using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class AutoExportBibSchedulerTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _vaultDir;
    private readonly string _userConfigPath;
    private readonly VaultSessionCoordinator _vault;
    private readonly OnnxSearchService _search;
    private readonly InMemoryCredentialStore _credentials;
    private readonly HttpClient _http;
    private readonly S3BlobClient _blobs;
    private readonly GoogleDriveClient _google;
    private readonly FakeRpcHostAdapter _host;
    private readonly RpcDispatcher _rpc;

    public AutoExportBibSchedulerTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-autoexport-sched-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        _userConfigPath = Path.Combine(_tempRoot, "user-config", "config.json");
        Directory.CreateDirectory(_vaultDir);

        _vault = new VaultSessionCoordinator(_vaultDir);
        _search = new OnnxSearchService();
        _credentials = new InMemoryCredentialStore();
        _http = new HttpClient();
        _blobs = new S3BlobClient(_http);
        _google = new GoogleDriveClient(_credentials, _http);
        _host = new FakeRpcHostAdapter(_vaultDir);
        _rpc = new RpcDispatcher(
            _vault,
            _credentials,
            _blobs,
            _search,
            _google,
            _host,
            _http,
            userConfigPath: _userConfigPath);
    }

    public void Dispose()
    {
        _rpc.Dispose();
        _search.Dispose();
        _vault.Dispose();
        _http.Dispose();
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private async Task<JsonElement> CallOkAsync(string method, object? parameters = null)
    {
        var raw = JsonSerializer.Serialize(new
        {
            id = Guid.NewGuid().ToString("N"),
            method,
            @params = parameters ?? new { },
        });
        var envelope = await _rpc.HandleMessageAsync(raw);
        Assert.True(envelope.response.ok, $"{method} failed: {envelope.response.error?.message}");
        return JsonDocument.Parse(JsonSerializer.Serialize(envelope.response.result)).RootElement.Clone();
    }

    [Fact]
    public async Task ExportBibTeX_UsesWalReadConnection_AndCompletesWhileSyncRootIsHeld()
    {
        var parentCol = (await CallOkAsync("collections.create", new { name = "Parent" })).GetProperty("key").GetString()!;
        var childCol = (await CallOkAsync("collections.create", new { name = "Child", parentKey = parentCol })).GetProperty("key").GetString()!;
        var created = await CallOkAsync("items.create", new
        {
            title = "Concurrent WAL Export Paper",
            itemType = "journalArticle",
            authors = new[] { "Grace Hopper" },
            year = 2025,
            collectionKeys = new[] { childCol },
        });
        var itemKey = created.GetProperty("itemKey").GetString()!;

        using var lease = _vault.AcquireLease();
        var db = lease.Db;
        int readConnectionsOpened = 0;
        db.OnReadConnectionOpened = _ => Interlocked.Increment(ref readConnectionsOpened);

        using var lockAcquired = new ManualResetEventSlim(false);
        using var releaseLock = new ManualResetEventSlim(false);

        var holderTask = Task.Run(() =>
        {
            lock (db.SyncRoot)
            {
                lockAcquired.Set();
                releaseLock.Wait(TimeSpan.FromSeconds(10));
            }
        });

        Assert.True(lockAcquired.Wait(TimeSpan.FromSeconds(5)), "Failed to acquire db.SyncRoot on holder thread.");
        try
        {
            var exportTask = Task.Run(() =>
            {
                var allEntries = LibraryCliService.ExportBibTeX(db, col: null, keysCsv: null);
                var colEntries = LibraryCliService.ExportBibTeX(db, col: parentCol, keysCsv: null);
                var keyEntries = LibraryCliService.ExportBibTeX(db, col: null, keysCsv: itemKey);
                return (allEntries, colEntries, keyEntries);
            });

            var completed = await Task.WhenAny(exportTask, Task.Delay(TimeSpan.FromSeconds(5)));
            Assert.Same(exportTask, completed);

            var (allEntries, colEntries, keyEntries) = await exportTask;
            Assert.Single(allEntries);
            Assert.Single(colEntries);
            Assert.Single(keyEntries);
            Assert.Contains("Concurrent WAL Export Paper", allEntries[0].Bibtex);
            Assert.Contains("Concurrent WAL Export Paper", colEntries[0].Bibtex);
            Assert.Contains("Concurrent WAL Export Paper", keyEntries[0].Bibtex);
            Assert.True(Volatile.Read(ref readConnectionsOpened) >= 3,
                $"Expected at least 3 WAL read connections opened, got {readConnectionsOpened}.");
        }
        finally
        {
            releaseLock.Set();
            await holderTask;
            db.OnReadConnectionOpened = null;
        }
    }

    [Fact]
    public async Task MutationRpcs_ReturnWithoutWaitingForAutoExport()
    {
        var bibPath = Path.Combine(_tempRoot, "exports", "nonblocking.bib");
        await CallOkAsync("collections.setAutoExportBib", new
        {
            collectionKey = "all",
            outputPath = bibPath,
            enabled = true,
        });

        using var exportEntered = new ManualResetEventSlim(false);
        using var allowExportFinish = new ManualResetEventSlim(false);
        int exportRuns = 0;

        _rpc.AutoExportBibScheduler.ExportOverride = (db, store, ct) =>
        {
            Interlocked.Increment(ref exportRuns);
            exportEntered.Set();
            allowExportFinish.Wait(TimeSpan.FromSeconds(10));
            VaultSyncService.RunAutoExportBibSafe(db, store, ct);
        };

        try
        {
            // Even when ExportOverride blocks until allowExportFinish is signaled,
            // mutation RPCs must return immediately without waiting for export.
            var createTask = CallOkAsync("items.create", new
            {
                title = "Non-Blocking Create Paper",
                itemType = "journalArticle",
                year = 2025,
            });
            var createDone = await Task.WhenAny(createTask, Task.Delay(TimeSpan.FromSeconds(2)));
            Assert.Same(createTask, createDone);
            var itemKey = (await createTask).GetProperty("itemKey").GetString()!;

            // Trigger an export pass so the single-flight worker is actively blocked inside ExportOverride.
            var flushTask = _rpc.FlushAutoExportBibAsync();
            Assert.True(exportEntered.Wait(TimeSpan.FromSeconds(5)), "Expected background export to start.");

            // A subsequent mutation RPC must still complete immediately while export is blocked.
            var updateTask = CallOkAsync("items.update", new
            {
                itemKey,
                title = "Non-Blocking Update Paper",
            });
            var updateDone = await Task.WhenAny(updateTask, Task.Delay(TimeSpan.FromSeconds(2)));
            Assert.Same(updateTask, updateDone);
            await updateTask;

            // Unblock export and flush trailing pass.
            allowExportFinish.Set();
            await flushTask;
            await _rpc.FlushAutoExportBibAsync();

            Assert.True(Volatile.Read(ref exportRuns) >= 1);
            Assert.Contains("Non-Blocking Update Paper", File.ReadAllText(bibPath));
        }
        finally
        {
            allowExportFinish.Set();
            _rpc.AutoExportBibScheduler.ExportOverride = null;
        }
    }

    [Fact]
    public async Task ItemsUpdateState_DoesNotScheduleOrExecuteAutoExport()
    {
        var itemKey = (await CallOkAsync("items.create", new
        {
            title = "State Toggle Paper",
            itemType = "journalArticle",
            year = 2025,
        })).GetProperty("itemKey").GetString()!;
        await _rpc.FlushAutoExportBibAsync();

        var bibPath = Path.Combine(_tempRoot, "exports", "state-check.bib");
        await CallOkAsync("collections.setAutoExportBib", new
        {
            collectionKey = "all",
            outputPath = bibPath,
            enabled = true,
        });

        var beforeCount = _rpc.AutoExportBibScheduler.ExportPassCount;
        var beforeText = File.ReadAllText(bibPath);

        await CallOkAsync("items.updateState", new
        {
            itemKey,
            starred = true,
            readStatus = "reading",
            coverAnnotationKey = "ANN_STATE",
        });

        // Flush and wait briefly beyond the debounce window to verify zero passes run.
        await _rpc.FlushAutoExportBibAsync();
        await Task.Delay(400);

        Assert.Equal(beforeCount, _rpc.AutoExportBibScheduler.ExportPassCount);
        Assert.Equal(beforeText, File.ReadAllText(bibPath));
    }

    [Fact]
    public async Task RapidMutations_CoalesceIntoFewerExportPasses_AndReflectLatestState()
    {
        var bibPath = Path.Combine(_tempRoot, "exports", "coalesce.bib");
        await CallOkAsync("collections.setAutoExportBib", new
        {
            collectionKey = "all",
            outputPath = bibPath,
            enabled = true,
        });

        var itemKey = (await CallOkAsync("items.create", new
        {
            title = "Initial Coalesce Paper",
            itemType = "journalArticle",
            year = 2025,
        })).GetProperty("itemKey").GetString()!;
        await _rpc.FlushAutoExportBibAsync();

        var passesBefore = _rpc.AutoExportBibScheduler.ExportPassCount;
        const int mutationCount = 10;
        for (int i = 1; i <= mutationCount; i++)
        {
            await CallOkAsync("items.update", new
            {
                itemKey,
                title = $"Coalesced Revision {i}",
            });
        }

        await _rpc.FlushAutoExportBibAsync();
        var passesRun = _rpc.AutoExportBibScheduler.ExportPassCount - passesBefore;

        Assert.True(passesRun >= 1 && passesRun < mutationCount,
            $"Expected rapid mutations to coalesce (1 <= passes < {mutationCount}), got {passesRun}.");
        var bibContent = File.ReadAllText(bibPath);
        Assert.Contains($"Coalesced Revision {mutationCount}", bibContent);
        Assert.DoesNotContain("Coalesced Revision 1}", bibContent);
    }

    [Fact]
    public async Task Scheduler_SingleFlight_RunsExactlyOneTrailingPassForMidExportMutations()
    {
        var store = new AutoExportBibStore(_userConfigPath);
        using var scheduler = new AutoExportBibScheduler(_vault, store, TimeSpan.FromMilliseconds(20));

        using var firstStarted = new ManualResetEventSlim(false);
        using var allowFirstFinish = new ManualResetEventSlim(false);
        int active = 0;
        int maxActive = 0;
        int totalPasses = 0;

        scheduler.ExportOverride = (_, _, _) =>
        {
            var cur = Interlocked.Increment(ref active);
            while (true)
            {
                var prev = Volatile.Read(ref maxActive);
                if (cur <= prev || Interlocked.CompareExchange(ref maxActive, cur, prev) == prev) break;
            }

            try
            {
                var pass = Interlocked.Increment(ref totalPasses);
                if (pass == 1)
                {
                    firstStarted.Set();
                    allowFirstFinish.Wait(TimeSpan.FromSeconds(10));
                }
            }
            finally
            {
                Interlocked.Decrement(ref active);
            }
        };

        scheduler.Schedule();
        Assert.True(firstStarted.Wait(TimeSpan.FromSeconds(5)), "First export pass did not start.");

        // Fire 5 mutations while pass 1 is actively running.
        for (int i = 0; i < 5; i++)
        {
            scheduler.Schedule();
        }

        allowFirstFinish.Set();
        await scheduler.FlushAsync();

        Assert.Equal(1, maxActive);
        Assert.Equal(2, totalPasses);
    }

    [Fact]
    public async Task VaultSwitchAndDispose_CancelPendingAndDrainActiveLeaseCleanly()
    {
        var vault2Dir = Path.Combine(_tempRoot, "vault-2");
        Directory.CreateDirectory(vault2Dir);
        using var localVault = new VaultSessionCoordinator(_vaultDir);
        var store = new AutoExportBibStore(_userConfigPath);
        using var scheduler = new AutoExportBibScheduler(localVault, store, TimeSpan.FromMilliseconds(50));

        // 1. Pending debounce timer canceled before vault switch -> never runs on old vault.
        int canceledRuns = 0;
        scheduler.ExportOverride = (_, _, _) => Interlocked.Increment(ref canceledRuns);
        scheduler.Schedule();
        await localVault.SwitchVaultAsync(vault2Dir, () => scheduler.CancelPending());
        await Task.Delay(120);
        Assert.Equal(0, Volatile.Read(ref canceledRuns));

        // 2. Active export pass running during coordinator shutdown -> observes cancellation and drains lease cleanly.
        using var passStarted = new ManualResetEventSlim(false);
        using var allowExit = new ManualResetEventSlim(false);
        bool observedCancellation = false;

        scheduler.ExportOverride = (_, _, ct) =>
        {
            passStarted.Set();
            observedCancellation = ct.WaitHandle.WaitOne(TimeSpan.FromSeconds(5));
            allowExit.Wait(TimeSpan.FromSeconds(5));
        };

        scheduler.Schedule();
        Assert.True(passStarted.Wait(TimeSpan.FromSeconds(5)), "Active export pass did not start.");

        var closeTask = Task.Run(() =>
        {
            scheduler.Dispose();
            localVault.Dispose();
        });

        // Give Dispose a moment to cancel the session token, then release the export pass.
        await Task.Delay(50);
        allowExit.Set();

        var finished = await Task.WhenAny(closeTask, Task.Delay(TimeSpan.FromSeconds(5)));
        Assert.Same(closeTask, finished);
        await closeTask;
        Assert.True(observedCancellation, "Expected active export pass to observe lease token cancellation on shutdown.");
    }

    [Fact]
    public async Task SetAutoExportBib_InitialExportRemainsSynchronous()
    {
        await CallOkAsync("items.create", new
        {
            title = "Sync Initial Export Paper",
            itemType = "journalArticle",
            year = 2026,
        });

        var bibPath = Path.Combine(_tempRoot, "exports", "immediate.bib");
        await CallOkAsync("collections.setAutoExportBib", new
        {
            collectionKey = "all",
            outputPath = bibPath,
            enabled = true,
        });

        // Without calling FlushAutoExportBibAsync(), the target .bib file must already exist and be populated.
        Assert.True(File.Exists(bibPath));
        Assert.Contains("Sync Initial Export Paper", File.ReadAllText(bibPath));
    }

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _store = new();
        public void Set(string service, string account, string secret) => _store[(service, account)] = secret;
        public string? Get(string service, string account) => _store.TryGetValue((service, account), out var v) ? v : null;
        public void Delete(string service, string account) => _store.Remove((service, account));
    }

    private sealed class FakeRpcHostAdapter : IRpcHostAdapter
    {
        private readonly string _defaultVaultDir;
        public FakeRpcHostAdapter(string defaultVaultDir) => _defaultVaultDir = defaultVaultDir;
        public Task<string?> PickFolderAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default) => Task.FromResult<IReadOnlyList<string>>(Array.Empty<string>());
        public Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public bool OpenExternalUri(Uri uri) => true;
        public bool OpenLocalFile(string fullPath) => true;
        public bool RevealInFileManager(string fullPath) => true;
        public void OpenReaderWindow(string vaultRoot, string query) { }
        public void SetWindowTitle(string title) { }
        public void CloseWindow() { }
        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect) { }
        public void EmitEvent(string eventName, object? payload) { }
        public void SaveVaultRootConfig(string vaultDir) { }
        public string GetDefaultVaultDir() => _defaultVaultDir;
    }
}
