using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace Quillore.Windows.Core.Search;

public sealed record ModelStatusDto(
    string embedderID,
    bool installed,
    bool isManagedInstall,
    bool neuralEngineAvailable,
    string acceleratorLabel,
    string path,
    string installDirectory,
    long diskBytes,
    string downloadURL,
    long expectedDownloadBytes,
    string expectedSHA256);

/// <summary>
/// On-demand downloader, verifier, and uninstaller for the Windows local Qwen3-Embedding ONNX model.
/// Supports default ModelScope source, HuggingFace/custom mirrors, direct <c>.onnx</c> URLs,
/// local model directories, and local/remote <c>.zip</c> archives.
/// </summary>
public sealed class OnnxModelInstaller
{
    private const int DownloadBufferBytes = 256 * 1024;
    internal const int DefaultMaxZipEntries = 64;
    internal const long DefaultMaxZipUncompressedBytes = 2L * 1024 * 1024 * 1024;
    internal const long DefaultMaxDownloadBytes = 2L * 1024 * 1024 * 1024;
    private const string BackupDirPrefix = ".qwen3_onnx.old.";
    private const string StagingDirPrefix = ".qwen3_onnx.staging.";
    private const string TempZipPrefix = ".qwen3_onnx.";
    private static readonly TimeSpan ProgressThrottle = TimeSpan.FromMilliseconds(150);

    private static readonly Lazy<bool> CachedDirectMlAvailable = new(ProbeDirectMlAvailable);
    private static int s_directMlCircuitBroken;
    internal static Func<bool>? DirectMlProbeOverride { get; set; }
    private static readonly ConcurrentDictionary<string, byte> ActiveSwapPaths = new(StringComparer.OrdinalIgnoreCase);

    private readonly HttpClient _http;
    private readonly string _expectedModelSha256;
    private readonly string _expectedTokenizerSha256;
    private readonly int _maxZipEntries;
    private readonly long _maxZipUncompressedBytes;
    private readonly long _maxDownloadBytes;
    internal Action<string>? OnBeforeDirectoryMutation { get; set; }

    public OnnxModelInstaller(HttpClient? httpClient = null)
        : this(
            httpClient,
            OnnxEmbeddingContract.ExpectedModelSha256,
            OnnxEmbeddingContract.ExpectedTokenizerSha256,
            DefaultMaxZipEntries,
            DefaultMaxZipUncompressedBytes,
            DefaultMaxDownloadBytes)
    {
    }

