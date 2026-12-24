using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Quillore.Cli;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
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

        // Without --json and without --url, the launcher IS invoked
        exitCode = await Program.RunAsync(
            new[] { "open", itemKey, "--page", "4", "--vault", _vaultRoot },
            openUrlHandler: url => launched.Add(url));

        Assert.Equal(0, exitCode);
        Assert.Single(launched);
        Assert.Equal($"quillore://open?item={itemKey}&page=4", launched[0]);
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

        var (exitCode, stdoutBytes, _) = RunCliProcess("open", itemKey, "--vault", _vaultRoot, "--json");

        Assert.Equal(0, exitCode);
        AssertNoUtf8Bom(stdoutBytes);

        using var doc = JsonDocument.Parse(stdoutBytes);
        Assert.Equal(itemKey, doc.RootElement.GetProperty("item_key").GetString());
        Assert.Equal($"quillore://open?item={itemKey}", doc.RootElement.GetProperty("url").GetString());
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
        using (var db = new VaultDatabase(_vaultRoot))
        {
            db.SetSyncState("blob_backend", "local");
            db.SetSyncState("local_blob_path", blobDir);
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

        var exitCode = await Program.RunAsync(new[] { "attach", "delete", attKey, "--vault", _vaultRoot, "--json" });
        Assert.Equal(0, exitCode);
        Assert.False(File.Exists(localPdfPath));
        Assert.Empty(Directory.GetFiles(blobDir, "*", SearchOption.AllDirectories));

        // Deleting an unknown attachment key returns exit code 4
        var missingExit = await Program.RunAsync(new[] { "attach", "delete", "NO_SUCH_KEY", "--vault", _vaultRoot, "--json" });
        Assert.Equal(4, missingExit);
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

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _secrets = new();

        public void Set(string service, string account, string secret) => _secrets[(service, account)] = secret;

        public string? Get(string service, string account) =>
            _secrets.TryGetValue((service, account), out var value) ? value : null;

        public void Delete(string service, string account) => _secrets.Remove((service, account));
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
