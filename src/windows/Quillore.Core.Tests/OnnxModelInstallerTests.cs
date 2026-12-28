using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

[CollectionDefinition("OnnxModelInstallerEnvTests", DisableParallelization = true)]
public sealed class OnnxModelInstallerEnvTestCollection;

[Collection("OnnxModelInstallerEnvTests")]
public sealed class OnnxModelInstallerTests : IDisposable
{
    private static readonly byte[] ValidModelBytes = Encoding.UTF8.GetBytes("fake-onnx-model-payload-v1");
    private static readonly byte[] ValidTokenizerBytes = Encoding.UTF8.GetBytes("{\"version\":\"1.0\",\"model\":{}}");
    private static readonly byte[] TamperedModelBytes = Encoding.UTF8.GetBytes("tampered-onnx-model-payload");
    private static readonly string ValidModelSha256 = ComputeSha256Hex(ValidModelBytes);
    private static readonly string ValidTokenizerSha256 = ComputeSha256Hex(ValidTokenizerBytes);

    private readonly string _tempRoot;
    private readonly string _modelDir;
    private readonly string? _origModelDir;
    private readonly string? _origModelUrl;
    private readonly string? _origHfEndpoint;

    public OnnxModelInstallerTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-onnx-tests-{Guid.NewGuid():N}");
        _modelDir = Path.Combine(_tempRoot, "custom-models", "qwen3_onnx");
        Directory.CreateDirectory(_tempRoot);

        _origModelDir = Environment.GetEnvironmentVariable("QUILLORE_MODEL_DIR");
        _origModelUrl = Environment.GetEnvironmentVariable("QUILLORE_MODEL_URL");
        _origHfEndpoint = Environment.GetEnvironmentVariable("HF_ENDPOINT");

