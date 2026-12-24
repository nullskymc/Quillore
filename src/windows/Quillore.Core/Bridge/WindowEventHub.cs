namespace Quillore.Windows.Bridge;

/// <summary>
/// Thread-safe app-level event hub that broadcasts vault and sync events
/// (such as <c>vaultDidChange</c>, <c>sync.status</c>, <c>model.progress</c>,
/// and <c>search.indexProgress</c>) to every registered open window.
/// Kept in <c>Quillore.Core</c> with zero WinUI dependencies so multi-window
/// event fan-out and vault-switch notifications can be unit tested directly.
/// </summary>
public sealed class WindowEventHub
{
    private readonly object _gate = new();
    private readonly Dictionary<long, Action<string, object?>> _subscribers = new();
    private long _nextId;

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
    /// Registers a window event sink. Disposing the returned handle unregisters it.
    /// </summary>
    public IDisposable Register(Action<string, object?> emitEvent)
    {
        ArgumentNullException.ThrowIfNull(emitEvent);
        long id;
        lock (_gate)
        {
            id = ++_nextId;
            _subscribers[id] = emitEvent;
        }
        return new Subscription(this, id);
    }

    /// <summary>
    /// Broadcasts an event to all currently registered windows.
    /// Exceptions thrown by individual targets are isolated so a closing window
    /// never interrupts delivery to other open windows.
    /// </summary>
    public void Broadcast(string eventName, object? payload)
    {
        Action<string, object?>[] snapshot;
        lock (_gate)
        {
            if (_subscribers.Count == 0) return;
            snapshot = _subscribers.Values.ToArray();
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

    private void Unregister(long id)
    {
        lock (_gate)
        {
            _subscribers.Remove(id);
        }
    }

    private sealed class Subscription : IDisposable
    {
        private WindowEventHub? _hub;
        private readonly long _id;

        public Subscription(WindowEventHub hub, long id)
        {
            _hub = hub;
            _id = id;
        }

        public void Dispose()
        {
            var hub = Interlocked.Exchange(ref _hub, null);
            hub?.Unregister(_id);
        }
    }
}
