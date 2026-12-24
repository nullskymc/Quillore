using System.Text.Json;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class VaultSessionCoordinatorTests : IDisposable
{
    private readonly string _tempRoot;

    public VaultSessionCoordinatorTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-coord-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Fact]
    public async Task SwitchVaultAsync_WaitsForInFlightLeases_AndDisposesOldVaultCleanly()
    {
        var vaultA = Path.Combine(_tempRoot, "vaultA");
        var vaultB = Path.Combine(_tempRoot, "vaultB");

        await using var coordinator = new VaultSessionCoordinator(vaultA);

        using var leaseStarted = new ManualResetEventSlim(false);
        using var cancelObservedEvent = new ManualResetEventSlim(false);
        using var allowLeaseFinish = new ManualResetEventSlim(false);
        VaultDatabase? oldDbRef = null;
        bool observedCancel = false;

        var inFlightTask = Task.Factory.StartNew(() =>
        {
            using var lease = coordinator.AcquireLease();
            oldDbRef = lease.Db;
            leaseStarted.Set();

            // Wait until SwitchVaultAsync requests cancellation.
            observedCancel = lease.Token.WaitHandle.WaitOne(TimeSpan.FromSeconds(5));
            cancelObservedEvent.Set();
            allowLeaseFinish.Wait(TimeSpan.FromSeconds(5));

            // Even after SwitchVaultAsync started, the old DB must remain alive until this lease is disposed!
            var snap = lease.Db.GetLibrarySnapshot();
            Assert.NotNull(snap);
        }, TaskCreationOptions.LongRunning);

        Assert.True(leaseStarted.Wait(TimeSpan.FromSeconds(5)));

        var switchTask = coordinator.SwitchVaultAsync(vaultB);

        // Wait deterministically until SwitchVaultAsync has swapped and cancelled the old session.
        Assert.True(cancelObservedEvent.Wait(TimeSpan.FromSeconds(5)));
        Assert.False(switchTask.IsCompleted);

        // New requests already see Vault B!
        using (var newLease = coordinator.AcquireLease())
        {
            Assert.Equal(Path.GetFullPath(vaultB), newLease.Db.VaultRoot);
        }

        // Now allow the in-flight lease on Vault A to finish.
        allowLeaseFinish.Set();
        await inFlightTask;
        await switchTask;

        Assert.True(observedCancel, "Old session CancellationToken was not cancelled during SwitchVaultAsync.");
        Assert.NotNull(oldDbRef);

        // Old VaultDatabase must now be disposed.
        Assert.Throws<ObjectDisposedException>(() => oldDbRef!.OpenReadConnection());
    }

    [Fact]
    public async Task BeginClose_DrainsInFlightTasksWithoutDisposalErrors()
    {
        var vaultDir = Path.Combine(_tempRoot, "vaultClose");
        var coordinator = new VaultSessionCoordinator(vaultDir);

        var errors = new System.Collections.Concurrent.ConcurrentBag<Exception>();
        using var allStarted = new CountdownEvent(4);
        using var release = new ManualResetEventSlim(false);

        var workers = Enumerable.Range(0, 4).Select(i => Task.Factory.StartNew(() =>
        {
            try
            {
                using var lease = coordinator.AcquireLease();
                allStarted.Signal();
                release.Wait(TimeSpan.FromSeconds(5));
                _ = lease.Db.GetSyncState("k", "default");
            }
            catch (Exception ex)
            {
                errors.Add(ex);
            }
        }, TaskCreationOptions.LongRunning)).ToArray();

        Assert.True(allStarted.Wait(TimeSpan.FromSeconds(5)));

        var closeTask = coordinator.BeginClose();
        Assert.Null(coordinator.TryAcquireLease());
        Assert.False(closeTask.IsCompleted);

        release.Set();
        await Task.WhenAll(workers);
        await closeTask;

        Assert.Empty(errors);
        coordinator.Dispose();
    }

    [Fact]
    public async Task BeginClose_CalledTwiceWhileLeaseHeld_BothReturnIncompleteTaskUntilLeaseDisposed()
    {
        var vaultDir = Path.Combine(_tempRoot, "vaultDoubleClose");
        await using var coordinator = new VaultSessionCoordinator(vaultDir);

        var lease = coordinator.AcquireLease();
        var closeTask1 = coordinator.BeginClose();
        var closeTask2 = coordinator.BeginClose();

        Assert.Same(closeTask1, closeTask2);
        Assert.False(closeTask1.IsCompleted);
        Assert.False(closeTask2.IsCompleted);
        Assert.True(lease.Token.IsCancellationRequested);

        lease.Dispose();
        await Task.WhenAll(closeTask1, closeTask2).WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(closeTask1.IsCompletedSuccessfully);
        Assert.True(closeTask2.IsCompletedSuccessfully);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Dispose_WhileSwitchBlockedDrainingOldSession_CompletesWithoutObjectDisposedException(bool useAsyncDispose)
    {
        var vaultA = Path.Combine(_tempRoot, $"vaultA-drain-{useAsyncDispose}");
        var vaultB = Path.Combine(_tempRoot, $"vaultB-drain-{useAsyncDispose}");
        var coordinator = new VaultSessionCoordinator(vaultA);

        var oldLease = coordinator.AcquireLease();
        var switchTask = coordinator.SwitchVaultAsync(vaultB);

        // Wait until SwitchVaultAsync has swapped in Vault B and cancelled Vault A.
        Assert.True(oldLease.Token.WaitHandle.WaitOne(TimeSpan.FromSeconds(5)));
        Assert.False(switchTask.IsCompleted);

        // Start DisposeAsync / Dispose while SwitchVaultAsync still holds _switchGate awaiting oldSession.DrainedTask.
        var disposeTask = useAsyncDispose
            ? coordinator.DisposeAsync().AsTask()
            : Task.Run(() => coordinator.Dispose());

        // Dispose must not complete until the old session finishes draining and SwitchVaultAsync releases _switchGate.
        await Task.Delay(50);
        Assert.False(disposeTask.IsCompleted);

        oldLease.Dispose();

        // Both SwitchVaultAsync and Dispose/DisposeAsync must complete cleanly with zero ObjectDisposedException.
        var switchedPath = await switchTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.False(string.IsNullOrEmpty(switchedPath));
        await disposeTask.WaitAsync(TimeSpan.FromSeconds(5));

        // Repeated dispose must also be idempotent and safe.
        await coordinator.DisposeAsync();
        coordinator.Dispose();
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Dispose_WhileSwitchBlockedOpeningNewDatabase_DisposesNewDatabaseAndCompletesCleanly(bool useAsyncDispose)
    {
        var vaultA = Path.Combine(_tempRoot, $"vaultA-open-{useAsyncDispose}");
        var vaultB = Path.Combine(_tempRoot, $"vaultB-open-{useAsyncDispose}");
        using var openingNewDb = new ManualResetEventSlim(false);
        using var allowFinishOpen = new ManualResetEventSlim(false);
        VaultDatabase? createdNewDb = null;

        var coordinator = new VaultSessionCoordinator(
            vaultA,
            httpClient: null,
            databaseFactory: dir =>
            {
                var db = new VaultDatabase(dir);
                if (string.Equals(Path.GetFullPath(dir), Path.GetFullPath(vaultB), StringComparison.OrdinalIgnoreCase))
                {
                    createdNewDb = db;
                    openingNewDb.Set();
                    allowFinishOpen.Wait(TimeSpan.FromSeconds(5));
                }
                return db;
            });

        var switchTask = coordinator.SwitchVaultAsync(vaultB);
        Assert.True(openingNewDb.Wait(TimeSpan.FromSeconds(5)));

        // Start DisposeAsync / Dispose while SwitchVaultAsync is blocked inside Task.Run opening Vault B.
        var disposeTask = useAsyncDispose
            ? coordinator.DisposeAsync().AsTask()
            : Task.Run(() => coordinator.Dispose());

        await Task.Delay(50);
        Assert.False(disposeTask.IsCompleted);

        allowFinishOpen.Set();

        // SwitchVaultAsync should fail with ObjectDisposedException because the coordinator closed,
        // NOT leak createdNewDb, and NOT throw from _switchGate.Release().
        await Assert.ThrowsAsync<ObjectDisposedException>(() => switchTask.WaitAsync(TimeSpan.FromSeconds(5)));
        await disposeTask.WaitAsync(TimeSpan.FromSeconds(5));

        Assert.NotNull(createdNewDb);
        Assert.Throws<ObjectDisposedException>(() => createdNewDb!.OpenReadConnection());
    }
}
