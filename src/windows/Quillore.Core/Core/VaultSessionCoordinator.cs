namespace Quillore.Windows.Core;

/// <summary>
/// Coordinates the lifetime of the active <see cref="VaultDatabase"/> and <see cref="PostgresSyncClient"/>
/// across concurrent background operations, vault switches, and window shutdown.
/// In-flight operations acquire a <see cref="VaultLease"/>; switching or closing cancels the old session
/// and defers disposing the old <see cref="VaultDatabase"/> until all active leases have completed.
/// </summary>
public sealed class VaultSessionCoordinator : IAsyncDisposable, IDisposable
{
    internal sealed class Session
    {
        public VaultDatabase Db { get; }
        public PostgresSyncClient Pg { get; }
        public CancellationTokenSource Cts { get; } = new();
        public SemaphoreSlim SyncGate { get; } = new(1, 1);

        private readonly object _syncStatusLock = new();
        private string _syncStatusState = "idle";
        private long? _lastSyncedAt;
        private string? _lastSyncError;

        private readonly TaskCompletionSource _drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
        // Starts at 1 for coordinator ownership.
        private int _refCount = 1;
        private int _disposed;

        public Session(VaultDatabase db, HttpClient? httpClient = null)
        {
            Db = db;
            Pg = new PostgresSyncClient(db, httpClient);
        }

        public (string State, long? LastSyncedAt, string? LastError) GetSyncStatusSnapshot()
        {
            lock (_syncStatusLock)
            {
                return (_syncStatusState, _lastSyncedAt, _lastSyncError);
            }
        }

        public void SetSyncStatus(string state, long? lastSyncedAt = null, string? lastError = null, bool preserveLastSyncedAt = false)
        {
            lock (_syncStatusLock)
            {
                _syncStatusState = state;
                if (!preserveLastSyncedAt) _lastSyncedAt = lastSyncedAt;
                _lastSyncError = lastError;
            }
        }

        public bool TryAddRef()
        {
            while (true)
            {
                int current = Volatile.Read(ref _refCount);
                if (current <= 0) return false;
                if (Interlocked.CompareExchange(ref _refCount, current + 1, current) == current)
                {
                    return true;
                }
            }
        }

        public void ReleaseRef()
        {
            int remaining = Interlocked.Decrement(ref _refCount);
            if (remaining == 0)
            {
                DisposeCore();
            }
        }

        public void RequestCancel()
        {
            try { Cts.Cancel(); } catch (ObjectDisposedException) { }
        }

        public Task DrainedTask => _drained.Task;

        private void DisposeCore()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            try
            {
                Pg.Dispose();
            }
            finally
            {
                try
                {
                    Db.Dispose();
                }
                finally
                {
                    Cts.Dispose();
                    SyncGate.Dispose();
                    _drained.TrySetResult();
                }
            }
        }
    }

    public sealed class VaultLease : IDisposable
    {
        private Session? _session;

        internal VaultLease(Session session)
        {
            _session = session;
            Db = session.Db;
            Pg = session.Pg;
            Token = session.Cts.Token;
            SyncGate = session.SyncGate;
        }

        public VaultDatabase Db { get; }
        public PostgresSyncClient Pg { get; }
        public CancellationToken Token { get; }
        public SemaphoreSlim SyncGate { get; }

        public (string State, long? LastSyncedAt, string? LastError) GetSyncStatusSnapshot() =>
            _session?.GetSyncStatusSnapshot() ?? ("idle", null, null);

        public void SetSyncStatus(string state, long? lastSyncedAt = null, string? lastError = null, bool preserveLastSyncedAt = false) =>
            _session?.SetSyncStatus(state, lastSyncedAt, lastError, preserveLastSyncedAt);

        public void Dispose()
        {
            var s = Interlocked.Exchange(ref _session, null);
            s?.ReleaseRef();
        }
    }

    private readonly SemaphoreSlim _switchGate = new(1, 1);
    private readonly object _currentLock = new();
    private readonly HttpClient? _httpClient;
    private Session? _current;
    private bool _closed;

    public VaultSessionCoordinator(string initialVaultDir, HttpClient? httpClient = null)
    {
        _httpClient = httpClient;
        _current = new Session(new VaultDatabase(initialVaultDir), _httpClient);
    }

    public string CurrentVaultRoot
    {
        get
        {
            lock (_currentLock)
            {
                return _current?.Db.VaultRoot ?? throw new ObjectDisposedException(nameof(VaultSessionCoordinator));
            }
        }
    }

    /// <summary>
    /// Attempts to acquire a lease on the currently active vault session.
    /// Returns <c>null</c> if the coordinator is closed.
    /// </summary>
    public VaultLease? TryAcquireLease()
    {
        lock (_currentLock)
        {
            if (_closed || _current is null) return null;
            return _current.TryAddRef() ? new VaultLease(_current) : null;
        }
    }

    /// <summary>
    /// Acquires a lease on the currently active vault session or throws <see cref="ObjectDisposedException"/> if closed.
    /// </summary>
    public VaultLease AcquireLease() =>
        TryAcquireLease() ?? throw new ObjectDisposedException(nameof(VaultSessionCoordinator));

    /// <summary>
    /// Opens a new vault database on a background thread, atomically swaps it in,
    /// cancels the previous session, and waits for all in-flight leases on the old vault to drain
    /// before returning (disposing the old <see cref="VaultDatabase"/> cleanly).
    /// </summary>
    public async Task<string> SwitchVaultAsync(string newVaultDir, Action? onBeforeSwitch = null)
    {
        await _switchGate.WaitAsync().ConfigureAwait(false);
        try
        {
            if (_closed) throw new ObjectDisposedException(nameof(VaultSessionCoordinator));

            onBeforeSwitch?.Invoke();

            var newDb = await Task.Run(() => new VaultDatabase(newVaultDir)).ConfigureAwait(false);
            var nextSession = new Session(newDb, _httpClient);
            Session? oldSession;

            lock (_currentLock)
            {
                if (_closed)
                {
                    nextSession.ReleaseRef();
                    throw new ObjectDisposedException(nameof(VaultSessionCoordinator));
                }
                oldSession = _current;
                _current = nextSession;
            }

            if (oldSession is not null)
            {
                oldSession.RequestCancel();
                oldSession.ReleaseRef();
                await oldSession.DrainedTask.ConfigureAwait(false);
            }

            return nextSession.Db.DbPath;
        }
        finally
        {
            _switchGate.Release();
        }
    }

    /// <summary>
    /// Initiates non-blocking shutdown (suitable for UI window Closed handlers):
    /// cancels the active session and releases coordinator ownership so the underlying
    /// <see cref="VaultDatabase"/> is disposed as soon as any in-flight leases finish.
    /// </summary>
    public Task BeginClose(Action? onBeforeClose = null)
    {
        Session? oldSession;
        lock (_currentLock)
        {
            if (_closed) return Task.CompletedTask;
            _closed = true;
            oldSession = _current;
            _current = null;
        }

        onBeforeClose?.Invoke();

        if (oldSession is not null)
        {
            oldSession.RequestCancel();
            oldSession.ReleaseRef();
            return oldSession.DrainedTask;
        }

        return Task.CompletedTask;
    }

    public async ValueTask DisposeAsync()
    {
        await BeginClose().ConfigureAwait(false);
        _switchGate.Dispose();
    }

    public void Dispose()
    {
        BeginClose().GetAwaiter().GetResult();
        _switchGate.Dispose();
    }
}
