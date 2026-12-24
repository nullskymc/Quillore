namespace Quillore.Windows.Bridge;

/// <summary>
/// Registration handle returned by <see cref="WindowEventHub.Register"/>.
/// Exposes the unique <see cref="SubscriberId"/> for originator-aware event routing
/// and unregisters the subscriber (canceling any pending debounced notifications) on dispose.
/// </summary>
public sealed class WindowEventSubscription : IDisposable
{
    private WindowEventHub? _hub;

    public long SubscriberId { get; }

    internal WindowEventSubscription(WindowEventHub hub, long subscriberId)
    {
        _hub = hub;
        SubscriberId = subscriberId;
    }

    public void Dispose()
    {
        var hub = Interlocked.Exchange(ref _hub, null);
        hub?.Unregister(SubscriberId);
    }
}

/// <summary>
/// Thread-safe app-level event hub that broadcasts vault and sync events
/// (such as <c>vaultDidChange</c>, <c>sync.status</c>, <c>model.progress</c>,
/// and <c>search.indexProgress</c>) to every registered open window.
/// Kept in <c>Quillore.Core</c> with zero WinUI dependencies so multi-window
/// event fan-out, originator-aware <c>vaultDidChange</c> coalescing, and
/// vault-switch notifications can be unit tested directly.
/// </summary>
public sealed class WindowEventHub : IDisposable
{
    public static readonly TimeSpan DefaultVaultChangeDebounce = TimeSpan.FromMilliseconds(300);

    private readonly object _gate = new();
    private readonly Dictionary<long, SubscriberEntry> _subscribers = new();
    private readonly TimeSpan _vaultChangeDebounce;
    private long _nextId;
    private bool _disposed;

    public WindowEventHub(TimeSpan? vaultChangeDebounce = null)
    {
        var debounce = vaultChangeDebounce ?? DefaultVaultChangeDebounce;
        _vaultChangeDebounce = debounce < TimeSpan.Zero ? TimeSpan.Zero : debounce;
    }

    /// <summary>
    /// Raised after the shared <see cref="Core.VaultSessionCoordinator"/> switches vaults
    /// so the shell can close child reader windows before broadcasting <c>vaultDidChange</c>.
    /// </summary>
    public event Action<string>? VaultSwitched;

    public int SubscriberCount
    {
        get
        {
            lock (_gate)
            {
                return _subscribers.Count;
            }
        }
    }

    /// <summary>
    /// Registers a window event sink and returns a subscription handle carrying its unique
    /// <see cref="WindowEventSubscription.SubscriberId"/>. Disposing the handle unregisters
    /// the window and cancels any pending debounced notifications.
    /// </summary>
    public WindowEventSubscription Register(Action<string, object?> emitEvent)
    {
        ArgumentNullException.ThrowIfNull(emitEvent);
        long id;
        lock (_gate)
        {
            id = ++_nextId;
            if (!_disposed)
            {
                _subscribers[id] = new SubscriberEntry(id, emitEvent);
            }
        }
        return new WindowEventSubscription(this, id);
    }

    /// <summary>
    /// Broadcasts an event immediately to all currently registered windows.
    /// Exceptions thrown by individual targets are isolated so a closing window
    /// never interrupts delivery to other open windows.
    /// </summary>
    public void Broadcast(string eventName, object? payload)
    {
        Action<string, object?>[] snapshot;
        lock (_gate)
        {
            if (_disposed || _subscribers.Count == 0) return;
            snapshot = new Action<string, object?>[_subscribers.Count];
            var i = 0;
            foreach (var entry in _subscribers.Values)
            {
                snapshot[i++] = entry.Sink;
            }
        }

        foreach (var sink in snapshot)
        {
            try
            {
                sink(eventName, payload);
            }
            catch
            {
                // Best-effort per-window delivery; ignore closing/disposed window errors.
            }
        }
    }

    /// <summary>
    /// Schedules a coalesced <c>vaultDidChange</c> notification for a local UI mutation.
    /// The originating subscriber receives <c>{ type: "vaultDidChange", source: "local", mutationToken }</c>
    /// while all peer subscribers receive <c>{ type: "vaultDidChange", source: "external" }</c>.
    /// Pending <c>"external"</c> notifications are never downgraded to <c>"local"</c>.
    /// </summary>
    public void NotifyLocalVaultChanged(long? originatorSubscriberId, string? mutationToken = null)
    {
        var token = string.IsNullOrWhiteSpace(mutationToken)
            ? Guid.NewGuid().ToString("D")
            : mutationToken.Trim();

        lock (_gate)
        {
            if (_disposed || _subscribers.Count == 0) return;

            foreach (var entry in _subscribers.Values)
            {
                var isOriginator = originatorSubscriberId.HasValue && entry.Id == originatorSubscriberId.Value;
                ScheduleVaultChangeLocked(
                    entry,
                    source: isOriginator ? "local" : "external",
                    mutationToken: isOriginator ? token : null);
            }
        }
    }