        Environment.SetEnvironmentVariable("QUILLORE_MODEL_DIR", _modelDir);
        Environment.SetEnvironmentVariable("QUILLORE_MODEL_URL", null);
        Environment.SetEnvironmentVariable("HF_ENDPOINT", null);
    }

    public void Dispose()
    {
        Environment.SetEnvironmentVariable("QUILLORE_MODEL_DIR", _origModelDir);
        Environment.SetEnvironmentVariable("QUILLORE_MODEL_URL", _origModelUrl);
        Environment.SetEnvironmentVariable("HF_ENDPOINT", _origHfEndpoint);

        try
        {
            if (Directory.Exists(_tempRoot))
            {
                Directory.Delete(_tempRoot, recursive: true);
            }
        }
        catch
        {
            // Best-effort temp cleanup.
        }
    }

    [Theory]
    [InlineData("http://mirror.example.invalid/models")]
    [InlineData("HTTP://mirror.example.invalid/models")]
    [InlineData("file:///tmp/local-models")]
    [InlineData("ftp://mirror.example.invalid/models")]
    public void DefaultBaseUrl_RejectsNonHttpsQuilloreModelUrl(string invalidUrl)
    {
        Environment.SetEnvironmentVariable("QUILLORE_MODEL_URL", invalidUrl);

        var url = OnnxEmbeddingContract.DefaultBaseUrl();

        Assert.StartsWith("https://modelscope.cn/", url, StringComparison.Ordinal);
    }

    [Fact]
    public void DefaultBaseUrl_AcceptsHttpsQuilloreModelUrl()
    {
        Environment.SetEnvironmentVariable("QUILLORE_MODEL_URL", "https://mirror.example.invalid/models/");

        var url = OnnxEmbeddingContract.DefaultBaseUrl();

        Assert.Equal("https://mirror.example.invalid/models", url);
    }

    [Theory]
    [InlineData("http://hf-mirror.example.invalid")]
    [InlineData("HTTP://hf-mirror.example.invalid/")]
    [InlineData("file:///tmp/hf")]
    [InlineData("not-a-uri")]
    public void DefaultBaseUrl_RejectsNonHttpsHfEndpoint(string invalidEndpoint)
    {
        Environment.SetEnvironmentVariable("HF_ENDPOINT", invalidEndpoint);

        var url = OnnxEmbeddingContract.DefaultBaseUrl();

        Assert.StartsWith("https://modelscope.cn/", url, StringComparison.Ordinal);
    }

    [Fact]
    public void DefaultBaseUrl_AcceptsHttpsHfEndpoint()
    {
        Environment.SetEnvironmentVariable("HF_ENDPOINT", "https://hf-mirror.example.invalid/");

        var url = OnnxEmbeddingContract.DefaultBaseUrl();

        Assert.Equal(
            $"https://hf-mirror.example.invalid/{OnnxEmbeddingContract.HuggingFaceRepo}/resolve/main",
            url);
    }

    [Theory]
    [InlineData("http://mirror.example.invalid/repo")]
    [InlineData("http://mirror.example.invalid/model.zip")]
    [InlineData("http://mirror.example.invalid/onnx/model.onnx")]
    [InlineData("HTTP://mirror.example.invalid/model.zip")]
    public async Task InstallAsync_RejectsPlaintextHttpCustomUrls(string httpUrl)
    {
        var installer = CreateInstaller();

        var ex = await Assert.ThrowsAsync<ArgumentException>(() =>
            installer.InstallAsync(httpUrl, skipVerify: true, (_, _, _) => { }, CancellationToken.None));

        Assert.Contains("HTTPS", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.False(Directory.Exists(_modelDir));
    }

    [Fact]
    public async Task InstallAsync_RejectsHttpsToHttpRedirect()
    {
        var handler = new StubHttpMessageHandler(req =>
        {
            var resp = new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(ValidModelBytes),
                RequestMessage = new HttpRequestMessage(HttpMethod.Get, "http://downgraded.example.invalid/model.onnx"),
            };
            return resp;
        });

        var installer = CreateInstaller(handler);

        await Assert.ThrowsAsync<HttpRequestException>(() =>
            installer.InstallAsync("https://mirror.example.invalid/repo", skipVerify: true, (_, _, _) => { }, CancellationToken.None));
    }

    [Fact]
    public async Task InstallAsync_RemoteBaseUrl_VerifiesSha256UnlessSkipped()
    {
        var tamperedHandler = CreateBaseUrlHandler(TamperedModelBytes, ValidTokenizerBytes);
        var installer = CreateInstaller(tamperedHandler);

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync("https://mirror.example.invalid/repo", skipVerify: false, (_, _, _) => { }, CancellationToken.None));
        Assert.Contains("SHA-256 mismatch", ex.Message, StringComparison.Ordinal);
        Assert.False(installer.IsInstalled());

        await installer.InstallAsync("https://mirror.example.invalid/repo", skipVerify: true, (_, _, _) => { }, CancellationToken.None);
        Assert.True(installer.IsInstalled());
        installer.Uninstall();

        var validInstaller = CreateInstaller(CreateBaseUrlHandler(ValidModelBytes, ValidTokenizerBytes));
        await validInstaller.InstallAsync("https://mirror.example.invalid/repo", skipVerify: false, (_, _, _) => { }, CancellationToken.None);
        Assert.True(validInstaller.IsInstalled());
    }

    [Fact]
    public async Task InstallAsync_RemoteZipUrl_VerifiesSha256UnlessSkipped()
    {
        var tamperedZip = CreateModelZipBytes(TamperedModelBytes, ValidTokenizerBytes);
        var validZip = CreateModelZipBytes(ValidModelBytes, ValidTokenizerBytes);

        var tamperedInstaller = CreateInstaller(new StubHttpMessageHandler(_ =>
            new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(tamperedZip) }));

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            tamperedInstaller.InstallAsync("https://mirror.example.invalid/qwen3.zip", skipVerify: false, (_, _, _) => { }, CancellationToken.None));
        Assert.Contains("SHA-256 mismatch", ex.Message, StringComparison.Ordinal);
        Assert.False(tamperedInstaller.IsInstalled());

        await tamperedInstaller.InstallAsync("https://mirror.example.invalid/qwen3.zip", skipVerify: true, (_, _, _) => { }, CancellationToken.None);
        Assert.True(tamperedInstaller.IsInstalled());
        tamperedInstaller.Uninstall();

        var validInstaller = CreateInstaller(new StubHttpMessageHandler(_ =>
            new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(validZip) }));
        await validInstaller.InstallAsync("https://mirror.example.invalid/qwen3.zip", skipVerify: false, (_, _, _) => { }, CancellationToken.None);
        Assert.True(validInstaller.IsInstalled());
    }

    [Fact]
    public async Task InstallAsync_DirectOnnxUrl_VerifiesSha256UnlessSkipped()
    {
        var tamperedHandler = new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var body = path.EndsWith(".onnx", StringComparison.OrdinalIgnoreCase)
                ? TamperedModelBytes
                : ValidTokenizerBytes;
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(body) };
        });

        var tamperedInstaller = CreateInstaller(tamperedHandler);
        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            tamperedInstaller.InstallAsync("https://mirror.example.invalid/onnx/model.onnx", skipVerify: false, (_, _, _) => { }, CancellationToken.None));
        Assert.Contains("SHA-256 mismatch", ex.Message, StringComparison.Ordinal);

        await tamperedInstaller.InstallAsync("https://mirror.example.invalid/onnx/model.onnx", skipVerify: true, (_, _, _) => { }, CancellationToken.None);
        Assert.True(tamperedInstaller.IsInstalled());
        tamperedInstaller.Uninstall();

        var validHandler = new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var body = path.EndsWith(".onnx", StringComparison.OrdinalIgnoreCase)
                ? ValidModelBytes
                : ValidTokenizerBytes;
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(body) };
        });
        var validInstaller = CreateInstaller(validHandler);
        await validInstaller.InstallAsync("https://mirror.example.invalid/onnx/model.onnx", skipVerify: false, (_, _, _) => { }, CancellationToken.None);
        Assert.True(validInstaller.IsInstalled());
    }

    [Fact]
    public async Task InstallAsync_LocalDirectoryAndFileUri_VerifySha256UnlessSkipped()
    {
        var tamperedDir = Path.Combine(_tempRoot, "src-tampered");
        var validDir = Path.Combine(_tempRoot, "src-valid");
        WriteModelFiles(tamperedDir, TamperedModelBytes, ValidTokenizerBytes);
        WriteModelFiles(validDir, ValidModelBytes, ValidTokenizerBytes);

        var installer = CreateInstaller();

        await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(tamperedDir, skipVerify: false, (_, _, _) => { }, CancellationToken.None));

        var fileUri = new Uri(tamperedDir).AbsoluteUri;
        await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(fileUri, skipVerify: false, (_, _, _) => { }, CancellationToken.None));

        await installer.InstallAsync(tamperedDir, skipVerify: true, (_, _, _) => { }, CancellationToken.None);
        Assert.True(installer.IsInstalled());
        installer.Uninstall();

        await installer.InstallAsync(new Uri(validDir).AbsoluteUri, skipVerify: false, (_, _, _) => { }, CancellationToken.None);
        Assert.True(installer.IsInstalled());
    }

    [Fact]
    public async Task InstallAsync_LocalZipAndFileUriZip_VerifySha256UnlessSkipped()
    {
        var tamperedZipPath = Path.Combine(_tempRoot, "tampered.zip");
        var validZipPath = Path.Combine(_tempRoot, "valid.zip");
        File.WriteAllBytes(tamperedZipPath, CreateModelZipBytes(TamperedModelBytes, ValidTokenizerBytes));
        File.WriteAllBytes(validZipPath, CreateModelZipBytes(ValidModelBytes, ValidTokenizerBytes));

        var installer = CreateInstaller();

        await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(tamperedZipPath, skipVerify: false, (_, _, _) => { }, CancellationToken.None));

        await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(new Uri(tamperedZipPath).AbsoluteUri, skipVerify: false, (_, _, _) => { }, CancellationToken.None));

        await installer.InstallAsync(tamperedZipPath, skipVerify: true, (_, _, _) => { }, CancellationToken.None);
        Assert.True(installer.IsInstalled());
        installer.Uninstall();

        await installer.InstallAsync(validZipPath, skipVerify: false, (_, _, _) => { }, CancellationToken.None);
        Assert.True(installer.IsInstalled());
    }

    [Fact]
    public async Task InstallAsync_ZipExceedingEntryCountCap_ThrowsInvalidDataException()
    {
        var zipPath = Path.Combine(_tempRoot, "too-many-entries.zip");
        using (var archive = ZipFile.Open(zipPath, ZipArchiveMode.Create))
        {
            for (int i = 0; i < OnnxModelInstaller.DefaultMaxZipEntries + 1; i++)
            {
                var entry = archive.CreateEntry($"file_{i}.txt");
                using var writer = new StreamWriter(entry.Open());
                writer.Write("x");
            }
        }

        var installer = CreateInstaller();

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(zipPath, skipVerify: true, (_, _, _) => { }, CancellationToken.None));
        Assert.Contains("entry count", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task InstallAsync_ZipExceedingUncompressedSizeCap_ThrowsInvalidDataException()
    {
        var zipPath = Path.Combine(_tempRoot, "zip-bomb.zip");
        var payload = new byte[4096];
        Array.Fill(payload, (byte)'A');
        File.WriteAllBytes(zipPath, CreateModelZipBytes(payload, ValidTokenizerBytes));

        var installer = CreateInstaller(maxZipUncompressedBytes: 1024);

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(zipPath, skipVerify: true, (_, _, _) => { }, CancellationToken.None));
        Assert.Contains("uncompressed size", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task InstallAsync_ZipWithSpoofedSmallHeaderSize_EnforcesActualCopiedBytesCap()
    {
        var zipPath = Path.Combine(_tempRoot, "spoofed-header.zip");
        var payload = new byte[4096];
        Array.Fill(payload, (byte)'Z');
        var rawZip = CreateModelZipBytes(payload, ValidTokenizerBytes, CompressionLevel.NoCompression);

        // Patch only the 4-byte uncompressed size field (leaving compressed size = 4096 intact)
        // in local (+22) and central directory (+24) headers so entry.Length reports 1 byte while
        // entry.Open() actually streams 4096 bytes.
        int patched = PatchZipUncompressedSizeHeaders(rawZip, expectedValue: 4096u, replacementValue: 1u);
        Assert.Equal(2, patched);
        File.WriteAllBytes(zipPath, rawZip);

        var installer = CreateInstaller(maxZipUncompressedBytes: 512);

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(zipPath, skipVerify: true, (_, _, _) => { }, CancellationToken.None));
        Assert.Contains("uncompressed size", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task InstallAsync_TruncatedDownload_ThrowsIOException()
    {
        var handler = new StubHttpMessageHandler(_ =>
        {
            var content = new TruncatedHttpContent(ValidModelBytes, advertisedLength: ValidModelBytes.Length + 100);
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = content };
        });

        var installer = CreateInstaller(handler);

        var ex = await Assert.ThrowsAsync<IOException>(() =>
            installer.InstallAsync("https://mirror.example.invalid/repo", skipVerify: true, (_, _, _) => { }, CancellationToken.None));
        Assert.Contains("Incomplete download", ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task InstallAsync_OmittedContentLength_SucceedsWhenSha256Matches()
    {
        var handler = new StubHttpMessageHandler(req =>
        {
            var isModel = req.RequestUri!.AbsolutePath.EndsWith(".onnx", StringComparison.OrdinalIgnoreCase);
            var bytes = isModel ? ValidModelBytes : ValidTokenizerBytes;
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new UnknownLengthHttpContent(bytes),
            };
        });

        var installer = CreateInstaller(handler);

        var status = await installer.InstallAsync(
            "https://mirror.example.invalid/repo",
            skipVerify: false,
            (_, _, _) => { },
            CancellationToken.None);

        Assert.True(status.installed);
        Assert.Equal(_modelDir, status.path);
    }

    [Theory]
    [InlineData("https://mirror.example.invalid/repo")]
    [InlineData("https://mirror.example.invalid/qwen3.zip")]
    [InlineData("https://mirror.example.invalid/onnx/model.onnx")]
    public async Task InstallAsync_OversizedContentLength_RejectsBeforeReadingBodyAndCleansUp(string url)
    {
        bool bodyStreamOpened = false;
        var handler = new StubHttpMessageHandler(_ =>
        {
            var content = new TrackingLengthHttpContent(
                actualBytes: new byte[256],
                advertisedLength: 256,
                onStreamOpened: () => bodyStreamOpened = true);
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = content };
        });

        var installer = CreateInstaller(handler, maxDownloadBytes: 64);

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(url, skipVerify: true, (_, _, _) => { }, CancellationToken.None));

        Assert.Contains("maximum allowed size", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.False(bodyStreamOpened, "Oversized Content-Length should be rejected before reading the response stream.");
        Assert.False(installer.IsInstalled());
        AssertNoStagingOrTempFiles();
    }

    [Theory]
    [InlineData("https://mirror.example.invalid/repo")]
    [InlineData("https://mirror.example.invalid/qwen3.zip")]
    public async Task InstallAsync_OversizedChunkedStreamWithoutContentLength_ThrowsInvalidDataExceptionAndCleansUp(string url)
    {
        var payload = new byte[4096];
        Array.Fill(payload, (byte)'X');
        var handler = new StubHttpMessageHandler(_ =>
            new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new UnknownLengthHttpContent(payload),
            });

        var installer = CreateInstaller(handler, maxDownloadBytes: 512);

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(url, skipVerify: true, (_, _, _) => { }, CancellationToken.None));

        Assert.Contains("maximum allowed size", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.False(installer.IsInstalled());
        AssertNoStagingOrTempFiles();
    }

    [Theory]
    [InlineData("https://mirror.example.invalid/repo")]
    [InlineData("https://mirror.example.invalid/qwen3.zip")]
    public async Task InstallAsync_SpoofedSmallContentLength_ThrowsInvalidDataExceptionAndCleansUp(string url)
    {
        var payload = new byte[4096];
        Array.Fill(payload, (byte)'S');
        var handler = new StubHttpMessageHandler(_ =>
            new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new TruncatedHttpContent(payload, advertisedLength: 16),
            });

        var installer = CreateInstaller(handler, maxDownloadBytes: 512);

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(url, skipVerify: true, (_, _, _) => { }, CancellationToken.None));

        Assert.Contains("maximum allowed size", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.False(installer.IsInstalled());
        AssertNoStagingOrTempFiles();
    }

    [Theory]
    [InlineData("https://mirror.example.invalid/repo")]
    [InlineData("https://mirror.example.invalid/onnx/model.onnx")]
    public async Task InstallAsync_MultiFileDownloadExceedingCombinedCap_ThrowsInvalidDataExceptionAndCleansUp(string url)
    {
        var handler = new StubHttpMessageHandler(req =>
        {
            var isModel = req.RequestUri!.AbsolutePath.EndsWith(".onnx", StringComparison.OrdinalIgnoreCase);
            var body = isModel ? ValidModelBytes : ValidTokenizerBytes;
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(body) };
        });

        // Each file fits individually, but their combined size exceeds the cap.
        long maxPerFile = Math.Max(ValidModelBytes.Length, ValidTokenizerBytes.Length);
        long combinedCap = ValidModelBytes.Length + ValidTokenizerBytes.Length - 1;
        Assert.True(combinedCap >= maxPerFile);

        var installer = CreateInstaller(handler, maxDownloadBytes: combinedCap);

        var ex = await Assert.ThrowsAsync<InvalidDataException>(() =>
            installer.InstallAsync(url, skipVerify: true, (_, _, _) => { }, CancellationToken.None));

        Assert.Contains("maximum allowed size", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.False(installer.IsInstalled());
        AssertNoStagingOrTempFiles();
    }

    [Fact]
    public async Task InstallAsync_CombinedDownloadMatchingExactByteCap_Succeeds()
    {
        var installer = CreateInstaller(
            CreateBaseUrlHandler(ValidModelBytes, ValidTokenizerBytes),
            maxDownloadBytes: ValidModelBytes.Length + ValidTokenizerBytes.Length);

        var status = await installer.InstallAsync(
            "https://mirror.example.invalid/repo",
            skipVerify: false,
            (_, _, _) => { },
            CancellationToken.None);

        Assert.True(status.installed);
        AssertNoStagingOrTempFiles();
    }

    [Fact]
    public async Task InstallAndUninstall_HonorQuilloreModelDir()
    {
        var sourceDir = Path.Combine(_tempRoot, "local-model-src");
        WriteModelFiles(sourceDir, ValidModelBytes, ValidTokenizerBytes);

        var installer = CreateInstaller();
        Assert.False(installer.IsInstalled());

        var installedStatus = await installer.InstallAsync(sourceDir, skipVerify: false, (_, _, _) => { }, CancellationToken.None);

        Assert.True(installedStatus.installed);
        Assert.Equal(_modelDir, installedStatus.path);
        Assert.True(File.Exists(Path.Combine(_modelDir, OnnxEmbeddingContract.ModelFileName)));
        Assert.True(File.Exists(Path.Combine(_modelDir, OnnxEmbeddingContract.TokenizerFileName)));

        var uninstalledStatus = installer.Uninstall();

        Assert.False(uninstalledStatus.installed);
        Assert.False(Directory.Exists(_modelDir));
    }

    [Fact]
    public void RecoverOrphanedSwapDirectories_RestoresBackupWhenTargetMissingAndCleansStaging()
    {
        var parentDir = Path.GetDirectoryName(_modelDir)!;
        Directory.CreateDirectory(parentDir);

        var backupDir = Path.Combine(parentDir, $".qwen3_onnx.old.{Guid.NewGuid():N}");
        var orphanedStaging = Path.Combine(parentDir, $".qwen3_onnx.staging.{Guid.NewGuid():N}");
        var orphanedZip = Path.Combine(parentDir, $".qwen3_onnx.{Guid.NewGuid():N}.zip");

        WriteModelFiles(backupDir, ValidModelBytes, ValidTokenizerBytes);
        Directory.CreateDirectory(orphanedStaging);
        File.WriteAllText(Path.Combine(orphanedStaging, "partial.bin"), "partial");
        File.WriteAllText(orphanedZip, "zip");

        var installer = CreateInstaller();

        Assert.True(installer.IsInstalled());
        Assert.True(Directory.Exists(_modelDir));
        Assert.True(File.Exists(Path.Combine(_modelDir, OnnxEmbeddingContract.ModelFileName)));
        Assert.False(Directory.Exists(backupDir));
        Assert.False(Directory.Exists(orphanedStaging));
        Assert.False(File.Exists(orphanedZip));
    }

    [Fact]
    public void RecoverOrphanedSwapDirectories_DeletesOrphanedBackupsAndStagingWhenTargetIntact()
    {
        var parentDir = Path.GetDirectoryName(_modelDir)!;
        WriteModelFiles(_modelDir, ValidModelBytes, ValidTokenizerBytes);

        var orphanedBackup = Path.Combine(parentDir, $".qwen3_onnx.old.{Guid.NewGuid():N}");
        var orphanedStaging = Path.Combine(parentDir, $".qwen3_onnx.staging.{Guid.NewGuid():N}");
        var orphanedZip = Path.Combine(parentDir, $".qwen3_onnx.{Guid.NewGuid():N}.zip");

        WriteModelFiles(orphanedBackup, TamperedModelBytes, ValidTokenizerBytes);
        Directory.CreateDirectory(orphanedStaging);
        File.WriteAllText(orphanedZip, "zip");

        var installer = CreateInstaller();
        var status = installer.GetStatus();

        Assert.True(status.installed);
        Assert.Equal(ValidModelBytes, File.ReadAllBytes(Path.Combine(_modelDir, OnnxEmbeddingContract.ModelFileName)));
        Assert.False(Directory.Exists(orphanedBackup));
        Assert.False(Directory.Exists(orphanedStaging));
        Assert.False(File.Exists(orphanedZip));
    }

    [Fact]
    public void RecoverOrphanedSwapDirectories_SkipsCleanupWhenNamedMutexHeldByAnotherOwner()
    {
        var parentDir = Path.GetDirectoryName(_modelDir)!;
        WriteModelFiles(_modelDir, ValidModelBytes, ValidTokenizerBytes);

        var activeStaging = Path.Combine(parentDir, $".qwen3_onnx.staging.{Guid.NewGuid():N}");
        var activeZip = Path.Combine(parentDir, $".qwen3_onnx.{Guid.NewGuid():N}.zip");
        var activeBackup = Path.Combine(parentDir, $".qwen3_onnx.old.{Guid.NewGuid():N}");

        Directory.CreateDirectory(activeStaging);
        File.WriteAllText(Path.Combine(activeStaging, "downloading.part"), "in-progress");
        File.WriteAllText(activeZip, "active-zip");
        WriteModelFiles(activeBackup, TamperedModelBytes, ValidTokenizerBytes);

        var mutexName = OnnxModelInstaller.GetInstallMutexName(_modelDir);
        using var mutexHeld = new ManualResetEventSlim(false);
        using var releaseMutex = new ManualResetEventSlim(false);

        var holderThread = new Thread(() =>
        {
            using var mutex = new Mutex(initiallyOwned: false, name: mutexName);
            bool acquired = false;
            try
            {
                try { acquired = mutex.WaitOne(); }
                catch (AbandonedMutexException) { acquired = true; }

                mutexHeld.Set();
                releaseMutex.Wait(TimeSpan.FromSeconds(10));
            }
            finally
            {
                if (acquired) mutex.ReleaseMutex();
            }
        })
        { IsBackground = true };

        holderThread.Start();
        Assert.True(mutexHeld.Wait(TimeSpan.FromSeconds(5)), "Background thread did not acquire install mutex.");

        try
        {
            var installer = CreateInstaller();

            // Must return immediately without blocking and without deleting active staging/temp files.
            OnnxModelInstaller.RecoverOrphanedSwapDirectories(_modelDir);
            Assert.True(installer.IsInstalled());
            var status = installer.GetStatus();
            Assert.True(status.installed);

            Assert.True(Directory.Exists(activeStaging));
            Assert.True(File.Exists(activeZip));
            Assert.True(Directory.Exists(activeBackup));
        }
        finally
        {
            releaseMutex.Set();
            holderThread.Join(TimeSpan.FromSeconds(5));
        }

        // Once the other owner releases the mutex, recovery cleans up the orphaned artifacts.
        OnnxModelInstaller.RecoverOrphanedSwapDirectories(_modelDir);
        Assert.False(Directory.Exists(activeStaging));
        Assert.False(File.Exists(activeZip));
        Assert.False(Directory.Exists(activeBackup));
    }

    private void AssertNoStagingOrTempFiles()
    {
        var parentDir = Path.GetDirectoryName(_modelDir)!;
        if (!Directory.Exists(parentDir))
        {
            return;
        }
        Assert.Empty(Directory.EnumerateDirectories(parentDir, ".qwen3_onnx.staging.*", SearchOption.TopDirectoryOnly));
        Assert.Empty(Directory.EnumerateFiles(parentDir, ".qwen3_onnx.*.zip", SearchOption.TopDirectoryOnly));
    }

    private static OnnxModelInstaller CreateInstaller(
        HttpMessageHandler? handler = null,
        int maxZipEntries = OnnxModelInstaller.DefaultMaxZipEntries,
        long maxZipUncompressedBytes = OnnxModelInstaller.DefaultMaxZipUncompressedBytes,
        long maxDownloadBytes = OnnxModelInstaller.DefaultMaxDownloadBytes)
    {
        var client = handler is not null ? new HttpClient(handler) : new HttpClient();
        return new OnnxModelInstaller(
            client,
            ValidModelSha256,
            ValidTokenizerSha256,
            maxZipEntries,
            maxZipUncompressedBytes,
            maxDownloadBytes);
    }

    private static StubHttpMessageHandler CreateBaseUrlHandler(byte[] modelBytes, byte[] tokenizerBytes) =>
        new(req =>
        {
            var isModel = req.RequestUri!.AbsolutePath.EndsWith(
                OnnxEmbeddingContract.RemoteModelRelPath,
                StringComparison.OrdinalIgnoreCase);
            var body = isModel ? modelBytes : tokenizerBytes;
            return new HttpResponseMessage(HttpStatusCode.OK) { Content = new ByteArrayContent(body) };
        });

    private static void WriteModelFiles(string dir, byte[] modelBytes, byte[] tokenizerBytes)
    {
        Directory.CreateDirectory(dir);
        File.WriteAllBytes(Path.Combine(dir, OnnxEmbeddingContract.ModelFileName), modelBytes);
        File.WriteAllBytes(Path.Combine(dir, OnnxEmbeddingContract.TokenizerFileName), tokenizerBytes);
    }

    private static byte[] CreateModelZipBytes(
        byte[] modelBytes,
        byte[] tokenizerBytes,
        CompressionLevel compressionLevel = CompressionLevel.Optimal)
    {
        using var ms = new MemoryStream();
        using (var archive = new ZipArchive(ms, ZipArchiveMode.Create, leaveOpen: true))
        {
            var modelEntry = archive.CreateEntry($"pkg/{OnnxEmbeddingContract.ModelFileName}", compressionLevel);
            using (var s = modelEntry.Open()) s.Write(modelBytes, 0, modelBytes.Length);

            var tokEntry = archive.CreateEntry($"pkg/{OnnxEmbeddingContract.TokenizerFileName}", compressionLevel);
            using (var s = tokEntry.Open()) s.Write(tokenizerBytes, 0, tokenizerBytes.Length);
        }
        return ms.ToArray();
    }

    private static int PatchZipUncompressedSizeHeaders(byte[] zipBytes, uint expectedValue, uint replacementValue)
    {
        var replacementBytes = BitConverter.GetBytes(replacementValue);
        int count = 0;

        for (int i = 0; i <= zipBytes.Length - 28; i++)
        {
            // Local file header: PK\x03\x04 -> uncompressed size at offset +22
            if (zipBytes[i] == 0x50 && zipBytes[i + 1] == 0x4B && zipBytes[i + 2] == 0x03 && zipBytes[i + 3] == 0x04)
            {
                if (BitConverter.ToUInt32(zipBytes, i + 22) == expectedValue)
                {
                    Buffer.BlockCopy(replacementBytes, 0, zipBytes, i + 22, 4);
                    count++;
                }
            }
            // Central directory file header: PK\x01\x02 -> uncompressed size at offset +24
            else if (zipBytes[i] == 0x50 && zipBytes[i + 1] == 0x4B && zipBytes[i + 2] == 0x01 && zipBytes[i + 3] == 0x02)
            {
                if (BitConverter.ToUInt32(zipBytes, i + 24) == expectedValue)
                {
                    Buffer.BlockCopy(replacementBytes, 0, zipBytes, i + 24, 4);
                    count++;
                }
            }
        }

        return count;
    }

    private static string ComputeSha256Hex(byte[] data) =>
        Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();

    private sealed class StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> responder) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var response = responder(request);
            response.RequestMessage ??= request;
            return Task.FromResult(response);
        }
    }

    private sealed class TruncatedHttpContent : HttpContent
    {
        private readonly byte[] _actualBytes;
        private readonly long _advertisedLength;

        public TruncatedHttpContent(byte[] actualBytes, long advertisedLength)
        {
            _actualBytes = actualBytes;
            _advertisedLength = advertisedLength;
            Headers.ContentLength = advertisedLength;
        }

        protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
            stream.WriteAsync(_actualBytes, 0, _actualBytes.Length);

        protected override Task<Stream> CreateContentReadStreamAsync() =>
            Task.FromResult<Stream>(new MemoryStream(_actualBytes, writable: false));

        protected override bool TryComputeLength(out long length)
        {
            length = _advertisedLength;
            return true;
        }
    }

    private sealed class UnknownLengthHttpContent(byte[] data) : HttpContent
    {
        protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) =>
            stream.WriteAsync(data, 0, data.Length);

        protected override Task<Stream> CreateContentReadStreamAsync() =>
            Task.FromResult<Stream>(new MemoryStream(data, writable: false));

        protected override bool TryComputeLength(out long length)
        {
            length = 0;
            return false;
        }
    }

    private sealed class TrackingLengthHttpContent : HttpContent
    {
        private readonly byte[] _actualBytes;
        private readonly long _advertisedLength;
        private readonly Action _onStreamOpened;

        public TrackingLengthHttpContent(byte[] actualBytes, long advertisedLength, Action onStreamOpened)
        {
            _actualBytes = actualBytes;
            _advertisedLength = advertisedLength;
            _onStreamOpened = onStreamOpened;
            Headers.ContentLength = advertisedLength;
        }

        protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context)
        {
            _onStreamOpened();
            return stream.WriteAsync(_actualBytes, 0, _actualBytes.Length);
        }

        protected override Task<Stream> CreateContentReadStreamAsync()
        {
            _onStreamOpened();
            return Task.FromResult<Stream>(new MemoryStream(_actualBytes, writable: false));
        }

        protected override bool TryComputeLength(out long length)
        {
            length = _advertisedLength;
            return true;
        }
    }
}
