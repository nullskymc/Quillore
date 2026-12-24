namespace Quillore.Windows.Core.Search;

/// <summary>
/// Writer-preferring asynchronous reader-writer lock used to coordinate concurrent
/// embedder leases (shared readers) with exclusive model swap/uninstall operations (writers).
/// </summary>
internal sealed class AsyncReaderWriterLock : IDisposable
{
    private sealed class Waiter
    {
        public TaskCompletionSource<IDisposable> Tcs { get; } =
            new(TaskCreationOptions.RunContinuationsAsynchronously);
        public CancellationTokenRegistration Registration;
        public bool Completed;
    }

    private sealed class ReadReleaser : IDisposable
    {
        private AsyncReaderWriterLock? _owner;

        public ReadReleaser(AsyncReaderWriterLock owner) => _owner = owner;

        public void Dispose()
        {
            var owner = Interlocked.Exchange(ref _owner, null);
            owner?.ExitReadLock();
        }
    }

    private sealed class WriteReleaser : IDisposable
    {
        private AsyncReaderWriterLock? _owner;

        public WriteReleaser(AsyncReaderWriterLock owner) => _owner = owner;

        public void Dispose()
        {
            var owner = Interlocked.Exchange(ref _owner, null);
            owner?.ExitWriteLock();
        }
    }

    private readonly object _sync = new();
    private readonly Queue<Waiter> _waitingReaders = new();
    private readonly Queue<Waiter> _waitingWriters = new();
    private int _activeReaders;
    private int _pendingWriters;
    private bool _writerActive;
    private bool _disposed;

    public Task<IDisposable> EnterReadLockAsync(CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();

        Waiter waiter;
        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);

            if (!_writerActive && _pendingWriters == 0)
            {
                _activeReaders++;
                return Task.FromResult<IDisposable>(new ReadReleaser(this));
            }

