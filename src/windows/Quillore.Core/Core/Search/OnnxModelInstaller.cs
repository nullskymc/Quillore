using System.Diagnostics;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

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
    private static readonly TimeSpan ProgressThrottle = TimeSpan.FromMilliseconds(150);

    private static readonly Lazy<bool> CachedDirectMlAvailable = new(ProbeDirectMlAvailable);

    private readonly HttpClient _http;

    public OnnxModelInstaller(HttpClient? httpClient = null)
    {
        _http = httpClient ?? new HttpClient { Timeout = TimeSpan.FromHours(1) };
        if (_http.DefaultRequestHeaders.UserAgent.Count == 0)
        {
            _http.DefaultRequestHeaders.UserAgent.ParseAdd("Quillore-Windows/0.8.0");
        }
    }

    public static bool IsDirectMlAvailable()
    {
        var forceCpu = Environment.GetEnvironmentVariable("QUILLORE_ONNX_CPU")?.Trim();
        if (forceCpu is "1" or "true" or "TRUE") return false;
        return CachedDirectMlAvailable.Value;
    }

    public bool IsInstalled() =>
        OnnxEmbeddingContract.IsModelDirectoryReady(OnnxEmbeddingContract.ResolvedModelDirectory());

    public ModelStatusDto GetStatus(string? activeExecutionProvider = null)
    {
        var managed = OnnxEmbeddingContract.DefaultInstallDirectory;
        var resolved = OnnxEmbeddingContract.ResolvedModelDirectory();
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

    public async Task<ModelStatusDto> InstallAsync(
        string? customUrl,
        bool skipVerify,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        var targetDir = OnnxEmbeddingContract.DefaultInstallDirectory;
        var parentDir = Path.GetDirectoryName(targetDir)!;
        Directory.CreateDirectory(parentDir);

        var stagingDir = Path.Combine(parentDir, $".qwen3_onnx.staging.{Guid.NewGuid():N}");
        var tempZip = Path.Combine(parentDir, $".qwen3_onnx.{Guid.NewGuid():N}.zip");
        Directory.CreateDirectory(stagingDir);

        try
        {
            var trimmed = customUrl?.Trim();
            if (string.IsNullOrEmpty(trimmed))
            {
                await DownloadFromBaseUrlAsync(
                    OnnxEmbeddingContract.DefaultBaseUrl(),
                    stagingDir,
                    skipVerify,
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
            else if (trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase)
                     || trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
            {
                if (trimmed.Split('?', '#')[0].EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
                {
                    onProgress("downloading", 0, OnnxEmbeddingContract.ExpectedTotalDownloadBytes);
                    await DownloadFileAsync(trimmed, tempZip, 0, OnnxEmbeddingContract.ExpectedTotalDownloadBytes, onProgress, ct);
                    await InstallFromZipFileAsync(tempZip, stagingDir, onProgress, ct);
                }
                else if (trimmed.Split('?', '#')[0].EndsWith(".onnx", StringComparison.OrdinalIgnoreCase))
                {
                    await DownloadDirectOnnxAsync(trimmed, stagingDir, onProgress, ct);
                }
                else
                {
                    await DownloadFromBaseUrlAsync(trimmed.TrimEnd('/'), stagingDir, skipVerify, onProgress, ct);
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

            ReplaceDirectoryAtomically(payloadDir, targetDir);
            onProgress("done", 1, 1);
            return GetStatus();
        }
        finally
        {
            TryDeleteFile(tempZip);
            TryDeleteDirectory(stagingDir);
        }
    }

    public ModelStatusDto Uninstall()
    {
        var managed = OnnxEmbeddingContract.DefaultInstallDirectory;
        if (Directory.Exists(managed))
        {
            Directory.Delete(managed, recursive: true);
        }
        return GetStatus();
    }

    private async Task DownloadFromBaseUrlAsync(
        string baseUrl,
        string stagingDir,
        bool skipVerify,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        var modelUrl = $"{baseUrl}/{OnnxEmbeddingContract.RemoteModelRelPath}";
        var tokenizerUrl = $"{baseUrl}/{OnnxEmbeddingContract.RemoteTokenizerRelPath}";
        var modelDest = Path.Combine(stagingDir, OnnxEmbeddingContract.ModelFileName);
        var tokDest = Path.Combine(stagingDir, OnnxEmbeddingContract.TokenizerFileName);

        var totalExpected = OnnxEmbeddingContract.ExpectedTotalDownloadBytes;
        onProgress("downloading", 0, totalExpected);

        var modelBytes = await DownloadFileAsync(modelUrl, modelDest, 0, totalExpected, onProgress, ct);
        await DownloadFileAsync(tokenizerUrl, tokDest, modelBytes, totalExpected, onProgress, ct);

        if (!skipVerify)
        {
            ct.ThrowIfCancellationRequested();
            onProgress("verifying", 0, 0);
            VerifySha256(modelDest, OnnxEmbeddingContract.ExpectedModelSha256, "model.onnx");
            VerifySha256(tokDest, OnnxEmbeddingContract.ExpectedTokenizerSha256, "tokenizer.json");
        }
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
        var modelBytes = await DownloadFileAsync(onnxUrl, modelDest, 0, totalExpected, onProgress, ct);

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
                await DownloadFileAsync(tokUrl, tokDest, modelBytes, modelBytes + OnnxEmbeddingContract.ExpectedTokenizerBytes, onProgress, ct);
                fetchedTok = true;
                break;
            }
            catch (OperationCanceledException)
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

    private static Task InstallFromZipFileAsync(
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

            foreach (var entry in archive.Entries)
            {
                ct.ThrowIfCancellationRequested();
                var entryName = entry.FullName.Replace('/', Path.DirectorySeparatorChar);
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

                if (string.IsNullOrEmpty(entry.Name))
                {
                    Directory.CreateDirectory(outPath);
                    continue;
                }
                Directory.CreateDirectory(Path.GetDirectoryName(outPath)!);
                entry.ExtractToFile(outPath, overwrite: true);
            }
        }, ct);
    }

    private async Task<long> DownloadFileAsync(
        string url,
        string destPath,
        long baseCompleted,
        long fallbackTotal,
        Action<string, long, long> onProgress,
        CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Get, url);
        using var resp = await _http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (!resp.IsSuccessStatusCode)
        {
            throw new HttpRequestException($"Failed to download {url}: HTTP {(int)resp.StatusCode} {resp.ReasonPhrase}");
        }

        var contentLen = resp.Content.Headers.ContentLength;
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
            await output.WriteAsync(buffer.AsMemory(0, read), ct);
            written += read;

            if (sw.Elapsed - lastEmit >= ProgressThrottle)
            {
                lastEmit = sw.Elapsed;
                onProgress("downloading", baseCompleted + written, Math.Max(expectedTotal, baseCompleted + written));
            }
        }

        onProgress("downloading", baseCompleted + written, Math.Max(expectedTotal, baseCompleted + written));
        return written;
    }

    private static void VerifySha256(string filePath, string expectedHex, string label)
    {
        using var sha = SHA256.Create();
        using var stream = File.OpenRead(filePath);
        var actualHex = Convert.ToHexString(sha.ComputeHash(stream)).ToLowerInvariant();
        if (!string.Equals(actualHex, expectedHex, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException(
                $"SHA-256 mismatch for {label} (expected {expectedHex[..12]}..., got {actualHex[..12]}...).");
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

    private static void ReplaceDirectoryAtomically(string payloadDir, string targetDir)
    {
        var parentDir = Path.GetDirectoryName(targetDir)!;
        var backupDir = Path.Combine(parentDir, $".qwen3_onnx.old.{Guid.NewGuid():N}");
        bool hadExisting = Directory.Exists(targetDir);

        if (hadExisting)
        {
            Directory.Move(targetDir, backupDir);
        }

        try
        {
            Directory.Move(payloadDir, targetDir);
            if (hadExisting)
            {
                TryDeleteDirectory(backupDir);
            }
        }
        catch
        {
            if (hadExisting && Directory.Exists(backupDir) && !Directory.Exists(targetDir))
            {
                try { Directory.Move(backupDir, targetDir); } catch { }
            }
            throw;
        }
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
