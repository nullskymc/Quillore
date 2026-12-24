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