    internal OnnxModelInstaller(
        HttpClient? httpClient,
        string expectedModelSha256,
        string expectedTokenizerSha256,
        int maxZipEntries = DefaultMaxZipEntries,
        long maxZipUncompressedBytes = DefaultMaxZipUncompressedBytes,
        long maxDownloadBytes = DefaultMaxDownloadBytes)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxDownloadBytes);
        _http = httpClient ?? ProxySettings.CreateHttpClient(TimeSpan.FromHours(1));
        if (_http.DefaultRequestHeaders.UserAgent.Count == 0)
        {
            _http.DefaultRequestHeaders.UserAgent.ParseAdd("Quillore-Windows/0.10.0");
        }
        _expectedModelSha256 = expectedModelSha256;
        _expectedTokenizerSha256 = expectedTokenizerSha256;
        _maxZipEntries = maxZipEntries;
        _maxZipUncompressedBytes = maxZipUncompressedBytes;
        _maxDownloadBytes = maxDownloadBytes;
    }

    public static bool IsDirectMlCircuitBroken => Volatile.Read(ref s_directMlCircuitBroken) != 0;

    internal static void TripDirectMlCircuitBreaker() =>
        Interlocked.Exchange(ref s_directMlCircuitBroken, 1);

    internal static void ResetDirectMlCircuitBreakerForTests() =>
        Interlocked.Exchange(ref s_directMlCircuitBroken, 0);

    public static bool IsDirectMlAvailable()
    {
        if (IsDirectMlCircuitBroken) return false;
        var forceCpu = Environment.GetEnvironmentVariable("QUILLORE_ONNX_CPU")?.Trim();
        if (forceCpu is "1" or "true" or "TRUE") return false;
        return DirectMlProbeOverride?.Invoke() ?? CachedDirectMlAvailable.Value;
    }

    public bool IsInstalled()
    {
        var resolved = OnnxEmbeddingContract.ResolvedModelDirectory();
        RecoverOrphanedSwapDirectories(resolved);
        return OnnxEmbeddingContract.IsModelDirectoryReady(resolved);
    }

    public ModelStatusDto GetStatus(string? activeExecutionProvider = null)
    {
        var managed = OnnxEmbeddingContract.DefaultInstallDirectory;
        var resolved = OnnxEmbeddingContract.ResolvedModelDirectory();
        RecoverOrphanedSwapDirectories(resolved);
        var installed = OnnxEmbeddingContract.IsModelDirectoryReady(resolved);
        var isManaged = installed && string.Equals(
            Path.GetFullPath(resolved).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
            Path.GetFullPath(managed).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
            StringComparison.OrdinalIgnoreCase);
        var diskBytes = installed ? GetDirectorySize(resolved) : 0L;
        var dmlAvailable = IsDirectMlAvailable();

        string acceleratorLabel;
        if (!string.IsNullOrEmpty(activeExecutionProvider))
        {
            acceleratorLabel = activeExecutionProvider == "DirectML" ? "DirectML GPU" : "ONNX CPU";
        }
        else
        {
            acceleratorLabel = dmlAvailable ? "DirectML GPU" : "ONNX CPU";
        }

        return new ModelStatusDto(
            embedderID: OnnxEmbeddingContract.EmbedderId,
            installed: installed,
            isManagedInstall: isManaged,
            neuralEngineAvailable: dmlAvailable,
            acceleratorLabel: acceleratorLabel,
            path: resolved,
            installDirectory: managed,
            diskBytes: diskBytes,
            downloadURL: OnnxEmbeddingContract.DefaultBaseUrl(),
            expectedDownloadBytes: OnnxEmbeddingContract.ExpectedTotalDownloadBytes,
            expectedSHA256: OnnxEmbeddingContract.ExpectedModelSha256);
    }

    public Task<ModelStatusDto> InstallAsync(
        string? customUrl,
        bool skipVerify,
        Action<string, long, long> onProgress,
        CancellationToken ct) =>
        InstallAsync(customUrl, skipVerify, onProgress, ct, acquireSwapGateAsync: null);

    internal async Task<ModelStatusDto> InstallAsync(
        string? customUrl,
        bool skipVerify,
        Action<string, long, long> onProgress,
        CancellationToken ct,
        Func<CancellationToken, Task<IDisposable>>? acquireSwapGateAsync)
    {
        var targetDir = NormalizeDirectoryPath(OnnxEmbeddingContract.ResolvedModelDirectory());
        var parentDir = Path.GetDirectoryName(targetDir)
            ?? throw new InvalidOperationException($"Invalid model install directory: {targetDir}");

        using (await AcquireInstallMutexAsync(targetDir, ct))
        {
            RecoverOrphanedSwapDirectoriesCore(targetDir);
            Directory.CreateDirectory(parentDir);

            var stagingDir = Path.Combine(parentDir, $"{StagingDirPrefix}{Guid.NewGuid():N}");
            var tempZip = Path.Combine(parentDir, $"{TempZipPrefix}{Guid.NewGuid():N}.zip");
            ActiveSwapPaths[stagingDir] = 0;
            ActiveSwapPaths[tempZip] = 0;
            Directory.CreateDirectory(stagingDir);

            try
            {
                var trimmed = customUrl?.Trim();
                if (string.IsNullOrEmpty(trimmed))
                {
                    await DownloadFromBaseUrlAsync(
                        OnnxEmbeddingContract.DefaultBaseUrl(),
                        stagingDir,
                        onProgress,
                        ct);
                }
                else if (Directory.Exists(trimmed))
                {
                    InstallFromLocalDirectory(trimmed, stagingDir, onProgress, ct);
                }
                else if (File.Exists(trimmed) && trimmed.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                {
                    await InstallFromZipFileAsync(trimmed, stagingDir, onProgress, ct);
                }
                else if (trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
                {
                    throw new ArgumentException("Insecure HTTP model URLs are not allowed; use HTTPS instead.", nameof(customUrl));
                }
                else if (trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                {
                    if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var remoteUri)
                        || !string.Equals(remoteUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
                    {
                        throw new ArgumentException($"Invalid HTTPS model URL: {trimmed}", nameof(customUrl));
                    }

                    if (trimmed.Split('?', '#')[0].EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                    {
                        onProgress("downloading", 0, OnnxEmbeddingContract.ExpectedTotalDownloadBytes);
                        await DownloadFileAsync(trimmed, tempZip, 0, OnnxEmbeddingContract.ExpectedTotalDownloadBytes, _maxDownloadBytes, onProgress, ct);
                        await InstallFromZipFileAsync(tempZip, stagingDir, onProgress, ct);
                    }
                    else if (trimmed.Split('?', '#')[0].EndsWith(".onnx", StringComparison.OrdinalIgnoreCase))
                    {
                        await DownloadDirectOnnxAsync(trimmed, stagingDir, onProgress, ct);
                    }
                    else
                    {
                        await DownloadFromBaseUrlAsync(trimmed.TrimEnd('/'), stagingDir, onProgress, ct);
                    }
                }
                else if (Uri.TryCreate(trimmed, UriKind.Absolute, out var fileUri) && fileUri.IsFile)
                {
                    var localPath = fileUri.LocalPath;
                    if (Directory.Exists(localPath))
                    {
                        InstallFromLocalDirectory(localPath, stagingDir, onProgress, ct);
                    }
                    else if (File.Exists(localPath) && localPath.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                    {
                        await InstallFromZipFileAsync(localPath, stagingDir, onProgress, ct);
                    }
                    else
                    {
                        throw new FileNotFoundException($"Model source path not found: {localPath}");
                    }
                }
                else
                {
                    throw new ArgumentException($"Unsupported model source URL or path: {trimmed}");
                }

                ct.ThrowIfCancellationRequested();

                var payloadDir = LocatePayloadDirectory(stagingDir)
                    ?? throw new InvalidDataException($"Model package is missing {OnnxEmbeddingContract.ModelFileName} or {OnnxEmbeddingContract.TokenizerFileName}.");

                if (!skipVerify)
                {
                    ct.ThrowIfCancellationRequested();
                    onProgress("verifying", 0, 0);
                    VerifyPayloadSha256(payloadDir);
                }

                if (acquireSwapGateAsync is not null)
                {
                    using (await acquireSwapGateAsync(ct).ConfigureAwait(false))
                    {
                        OnBeforeDirectoryMutation?.Invoke("move");
                        ReplaceDirectoryAtomically(payloadDir, targetDir);
                    }
                }
                else
                {
                    OnBeforeDirectoryMutation?.Invoke("move");
                    ReplaceDirectoryAtomically(payloadDir, targetDir);
                }
                onProgress("done", 1, 1);
            }
            finally
            {
                TryDeleteFile(tempZip);
                TryDeleteDirectory(stagingDir);
                ActiveSwapPaths.TryRemove(tempZip, out _);
                ActiveSwapPaths.TryRemove(stagingDir, out _);
            }
        }

        return GetStatus();
    }

    public ModelStatusDto Uninstall()
    {
        var targetDir = NormalizeDirectoryPath(OnnxEmbeddingContract.ResolvedModelDirectory());
        WithInstallMutex(targetDir, () =>
        {
            RecoverOrphanedSwapDirectoriesCore(targetDir);
            if (Directory.Exists(targetDir))
            {
                OnBeforeDirectoryMutation?.Invoke("delete");
                Directory.Delete(targetDir, recursive: true);
            }
        });
        return GetStatus();
    }

    private async Task DownloadFromBaseUrlAsync(
        string baseUrl,
        string stagingDir,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        var modelUrl = $"{baseUrl}/{OnnxEmbeddingContract.RemoteModelRelPath}";
        var tokenizerUrl = $"{baseUrl}/{OnnxEmbeddingContract.RemoteTokenizerRelPath}";
        var modelDest = Path.Combine(stagingDir, OnnxEmbeddingContract.ModelFileName);
        var tokDest = Path.Combine(stagingDir, OnnxEmbeddingContract.TokenizerFileName);

        var totalExpected = OnnxEmbeddingContract.ExpectedTotalDownloadBytes;
        onProgress("downloading", 0, totalExpected);

        var modelBytes = await DownloadFileAsync(modelUrl, modelDest, 0, totalExpected, _maxDownloadBytes, onProgress, ct);
        await DownloadFileAsync(tokenizerUrl, tokDest, modelBytes, totalExpected, _maxDownloadBytes - modelBytes, onProgress, ct);
    }

    private async Task DownloadDirectOnnxAsync(
        string onnxUrl,
        string stagingDir,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        var modelDest = Path.Combine(stagingDir, OnnxEmbeddingContract.ModelFileName);
        var tokDest = Path.Combine(stagingDir, OnnxEmbeddingContract.TokenizerFileName);

        var uri = new Uri(onnxUrl);
        var basePath = uri.GetLeftPart(UriPartial.Path);
        var lastSlash = basePath.LastIndexOf('/');
        var sameDir = lastSlash > 0 ? basePath[..lastSlash] : basePath;
        var parentSlash = sameDir.LastIndexOf('/');
        var parentDir = parentSlash > 0 ? sameDir[..parentSlash] : sameDir;
        var query = uri.Query;

        var totalExpected = OnnxEmbeddingContract.ExpectedTotalDownloadBytes;
        onProgress("downloading", 0, totalExpected);
        var modelBytes = await DownloadFileAsync(onnxUrl, modelDest, 0, totalExpected, _maxDownloadBytes, onProgress, ct);
        var remainingBytes = _maxDownloadBytes - modelBytes;

        var tokCandidates = new[]
        {
            $"{sameDir}/{OnnxEmbeddingContract.TokenizerFileName}{query}",
            $"{parentDir}/{OnnxEmbeddingContract.TokenizerFileName}{query}",
        };

        Exception? lastErr = null;
        bool fetchedTok = false;
        foreach (var tokUrl in tokCandidates.Distinct(StringComparer.OrdinalIgnoreCase))
        {
            try
            {
                await DownloadFileAsync(tokUrl, tokDest, modelBytes, modelBytes + OnnxEmbeddingContract.ExpectedTokenizerBytes, remainingBytes, onProgress, ct);
                fetchedTok = true;
                break;
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch (InvalidDataException)
            {
                throw;
            }
            catch (Exception ex)
            {
                lastErr = ex;
            }
        }

        if (!fetchedTok)
        {
            throw new InvalidOperationException(
                $"Downloaded model.onnx, but could not find sibling tokenizer.json ({lastErr?.Message}).",
                lastErr);
        }
    }

    private void InstallFromLocalDirectory(
        string sourceDir,
        string stagingDir,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        var modelSrc = OnnxEmbeddingContract.FindModelFile(sourceDir)
            ?? throw new FileNotFoundException($"No .onnx model file found in {sourceDir}");
        var tokSrc = Path.Combine(sourceDir, OnnxEmbeddingContract.TokenizerFileName);
        if (!File.Exists(tokSrc))
        {
            throw new FileNotFoundException($"Missing tokenizer.json in {sourceDir}", tokSrc);
        }

        var modelInfo = new FileInfo(modelSrc);
        var tokInfo = new FileInfo(tokSrc);
        long total = modelInfo.Length + tokInfo.Length;
        onProgress("downloading", 0, total);
        ct.ThrowIfCancellationRequested();

        File.Copy(modelSrc, Path.Combine(stagingDir, OnnxEmbeddingContract.ModelFileName), overwrite: true);
        onProgress("downloading", modelInfo.Length, total);
        ct.ThrowIfCancellationRequested();

        File.Copy(tokSrc, Path.Combine(stagingDir, OnnxEmbeddingContract.TokenizerFileName), overwrite: true);
        onProgress("downloading", total, total);
    }

    private Task InstallFromZipFileAsync(
        string zipPath,
        string stagingDir,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        return Task.Run(() =>
        {
            onProgress("extracting", 0, 0);
            var fullDest = Path.GetFullPath(stagingDir);
            var fullDestPrefix = fullDest.EndsWith(Path.DirectorySeparatorChar)
                ? fullDest
                : fullDest + Path.DirectorySeparatorChar;

            using var archive = ZipFile.OpenRead(zipPath);
            if (archive.Entries.Count == 0)
            {
                throw new InvalidDataException("Model archive is empty.");
            }
            if (archive.Entries.Count > _maxZipEntries)
            {
                throw new InvalidDataException($"Model archive exceeds maximum allowed entry count ({_maxZipEntries}).");
            }

            long totalUncompressedBytes = 0;
            int entryCount = 0;
            var buffer = new byte[DownloadBufferBytes];

            foreach (var entry in archive.Entries)
            {
                ct.ThrowIfCancellationRequested();
                entryCount++;
                if (entryCount > _maxZipEntries)
                {
                    throw new InvalidDataException($"Model archive exceeds maximum allowed entry count ({_maxZipEntries}).");
                }

                var entryName = entry.FullName
                    .Replace('\\', Path.DirectorySeparatorChar)
                    .Replace('/', Path.DirectorySeparatorChar);
                if (Path.IsPathRooted(entryName))
                {
                    throw new InvalidDataException($"Archive contains rooted path: {entry.FullName}");
                }
                var outPath = Path.GetFullPath(Path.Combine(fullDest, entryName));
                if (!outPath.StartsWith(fullDestPrefix, StringComparison.OrdinalIgnoreCase)
                    && !string.Equals(outPath, fullDest, StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidDataException($"Archive entry escapes target directory: {entry.FullName}");
                }

                if (string.IsNullOrEmpty(entry.Name) || entry.FullName.EndsWith('/') || entry.FullName.EndsWith('\\'))
                {
                    Directory.CreateDirectory(outPath);
                    continue;
                }

                if (entry.Length < 0 || entry.Length > _maxZipUncompressedBytes - totalUncompressedBytes)
                {
                    throw new InvalidDataException(
                        $"Model archive exceeds maximum allowed uncompressed size ({_maxZipUncompressedBytes} bytes).");
                }

                Directory.CreateDirectory(Path.GetDirectoryName(outPath)!);
                using var entryStream = entry.Open();
                using var outStream = new FileStream(outPath, FileMode.Create, FileAccess.Write, FileShare.None, DownloadBufferBytes);
                while (true)
                {
                    ct.ThrowIfCancellationRequested();
                    int read = entryStream.Read(buffer, 0, buffer.Length);
                    if (read == 0) break;

                    if (read > _maxZipUncompressedBytes - totalUncompressedBytes)
                    {
                        throw new InvalidDataException(
                            $"Model archive exceeds maximum allowed uncompressed size ({_maxZipUncompressedBytes} bytes).");
                    }

                    totalUncompressedBytes += read;
                    outStream.Write(buffer, 0, read);
                }
            }
        }, ct);
    }

    private async Task<long> DownloadFileAsync(
        string url,
        string destPath,
        long baseCompleted,
        long fallbackTotal,
        long maxBytes,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var requestUri)
            || !string.Equals(requestUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException($"Insecure or unsupported download URL (HTTPS required): {url}", nameof(url));
        }

        if (maxBytes < 0)
        {
            throw new InvalidDataException(
                $"Model download exceeds maximum allowed size ({_maxDownloadBytes} bytes).");
        }

        using var req = new HttpRequestMessage(HttpMethod.Get, requestUri);
        using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (resp.RequestMessage?.RequestUri is { } finalUri
            && !string.Equals(finalUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
        {
            throw new HttpRequestException($"Refused redirect to non-HTTPS URL: {finalUri}");
        }
        if (!resp.IsSuccessStatusCode)
        {
            throw new HttpRequestException($"Failed to download {url}: HTTP {(int)resp.StatusCode} {resp.ReasonPhrase}");
        }

        var contentLen = resp.Content.Headers.ContentLength;
        if (contentLen.HasValue && (contentLen.Value < 0 || contentLen.Value > maxBytes))
        {
            throw new InvalidDataException(
                $"Model download exceeds maximum allowed size ({_maxDownloadBytes} bytes).");
        }

        var expectedTotal = contentLen.HasValue && contentLen.Value > 0
            ? Math.Max(fallbackTotal, baseCompleted + contentLen.Value)
            : fallbackTotal;

        var buffer = new byte[DownloadBufferBytes];
        long written = 0;
        var sw = Stopwatch.StartNew();
        var lastEmit = TimeSpan.Zero;

        await using var input = await resp.Content.ReadAsStreamAsync(ct);
        await using var output = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None, DownloadBufferBytes, useAsync: true);

        while (true)
        {
            var read = await input.ReadAsync(buffer, ct);
            if (read == 0) break;
            if (read > maxBytes - written)
            {
                throw new InvalidDataException(
                    $"Model download exceeds maximum allowed size ({_maxDownloadBytes} bytes).");
            }
            await output.WriteAsync(buffer.AsMemory(0, read), ct);
            written += read;

            if (sw.Elapsed - lastEmit >= ProgressThrottle)
            {
                lastEmit = sw.Elapsed;
                onProgress("downloading", baseCompleted + written, Math.Max(expectedTotal, baseCompleted + written));
            }
        }

        if (contentLen.HasValue && written != contentLen.Value)
        {
            throw new IOException(
                $"Incomplete download for {url}: expected {contentLen.Value} bytes, received {written} bytes.");
        }

        onProgress("downloading", baseCompleted + written, Math.Max(expectedTotal, baseCompleted + written));
        return written;
    }

    private void VerifyPayloadSha256(string payloadDir)
    {
        var modelFile = OnnxEmbeddingContract.FindModelFile(payloadDir)
            ?? throw new InvalidDataException($"Model package is missing {OnnxEmbeddingContract.ModelFileName}.");
        var tokFile = Path.Combine(payloadDir, OnnxEmbeddingContract.TokenizerFileName);
        if (!File.Exists(tokFile))
        {
            throw new InvalidDataException($"Model package is missing {OnnxEmbeddingContract.TokenizerFileName}.");
        }

        VerifySha256(modelFile, _expectedModelSha256, Path.GetFileName(modelFile));
        VerifySha256(tokFile, _expectedTokenizerSha256, OnnxEmbeddingContract.TokenizerFileName);
    }

    private static void VerifySha256(string filePath, string expectedHex, string label)
    {
        using var sha = SHA256.Create();
        using var stream = File.OpenRead(filePath);
        var actualHex = Convert.ToHexString(sha.ComputeHash(stream)).ToLowerInvariant();
        if (!string.Equals(actualHex, expectedHex, StringComparison.OrdinalIgnoreCase))
        {
            var expectedPrefix = expectedHex[..Math.Min(12, expectedHex.Length)];
            var actualPrefix = actualHex[..Math.Min(12, actualHex.Length)];
            throw new InvalidDataException(
                $"SHA-256 mismatch for {label} (expected {expectedPrefix}..., got {actualPrefix}...).");
        }
    }

    private static string? LocatePayloadDirectory(string stagingDir)
    {
        if (OnnxEmbeddingContract.IsModelDirectoryReady(stagingDir))
        {
            return stagingDir;
        }
        foreach (var child in Directory.EnumerateDirectories(stagingDir))
        {
            if (OnnxEmbeddingContract.IsModelDirectoryReady(child))
            {
                return child;
            }
        }
        return null;
    }

    internal static string GetInstallMutexName(string targetDir)
    {
        var normalized = NormalizeDirectoryPath(targetDir);
        var canonical = OperatingSystem.IsWindows() ? normalized.ToUpperInvariant() : normalized;
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(canonical))).ToLowerInvariant();
        return $"Local\\Quillore.OnnxModel.{hash[..32]}";
    }

    public static void RecoverOrphanedSwapDirectories(string targetDir)
    {
        if (string.IsNullOrWhiteSpace(targetDir)) return;

        var normalizedTarget = NormalizeDirectoryPath(targetDir);
        Mutex? mutex = null;
        bool acquired = false;
        try
        {
            mutex = new Mutex(initiallyOwned: false, name: GetInstallMutexName(normalizedTarget));
            acquired = TryAcquireMutexNonBlocking(mutex);
            if (!acquired)
            {
                // Another process holds the install mutex (active download/swap); skip cleanup without blocking.
                return;
            }
            RecoverOrphanedSwapDirectoriesCore(normalizedTarget);
        }
        catch
        {
            // Best-effort cleanup and recovery; never block startup or lookup.
        }
        finally
        {
            if (acquired && mutex is not null)
            {
                SafeReleaseMutex(mutex);
            }
            mutex?.Dispose();
        }
    }

    private static void RecoverOrphanedSwapDirectoriesCore(string normalizedTarget)
    {
        var parentDir = Path.GetDirectoryName(normalizedTarget);
        if (string.IsNullOrEmpty(parentDir) || !Directory.Exists(parentDir))
        {
            return;
        }

        try
        {
            var backupDirs = Directory.EnumerateDirectories(parentDir, $"{BackupDirPrefix}*", SearchOption.TopDirectoryOnly)
                .Where(d => !ActiveSwapPaths.ContainsKey(d))
                .OrderByDescending(GetSafeLastWriteTimeUtc)
                .ToList();

            if (!Directory.Exists(normalizedTarget) && backupDirs.Count > 0)
            {
                var toRestore = backupDirs.FirstOrDefault(OnnxEmbeddingContract.IsModelDirectoryReady)
                    ?? backupDirs[0];
                try
                {
                    Directory.Move(toRestore, normalizedTarget);
                    backupDirs.Remove(toRestore);
                }
                catch
                {
                    // Best-effort recovery; do not crash status/lookup paths.
                }
            }

            if (Directory.Exists(normalizedTarget))
            {
                foreach (var backupDir in backupDirs)
                {
                    TryDeleteDirectory(backupDir);
                }
            }

            foreach (var stagingDir in Directory.EnumerateDirectories(parentDir, $"{StagingDirPrefix}*", SearchOption.TopDirectoryOnly))
            {
                if (!ActiveSwapPaths.ContainsKey(stagingDir))
                {
                    TryDeleteDirectory(stagingDir);
                }
            }

            foreach (var tempZip in Directory.EnumerateFiles(parentDir, $"{TempZipPrefix}*.zip", SearchOption.TopDirectoryOnly))
            {
                if (!ActiveSwapPaths.ContainsKey(tempZip))
                {
                    TryDeleteFile(tempZip);
                }
            }
        }
        catch
        {
            // Best-effort cleanup and recovery; never block startup or lookup.
        }
    }

    private static bool TryAcquireMutexNonBlocking(Mutex mutex)
    {
        try
        {
            return mutex.WaitOne(0);
        }
        catch (AbandonedMutexException)
        {
            // The previous owner process exited abnormally; the current thread now owns the mutex.
            return true;
        }
    }

    private static void WithInstallMutex(string targetDir, Action action)
    {
        using var mutex = new Mutex(initiallyOwned: false, name: GetInstallMutexName(targetDir));
        bool acquired = false;
        try
        {
            try
            {
                acquired = mutex.WaitOne();
            }
            catch (AbandonedMutexException)
            {
                acquired = true;
            }
            action();
        }
        finally
        {
            if (acquired)
            {
                SafeReleaseMutex(mutex);
            }
        }
    }

    private static Task<IDisposable> AcquireInstallMutexAsync(string targetDir, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var mutexName = GetInstallMutexName(targetDir);
        var acquiredTcs = new TaskCompletionSource<IDisposable>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSignal = new ManualResetEventSlim(false);
        var exitedSignal = new ManualResetEventSlim(false);

        var ownerThread = new Thread(() =>
        {
            Mutex? mutex = null;
            bool acquired = false;
            try
            {
                mutex = new Mutex(initiallyOwned: false, name: mutexName);
                try
                {
                    if (ct.CanBeCanceled)
                    {
                        if (OperatingSystem.IsWindows())
                        {
                            int signaled = WaitHandle.WaitAny(new[] { mutex, ct.WaitHandle });
                            if (signaled == 1)
                            {
                                acquiredTcs.TrySetCanceled(ct);
                                return;
                            }
                            acquired = signaled == 0;
                        }
                        else
                        {
                            while (!acquired)
                            {
                                if (ct.IsCancellationRequested)
                                {
                                    acquiredTcs.TrySetCanceled(ct);
                                    return;
                                }
                                acquired = mutex.WaitOne(25);
                            }
                        }
                    }
                    else
                    {
                        acquired = mutex.WaitOne();
                    }
                }
                catch (AbandonedMutexException)
                {
                    acquired = true;
                }

                if (!acquired)
                {
                    acquiredTcs.TrySetException(new InvalidOperationException($"Failed to acquire model install mutex: {mutexName}"));
                    return;
                }

                var lease = new CrossProcessMutexLease(releaseSignal, exitedSignal);
                if (!acquiredTcs.TrySetResult(lease))
                {
                    return;
                }

                releaseSignal.Wait();
            }
            catch (Exception ex)
            {
                acquiredTcs.TrySetException(ex);
            }
            finally
            {
                if (acquired && mutex is not null)
                {
                    SafeReleaseMutex(mutex);
                }
                mutex?.Dispose();
                exitedSignal.Set();
            }
        })
        {
            IsBackground = true,
            Name = "Quillore-OnnxInstallMutex",
        };

        ownerThread.Start();
        return acquiredTcs.Task;
    }

    private static void SafeReleaseMutex(Mutex mutex)
    {
        try
        {
            mutex.ReleaseMutex();
        }
        catch (ApplicationException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    private sealed class CrossProcessMutexLease : IDisposable
    {
        private readonly ManualResetEventSlim _releaseSignal;
        private readonly ManualResetEventSlim _exitedSignal;
        private int _disposed;

        public CrossProcessMutexLease(ManualResetEventSlim releaseSignal, ManualResetEventSlim exitedSignal)
        {
            _releaseSignal = releaseSignal;
            _exitedSignal = exitedSignal;
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
            _releaseSignal.Set();
            _exitedSignal.Wait();
            _releaseSignal.Dispose();
            _exitedSignal.Dispose();
        }
    }

    private static void ReplaceDirectoryAtomically(string payloadDir, string targetDir)
    {
        var normalizedTarget = NormalizeDirectoryPath(targetDir);
        var parentDir = Path.GetDirectoryName(normalizedTarget)!;
        var backupDir = Path.Combine(parentDir, $"{BackupDirPrefix}{Guid.NewGuid():N}");
        ActiveSwapPaths[backupDir] = 0;

        try
        {
            bool hadExisting = Directory.Exists(normalizedTarget);

            if (hadExisting)
            {
                Directory.Move(normalizedTarget, backupDir);
            }

            try
            {
                Directory.Move(payloadDir, normalizedTarget);
                if (hadExisting)
                {
                    TryDeleteDirectory(backupDir);
                }
            }
            catch
            {
                if (hadExisting && Directory.Exists(backupDir) && !Directory.Exists(normalizedTarget))
                {
                    try { Directory.Move(backupDir, normalizedTarget); } catch { }
                }
                throw;
            }
        }
        finally
        {
            ActiveSwapPaths.TryRemove(backupDir, out _);
        }
    }

    private static string NormalizeDirectoryPath(string path) =>
        Path.GetFullPath(path).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

    private static DateTime GetSafeLastWriteTimeUtc(string path)
    {
        try { return Directory.GetLastWriteTimeUtc(path); }
        catch { return DateTime.MinValue; }
    }

    private static long GetDirectorySize(string dir)
    {
        long total = 0;
        try
        {
            foreach (var file in Directory.EnumerateFiles(dir, "*", SearchOption.AllDirectories))
            {
                try { total += new FileInfo(file).Length; } catch { }
            }
        }
        catch { }
        return total;
    }

    private static bool ProbeDirectMlAvailable()
    {
        if (!OperatingSystem.IsWindows()) return false;
        try
        {
            if (NativeLibrary.TryLoad("DirectML.dll", typeof(OnnxModelInstaller).Assembly, DllImportSearchPath.ApplicationDirectory | DllImportSearchPath.System32, out var handle))
            {
                NativeLibrary.Free(handle);
                return true;
            }
        }
        catch { }
        return false;
    }

    private static void TryDeleteFile(string path)
    {
        try { if (File.Exists(path)) File.Delete(path); } catch { }
    }

    private static void TryDeleteDirectory(string path)
    {
        try { if (Directory.Exists(path)) Directory.Delete(path, recursive: true); } catch { }
    }
}
