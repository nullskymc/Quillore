using System.Collections.Concurrent;
using System.Diagnostics;
using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class SyncAutoExportBibTests : IDisposable
{
    private const string TestEndpoint = "https://sync.example.test";
    private const string TestJwt = "test-jwt";

    private readonly string _tempRoot;

    public SyncAutoExportBibTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-sync-bib-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Fact]
    public async Task VaultSyncService_NoOpSync_PerformsZeroBibScansAndZeroWrites()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-noop");
        var bibPath = Path.Combine(_tempRoot, "exports", "noop.bib");
        var store = new AutoExportBibStore(Path.Combine(_tempRoot, "config-noop.json"));
        var creds = CreateConfiguredCredentials();

        using var db = new VaultDatabase(vaultRoot);
        store.SetRule(vaultRoot, "all", bibPath, enabled: true);

        bool afterPush = false;
        int postPushReadConnections = 0;
        db.OnReadConnectionOpened = _ =>
        {
            if (Volatile.Read(ref afterPush))
            {
                Interlocked.Increment(ref postPushReadConnections);
            }
        };

        using var http = new HttpClient(new ConfigurableSyncHandler());
        using var pg = new PostgresSyncClient(db, http);
        using var google = new GoogleDriveClient(creds);
        using var blobs = new S3BlobClient();

        var result = await VaultSyncService.RunAsync(
            db, pg, creds, google, blobs,
            new VaultSyncOptions(),
            onProgress: p =>
            {
                if (p.Phase == "push" && p.Completed == 1)
                {
                    Volatile.Write(ref afterPush, true);
                }
            },
            autoExportBibStore: store);

        Assert.True(result.Ok);
        Assert.Equal(0, result.Pulled);
        Assert.Equal(0, result.Pushed);
        // Only pg.ReadLastSeq() opens a read connection after push; zero BibTeX scans run.
        Assert.Equal(1, Volatile.Read(ref postPushReadConnections));
        Assert.False(File.Exists(bibPath));
    }

    [Fact]
    public async Task VaultSyncService_FilesOnlySync_PerformsZeroBibScansAndZeroWrites()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-files-only");
        var blobDir = Path.Combine(_tempRoot, "local-blobs-files-only");
        var bibPath = Path.Combine(_tempRoot, "exports", "files-only.bib");
        var pdfPath = Path.Combine(_tempRoot, "sample.pdf");
        Directory.CreateDirectory(blobDir);
        File.WriteAllBytes(pdfPath, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));

        var store = new AutoExportBibStore(Path.Combine(_tempRoot, "config-files-only.json"));
        var creds = CreateConfiguredCredentials();

        using var db = new VaultDatabase(vaultRoot);
        db.SetSyncState("blob_backend", "local");
        LocalBlobSettings.SetPath(creds, vaultRoot, blobDir);
        store.SetRule(vaultRoot, "all", bibPath, enabled: true);

        var item = CreateTestItem(db, "Attachment Only Paper");
        db.ImportLocalPdf(item.item_key, pdfPath);

        bool afterFiles = false;
        int postFilesReadConnections = 0;
        db.OnReadConnectionOpened = _ =>
        {
            if (Volatile.Read(ref afterFiles))
            {
                Interlocked.Increment(ref postFilesReadConnections);
            }
        };

        using var http = new HttpClient(new ConfigurableSyncHandler());
        using var pg = new PostgresSyncClient(db, http);
        using var google = new GoogleDriveClient(creds);
        using var blobs = new S3BlobClient();

        var result = await VaultSyncService.RunAsync(
            db, pg, creds, google, blobs,
            new VaultSyncOptions(FilesOnly: true),
            onProgress: p =>
            {
                if (p.Phase == "files" && p.Completed == 1)
                {
                    Volatile.Write(ref afterFiles, true);
                }
            },
            autoExportBibStore: store);

        Assert.True(result.Ok);
        Assert.NotNull(result.Files);
        Assert.Equal(1, result.Files!.Uploaded);
        // Only pg.ReadLastSeq() opens a read connection after files sync; zero BibTeX scans run.
        Assert.Equal(1, Volatile.Read(ref postFilesReadConnections));
        Assert.False(File.Exists(bibPath));
    }

    [Fact]
    public async Task VaultSyncService_RunAutoExportBibDisabled_SkipsSyncExportEvenWhenMetadataChanges()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-disabled-flag");
        var bibPath = Path.Combine(_tempRoot, "exports", "disabled.bib");
        var store = new AutoExportBibStore(Path.Combine(_tempRoot, "config-disabled.json"));
        var creds = CreateConfiguredCredentials();

        using var db = new VaultDatabase(vaultRoot);
        store.SetRule(vaultRoot, "all", bibPath, enabled: true);
        CreateTestItem(db, "Local Pushed Paper");

        bool afterPush = false;
        int postPushReadConnections = 0;
        db.OnReadConnectionOpened = _ =>
        {
            if (Volatile.Read(ref afterPush))
            {
                Interlocked.Increment(ref postPushReadConnections);
            }
        };

        var handler = new ConfigurableSyncHandler
        {
            PulledItems = new[] { MakeServerItem("REMOTE01", "Remote Pulled Paper", seq: 2) },
            NextSeq = 2,
        };
        using var http = new HttpClient(handler);
        using var pg = new PostgresSyncClient(db, http);
        using var google = new GoogleDriveClient(creds);
        using var blobs = new S3BlobClient();

        var result = await VaultSyncService.RunAsync(
            db, pg, creds, google, blobs,
            new VaultSyncOptions(RunAutoExportBib: false),
            onProgress: p =>
            {
                if (p.Phase == "push" && p.Completed == 1)
                {
                    Volatile.Write(ref afterPush, true);
                }
            },
            autoExportBibStore: store);

        Assert.True(result.Ok);
        Assert.Equal(1, result.Pulled);
        Assert.Equal(1, result.Pushed);
        Assert.Equal(1, Volatile.Read(ref postPushReadConnections));
        Assert.False(File.Exists(bibPath));
    }

    [Fact]
    public async Task VaultSyncService_PulledMetadata_WritesBibSynchronously_AndForwardsCancellationToken()
    {
        var vaultRoot = Path.Combine(_tempRoot, "vault-pull-ct");
        var bibPath = Path.Combine(_tempRoot, "exports", "pulled.bib");
        var store = new AutoExportBibStore(Path.Combine(_tempRoot, "config-pull-ct.json"));
        var creds = CreateConfiguredCredentials();

        using var db = new VaultDatabase(vaultRoot);
        store.SetRule(vaultRoot, "all", bibPath, enabled: true);

        // 1. Cancellation signaled immediately after push phase must abort RunAutoExportBibSafe before scanning or writing.
        var handler1 = new ConfigurableSyncHandler
        {
            PulledItems = new[] { MakeServerItem("REMOTE_CT1", "Canceled Export Paper", seq: 5) },
            NextSeq = 5,
        };
        using (var http1 = new HttpClient(handler1))
        using (var pg1 = new PostgresSyncClient(db, http1))
        using (var google1 = new GoogleDriveClient(creds))
        using (var blobs1 = new S3BlobClient())
        using (var cts = new CancellationTokenSource())
        {
            bool afterPush = false;
            int postPushReadConnections = 0;
            db.OnReadConnectionOpened = _ =>
            {
                if (Volatile.Read(ref afterPush))
                {
                    Interlocked.Increment(ref postPushReadConnections);
                }
            };

            var canceledRes = await VaultSyncService.RunAsync(
                db, pg1, creds, google1, blobs1,
                new VaultSyncOptions(),
                onProgress: p =>
                {
                    if (p.Phase == "push" && p.Completed == 1)
                    {
                        Volatile.Write(ref afterPush, true);
                        cts.Cancel();
                    }
                },
                ct: cts.Token,
                autoExportBibStore: store);

            Assert.True(canceledRes.Ok);
            Assert.Equal(1, canceledRes.Pulled);
            Assert.Equal(1, Volatile.Read(ref postPushReadConnections));
            Assert.False(File.Exists(bibPath));
        }

        // 2. Normal pull without cancellation writes updated .bib synchronously before RunAsync returns.
        bool afterPush2 = false;
        int postPushReadConnections2 = 0;
        db.OnReadConnectionOpened = _ =>
        {
            if (Volatile.Read(ref afterPush2))
            {
                Interlocked.Increment(ref postPushReadConnections2);
            }
        };
        var handler2 = new ConfigurableSyncHandler
        {
            PulledItems = new[] { MakeServerItem("REMOTE_OK1", "Pulled Sync Paper", seq: 6) },
            NextSeq = 6,
        };
        using var http2 = new HttpClient(handler2);
        using var pg2 = new PostgresSyncClient(db, http2);
        using var google2 = new GoogleDriveClient(creds);
        using var blobs2 = new S3BlobClient();

        var okRes = await VaultSyncService.RunAsync(
            db, pg2, creds, google2, blobs2,
            new VaultSyncOptions(),
            onProgress: p =>
            {
                if (p.Phase == "push" && p.Completed == 1)
                {
                    Volatile.Write(ref afterPush2, true);
                }
            },
            autoExportBibStore: store);

        Assert.True(okRes.Ok);
        Assert.Equal(1, okRes.Pulled);
        // 1 read connection for ExportBibTeX + 1 for pg.ReadLastSeq().
        Assert.True(Volatile.Read(ref postPushReadConnections2) >= 2);
        Assert.True(File.Exists(bibPath));
        Assert.Contains("Pulled Sync Paper", File.ReadAllText(bibPath));
    }

    [Fact]
    public async Task DesktopSyncRunNow_NoOpAndPushOnly_DoNotScheduleRedundantAutoExport()
    {
        var vaultDir = Path.Combine(_tempRoot, "desktop-noop-push");
        var userConfigPath = Path.Combine(_tempRoot, "desktop-noop-push-config.json");
        var bibPath = Path.Combine(_tempRoot, "exports", "desktop-noop-push.bib");
        Directory.CreateDirectory(vaultDir);

        var handler = new ConfigurableSyncHandler();
        using var http = new HttpClient(handler);
        using var vault = new VaultSessionCoordinator(vaultDir, http);
        using var search = new OnnxSearchService();
        var creds = CreateConfiguredCredentials();
        using var blobs = new S3BlobClient(http);
        using var google = new GoogleDriveClient(creds, http);
        var host = new RecordingRpcHostAdapter(vaultDir);
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, http, userConfigPath: userConfigPath);

        // Configure auto-export rule (initial export is synchronous).
        await CallOkAsync(rpc, "collections.setAutoExportBib", new
        {
            collectionKey = "all",
            outputPath = bibPath,
            enabled = true,
        });
        await rpc.FlushAutoExportBibAsync();

        // 1. No-op sync: pulled == 0 && pushed == 0 -> zero background export passes.
        var passesBeforeNoOp = rpc.AutoExportBibScheduler.ExportPassCount;
        var noOpRes = await CallOkAsync(rpc, "sync.runNow");
        Assert.Equal(0, noOpRes.GetProperty("pulled").GetInt32());
        Assert.Equal(0, noOpRes.GetProperty("pushed").GetInt32());
        await rpc.FlushAutoExportBibAsync();
        await Task.Delay(350);
        Assert.Equal(passesBeforeNoOp, rpc.AutoExportBibScheduler.ExportPassCount);

        // 2. Local edit schedules its own background export; flush it before syncing.
        await CallOkAsync(rpc, "items.create", new
        {
            title = "Local Desktop Paper",
            itemType = "journalArticle",
            year = 2026,
        });
        await rpc.FlushAutoExportBibAsync();
        Assert.Contains("Local Desktop Paper", File.ReadAllText(bibPath));

        // 3. Push-only sync: pulled == 0 && pushed > 0 -> must NOT schedule a redundant post-sync export.
        var passesBeforePush = rpc.AutoExportBibScheduler.ExportPassCount;
        var pushRes = await CallOkAsync(rpc, "sync.runNow");
        Assert.Equal(0, pushRes.GetProperty("pulled").GetInt32());
        Assert.Equal(1, pushRes.GetProperty("pushed").GetInt32());
        await rpc.FlushAutoExportBibAsync();
        await Task.Delay(350);
        Assert.Equal(passesBeforePush, rpc.AutoExportBibScheduler.ExportPassCount);
    }

    [Fact]
    public async Task DesktopSyncRunNow_WithPulledChanges_ReleasesSyncGateAndReportsIdleBeforeBackgroundExportCompletes()
    {
        var vaultDir = Path.Combine(_tempRoot, "desktop-pull-async");
        var userConfigPath = Path.Combine(_tempRoot, "desktop-pull-async-config.json");
        var bibPath = Path.Combine(_tempRoot, "exports", "desktop-pull-async.bib");
        Directory.CreateDirectory(vaultDir);

        var handler = new ConfigurableSyncHandler
        {
            PulledItems = new[] { MakeServerItem("REMOTE_DESK1", "Remote Desktop Citation", seq: 10) },
            NextSeq = 10,
        };
        using var http = new HttpClient(handler);
        using var vault = new VaultSessionCoordinator(vaultDir, http);
        using var search = new OnnxSearchService();
        var creds = CreateConfiguredCredentials();
        using var blobs = new S3BlobClient(http);
        using var google = new GoogleDriveClient(creds, http);
        var host = new RecordingRpcHostAdapter(vaultDir);
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, http, userConfigPath: userConfigPath);

        await CallOkAsync(rpc, "collections.setAutoExportBib", new
        {
            collectionKey = "all",
            outputPath = bibPath,
            enabled = true,
        });
        await rpc.FlushAutoExportBibAsync();

        using var exportStarted = new ManualResetEventSlim(false);
        using var allowExportFinish = new ManualResetEventSlim(false);
        int observedSyncGateCountDuringExport = -1;
        string? observedSyncStateDuringExport = null;

        rpc.AutoExportBibScheduler.ExportOverride = (db, store, ct) =>
        {
            using var checkLease = vault.AcquireLease();
            observedSyncGateCountDuringExport = checkLease.SyncGate.CurrentCount;
            observedSyncStateDuringExport = checkLease.GetSyncStatusSnapshot().State;
            exportStarted.Set();
            allowExportFinish.Wait(TimeSpan.FromSeconds(10));
            VaultSyncService.RunAutoExportBibSafe(db, store, ct);
        };

        try
        {
            var sw = Stopwatch.StartNew();
            var syncTask = CallOkAsync(rpc, "sync.runNow");
            var completed = await Task.WhenAny(syncTask, Task.Delay(TimeSpan.FromSeconds(2)));
            sw.Stop();

            // sync.runNow must return immediately even while background BibTeX export is blocked.
            Assert.Same(syncTask, completed);
            var syncRes = await syncTask;
            Assert.Equal(1, syncRes.GetProperty("pulled").GetInt32());

            // Status must already be idle and SyncGate released before background export completes.
            var status = await CallOkAsync(rpc, "sync.status");
            Assert.Equal("idle", status.GetProperty("state").GetString());
            Assert.Contains(host.SyncStatusStates, s => s == "idle");
            using (var verifyLease = vault.AcquireLease())
            {
                Assert.Equal(1, verifyLease.SyncGate.CurrentCount);
            }

            // BibTeX file does not yet contain the pulled item because background export is blocked.
            Assert.DoesNotContain("Remote Desktop Citation", File.ReadAllText(bibPath));

            // Flush starts/awaits the background export pass; verify it observes SyncGate released and idle status.
            var flushTask = rpc.FlushAutoExportBibAsync();
            Assert.True(exportStarted.Wait(TimeSpan.FromSeconds(5)), "Expected background export to start.");
            Assert.Equal(1, observedSyncGateCountDuringExport);
            Assert.Equal("idle", observedSyncStateDuringExport);

            // Release the blocked export and confirm the .bib file is updated safely.
            allowExportFinish.Set();
            await flushTask;
            Assert.Contains("Remote Desktop Citation", File.ReadAllText(bibPath));
        }
        finally
        {
            allowExportFinish.Set();
            rpc.AutoExportBibScheduler.ExportOverride = null;
        }
    }

    private static InMemoryCredentialStore CreateConfiguredCredentials()
    {
        var creds = new InMemoryCredentialStore();
        PostgresSyncSettings.SetEndpoint(creds, TestEndpoint);
        PostgresSyncSettings.SetStaticToken(creds, TestEndpoint, TestJwt);
        return creds;
    }

    private static ItemDetailDto CreateTestItem(VaultDatabase db, string title) =>
        LibraryCliService.CreateItemFull(
            db,
            title: title,
            itemType: "journalArticle",
            authors: new List<string> { "Ada Lovelace" },
            year: 2025,
            venue: "NeurIPS",
            doi: null,
            arxiv: null,
            url: null,
            abs: null,
            citeKey: null,
            cols: new List<string>(),
            tags: new List<string>());

    private static object MakeServerItem(string key, string title, long seq) => new
    {
        zotero_key = key,
        item_type = "journalArticle",
        title,
        creators_json = """[{"firstName":"Alan","lastName":"Turing","creatorType":"author"}]""",
        year = 2026,
        venue = "ICML",
        cite_key = $"Turing2026_{key}",
        seq,
        is_deleted = false,
    };

    private static async Task<JsonElement> CallOkAsync(RpcDispatcher rpc, string method, object? parameters = null)
    {
        var raw = JsonSerializer.Serialize(new
        {
            id = Guid.NewGuid().ToString("N"),
            method,
            @params = parameters ?? new { },
        });
        var envelope = await rpc.HandleMessageAsync(raw);
        Assert.True(envelope.response.ok, $"{method} failed: {envelope.response.error?.message}");
        return JsonDocument.Parse(JsonSerializer.Serialize(envelope.response.result)).RootElement.Clone();
    }

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _store = new();
        public void Set(string service, string account, string secret) => _store[(service, account)] = secret;
        public string? Get(string service, string account) => _store.TryGetValue((service, account), out var v) ? v : null;
        public void Delete(string service, string account) => _store.Remove((service, account));
    }

    private sealed class RecordingRpcHostAdapter : IRpcHostAdapter
    {
        private readonly string _defaultVaultDir;
        public ConcurrentQueue<string> SyncStatusStates { get; } = new();

        public RecordingRpcHostAdapter(string defaultVaultDir) => _defaultVaultDir = defaultVaultDir;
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
        public void SaveVaultRootConfig(string vaultDir) { }
        public string GetDefaultVaultDir() => _defaultVaultDir;

        public void EmitEvent(string eventName, object? payload)
        {
            if (eventName == "sync.status" && payload is not null)
            {
                using var doc = JsonDocument.Parse(JsonSerializer.Serialize(payload));
                if (doc.RootElement.TryGetProperty("state", out var stateEl) && stateEl.ValueKind == JsonValueKind.String)
                {
                    SyncStatusStates.Enqueue(stateEl.GetString()!);
                }
            }
        }
    }

    private sealed class ConfigurableSyncHandler : HttpMessageHandler
    {
        public object[] PulledItems { get; set; } = Array.Empty<object>();
        public long NextSeq { get; set; } = 1;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath.TrimStart('/');
            if (path.EndsWith("rpc/sync_pull", StringComparison.Ordinal))
            {
                var payload = JsonSerializer.Serialize(new
                {
                    nextSeq = NextSeq,
                    hasMore = false,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = PulledItems,
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(payload, Encoding.UTF8, "application/json"),
                };
            }

            if (path.EndsWith("rpc/sync_push", StringComparison.Ordinal))
            {
                var body = request.Content is not null ? await request.Content.ReadAsStringAsync(cancellationToken) : "{}";
                using var doc = JsonDocument.Parse(body);
                var applied = new List<object>();
                long seq = Math.Max(10, NextSeq + 1);
                if (doc.RootElement.TryGetProperty("p_mutations", out var muts) && muts.ValueKind == JsonValueKind.Array)
                {
                    foreach (var m in muts.EnumerateArray())
                    {
                        applied.Add(new
                        {
                            entity = m.GetProperty("entity").GetString(),
                            key = m.GetProperty("key").GetString(),
                            seq = ++seq,
                        });
                    }
                }
                var resp = JsonSerializer.Serialize(new { applied, conflicts = Array.Empty<object>(), serverSeq = seq });
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(resp, Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }
    }
}
