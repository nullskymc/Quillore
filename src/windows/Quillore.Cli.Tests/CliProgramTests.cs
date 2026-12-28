using System.Diagnostics;
using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Cli;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Cli.Tests;

public sealed class CliProgramTests : IDisposable
{
    private readonly string _vaultRoot;
    private readonly string _cliDllPath;

    public CliProgramTests()
    {
        _vaultRoot = Path.Combine(Path.GetTempPath(), $"quillore-cli-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_vaultRoot);
        _cliDllPath = Path.Combine(AppContext.BaseDirectory, "quillore-cli.dll");
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_vaultRoot))
            {
                Directory.Delete(_vaultRoot, recursive: true);
            }
        }
        catch
        {
        }
    }

    [Fact]
    public void VersionJson_OutOfProcess_EmitsBomFreeValidJson()
    {
        var (exitCode, stdoutBytes, stderr) = RunCliProcess("--version", "--json");

        Assert.Equal(0, exitCode);
        Assert.True(string.IsNullOrEmpty(stderr), $"Expected empty stderr, got: {stderr}");
        AssertNoUtf8Bom(stdoutBytes);

        using var doc = JsonDocument.Parse(stdoutBytes);
        var version = doc.RootElement.GetProperty("version").GetString();
        Assert.False(string.IsNullOrWhiteSpace(version));
    }

    [Fact]
    public void DoctorJson_HealthyVault_ExitsZeroWithBomFreeJson()
    {
        using (var db = new VaultDatabase(_vaultRoot)) { }

        var (exitCode, stdoutBytes, _) = RunCliProcess("doctor", "--vault", _vaultRoot, "--json");

        Assert.Equal(0, exitCode);
        AssertNoUtf8Bom(stdoutBytes);

        using var doc = JsonDocument.Parse(stdoutBytes);
        Assert.True(doc.RootElement.GetProperty("ok").GetBoolean());
        Assert.Equal("ok", doc.RootElement.GetProperty("sqlite_integrity").GetString());
    }

    [Fact]
    public void SyncDryRun_WithUntrustedVaultPgSyncUrl_FailsWithoutExplicitEndpoint_AndAcceptsExplicitFlag()
    {
        using (var db = new VaultDatabase(_vaultRoot))
        {
            db.SetSyncState("pg_sync_url", "http://127.0.0.1:19999");
        }

        // Without user-level endpoint configured, untrusted vault pg_sync_url must not be used.
        var (blockedExit, _, _) = RunCliProcess("sync", "--vault", _vaultRoot, "--dry-run", "--json");
        Assert.NotEqual(0, blockedExit);

        // Explicit --endpoint flag works for --dry-run.
        var (okExit, stdoutBytes, _) = RunCliProcess(
            "sync", "--vault", _vaultRoot, "--dry-run", "--endpoint", "https://sync.example.com", "--json");
        Assert.Equal(0, okExit);
        using var doc = JsonDocument.Parse(stdoutBytes);
        Assert.Equal("https://sync.example.com", doc.RootElement.GetProperty("endpoint").GetString());

        // Cleartext non-loopback --endpoint is rejected.
        var (badExit, _, _) = RunCliProcess(
            "sync", "--vault", _vaultRoot, "--dry-run", "--endpoint", "http://sync.example.com", "--json");
        Assert.Equal(2, badExit);
    }

    [Fact]
    public async Task Doctor_WhenHealthChecksFail_ReturnsNonZeroExitCode()
    {
        using (var db = new VaultDatabase(_vaultRoot)) { }

        var exitCode = await Program.RunAsync(
            new[] { "doctor", "--vault", _vaultRoot, "--json" },
            doctorRunner: (db, _) => new DoctorReportDto(
                ok: false,
                vault_root: db.VaultRoot,
                db_path: db.DbPath,
                sqlite_integrity: "corrupt page 1",
                item_count: 0,
                attachments: new DoctorAttachmentsDto(0, 0, 0, 0, 0),
                model: new DoctorModelDto(false, "bge", "cpu", ""),
                issues: new List<string> { "SQLite integrity_check returned: corrupt page 1" }));

        Assert.NotEqual(0, exitCode);
    }

    [Fact]
    public async Task Open_WithJsonFlag_DoesNotLaunchDesktopApp()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db,
                title: "Deep Link Test",
                itemType: "journalArticle",
                authors: new List<string> { "Alan Turing" },
                year: 1950,
                venue: "Mind",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Turing1950",
                cols: new List<string>(),
                tags: new List<string>()).item_key;
        }

        var launched = new List<string>();
        var exitCode = await Program.RunAsync(
            new[] { "open", itemKey, "--vault", _vaultRoot, "--json" },
            openUrlHandler: url => launched.Add(url));

        Assert.Equal(0, exitCode);
        Assert.Empty(launched);

        // Also verify --url without --json does not launch
        exitCode = await Program.RunAsync(
            new[] { "--vault", _vaultRoot, "open", itemKey, "--url" },
            openUrlHandler: url => launched.Add(url));

        Assert.Equal(0, exitCode);
        Assert.Empty(launched);

        // Without --json and without --url, the launcher IS invoked (and --page infers tab=read)
        exitCode = await Program.RunAsync(
            new[] { "open", itemKey, "--page", "4", "--vault", _vaultRoot },
            openUrlHandler: url => launched.Add(url));

        Assert.Equal(0, exitCode);
        Assert.Single(launched);
        Assert.Equal($"quillore://open?item={itemKey}&page=4&tab=read", launched[0]);
    }

    [Fact]
    public void OpenJson_OutOfProcess_EmitsBomFreeDeepLinkJson()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db,
                title: "Open JSON Paper",
                itemType: "preprint",
                authors: new List<string> { "Claude Shannon" },
                year: 1948,
                venue: "BSTJ",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Shannon1948",
                cols: new List<string>(),
                tags: new List<string>()).item_key;
        }

        var (exitCode, stdoutBytes, _) = RunCliProcess("open", itemKey, "--page", "5", "--new-window", "--vault", _vaultRoot, "--json");

        Assert.Equal(0, exitCode);
        AssertNoUtf8Bom(stdoutBytes);

        using var doc = JsonDocument.Parse(stdoutBytes);
        var root = doc.RootElement;
        Assert.Equal("Shannon1948", root.GetProperty("cite_key").GetString());
        Assert.Equal($"quillore://open?item={itemKey}&page=5&tab=read&window=new", root.GetProperty("deep_link").GetString());
        Assert.Equal(itemKey, root.GetProperty("item_key").GetString());
        Assert.False(root.GetProperty("launched").GetBoolean());
        Assert.True(root.GetProperty("new_window").GetBoolean());
        Assert.Equal(5, root.GetProperty("page").GetInt32());
        Assert.Equal("read", root.GetProperty("tab").GetString());
        Assert.Equal("Open JSON Paper", root.GetProperty("title").GetString());
    }

    [Fact]
    public async Task Open_InfersTabsAndPropagatesLaunchErrors()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db,
                title: "Tab Inference Paper",
                itemType: "journalArticle",
                authors: new List<string> { "Ada Lovelace" },
                year: 1843,
                venue: "Notes",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Lovelace1843",
                cols: new List<string>(),
                tags: new List<string>()).item_key;
        }

        var launched = new List<string>();
        Assert.Equal(0, await Program.RunAsync(
            new[] { "open", itemKey, "--note", "NOTE1", "--vault", _vaultRoot },
            openUrlHandler: url => launched.Add(url)));
        Assert.Equal($"quillore://open?item={itemKey}&tab=notes&note=NOTE1", launched[^1]);

        Assert.Equal(0, await Program.RunAsync(
            new[] { "open", itemKey, "--annotation", "ANN1", "--vault", _vaultRoot },
            openUrlHandler: url => launched.Add(url)));
        Assert.Equal($"quillore://open?item={itemKey}&tab=read&annotation=ANN1", launched[^1]);

        Assert.Equal(0, await Program.RunAsync(
            new[] { "open", itemKey, "--page", "3", "--tab", "overview", "--vault", _vaultRoot },
            openUrlHandler: url => launched.Add(url)));
        Assert.Equal($"quillore://open?item={itemKey}&page=3&tab=overview", launched[^1]);

        // Invalid page returns exit 2
        Assert.Equal(2, await Program.RunAsync(
            new[] { "open", itemKey, "--page", "0", "--vault", _vaultRoot }));

        // Launch failure must return non-zero instead of silently exiting 0
        var failedExit = await Program.RunAsync(
            new[] { "open", itemKey, "--vault", _vaultRoot },
            openUrlHandler: _ => throw new InvalidOperationException("No protocol handler registered"));
        Assert.NotEqual(0, failedExit);
    }

    [Fact]
    public async Task Render_WithValidOptions_EmitsMacOsCompatibleJsonAndValidatesBounds()
    {
        var pdfPath = Path.Combine(_vaultRoot, "sample.pdf");
        await File.WriteAllBytesAsync(pdfPath, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));
        var outDir = Path.Combine(_vaultRoot, "renders");

        var fakeRasterizer = new FakePdfPageRasterizer();

        // Invalid DPI rejected with exit 2
        Assert.Equal(2, await Program.RunAsync(
            new[] { "render", pdfPath, "--pages", "1", "--dpi", "50", "--json" },
            pdfRasterizer: fakeRasterizer));
        Assert.Equal(2, await Program.RunAsync(
            new[] { "render", pdfPath, "--pages", "1", "--dpi", "301", "--json" },
            pdfRasterizer: fakeRasterizer));

        // Missing --pages rejected with exit 2
        Assert.Equal(2, await Program.RunAsync(
            new[] { "render", pdfPath, "--json" },
            pdfRasterizer: fakeRasterizer));

        // Missing PDF rejected with exit 4
        Assert.Equal(4, await Program.RunAsync(
            new[] { "render", Path.Combine(_vaultRoot, "missing.pdf"), "--pages", "1", "--json" },
            pdfRasterizer: fakeRasterizer));

        // Valid render writes PNGs and matches macOS JSON schema
        var originalOut = Console.Out;
        using var sw = new StringWriter();
        Console.SetOut(sw);
        int exitCode;
        try
        {
            exitCode = await Program.RunAsync(
                new[] { "render", pdfPath, "--pages", "1-2,1", "--dpi", "150", "--out", outDir, "--json" },
                pdfRasterizer: fakeRasterizer);
        }
        finally
        {
            Console.SetOut(originalOut);
        }

        Assert.Equal(0, exitCode);
        using var doc = JsonDocument.Parse(sw.ToString());
        var root = doc.RootElement;
        Assert.Equal(Path.GetFullPath(pdfPath), root.GetProperty("path").GetString());
        Assert.Equal(150, root.GetProperty("dpi").GetInt32());
        var pages = root.GetProperty("pages");
        Assert.Equal(2, pages.GetArrayLength());
        Assert.Equal(1, pages[0].GetProperty("page").GetInt32());
        Assert.Equal(1275, pages[0].GetProperty("width").GetInt32());
        Assert.Equal(1650, pages[0].GetProperty("height").GetInt32());
        var pngPath = pages[0].GetProperty("image_path").GetString()!;
        Assert.True(File.Exists(pngPath));
        var pngBytes = await File.ReadAllBytesAsync(pngPath);
        Assert.True(pngBytes.Length >= 8 && pngBytes[0] == 0x89 && pngBytes[1] == 0x50 && pngBytes[2] == 0x4E && pngBytes[3] == 0x47);
    }

    [Fact]
    public async Task Serve_StartsEnforcesBearerAuthServesSearchAndStopsCleanly()
    {
        using (var db = new VaultDatabase(_vaultRoot))
        {
            LibraryCliService.CreateItemFull(
                db,
                title: "Quantum Error Correction Survey",
                itemType: "journalArticle",
                authors: new List<string> { "Peter Shor" },
                year: 1995,
                venue: "PhysRevA",
                doi: null,
                arxiv: null,
                url: null,
                abs: "Fault-tolerant quantum error correction codes.",
                citeKey: "Shor1995",
                cols: new List<string>(),
                tags: new List<string>());
        }

        // Missing token fails with exit 2
        var prevEnv = Environment.GetEnvironmentVariable("QUILLORE_REMOTE_TOKEN");
        try
        {
            Environment.SetEnvironmentVariable("QUILLORE_REMOTE_TOKEN", null);
            var emptyStore = new InMemoryCredentialStore();
            Assert.Equal(2, await Program.RunAsync(
                new[] { "serve", "--vault", _vaultRoot, "--port", "0", "--quiet" },
                credentialStore: emptyStore));

            // Invalid idle-timeout fails with exit 2
            Assert.Equal(2, await Program.RunAsync(
                new[] { "serve", "--vault", _vaultRoot, "--token", "secret", "--idle-timeout", "0", "--quiet" },
                credentialStore: emptyStore));
        }
        finally
        {
            Environment.SetEnvironmentVariable("QUILLORE_REMOTE_TOKEN", prevEnv);
        }

        using var cts = new CancellationTokenSource();
        var portTcs = new TaskCompletionSource<int>(TaskCreationOptions.RunContinuationsAsynchronously);
        var serveTask = Program.RunAsync(
            new[] { "serve", "--vault", _vaultRoot, "--host", "127.0.0.1", "--port", "0", "--token", "test-secret", "--quiet" },
            serveCancellationToken: cts.Token,
            onServeStarted: port => portTcs.TrySetResult(port));

        int port = await portTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(port > 0);

        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        // 1. /healthz works without auth
        var healthResp = await http.GetAsync("/healthz");
        Assert.Equal(System.Net.HttpStatusCode.OK, healthResp.StatusCode);

        // 2. /rpc without auth returns 401
        var unauthResp = await http.PostAsync("/rpc", new StringContent("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"health.ping\"}", Encoding.UTF8, "application/json"));
        Assert.Equal(System.Net.HttpStatusCode.Unauthorized, unauthResp.StatusCode);

        // 3. /rpc with wrong token returns 401
        using (var wrongReq = new HttpRequestMessage(HttpMethod.Post, "/rpc")
        {
            Content = new StringContent("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"health.ping\"}", Encoding.UTF8, "application/json"),
        })
        {
            wrongReq.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", "wrong-secret");
            var wrongResp = await http.SendAsync(wrongReq);
            Assert.Equal(System.Net.HttpStatusCode.Unauthorized, wrongResp.StatusCode);
        }

        // 4. /rpc with valid token serves search.query
        using (var searchReq = new HttpRequestMessage(HttpMethod.Post, "/rpc")
        {
            Content = new StringContent("{\"jsonrpc\":\"2.0\",\"id\":\"q1\",\"method\":\"search.query\",\"params\":{\"query\":\"Quantum Error Correction\",\"mode\":\"lexical\",\"top\":5}}", Encoding.UTF8, "application/json"),
        })
        {
            searchReq.Headers.Authorization = new System.Net.Http.Headers.AuthenticationHeaderValue("Bearer", "test-secret");
            var searchResp = await http.SendAsync(searchReq);
            Assert.Equal(System.Net.HttpStatusCode.OK, searchResp.StatusCode);
            var body = await searchResp.Content.ReadAsStringAsync();
            using var doc = JsonDocument.Parse(body);
            Assert.Equal("2.0", doc.RootElement.GetProperty("jsonrpc").GetString());
            Assert.Equal("q1", doc.RootElement.GetProperty("id").GetString());
            var results = doc.RootElement.GetProperty("result").GetProperty("results");
            Assert.True(results.GetArrayLength() >= 1);
            Assert.Equal("Shor1995", results[0].GetProperty("cite_key").GetString());
        }

        // 5. Graceful shutdown on cancellation
        cts.Cancel();
        var serveExit = await serveTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(0, serveExit);
    }

    private sealed class FakePdfPageRasterizer : IPdfPageRasterizer
    {
        private static readonly byte[] MinimalPngHeader = { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };

        public Task<RenderDocumentDto> RenderAsync(
            string pdfPath,
            IReadOnlyList<int> pages,
            int dpi,
            string outputDirectory,
            CancellationToken ct = default)
        {
            Directory.CreateDirectory(outputDirectory);
            var rendered = new List<RenderedPageDto>(pages.Count);
            foreach (var p in pages)
            {
                var path = Path.Combine(outputDirectory, $"page-{p}.png");
                File.WriteAllBytes(path, MinimalPngHeader);
                rendered.Add(new RenderedPageDto(p, path, (int)Math.Round(8.5 * dpi), (int)Math.Round(11.0 * dpi)));
            }
            return Task.FromResult(new RenderDocumentDto(pdfPath, dpi, rendered));
        }
    }

    [Fact]
    public void ReadLegacyArxivId_OutOfProcess_ResolvesItemWithoutPdfNotFound()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db,
                title: "Legacy ArXiv CLI Test",
                itemType: "preprint",
                authors: new List<string> { "Juan Maldacena" },
                year: 1999,
                venue: "arXiv",
                doi: null,
                arxiv: "hep-th/9901001",
                url: null,
                abs: null,
                citeKey: "Maldacena1999",
                cols: new List<string>(),
                tags: new List<string>()).item_key;
            LibraryCliService.SaveNoteForCli(db, itemKey, noteKey: null, "Legacy note text");
        }

        var (exitCode, stdoutBytes, _) = RunCliProcess("read", "hep-th/9901001", "--notes", "--vault", _vaultRoot, "--json");

        Assert.Equal(0, exitCode);
        AssertNoUtf8Bom(stdoutBytes);

        using var doc = JsonDocument.Parse(stdoutBytes);
        Assert.Equal($"quillore://open?item={itemKey}", doc.RootElement.GetProperty("deep_link").GetString());
        var notes = doc.RootElement.GetProperty("notes");
        Assert.Equal(1, notes.GetArrayLength());
        Assert.Equal("Legacy note text", notes[0].GetProperty("markdown").GetString());
    }

    [Fact]
    public async Task RunAsync_ConfiguresSavedProxyAtStartup_AndFallsBackOnInvalidProxy()
    {
        using (var db = new VaultDatabase(_vaultRoot)) { }

        var previousProxy = ProxySettings.Current;
        try
        {
            ProxySettings.Configure("");
            var validStore = new InMemoryCredentialStore();
            validStore.Set(ProxySettings.Service, ProxySettings.Account, "http://127.0.0.1:7890");

            var exitCode = await Program.RunAsync(
                new[] { "status", "--vault", _vaultRoot, "--json" },
                credentialStore: validStore);

            Assert.Equal(0, exitCode);
            Assert.Equal("http://127.0.0.1:7890", ProxySettings.Current);

            var invalidStore = new InMemoryCredentialStore();
            invalidStore.Set(ProxySettings.Service, ProxySettings.Account, "ftp://not-supported-proxy");

            exitCode = await Program.RunAsync(
                new[] { "status", "--vault", _vaultRoot, "--json" },
                credentialStore: invalidStore);

            Assert.Equal(0, exitCode);
            Assert.Equal("", ProxySettings.Current);
        }
        finally
        {
            ProxySettings.Configure(previousProxy);
        }
    }

    [Fact]
    public async Task BibOutput_WritesBomFreeUtf8AndCreatesNestedParentDirectories()
    {
        using (var db = new VaultDatabase(_vaultRoot))
        {
            LibraryCliService.CreateItemFull(
                db,
                title: "BibTeX Export Test",
                itemType: "journalArticle",
                authors: new List<string> { "Donald Knuth" },
                year: 1984,
                venue: "TUGboat",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Knuth1984Bib",
                cols: new List<string>(),
                tags: new List<string>());
        }

        var nestedOutPath = Path.Combine(_vaultRoot, "exports", "nested", "refs.bib");
        Assert.False(Directory.Exists(Path.GetDirectoryName(nestedOutPath)));

        var exitCode = await Program.RunAsync(
            new[] { "bib", "--vault", _vaultRoot, "-o", nestedOutPath, "--json" });

        Assert.Equal(0, exitCode);
        Assert.True(File.Exists(nestedOutPath));

        var bytes = File.ReadAllBytes(nestedOutPath);
        AssertNoUtf8Bom(bytes);
        var text = Encoding.UTF8.GetString(bytes);
        Assert.Contains("Knuth1984Bib", text);
        Assert.Contains("BibTeX Export Test", text);
    }

    [Fact]
    public void BibStdoutWithOutputFile_OutOfProcess_WritesFileAndEmitsToStdout()
    {
        using (var db = new VaultDatabase(_vaultRoot))
        {
            LibraryCliService.CreateItemFull(
                db,
                title: "BibTeX Stdout Test",
                itemType: "journalArticle",
                authors: new List<string> { "Leslie Lamport" },
                year: 1994,
                venue: "Addison-Wesley",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Lamport1994LaTeX",
                cols: new List<string>(),
                tags: new List<string>());
        }

        var outPath = Path.Combine(_vaultRoot, "out", "refs.bib");
        var (exitCode, stdoutBytes, _) = RunCliProcess("bib", "--vault", _vaultRoot, "-o", outPath, "--stdout");

        Assert.Equal(0, exitCode);
        AssertNoUtf8Bom(stdoutBytes);
        Assert.Contains("Lamport1994LaTeX", Encoding.UTF8.GetString(stdoutBytes));
        Assert.True(File.Exists(outPath));
        AssertNoUtf8Bom(File.ReadAllBytes(outPath));
    }

    [Fact]
    public async Task Init_DoesNotOverwriteGlobalVaultConfig()
    {
        var configPath = VaultConfigStore.WindowsConfigPath();
        var hadOriginal = File.Exists(configPath);
        var originalBytes = hadOriginal ? File.ReadAllBytes(configPath) : null;
        var sentinelVault = Path.Combine(_vaultRoot, "sentinel-vault");
        var tempInitVault = Path.Combine(_vaultRoot, "scratch-init-vault");

        try
        {
            VaultConfigStore.SaveVaultRoot(sentinelVault);
            var exitCode = await Program.RunAsync(new[] { "init", tempInitVault, "--json" });

            Assert.Equal(0, exitCode);
            Assert.True(File.Exists(Path.Combine(tempInitVault, ".quillore", "library.sqlite")));
            Assert.Equal(Path.GetFullPath(sentinelVault), VaultConfigStore.ResolveVaultRoot(null));
        }
        finally
        {
            if (hadOriginal && originalBytes is not null)
            {
                Directory.CreateDirectory(Path.GetDirectoryName(configPath)!);
                File.WriteAllBytes(configPath, originalBytes);
            }
            else if (File.Exists(configPath))
            {
                File.Delete(configPath);
            }
        }
    }

    [Fact]
    public async Task AttachDelete_DeletesLocalPdf_DrainsRemoteBlob_AndExits4ForUnknownKey()
    {
        var blobDir = Path.Combine(_vaultRoot, "local-blobs");
        Directory.CreateDirectory(blobDir);
        var samplePdf = Path.Combine(_vaultRoot, "source.pdf");
        CreateSamplePdf(samplePdf, "Attachment delete test PDF.");

        string attKey;
        string localPdfPath;
        var creds = new InMemoryCredentialStore();
        using (var db = new VaultDatabase(_vaultRoot))
        {
            db.SetSyncState("blob_backend", "local");
            LocalBlobSettings.SetPath(creds, _vaultRoot, blobDir);
            var item = LibraryCliService.CreateItemFull(
                db, "Attach Delete Test", "journalArticle", new List<string> { "Author" },
                2025, "Venue", null, null, null, null, null, new List<string>(), new List<string>());
            attKey = db.ImportLocalPdf(item.item_key, samplePdf);
            var relPath = db.GetAttachmentRelPath(attKey)!;
            localPdfPath = db.ResolveSafePath(relPath);

            // Sync attachment to local blob store so remote_backend/remote_object_key are populated
            using var s3 = new S3BlobClient();
            var localStore = new LocalBlobStoreAdapter(s3, blobDir);
            var syncReport = await AttachmentFileSync.RunAsync(db, localStore);
            Assert.Equal(1, syncReport.Uploaded);
        }

        Assert.True(File.Exists(localPdfPath));
        Assert.NotEmpty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));

        var exitCode = await Program.RunAsync(
            new[] { "attach", "delete", attKey, "--vault", _vaultRoot, "--json" },
            credentialStore: creds);
        Assert.Equal(0, exitCode);
        Assert.False(File.Exists(localPdfPath));
        Assert.Empty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));

        // Deleting an unknown attachment key returns exit code 4
        var missingExit = await Program.RunAsync(
            new[] { "attach", "delete", "NO_SUCH_KEY", "--vault", _vaultRoot, "--json" },
            credentialStore: creds);
        Assert.Equal(4, missingExit);
    }

    [Fact]
    public async Task ItemDelete_Online_DeletesSqliteChildren_LocalPdf_DrainsRemoteBlob_AndExits4ForUnknownKey()
    {
        var blobDir = Path.Combine(_vaultRoot, "local-blobs-item-online");
        Directory.CreateDirectory(blobDir);
        var samplePdf = Path.Combine(_vaultRoot, "item-online.pdf");
        CreateSamplePdf(samplePdf, "Item delete online test PDF.");

        string itemKey;
        string localPdfPath;
        var creds = new InMemoryCredentialStore();
        using (var db = new VaultDatabase(_vaultRoot))
        {
            db.SetSyncState("blob_backend", "local");
            LocalBlobSettings.SetPath(creds, _vaultRoot, blobDir);
            var item = LibraryCliService.CreateItemFull(
                db, "Item Delete Online Test", "journalArticle", new List<string> { "Author" },
                2025, "Venue", null, null, null, null, null, new List<string>(), new List<string>());
            itemKey = item.item_key;
            var attKey = db.ImportLocalPdf(itemKey, samplePdf);
            var relPath = db.GetAttachmentRelPath(attKey)!;
            localPdfPath = db.ResolveSafePath(relPath);

            LibraryCliService.SaveNoteForCli(db, itemKey, null, "Child note body");
            LibraryCliService.AddAnnotation(db, itemKey, 1, "Item delete online test PDF.", "note", "#ffd400", false);

            using var s3 = new S3BlobClient();
            var localStore = new LocalBlobStoreAdapter(s3, blobDir);
            var syncReport = await AttachmentFileSync.RunAsync(db, localStore);
            Assert.Equal(1, syncReport.Uploaded);
        }

        Assert.True(File.Exists(localPdfPath));
        Assert.NotEmpty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));

        var exitCode = await Program.RunAsync(
            new[] { "item", "delete", itemKey, "--vault", _vaultRoot, "--json" },
            credentialStore: creds);
        Assert.Equal(0, exitCode);
        Assert.False(File.Exists(localPdfPath));
        Assert.Empty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));

        using (var db = new VaultDatabase(_vaultRoot))
        {
            Assert.Empty(db.ListPendingBlobDeletes());
            using var conn = db.OpenReadConnection();
            using var cmd = conn.CreateCommand();
            cmd.CommandText = @"
SELECT
    (SELECT COUNT(*) FROM items WHERE zotero_key = $k) +
    (SELECT COUNT(*) FROM attachments WHERE parent_item_key = $k) +
    (SELECT COUNT(*) FROM notes WHERE parent_item_key = $k) +
    (SELECT COUNT(*) FROM annotations WHERE parent_item_key = $k)";
            cmd.Parameters.AddWithValue("$k", itemKey);
            Assert.Equal(0L, Convert.ToInt64(cmd.ExecuteScalar()));
        }

        var missingExit = await Program.RunAsync(
            new[] { "item", "delete", "NO_SUCH_ITEM", "--vault", _vaultRoot, "--json" },
            credentialStore: creds);
        Assert.Equal(4, missingExit);
    }

    [Fact]
    public async Task ItemDelete_OfflineOrFailingRemote_ExitsZero_DeletesLocalPdf_AndRetainsPendingBlobDeletes()
    {
        var blobDir = Path.Combine(_vaultRoot, "local-blobs-item-offline");
        Directory.CreateDirectory(blobDir);
        var pdfA = Path.Combine(_vaultRoot, "offline-a.pdf");
        var pdfB = Path.Combine(_vaultRoot, "offline-b.pdf");
        CreateSamplePdf(pdfA, "Offline failing blob store PDF.");
        CreateSamplePdf(pdfB, "Offline unconfigured backend PDF.");

        string itemKeyFailing;
        string attKeyFailing;
        string localPdfFailing;
        string itemKeyNoBackend;
        string attKeyNoBackend;
        string localPdfNoBackend;
        var creds = new InMemoryCredentialStore();

        using (var db = new VaultDatabase(_vaultRoot))
        {
            db.SetSyncState("blob_backend", "local");
            LocalBlobSettings.SetPath(creds, _vaultRoot, blobDir);

            itemKeyFailing = LibraryCliService.CreateItemFull(
                db, "Failing Remote Item", "journalArticle", new List<string> { "Alice" },
                2025, "Venue", null, null, null, null, null, new List<string>(), new List<string>()).item_key;
            attKeyFailing = db.ImportLocalPdf(itemKeyFailing, pdfA);
            localPdfFailing = db.ResolveSafePath(db.GetAttachmentRelPath(attKeyFailing)!);

            itemKeyNoBackend = LibraryCliService.CreateItemFull(
                db, "No Backend Item", "journalArticle", new List<string> { "Bob" },
                2025, "Venue", null, null, null, null, null, new List<string>(), new List<string>()).item_key;
            attKeyNoBackend = db.ImportLocalPdf(itemKeyNoBackend, pdfB);
            localPdfNoBackend = db.ResolveSafePath(db.GetAttachmentRelPath(attKeyNoBackend)!);

            using var s3 = new S3BlobClient();
            var localStore = new LocalBlobStoreAdapter(s3, blobDir);
            var syncReport = await AttachmentFileSync.RunAsync(db, localStore);
            Assert.Equal(2, syncReport.Uploaded);
        }

        // 1. Failing blobStoreOverride throws on DeleteAsync -> exits 0, deletes local PDF, keeps pending_blob_deletes row.
        var failingStore = new FailingDeleteBlobStore("local");
        var failExit = await Program.RunAsync(
            new[] { "item", "delete", itemKeyFailing, "--vault", _vaultRoot, "--json" },
            credentialStore: creds,
            blobStoreOverride: failingStore);
        Assert.Equal(0, failExit);
        Assert.True(failingStore.DeleteAttempts >= 1);
        Assert.False(File.Exists(localPdfFailing));

        using (var db = new VaultDatabase(_vaultRoot))
        {
            var pending = db.ListPendingBlobDeletes();
            Assert.Contains(pending, p => p.AttachmentKey == attKeyFailing);
        }

        // 2. No cloud backend configured -> exits 0, deletes local PDF, keeps pending_blob_deletes row.
        using (var db = new VaultDatabase(_vaultRoot))
        {
            db.SetSyncState("blob_backend", "");
        }

        var noBackendExit = await Program.RunAsync(
            new[] { "item", "delete", itemKeyNoBackend, "--vault", _vaultRoot, "--json" },
            credentialStore: new InMemoryCredentialStore());
        Assert.Equal(0, noBackendExit);
        Assert.False(File.Exists(localPdfNoBackend));

        using (var db = new VaultDatabase(_vaultRoot))
        {
            var pending = db.ListPendingBlobDeletes();
            Assert.Contains(pending, p => p.AttachmentKey == attKeyFailing);
            Assert.Contains(pending, p => p.AttachmentKey == attKeyNoBackend);
        }
    }

    [Fact]
    public async Task ItemDelete_MultipleAttachments_MissingLocalFile_AndMetadataOnlyItem_CleansUpAllFilesAndRemoteBlobs()
    {
        var blobDir = Path.Combine(_vaultRoot, "local-blobs-item-multi");
        Directory.CreateDirectory(blobDir);
        var pdf1 = Path.Combine(_vaultRoot, "multi-1.pdf");
        var pdf2 = Path.Combine(_vaultRoot, "multi-2.pdf");
        var pdf3 = Path.Combine(_vaultRoot, "multi-3.pdf");
        CreateSamplePdf(pdf1, "Multi attachment one.");
        CreateSamplePdf(pdf2, "Multi attachment two.");
        CreateSamplePdf(pdf3, "Multi attachment three.");

        string multiItemKey;
        string metadataOnlyItemKey;
        string localPath1;
        string localPath2;
        string localPath3;
        var creds = new InMemoryCredentialStore();

        using (var db = new VaultDatabase(_vaultRoot))
        {
            db.SetSyncState("blob_backend", "local");
            LocalBlobSettings.SetPath(creds, _vaultRoot, blobDir);

            multiItemKey = LibraryCliService.CreateItemFull(
                db, "Multi Attachment Paper", "journalArticle", new List<string> { "Author" },
                2025, "Venue", null, null, null, null, null, new List<string>(), new List<string>()).item_key;
            var att1 = db.ImportLocalPdf(multiItemKey, pdf1);
            var att2 = db.ImportLocalPdf(multiItemKey, pdf2);
            var att3 = db.ImportLocalPdf(multiItemKey, pdf3);
            localPath1 = db.ResolveSafePath(db.GetAttachmentRelPath(att1)!);
            localPath2 = db.ResolveSafePath(db.GetAttachmentRelPath(att2)!);
            localPath3 = db.ResolveSafePath(db.GetAttachmentRelPath(att3)!);

            metadataOnlyItemKey = LibraryCliService.CreateItemFull(
                db, "Metadata Only Paper", "journalArticle", new List<string> { "Author" },
                2025, "Venue", null, null, null, null, null, new List<string>(), new List<string>()).item_key;

            using var s3 = new S3BlobClient();
            var localStore = new LocalBlobStoreAdapter(s3, blobDir);
            var syncReport = await AttachmentFileSync.RunAsync(db, localStore);
            Assert.Equal(3, syncReport.Uploaded);
        }

        // Simulate one locally evicted PDF before deletion.
        File.Delete(localPath3);
        Assert.True(File.Exists(localPath1));
        Assert.True(File.Exists(localPath2));
        Assert.False(File.Exists(localPath3));
        Assert.Equal(3, Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories).Length);

        var multiExit = await Program.RunAsync(
            new[] { "item", "delete", multiItemKey, "--vault", _vaultRoot, "--quiet" },
            credentialStore: creds);
        Assert.Equal(0, multiExit);
        Assert.False(File.Exists(localPath1));
        Assert.False(File.Exists(localPath2));
        Assert.Empty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));

        var metaExit = await Program.RunAsync(
            new[] { "item", "delete", metadataOnlyItemKey, "--vault", _vaultRoot, "--json" },
            credentialStore: creds);
        Assert.Equal(0, metaExit);

        using (var db = new VaultDatabase(_vaultRoot))
        {
            Assert.Empty(db.ListPendingBlobDeletes());
        }
    }

    [Fact]
    public async Task NoteCreateRequiresInput_AndCrossItemNoteAndAnnotationMutationsExit4()
    {
        var samplePdf = Path.Combine(_vaultRoot, "ownership.pdf");
        CreateSamplePdf(samplePdf, "Unique highlight phrase on page one.");

        string itemAKey;
        string itemBKey;
        string noteAKey;
        string annAKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemAKey = LibraryCliService.CreateItemFull(
                db, "Item A", "journalArticle", new List<string> { "Alice" },
                2025, "Conf", null, null, null, null, null, new List<string>(), new List<string>()).item_key;
            itemBKey = LibraryCliService.CreateItemFull(
                db, "Item B", "journalArticle", new List<string> { "Bob" },
                2025, "Conf", null, null, null, null, null, new List<string>(), new List<string>()).item_key;
            db.ImportLocalPdf(itemAKey, samplePdf);

            var noteRes = LibraryCliService.SaveNoteForCli(db, itemAKey, null, "Note A");
            noteAKey = JsonDocument.Parse(JsonSerializer.Serialize(noteRes)).RootElement.GetProperty("note_key").GetString()!;

            var annRes = LibraryCliService.AddAnnotation(db, itemAKey, 1, "Unique highlight phrase", "c1", "#ffd400", false);
            annAKey = JsonDocument.Parse(JsonSerializer.Serialize(annRes)).RootElement.GetProperty("key").GetString()!;
        }

        // note create without text or with whitespace-only text exits 2
        Assert.Equal(2, await Program.RunAsync(new[] { "note", itemAKey, "create", "--vault", _vaultRoot, "--json" }));
        Assert.Equal(2, await Program.RunAsync(new[] { "note", itemAKey, "create", "--text", "   ", "--vault", _vaultRoot, "--json" }));
        Assert.Equal(0, await Program.RunAsync(new[] { "note", itemAKey, "create", "--text", "Real note", "--vault", _vaultRoot, "--json" }));

        // Cross-item mutations exit 4
        Assert.Equal(4, await Program.RunAsync(new[] { "note", itemBKey, "set", noteAKey, "--text", "hijack", "--vault", _vaultRoot, "--json" }));
        Assert.Equal(4, await Program.RunAsync(new[] { "note", itemBKey, "delete", noteAKey, "--vault", _vaultRoot, "--json" }));
        Assert.Equal(4, await Program.RunAsync(new[] { "annotate", itemBKey, "update", annAKey, "--comment", "hijack", "--vault", _vaultRoot, "--json" }));
        Assert.Equal(4, await Program.RunAsync(new[] { "annotate", itemBKey, "delete", annAKey, "--vault", _vaultRoot, "--json" }));
    }

    [Fact]
    public void AnnotateAdd_OutOfProcess_PopulatesRectsAndRejectsUnmatchedQuote()
    {
        var samplePdf = Path.Combine(_vaultRoot, "highlight.pdf");
        CreateSamplePdf(samplePdf, "Scaling laws for neural language models.");

        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db, "Scaling Laws", "preprint", new List<string> { "Jared Kaplan" },
                2020, "arXiv", null, null, null, null, null, new List<string>(), new List<string>()).item_key;
            db.ImportLocalPdf(itemKey, samplePdf);
        }

        var (okExit, stdoutBytes, _) = RunCliProcess(
            "annotate", itemKey, "add", "--page", "1", "--text", "neural language models", "--vault", _vaultRoot, "--json");
        Assert.Equal(0, okExit);
        using var doc = JsonDocument.Parse(stdoutBytes);
        Assert.True(doc.RootElement.GetProperty("rects").GetArrayLength() >= 1);

        var (missExit, _, _) = RunCliProcess(
            "annotate", itemKey, "add", "--page", "1", "--text", "quote missing from page", "--vault", _vaultRoot, "--json");
        Assert.Equal(4, missExit);
    }

    [Fact]
    public async Task SyncSubcommands_AndStrictValidation_WorkAsExpected()
    {
        using (var db = new VaultDatabase(_vaultRoot))
        {
            LibraryCliService.CreateItemFull(
                db, "Sync CLI Item", "journalArticle", new List<string> { "Author" },
                2025, "Venue", null, null, null, null, null, new List<string>(), new List<string>());
        }

        var creds = new InMemoryCredentialStore();

        // Unknown subcommand, extra positional, unknown flag, conflicting flags -> exit 2
        Assert.Equal(2, await Program.RunAsync(new[] { "sync", "bogus", "--vault", _vaultRoot, "--json" }, credentialStore: creds));
        Assert.Equal(2, await Program.RunAsync(new[] { "sync", "run", "extra-arg", "--vault", _vaultRoot, "--json" }, credentialStore: creds));
        Assert.Equal(2, await Program.RunAsync(new[] { "sync", "--unknown-flag", "--vault", _vaultRoot, "--json" }, credentialStore: creds));
        Assert.Equal(2, await Program.RunAsync(new[] { "sync", "--meta-only", "--files", "--vault", _vaultRoot, "--json" }, credentialStore: creds));

        // sync local
        var localBlobDir = Path.Combine(_vaultRoot, "blobs");
        Directory.CreateDirectory(localBlobDir);
        File.WriteAllText(Path.Combine(localBlobDir, "a.pdf"), "x");
        Assert.Equal(0, await Program.RunAsync(new[] { "sync", "local", localBlobDir, "--json" }, credentialStore: creds));
        Assert.Equal(4, await Program.RunAsync(new[] { "sync", "local", Path.Combine(_vaultRoot, "missing-dir"), "--json" }, credentialStore: creds));
        Assert.Equal(2, await Program.RunAsync(new[] { "sync", "local", Path.Combine(localBlobDir, "a.pdf"), "--json" }, credentialStore: creds));

        // sync pg-config
        Assert.Equal(0, await Program.RunAsync(
            new[] { "sync", "pg-config", "--url", "https://sync.example.test", "--token", "jwt-secret", "--vault", _vaultRoot, "--json" },
            credentialStore: creds));
        Assert.Equal("https://sync.example.test", PostgresSyncSettings.GetEndpoint(creds));
        Assert.Equal("jwt-secret", PostgresSyncSettings.GetStaticToken(creds, "https://sync.example.test"));

        // sync pg-status & pg-migrate with mock PostgresSyncClient
        var rpcCalls = new List<string>();
        Func<VaultDatabase, PostgresSyncClient> pgFactory = db =>
            new PostgresSyncClient(db, new HttpClient(new FakeSyncHttpHandler(rpcCalls)));

        Assert.Equal(0, await Program.RunAsync(
            new[] { "sync", "pg-status", "--vault", _vaultRoot, "--json" },
            credentialStore: creds,
            pgClientFactory: pgFactory));
        Assert.Contains("rpc/sync_status", rpcCalls);

        rpcCalls.Clear();
        Assert.Equal(0, await Program.RunAsync(
            new[] { "sync", "pg-migrate", "--dry-run", "--vault", _vaultRoot, "--json" },
            credentialStore: creds,
            pgClientFactory: pgFactory));
        Assert.Empty(rpcCalls);

        Assert.Equal(0, await Program.RunAsync(
            new[] { "sync", "pg-migrate", "--vault", _vaultRoot, "--json" },
            credentialStore: creds,
            pgClientFactory: pgFactory));
        Assert.Contains("rpc/sync_push", rpcCalls);

        // sync pg-config --clear-token & --clear
        Assert.Equal(0, await Program.RunAsync(
            new[] { "sync", "pg-config", "--clear-token", "--vault", _vaultRoot, "--json" },
            credentialStore: creds));
        Assert.Null(PostgresSyncSettings.GetStaticToken(creds, "https://sync.example.test"));

        Assert.Equal(0, await Program.RunAsync(
            new[] { "sync", "pg-config", "--clear", "--vault", _vaultRoot, "--json" },
            credentialStore: creds));
        Assert.Null(PostgresSyncSettings.GetEndpoint(creds));
    }

    [Fact]
    public void QuietFlag_OutOfProcess_PreservesPrimaryStdoutAcrossReadCommands()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db, "Quiet Output Paper", "journalArticle", new List<string> { "Grace Hopper" },
                1952, "ACM", null, null, null, null, "Hopper1952", new List<string>(), new List<string>()).item_key;
            LibraryCliService.SaveNoteForCli(db, itemKey, null, "Quiet note body");
        }

        var (listExit, listOut, _) = RunCliProcess("list", "--vault", _vaultRoot, "--quiet");
        Assert.Equal(0, listExit);
        Assert.Contains("Quiet Output Paper", Encoding.UTF8.GetString(listOut));

        var (showExit, showOut, _) = RunCliProcess("show", itemKey, "--vault", _vaultRoot, "--quiet");
        Assert.Equal(0, showExit);
        Assert.Contains("Quiet Output Paper", Encoding.UTF8.GetString(showOut));

        var (statusExit, statusOut, _) = RunCliProcess("status", "--vault", _vaultRoot, "--quiet");
        Assert.Equal(0, statusExit);
        Assert.Contains("vault:", Encoding.UTF8.GetString(statusOut));

        var (noteExit, noteOut, _) = RunCliProcess("note", itemKey, "get", "--vault", _vaultRoot, "--quiet");
        Assert.Equal(0, noteExit);
        Assert.Contains("Quiet note body", Encoding.UTF8.GetString(noteOut));
    }

    [Fact]
    public async Task Ingest_DefaultRunsIndexingAndSync_AndNoIndexNoSyncSkipThem()
    {
        using (var db = new VaultDatabase(_vaultRoot)) { }

        var pdf1 = Path.Combine(_vaultRoot, "paper-one.pdf");
        var pdf2 = Path.Combine(_vaultRoot, "paper-two.pdf");
        CreateSamplePdf(pdf1, "First paper about neural search.");
        CreateSamplePdf(pdf2, "Second paper about retrieval.");

        var creds = new InMemoryCredentialStore();
        PostgresSyncSettings.SetEndpoint(creds, "https://sync.example.test");
        PostgresSyncSettings.SetStaticToken(creds, "https://sync.example.test", "jwt-secret");

        var rpcCalls = new List<string>();
        Func<VaultDatabase, PostgresSyncClient> pgFactory = db =>
            new PostgresSyncClient(db, new HttpClient(new FakeSyncHttpHandler(rpcCalls)));

        int indexCalls = 0;
        Func<VaultDatabase, OnnxSearchService, CancellationToken, Task<IndexSummary>> fakeIndexer = (_, _, _) =>
        {
            indexCalls++;
            return Task.FromResult(new IndexSummary(
                indexed: 1,
                skipped: 0,
                failed: 0,
                total: 1,
                cancelled: false,
                stats: new IndexStats(1, 1, 1, totalChunks: 4, staleAttachments: 0, indexing: false, embedderId: "fake")));
        };

        // Default ingest: invokes both indexing and sync
        var (exitDefault, stdoutDefault) = await RunInProcessWithStdoutAsync(() =>
            Program.RunAsync(
                new[] { "ingest", pdf1, "--vault", _vaultRoot, "--json" },
                credentialStore: creds,
                pgClientFactory: pgFactory,
                indexRunner: fakeIndexer));

        Assert.Equal(0, exitDefault);
        Assert.Equal(1, indexCalls);
        Assert.Contains("rpc/sync_push", rpcCalls);

        using (var doc = JsonDocument.Parse(stdoutDefault))
        {
            Assert.False(string.IsNullOrWhiteSpace(doc.RootElement.GetProperty("item_key").GetString()));
            Assert.False(string.IsNullOrWhiteSpace(doc.RootElement.GetProperty("attachment_key").GetString()));
            Assert.Equal("paper-one", doc.RootElement.GetProperty("title").GetString());
            Assert.False(doc.RootElement.GetProperty("deduplicated").GetBoolean());
            Assert.Equal(4, doc.RootElement.GetProperty("indexed_chunks").GetInt32());
            Assert.True(doc.RootElement.GetProperty("sync").GetProperty("ran").GetBoolean());
        }

        // Flags before positional source: --no-sync --no-index skip both
        indexCalls = 0;
        rpcCalls.Clear();
        var (exitSkipped, stdoutSkipped) = await RunInProcessWithStdoutAsync(() =>
            Program.RunAsync(
                new[] { "ingest", "--no-sync", "--no-index", pdf2, "--vault", _vaultRoot, "--json" },
                credentialStore: creds,
                pgClientFactory: pgFactory,
                indexRunner: fakeIndexer));

        Assert.Equal(0, exitSkipped);
        Assert.Equal(0, indexCalls);
        Assert.Empty(rpcCalls);

        using (var doc = JsonDocument.Parse(stdoutSkipped))
        {
            Assert.False(string.IsNullOrWhiteSpace(doc.RootElement.GetProperty("item_key").GetString()));
            Assert.False(string.IsNullOrWhiteSpace(doc.RootElement.GetProperty("attachment_key").GetString()));
            Assert.Equal(0, doc.RootElement.GetProperty("indexed_chunks").GetInt32());
            Assert.False(doc.RootElement.TryGetProperty("sync", out _));
        }

        // Unknown flag on ingest -> exit 2
        var badFlagExit = await Program.RunAsync(
            new[] { "ingest", "--bogus-flag", pdf2, "--vault", _vaultRoot, "--json" },
            credentialStore: creds);
        Assert.Equal(2, badFlagExit);
    }

    [Fact]
    public async Task Ingest_WhenModelAndSyncBackendAreAbsent_ReturnsWarningsWithoutCrashing()
    {
        using (var db = new VaultDatabase(_vaultRoot)) { }

        var pdfPath = Path.Combine(_vaultRoot, "offline-friendly.pdf");
        CreateSamplePdf(pdfPath, "Sample text for absent model test.");

        var emptyCreds = new InMemoryCredentialStore();

        var (exitCode, stdout) = await RunInProcessWithStdoutAsync(() =>
            Program.RunAsync(
                new[] { "ingest", pdfPath, "--vault", _vaultRoot, "--json" },
                credentialStore: emptyCreds,
                indexRunner: (_, _, _) => throw new InvalidOperationException("ONNX model not installed")));

        Assert.Equal(0, exitCode);

        using var doc = JsonDocument.Parse(stdout);
        Assert.False(string.IsNullOrWhiteSpace(doc.RootElement.GetProperty("item_key").GetString()));
        Assert.False(string.IsNullOrWhiteSpace(doc.RootElement.GetProperty("attachment_key").GetString()));
        Assert.Equal(0, doc.RootElement.GetProperty("indexed_chunks").GetInt32());

        var syncObj = doc.RootElement.GetProperty("sync");
        Assert.False(syncObj.GetProperty("ran").GetBoolean());
        Assert.Contains("outbox", syncObj.GetProperty("message").GetString(), StringComparison.OrdinalIgnoreCase);

        var warnings = doc.RootElement.GetProperty("warnings")
            .EnumerateArray()
            .Select(e => e.GetString() ?? "")
            .ToList();
        Assert.Contains(warnings, w => w.Contains("Skipped indexing", StringComparison.OrdinalIgnoreCase));
        Assert.Contains(warnings, w => w.Contains("outbox", StringComparison.OrdinalIgnoreCase));
    }

    [Fact]
    public async Task Ingest_DryRun_PerformsNoWritesIndexingOrSync()
    {
        using (var db = new VaultDatabase(_vaultRoot)) { }

        var pdfPath = Path.Combine(_vaultRoot, "dryrun-paper.pdf");
        CreateSamplePdf(pdfPath, "Dry run paper content.");

        var creds = new InMemoryCredentialStore();
        PostgresSyncSettings.SetEndpoint(creds, "https://sync.example.test");
        PostgresSyncSettings.SetStaticToken(creds, "https://sync.example.test", "jwt-secret");
        var rpcCalls = new List<string>();
        int indexCalls = 0;

        var (exitCode, stdout) = await RunInProcessWithStdoutAsync(() =>
            Program.RunAsync(
                new[] { "ingest", "--dry-run", pdfPath, "--vault", _vaultRoot, "--json" },
                credentialStore: creds,
                pgClientFactory: db => new PostgresSyncClient(db, new HttpClient(new FakeSyncHttpHandler(rpcCalls))),
                indexRunner: (_, _, _) => { indexCalls++; throw new InvalidOperationException("Should not run"); }));

        Assert.Equal(0, exitCode);
        Assert.Equal(0, indexCalls);
        Assert.Empty(rpcCalls);

        using var doc = JsonDocument.Parse(stdout);
        Assert.True(doc.RootElement.GetProperty("dry_run").GetBoolean());

        using var checkDb = new VaultDatabase(_vaultRoot);
        using var listDoc = JsonDocument.Parse(JsonSerializer.Serialize(
            LibraryCliService.ListItems(checkDb, col: null, unfiled: false, tag: null, recent: 10)));
        Assert.Equal(0, listDoc.RootElement.GetProperty("count").GetInt32());
    }

    private static async Task<(int ExitCode, string Stdout)> RunInProcessWithStdoutAsync(Func<Task<int>> action)
    {
        var originalOut = Console.Out;
        var sw = new StringWriter();
        Console.SetOut(sw);
        try
        {
            var code = await action();
            return (code, sw.ToString());
        }
        finally
        {
            Console.SetOut(originalOut);
        }
    }

    private static void CreateSamplePdf(string path, string text)
    {
        var builder = new UglyToad.PdfPig.Writer.PdfDocumentBuilder();
        var font = builder.AddStandard14Font(UglyToad.PdfPig.Fonts.Standard14Fonts.Standard14Font.Helvetica);
        var page = builder.AddPage(UglyToad.PdfPig.Content.PageSize.A4);
        page.AddText(text, 12, new UglyToad.PdfPig.Core.PdfPoint(50, 750), font);
        File.WriteAllBytes(path, builder.Build());
    }

    private sealed class FakeSyncHttpHandler : HttpMessageHandler
    {
        private readonly List<string> _calls;
        public FakeSyncHttpHandler(List<string> calls) => _calls = calls;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath.TrimStart('/');
            _calls.Add(path);

            if (path.EndsWith("rpc/sync_status", StringComparison.Ordinal))
            {
                const string json = """{"userId":"user-1","schemaVersion":1,"latestSeq":42,"serverTimeMs":1700000000000}""";
                return new HttpResponseMessage(System.Net.HttpStatusCode.OK)
                {
                    Content = new StringContent(json, Encoding.UTF8, "application/json"),
                };
            }

            if (path.EndsWith("rpc/sync_pull", StringComparison.Ordinal))
            {
                const string json = """{"nextSeq":42,"hasMore":false,"changes":[]}""";
                return new HttpResponseMessage(System.Net.HttpStatusCode.OK)
                {
                    Content = new StringContent(json, Encoding.UTF8, "application/json"),
                };
            }

            if (path.EndsWith("rpc/sync_push", StringComparison.Ordinal))
            {
                var body = request.Content is not null ? await request.Content.ReadAsStringAsync(cancellationToken) : "{}";
                using var doc = JsonDocument.Parse(body);
                var applied = new List<object>();
                long seq = 42;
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
                return new HttpResponseMessage(System.Net.HttpStatusCode.OK)
                {
                    Content = new StringContent(resp, Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(System.Net.HttpStatusCode.NotFound);
        }
    }

    [Fact]
    public async Task NonSyncCommands_RejectUnknownFlagsAndOptions_WithExitCode2()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db,
                title: "Validation Guard Paper",
                itemType: "journalArticle",
                authors: new List<string> { "Ada Lovelace" },
                year: 2025,
                venue: "Nature",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Lovelace2025",
                cols: new List<string>(),
                tags: new List<string>()).item_key;
        }

        var commands = new[]
        {
            new[] { "--bogus-top-flag" },
            new[] { "version", "--bogus" },
            new[] { "help", "--bogus" },
            new[] { "init", Path.Combine(_vaultRoot, "new-vault"), "--bogus" },
            new[] { "status", "--vault", _vaultRoot, "--bogus" },
            new[] { "doctor", "--vault", _vaultRoot, "--bogus" },
            new[] { "search", "query", "--vault", _vaultRoot, "--limit", "5" },
            new[] { "list", "--vault", _vaultRoot, "--bogus" },
            new[] { "show", itemKey, "--vault", _vaultRoot, "--bogus" },
            new[] { "read", itemKey, "--vault", _vaultRoot, "--bogus" },
            new[] { "render", itemKey, "--pages", "1", "--vault", _vaultRoot, "--bogus" },
            new[] { "serve", "--vault", _vaultRoot, "--bogus" },
            new[] { "note", itemKey, "get", "--vault", _vaultRoot, "--bogus" },
            new[] { "note", itemKey, "set", "--text", "hi", "--vault", _vaultRoot, "--bogus" },
            new[] { "note", itemKey, "append", "--text", "hi", "--vault", _vaultRoot, "--bogus" },
            new[] { "note", itemKey, "create", "--text", "hi", "--vault", _vaultRoot, "--bogus" },
            new[] { "note", itemKey, "delete", "NOTE1", "--vault", _vaultRoot, "--bogus" },
            new[] { "annotate", itemKey, "list", "--vault", _vaultRoot, "--bogus" },
            new[] { "annotate", itemKey, "add", "--page", "1", "--text", "q", "--vault", _vaultRoot, "--bogus" },
            new[] { "annotate", itemKey, "update", "ANN1", "--vault", _vaultRoot, "--bogus" },
            new[] { "annotate", itemKey, "delete", "ANN1", "--vault", _vaultRoot, "--bogus" },
            new[] { "item", "create", "--title", "X", "--vault", _vaultRoot, "--bogus" },
            new[] { "item", "update", itemKey, "--publsher", "ACM", "--vault", _vaultRoot },
            new[] { "item", "delete", itemKey, "--vault", _vaultRoot, "--bogus" },
            new[] { "attach", "add", itemKey, "/tmp/x.pdf", "--vault", _vaultRoot, "--bogus" },
            new[] { "attach", "add-link", itemKey, "https://example.org", "--vault", _vaultRoot, "--bogus" },
            new[] { "attach", "rename", "ATT1", "--title", "T", "--vault", _vaultRoot, "--bogus" },
            new[] { "attach", "set-primary", itemKey, "ATT1", "--vault", _vaultRoot, "--bogus" },
            new[] { "attach", "delete", "ATT1", "--vault", _vaultRoot, "--bogus" },
            new[] { "collection", "create", "ML", "--vault", _vaultRoot, "--bogus" },
            new[] { "collection", "rename", "ML", "AI", "--vault", _vaultRoot, "--bogus" },
            new[] { "collection", "delete", "ML", "--vault", _vaultRoot, "--bogus" },
            new[] { "organize", itemKey, "--vault", _vaultRoot, "--bogus" },
            new[] { "bib", "--vault", _vaultRoot, "--bogus" },
            new[] { "ingest", "2602.15927", "--vault", _vaultRoot, "--bogus" },
            new[] { "index", "--vault", _vaultRoot, "--bogus" },
            new[] { "model", "status", "--bogus" },
            new[] { "model", "install", "--bogus" },
            new[] { "model", "uninstall", "--bogus" },
            new[] { "auth", "gdrive", "status", "--bogus" },
            new[] { "open", itemKey, "--vault", _vaultRoot, "--bogus" },
        };

        foreach (var argv in commands)
        {
            var code = await Program.RunAsync(argv);
            Assert.True(code == 2, $"Expected exit code 2 for '{string.Join(' ', argv)}', got {code}");
        }

        // Out-of-process JSON error format check and vault immutability check
        var (exitCode, stdoutBytes, stderr) = RunCliProcess(
            "item", "update", itemKey, "--title", "Should Not Apply", "--publsher", "ACM", "--vault", _vaultRoot, "--json");
        Assert.Equal(2, exitCode);
        Assert.True(string.IsNullOrEmpty(stderr), $"Expected empty stderr in --json mode, got: {stderr}");
        AssertNoUtf8Bom(stdoutBytes);
        using var errDoc = JsonDocument.Parse(stdoutBytes);
        var errObj = errDoc.RootElement.GetProperty("error");
        Assert.Equal(2, errObj.GetProperty("code").GetInt32());
        Assert.Contains("--publsher", errObj.GetProperty("message").GetString());

        using (var db = new VaultDatabase(_vaultRoot))
        {
            var detail = LibraryCliService.ShowItem(db, itemKey);
            Assert.Equal("Validation Guard Paper", detail.title);
            Assert.Null(detail.publisher);
        }
    }

    [Fact]
    public void ItemUpdate_AllMetadataOptionsAndEmptyClearing_OutOfProcessParity()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db,
                title: "Initial Title",
                itemType: "journalArticle",
                authors: new List<string> { "Old Author" },
                year: 2020,
                venue: "Old Venue",
                doi: "10.1000/old",
                arxiv: "2001.00001",
                url: "https://old.example.org",
                abs: "Old abstract",
                citeKey: "Old2020",
                cols: new List<string>(),
                tags: new List<string>()).item_key;
        }

        var (updateExit, updateStdout, updateStderr) = RunCliProcess(
            "item", "update", itemKey,
            "--title", "Updated Paper Title",
            "--type", "conferencePaper",
            "--author", "Alice Smith",
            "--author", "Bob Jones",
            "--year", "2026",
            "--date", "2026-06-15",
            "--venue", "SIGMOD",
            "--publisher", "ACM",
            "--pages", "1-12",
            "--volume", "4",
            "--issue", "2",
            "--place", "New York, NY",
            "--doi", "10.1145/1234567.8901234",
            "--arxiv", "2602.15927",
            "--url", "https://example.org/paper",
            "--abstract", "Updated abstract text.",
            "--cite-key", "Smith2026Updated",
            "--vault", _vaultRoot,
            "--json");

        Assert.Equal(0, updateExit);
        Assert.True(string.IsNullOrEmpty(updateStderr), $"Unexpected stderr: {updateStderr}");
        AssertNoUtf8Bom(updateStdout);

        using (var doc = JsonDocument.Parse(updateStdout))
        {
            var root = doc.RootElement;
            Assert.Equal("Updated Paper Title", root.GetProperty("title").GetString());
            Assert.Equal("conferencePaper", root.GetProperty("item_type").GetString());
            Assert.Equal(new[] { "Alice Smith", "Bob Jones" }, root.GetProperty("creators").EnumerateArray().Select(e => e.GetString()).ToArray());
            Assert.Equal(2026, root.GetProperty("year").GetInt32());
            Assert.Equal("2026-06-15", root.GetProperty("date_raw").GetString());
            Assert.Equal("SIGMOD", root.GetProperty("venue").GetString());
            Assert.Equal("ACM", root.GetProperty("publisher").GetString());
            Assert.Equal("1-12", root.GetProperty("pages").GetString());
            Assert.Equal("4", root.GetProperty("volume").GetString());
            Assert.Equal("2", root.GetProperty("issue").GetString());
            Assert.Equal("New York, NY", root.GetProperty("place").GetString());
            Assert.Equal("10.1145/1234567.8901234", root.GetProperty("doi").GetString());
            Assert.Equal("2602.15927", root.GetProperty("arxiv_id").GetString());
            Assert.Equal("https://example.org/paper", root.GetProperty("url").GetString());
            Assert.Equal("Updated abstract text.", root.GetProperty("abstract").GetString());
            Assert.Equal("Smith2026Updated", root.GetProperty("cite_key").GetString());
            Assert.Equal("dirty", root.GetProperty("sync_state").GetString());
        }

        // Clear optional fields using empty strings
        var (clearExit, clearStdout, _) = RunCliProcess(
            "item", "update", itemKey,
            "--year", "",
            "--date", "",
            "--venue", "",
            "--publisher", "",
            "--pages", "",
            "--volume", "",
            "--issue", "",
            "--place", "",
            "--doi", "",
            "--arxiv", "",
            "--url", "",
            "--abstract", "",
            "--cite-key", "",
            "--vault", _vaultRoot,
            "--json");

        Assert.Equal(0, clearExit);
        using (var doc = JsonDocument.Parse(clearStdout))
        {
            var root = doc.RootElement;
            Assert.Equal("Updated Paper Title", root.GetProperty("title").GetString());
            Assert.Equal("conferencePaper", root.GetProperty("item_type").GetString());
            Assert.Equal(JsonValueKind.Null, root.GetProperty("year").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("date_raw").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("venue").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("publisher").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("pages").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("volume").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("issue").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("place").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("doi").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("arxiv_id").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("url").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("abstract").ValueKind);
            Assert.Equal(JsonValueKind.Null, root.GetProperty("cite_key").ValueKind);
        }

        // Blank --title and blank --type must be rejected with exit code 2
        var (blankTitleExit, _, _) = RunCliProcess("item", "update", itemKey, "--title", "   ", "--vault", _vaultRoot, "--json");
        Assert.Equal(2, blankTitleExit);

        var (blankTypeExit, _, _) = RunCliProcess("item", "update", itemKey, "--type", "", "--vault", _vaultRoot, "--json");
        Assert.Equal(2, blankTypeExit);
    }

    [Fact]
    public void Attach_AllFiveActions_OutOfProcessParityWithMacOs()
    {
        string itemKey;
        using (var db = new VaultDatabase(_vaultRoot))
        {
            itemKey = LibraryCliService.CreateItemFull(
                db,
                title: "Attach Parity Paper",
                itemType: "journalArticle",
                authors: new List<string> { "Grace Hopper" },
                year: 2026,
                venue: "PLDI",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Hopper2026",
                cols: new List<string>(),
                tags: new List<string>()).item_key;
        }

        var pdfPath = Path.Combine(_vaultRoot, "paper.pdf");
        CreateSamplePdf(pdfPath, "Attachment parity test content.");

        // 1. attach add with optional --title
        var (addExit, addOut, _) = RunCliProcess("attach", "add", itemKey, pdfPath, "--title", "Original PDF", "--vault", _vaultRoot, "--json");
        Assert.Equal(0, addExit);
        string pdfAttKey;
        using (var doc = JsonDocument.Parse(addOut))
        {
            Assert.Equal(itemKey, doc.RootElement.GetProperty("item_key").GetString());
            pdfAttKey = doc.RootElement.GetProperty("attachment_key").GetString()!;
            Assert.False(string.IsNullOrWhiteSpace(pdfAttKey));
        }

        // 2. attach add-link with optional --title
        var (linkExit, linkOut, _) = RunCliProcess("attach", "add-link", itemKey, "https://example.org/slides", "--title", "Slides", "--vault", _vaultRoot, "--json");
        Assert.Equal(0, linkExit);
        string linkAttKey;
        using (var doc = JsonDocument.Parse(linkOut))
        {
            Assert.Equal(itemKey, doc.RootElement.GetProperty("item_key").GetString());
            linkAttKey = doc.RootElement.GetProperty("attachment_key").GetString()!;
            Assert.False(string.IsNullOrWhiteSpace(linkAttKey));
        }

        // Invalid link scheme -> exit 2
        var (badLinkExit, _, _) = RunCliProcess("attach", "add-link", itemKey, "ftp://example.org/file", "--vault", _vaultRoot, "--json");
        Assert.Equal(2, badLinkExit);

        // 3. attach rename
        var (renameExit, renameOut, _) = RunCliProcess("attach", "rename", pdfAttKey, "--title", "Main PDF", "--vault", _vaultRoot, "--json");
        Assert.Equal(0, renameExit);
        using (var doc = JsonDocument.Parse(renameOut))
        {
            Assert.Equal(pdfAttKey, doc.RootElement.GetProperty("attachment_key").GetString());
            Assert.Equal("Main PDF", doc.RootElement.GetProperty("title").GetString());
        }

        // Missing or blank --title on rename -> exit 2; unknown key -> exit 4
        Assert.Equal(2, RunCliProcess("attach", "rename", pdfAttKey, "--vault", _vaultRoot, "--json").ExitCode);
        Assert.Equal(2, RunCliProcess("attach", "rename", pdfAttKey, "--title", "  ", "--vault", _vaultRoot, "--json").ExitCode);
        Assert.Equal(4, RunCliProcess("attach", "rename", "NO_SUCH_ATT", "--title", "X", "--vault", _vaultRoot, "--json").ExitCode);

        // 4. attach set-primary
        var (primaryExit, primaryOut, _) = RunCliProcess("attach", "set-primary", itemKey, pdfAttKey, "--vault", _vaultRoot, "--json");
        Assert.Equal(0, primaryExit);
        using (var doc = JsonDocument.Parse(primaryOut))
        {
            Assert.Equal(itemKey, doc.RootElement.GetProperty("item_key").GetString());
            Assert.Equal(pdfAttKey, doc.RootElement.GetProperty("primary_attachment_key").GetString());
        }

        // Unknown attachment on set-primary -> exit 4
        Assert.Equal(4, RunCliProcess("attach", "set-primary", itemKey, "NO_SUCH_ATT", "--vault", _vaultRoot, "--json").ExitCode);

        // Verify SQLite state
        using (var db = new VaultDatabase(_vaultRoot))
        {
            using var conn = db.OpenReadConnection();
            using var itemCmd = conn.CreateCommand();
            itemCmd.CommandText = "SELECT primary_attachment_key FROM items WHERE zotero_key = $k";
            itemCmd.Parameters.AddWithValue("$k", itemKey);
            Assert.Equal(pdfAttKey, itemCmd.ExecuteScalar() as string);

            using var attCmd = conn.CreateCommand();
            attCmd.CommandText = "SELECT title, zotero_link_mode, url FROM attachments WHERE zotero_key = $k";
            attCmd.Parameters.AddWithValue("$k", linkAttKey);
            using var r = attCmd.ExecuteReader();
            Assert.True(r.Read());
            Assert.Equal("Slides", r.GetString(0));
            Assert.Equal("linked_url", r.GetString(1));
            Assert.Equal("https://example.org/slides", r.GetString(2));
        }

        // 5. attach delete
        var (delExit, delOut, _) = RunCliProcess("attach", "delete", linkAttKey, "--vault", _vaultRoot, "--json");
        Assert.Equal(0, delExit);
        using (var doc = JsonDocument.Parse(delOut))
        {
            Assert.Equal(linkAttKey, doc.RootElement.GetProperty("deleted").GetString());
        }
    }

    [Fact]
    public void HelpOutput_ListsAllItemUpdateOptionsAndAttachActions()
    {
        var (exitCode, stdoutBytes, _) = RunCliProcess("--help");
        Assert.Equal(0, exitCode);
        var help = Encoding.UTF8.GetString(stdoutBytes);
        Assert.Contains("--publisher", help);
        Assert.Contains("--place", help);
        Assert.Contains("add-link", help);
        Assert.Contains("rename", help);
        Assert.Contains("set-primary", help);
    }

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _secrets = new();

        public void Set(string service, string account, string secret) => _secrets[(service, account)] = secret;

        public string? Get(string service, string account) =>
            _secrets.TryGetValue((service, account), out var value) ? value : null;

        public void Delete(string service, string account) => _secrets.Remove((service, account));
    }

    private sealed class FailingDeleteBlobStore : IBlobStore
    {
        public string BackendKind { get; }
        public int DeleteAttempts { get; private set; }

        public FailingDeleteBlobStore(string backendKind) => BackendKind = backendKind;

        public Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId = null, CancellationToken ct = default)
            => throw new NotSupportedException();

        public Task<BlobDescriptor> PutAsync(
            string localFilePath,
            string objectKey,
            string contentType,
            string sha256,
            CancellationToken ct = default)
            => throw new NotSupportedException();

        public Task<BlobDescriptor> GetToFileAsync(
            string objectKey,
            string? providerId,
            string destinationPath,
            string? expectedSha256 = null,
            CancellationToken ct = default)
            => throw new NotSupportedException();

        public Task<BlobDescriptor> MoveAsync(
            string oldKey,
            string? providerId,
            string newKey,
            CancellationToken ct = default)
            => throw new NotSupportedException();

        public Task DeleteAsync(string objectKey, string? providerId = null, CancellationToken ct = default)
        {
            DeleteAttempts++;
            throw new IOException("Simulated remote storage failure.");
        }
    }

    [Fact]
    public async Task Sync_GatesAutoExportBib_OnMetadataChangesAndSkipsFilesOnlyAndNoOp()
    {
        var syncVaultRoot = Path.Combine(_vaultRoot, "cli-sync-vault");
        var blobDir = Path.Combine(_vaultRoot, "cli-sync-blobs");
        var bibPath = Path.Combine(_vaultRoot, "cli-sync-exports", "refs.bib");
        var pdfPath = Path.Combine(_vaultRoot, "cli-sync-paper.pdf");
        Directory.CreateDirectory(syncVaultRoot);
        Directory.CreateDirectory(blobDir);
        File.WriteAllBytes(pdfPath, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));

        var creds = new InMemoryCredentialStore();
        PostgresSyncSettings.SetEndpoint(creds, "https://sync.example.test");
        PostgresSyncSettings.SetStaticToken(creds, "https://sync.example.test", "test-jwt");

        var autoExportStore = new AutoExportBibStore(Path.Combine(_vaultRoot, "cli-auto-export.json"));
        using (var db = new VaultDatabase(syncVaultRoot))
        {
            db.SetSyncState("blob_backend", "local");
            LocalBlobSettings.SetPath(creds, syncVaultRoot, blobDir);
            autoExportStore.SetRule(syncVaultRoot, "all", bibPath, enabled: true);
        }

        var pulledItems = Array.Empty<object>();
        long nextSeq = 1;
        using var http = new HttpClient(new CliSyncMockHandler(() => (pulledItems, nextSeq)));

        // 1. No-op CLI sync: pulled == 0 && pushed == 0 -> must not write .bib file.
        var noOpExit = await Program.RunAsync(
            new[] { "sync", "--vault", syncVaultRoot, "--json" },
            credentialStore: creds,
            pgClientFactory: db => new PostgresSyncClient(db, http),
            autoExportBibStore: autoExportStore);
        Assert.Equal(0, noOpExit);
        Assert.False(File.Exists(bibPath));

        // 2. Attachment-only CLI sync (--files): must not write .bib file.
        using (var db = new VaultDatabase(syncVaultRoot))
        {
            var item = LibraryCliService.CreateItemFull(
                db,
                title: "CLI Local Paper",
                itemType: "journalArticle",
                authors: new List<string> { "Grace Hopper" },
                year: 2025,
                venue: "SOSP",
                doi: null,
                arxiv: null,
                url: null,
                abs: null,
                citeKey: "Hopper2025Cli",
                cols: new List<string>(),
                tags: new List<string>());
            db.ImportLocalPdf(item.item_key, pdfPath);
        }

        var filesExit = await Program.RunAsync(
            new[] { "sync", "--files", "--vault", syncVaultRoot, "--json" },
            credentialStore: creds,
            pgClientFactory: db => new PostgresSyncClient(db, http),
            autoExportBibStore: autoExportStore);
        Assert.Equal(0, filesExit);
        Assert.False(File.Exists(bibPath));

        // 3. CLI sync with pushed > 0 -> writes .bib file synchronously before exit.
        var pushExit = await Program.RunAsync(
            new[] { "sync", "--vault", syncVaultRoot, "--json" },
            credentialStore: creds,
            pgClientFactory: db => new PostgresSyncClient(db, http),
            autoExportBibStore: autoExportStore);
        Assert.Equal(0, pushExit);
        Assert.True(File.Exists(bibPath));
        Assert.Contains("CLI Local Paper", File.ReadAllText(bibPath));

        // 4. CLI sync with pulled > 0 -> updates .bib file synchronously before exit.
        pulledItems = new object[]
        {
            new
            {
                zotero_key = "CLI_PULL1",
                item_type = "journalArticle",
                title = "CLI Pulled Paper",
                creators_json = """[{"firstName":"Ada","lastName":"Lovelace","creatorType":"author"}]""",
                year = 2026,
                venue = "OSDI",
                cite_key = "Lovelace2026Cli",
                seq = 20L,
                is_deleted = false,
            },
        };
        nextSeq = 20;

        var pullExit = await Program.RunAsync(
            new[] { "sync", "--vault", syncVaultRoot, "--json" },
            credentialStore: creds,
            pgClientFactory: db => new PostgresSyncClient(db, http),
            autoExportBibStore: autoExportStore);
        Assert.Equal(0, pullExit);
        Assert.Contains("CLI Pulled Paper", File.ReadAllText(bibPath));
    }

    private sealed class CliSyncMockHandler : HttpMessageHandler
    {
        private readonly Func<(object[] PulledItems, long NextSeq)> _getPullState;

        public CliSyncMockHandler(Func<(object[] PulledItems, long NextSeq)> getPullState) =>
            _getPullState = getPullState;

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri!.AbsolutePath.TrimStart('/');
            if (path.EndsWith("rpc/sync_pull", StringComparison.Ordinal))
            {
                var (items, nextSeq) = _getPullState();
                var payload = JsonSerializer.Serialize(new
                {
                    nextSeq,
                    hasMore = false,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items,
                        attachments = Array.Empty<object>(),
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
                return new HttpResponseMessage(System.Net.HttpStatusCode.OK)
                {
                    Content = new StringContent(payload, Encoding.UTF8, "application/json"),
                };
            }

            if (path.EndsWith("rpc/sync_push", StringComparison.Ordinal))
            {
                var body = request.Content is not null ? await request.Content.ReadAsStringAsync(cancellationToken) : "{}";
                using var doc = JsonDocument.Parse(body);
                var applied = new List<object>();
                long seq = 10;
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
                return new HttpResponseMessage(System.Net.HttpStatusCode.OK)
                {
                    Content = new StringContent(resp, Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(System.Net.HttpStatusCode.NotFound);
        }
    }

    private (int ExitCode, byte[] StdoutBytes, string Stderr) RunCliProcess(params string[] cliArgs)
    {
        Assert.True(File.Exists(_cliDllPath), $"Expected CLI assembly at {_cliDllPath}");

        var psi = new ProcessStartInfo
        {
            FileName = "dotnet",
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };
        psi.ArgumentList.Add(_cliDllPath);
        foreach (var arg in cliArgs)
        {
            psi.ArgumentList.Add(arg);
        }

        using var proc = Process.Start(psi) ?? throw new InvalidOperationException("Failed to start dotnet process");
        using var ms = new MemoryStream();
        var stdoutTask = proc.StandardOutput.BaseStream.CopyToAsync(ms);
        var stderrTask = proc.StandardError.ReadToEndAsync();
        proc.WaitForExit(30_000);
        Task.WaitAll(stdoutTask, stderrTask);

        return (proc.ExitCode, ms.ToArray(), stderrTask.Result);
    }

    private static void AssertNoUtf8Bom(byte[] bytes)
    {
        Assert.NotEmpty(bytes);
        bool hasBom = bytes.Length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF;
        Assert.False(hasBom, $"Output unexpectedly started with UTF-8 BOM: {Encoding.UTF8.GetString(bytes)}");
    }
}
