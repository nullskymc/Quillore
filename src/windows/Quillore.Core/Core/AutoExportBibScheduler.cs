namespace Quillore.Windows.Core;

/// <summary>
/// Coalesces BibTeX auto-export triggers per vault onto a single-flight background worker
/// with a short trailing debounce window. Acquires a <see cref="VaultSessionCoordinator.VaultLease"/>
/// for each run so vault switches and window shutdown drain cleanly without using a disposed
/// <see cref="VaultDatabase"/>.
/// </summary>
public sealed class AutoExportBibScheduler : IDisposable
{
    public static readonly TimeSpan DefaultDebounceDelay = TimeSpan.FromMilliseconds(300);

    private readonly VaultSessionCoordinator _vault;
    private readonly AutoExportBibStore _store;
    private readonly TimeSpan _debounceDelay;
    private readonly object _gate = new();

    private CancellationTokenSource? _debounceCts;
    private TaskCompletionSource? _idleTcs;
    private long _generation;
    private long _exportPassCount;
    private bool _pending;
    private bool _running;
    private bool _flushRequested;
    private bool _disposed;

    internal Action<VaultDatabase, AutoExportBibStore, CancellationToken>? ExportOverride { get; set; }

    internal long ExportPassCount => Interlocked.Read(ref _exportPassCount);

    public AutoExportBibScheduler(
        VaultSessionCoordinator vault,
        AutoExportBibStore store,
        TimeSpan? debounceDelay = null)
    {
        _vault = vault ?? throw new ArgumentNullException(nameof(vault));
        _store = store ?? throw new ArgumentNullException(nameof(store));
        var delay = debounceDelay ?? DefaultDebounceDelay;
        _debounceDelay = delay < TimeSpan.Zero ? TimeSpan.Zero : delay;
    }

    /// <summary>
    /// Non-blocking trigger for a debounced background BibTeX auto-export pass.
    /// Rapid calls coalesce into a single trailing pass; calls arriving while a pass is active
    /// schedule one trailing pass after the active pass completes.
    /// </summary>
    public void Schedule()
    {
        lock (_gate)
        {
            if (_disposed) return;

            _pending = true;
            _generation++;
            EnsureIdleTcsLocked();

            if (_running)
            {
                return;
            }

            StartDebounceLocked(_generation);
        }
    }

    /// <summary>
    /// Cancels any pending (not yet started) debounced export pass, e.g. before switching vaults.
    /// An already running pass will observe its canceled <see cref="VaultSessionCoordinator.VaultLease.Token"/>
    /// and release its lease cleanly.
    /// </summary>
    public void CancelPending()
    {
        lock (_gate)
        {
            _pending = false;
            _flushRequested = false;
            _generation++;
            CancelDebounceLocked();
            if (!_running)
            {
                CompleteIdleTcsLocked();
            }
        }
    }

    /// <summary>
    /// Deterministically flushes any pending or in-flight auto-export work, bypassing remaining
    /// debounce delay and awaiting completion of the active pass (and any trailing pass).
    /// </summary>
    internal Task FlushAsync(CancellationToken ct = default)
    {
        Task waitTask;
        bool shouldStart = false;

        lock (_gate)
        {
            if (!_pending && !_running)
            {
                return Task.CompletedTask;
            }

            EnsureIdleTcsLocked();
            waitTask = _idleTcs!.Task;

            if (_pending && !_running && !_disposed)
            {
                _running = true;
                _pending = false;
                _flushRequested = false;
                _generation++;
                CancelDebounceLocked();
                shouldStart = true;
            }
            else if (_running && !_disposed)
            {
                _flushRequested = true;
            }
        }

        if (shouldStart)
        {
            _ = Task.Run(RunLoop);
        }

        return ct.CanBeCanceled ? waitTask.WaitAsync(ct) : waitTask;
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            _pending = false;
            _flushRequested = false;
            _generation++;
            CancelDebounceLocked();
            if (!_running)
            {
                CompleteIdleTcsLocked();
            }
        }
    }

    private void EnsureIdleTcsLocked()
    {
        if (_idleTcs is null || _idleTcs.Task.IsCompleted)
        {
            _idleTcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        }
    }

    private void CompleteIdleTcsLocked()
    {
        var tcs = _idleTcs;
        _idleTcs = null;
        tcs?.TrySetResult();
    }

    private void CancelDebounceLocked()
    {
        var cts = _debounceCts;
        _debounceCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch (ObjectDisposedException) { }
        }
    }

    private void StartDebounceLocked(long generation)
    {
        CancelDebounceLocked();
        if (_debounceDelay == TimeSpan.Zero)
        {
            _ = Task.Run(() => TryStartRun(generation, cts: null));
            return;
        }

        var cts = new CancellationTokenSource();
        _debounceCts = cts;
        _ = WaitAndStartRunAsync(generation, cts);
    }

    private async Task WaitAndStartRunAsync(long generation, CancellationTokenSource cts)
    {
        using (cts)
        {
            try
            {
                await Task.Delay(_debounceDelay, cts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (ObjectDisposedException)
            {
                return;
            }
        }

        await Task.Run(() => TryStartRun(generation, cts)).ConfigureAwait(false);
    }

    private void TryStartRun(long generation, CancellationTokenSource? cts)
    {
        bool shouldStart = false;
        lock (_gate)
        {
            if (cts is not null && ReferenceEquals(_debounceCts, cts))
            {
                _debounceCts = null;
            }

            if (_disposed || !_pending || _running || _generation != generation)
            {
                return;
            }

            _running = true;
            _pending = false;
            _flushRequested = false;
            shouldStart = true;
        }

        if (shouldStart)
        {
            RunLoop();
        }
    }

    private void RunLoop()
    {
        while (true)
        {
            ExecuteSinglePass();

            lock (_gate)
            {
                if (_disposed)
                {
                    _running = false;
                    _pending = false;
                    _flushRequested = false;
                    CompleteIdleTcsLocked();
                    return;
                }

                if (_pending)
                {
                    if (_flushRequested || _debounceDelay == TimeSpan.Zero)
                    {
                        _pending = false;
                        _flushRequested = false;
                        continue;
                    }

                    _running = false;
                    StartDebounceLocked(_generation);
                    return;
                }

                _running = false;
                _flushRequested = false;
                CompleteIdleTcsLocked();
                return;
            }
        }
    }

    private void ExecuteSinglePass()
    {
        using var lease = _vault.TryAcquireLease();
        if (lease is null || lease.Token.IsCancellationRequested)
        {
            return;
        }

        Interlocked.Increment(ref _exportPassCount);
        try
        {
            var overrideAction = ExportOverride;
            if (overrideAction is not null)
            {
                overrideAction(lease.Db, _store, lease.Token);
            }
            else
            {
                VaultSyncService.RunAutoExportBibSafe(lease.Db, _store, lease.Token);
            }
        }
        catch
        {
            // Never allow background auto-export exceptions to escape unobserved.
        }
    }
}