    /// <summary>
    /// Schedules a coalesced <c>vaultDidChange</c> notification with <c>source: "external"</c>
    /// for all registered subscribers (used for vault switches, sync pulls, and conflict resolution).
    /// </summary>
    public void NotifyExternalVaultChanged()
    {
        lock (_gate)
        {
            if (_disposed || _subscribers.Count == 0) return;

            foreach (var entry in _subscribers.Values)
            {
                ScheduleVaultChangeLocked(entry, source: "external", mutationToken: null);
            }
        }
    }

    public void NotifyVaultSwitched(string newVaultDir)
    {
        var handlers = VaultSwitched;
        if (handlers is null) return;
        foreach (Action<string> handler in handlers.GetInvocationList())
        {
            try
            {
                handler(newVaultDir);
            }
            catch
            {
                // Never abort a vault switch because a listener failed.
            }
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            foreach (var entry in _subscribers.Values)
            {
                CancelPendingVaultChangeLocked(entry);
            }
            _subscribers.Clear();
        }
    }

    internal void Unregister(long id)
    {
        lock (_gate)
        {
            if (_subscribers.Remove(id, out var entry))
            {
                CancelPendingVaultChangeLocked(entry);
            }
        }
    }

    private void ScheduleVaultChangeLocked(SubscriberEntry entry, string source, string? mutationToken)
    {
        if (entry.HasPendingVaultChange
            && string.Equals(entry.PendingVaultChangeSource, "external", StringComparison.Ordinal)
            && string.Equals(source, "local", StringComparison.Ordinal))
        {
            // Never downgrade a pending external refresh to local.
            return;
        }

        entry.HasPendingVaultChange = true;
        entry.PendingVaultChangeSource = source;
        entry.PendingVaultChangeToken = string.Equals(source, "local", StringComparison.Ordinal)
            ? mutationToken
            : null;

        var generation = ++entry.PendingGeneration;
        entry.PendingTimer?.Dispose();
        entry.PendingTimer = new Timer(
            static state =>
            {
                var (hub, subscriberId, expectedGeneration) = ((WindowEventHub, long, long))state!;
                hub.FlushPendingVaultChange(subscriberId, expectedGeneration);
            },
            (this, entry.Id, generation),
            _vaultChangeDebounce,
            Timeout.InfiniteTimeSpan);
    }

    private void FlushPendingVaultChange(long subscriberId, long expectedGeneration)
    {
        Action<string, object?> sink;
        object payload;

        lock (_gate)
        {
            if (_disposed
                || !_subscribers.TryGetValue(subscriberId, out var entry)
                || !entry.HasPendingVaultChange
                || entry.PendingGeneration != expectedGeneration)
            {
                return;
            }

            var resolvedSource = entry.PendingVaultChangeSource;
            var resolvedToken = entry.PendingVaultChangeToken;
            sink = entry.Sink;

            entry.HasPendingVaultChange = false;
            entry.PendingVaultChangeSource = "external";
            entry.PendingVaultChangeToken = null;
            entry.PendingTimer?.Dispose();
            entry.PendingTimer = null;

            payload = string.Equals(resolvedSource, "local", StringComparison.Ordinal) && !string.IsNullOrEmpty(resolvedToken)
                ? new { type = "vaultDidChange", source = "local", mutationToken = resolvedToken }
                : new { type = "vaultDidChange", source = resolvedSource };
        }

        try
        {
            sink("vaultDidChange", payload);
        }
        catch
        {
            // Best-effort per-window delivery; ignore closing/disposed window errors.
        }
    }

    private static void CancelPendingVaultChangeLocked(SubscriberEntry entry)
    {
        entry.HasPendingVaultChange = false;
        entry.PendingVaultChangeSource = "external";
        entry.PendingVaultChangeToken = null;
        entry.PendingGeneration++;
        entry.PendingTimer?.Dispose();
        entry.PendingTimer = null;
    }

    private sealed class SubscriberEntry
    {
        public long Id { get; }
        public Action<string, object?> Sink { get; }
        public Timer? PendingTimer { get; set; }
        public bool HasPendingVaultChange { get; set; }
        public string PendingVaultChangeSource { get; set; } = "external";
        public string? PendingVaultChangeToken { get; set; }
        public long PendingGeneration { get; set; }

        public SubscriberEntry(long id, Action<string, object?> sink)
        {
            Id = id;
            Sink = sink;
        }
    }
}