            waiter = new Waiter();
            _waitingReaders.Enqueue(waiter);
        }

        if (ct.CanBeCanceled)
        {
            waiter.Registration = ct.Register(static state =>
            {
                var (self, w, token) = ((AsyncReaderWriterLock, Waiter, CancellationToken))state!;
                self.CancelReaderWaiter(w, token);
            }, (this, waiter, ct));
        }

        return waiter.Tcs.Task;
    }

    public Task<IDisposable> EnterWriteLockAsync(
        CancellationToken ct = default,
        Action? onWriterQueued = null)
    {
        ct.ThrowIfCancellationRequested();

        Waiter? waiter = null;
        IDisposable? immediateReleaser = null;

        lock (_sync)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);

            if (!_writerActive && _activeReaders == 0 && _pendingWriters == 0)
            {
                _writerActive = true;
                immediateReleaser = new WriteReleaser(this);
            }
            else
            {
                _pendingWriters++;
                waiter = new Waiter();
                _waitingWriters.Enqueue(waiter);
            }
        }

        if (immediateReleaser is not null)
        {
            try
            {
                onWriterQueued?.Invoke();
            }
            catch
            {
                immediateReleaser.Dispose();
                throw;
            }
            return Task.FromResult(immediateReleaser);
        }

        try
        {
            onWriterQueued?.Invoke();
        }
        catch
        {
            CancelWriterWaiter(waiter!, CancellationToken.None, setCanceled: false);
            throw;
        }

        if (ct.CanBeCanceled)
        {
            waiter!.Registration = ct.Register(static state =>
            {
                var (self, w, token) = ((AsyncReaderWriterLock, Waiter, CancellationToken))state!;
                self.CancelWriterWaiter(w, token, setCanceled: true);
            }, (this, waiter, ct));
        }

        return waiter!.Tcs.Task;
    }

    private void ExitReadLock()
    {
        Waiter? writerToWake = null;

        lock (_sync)
        {
            _activeReaders--;
            if (_activeReaders == 0 && !_writerActive && !_disposed)
            {
                writerToWake = TryDequeueNextWriterLocked();
                if (writerToWake is not null)
                {
                    _writerActive = true;
                }
            }
        }

        if (writerToWake is not null)
        {
            writerToWake.Registration.Dispose();
            writerToWake.Tcs.TrySetResult(new WriteReleaser(this));
        }
    }

    private void ExitWriteLock()
    {
        Waiter? writerToWake = null;
        List<Waiter>? readersToWake = null;

        lock (_sync)
        {
            _writerActive = false;
            if (!_disposed)
            {
                writerToWake = TryDequeueNextWriterLocked();
                if (writerToWake is not null)
                {
                    _writerActive = true;
                }
                else
                {
                    readersToWake = DequeueAllReadersLocked();
                }
            }
        }

        if (writerToWake is not null)
        {
            writerToWake.Registration.Dispose();
            writerToWake.Tcs.TrySetResult(new WriteReleaser(this));
        }
        else if (readersToWake is not null)
        {
            foreach (var reader in readersToWake)
            {
                reader.Registration.Dispose();
                reader.Tcs.TrySetResult(new ReadReleaser(this));
            }
        }
    }

    private void CancelReaderWaiter(Waiter waiter, CancellationToken ct)
    {
        bool shouldCancel = false;
        lock (_sync)
        {
            if (!waiter.Completed)
            {
                waiter.Completed = true;
                shouldCancel = true;
            }
        }

        if (shouldCancel)
        {
            waiter.Registration.Dispose();
            waiter.Tcs.TrySetCanceled(ct);
        }
    }

    private void CancelWriterWaiter(Waiter waiter, CancellationToken ct, bool setCanceled)
    {
        bool shouldCancel = false;
        List<Waiter>? readersToWake = null;

        lock (_sync)
        {
            if (!waiter.Completed)
            {
                waiter.Completed = true;
                _pendingWriters--;
                shouldCancel = true;

                if (!_writerActive && _pendingWriters == 0 && !_disposed)
                {
                    readersToWake = DequeueAllReadersLocked();
                }
            }
        }

        if (shouldCancel)
        {
            waiter.Registration.Dispose();
            if (setCanceled)
            {
                waiter.Tcs.TrySetCanceled(ct);
            }
        }

        if (readersToWake is not null)
        {
            foreach (var reader in readersToWake)
            {
                reader.Registration.Dispose();
                reader.Tcs.TrySetResult(new ReadReleaser(this));
            }
        }
    }

    private Waiter? TryDequeueNextWriterLocked()
    {
        while (_waitingWriters.Count > 0)
        {
            var candidate = _waitingWriters.Dequeue();
            if (candidate.Completed)
            {
                continue;
            }
            candidate.Completed = true;
            _pendingWriters--;
            return candidate;
        }
        return null;
    }

    private List<Waiter>? DequeueAllReadersLocked()
    {
        List<Waiter>? list = null;
        while (_waitingReaders.Count > 0)
        {
            var candidate = _waitingReaders.Dequeue();
            if (candidate.Completed)
            {
                continue;
            }
            candidate.Completed = true;
            _activeReaders++;
            list ??= new List<Waiter>();
            list.Add(candidate);
        }
        return list;
    }

    public void Dispose()
    {
        List<Waiter>? toFault = null;
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;

            while (_waitingReaders.Count > 0)
            {
                var w = _waitingReaders.Dequeue();
                if (!w.Completed)
                {
                    w.Completed = true;
                    toFault ??= new List<Waiter>();
                    toFault.Add(w);
                }
            }

            while (_waitingWriters.Count > 0)
            {
                var w = _waitingWriters.Dequeue();
                if (!w.Completed)
                {
                    w.Completed = true;
                    _pendingWriters--;
                    toFault ??= new List<Waiter>();
                    toFault.Add(w);
                }
            }
        }

        if (toFault is not null)
        {
            foreach (var waiter in toFault)
            {
                waiter.Registration.Dispose();
                waiter.Tcs.TrySetException(new ObjectDisposedException(nameof(AsyncReaderWriterLock)));
            }
        }
    }
}
