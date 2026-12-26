using System.Security.Cryptography;

namespace Quillore.Windows.Core;

/// <summary>
/// Logical blob metadata returned by remote or local blob stores.
/// </summary>
public sealed record BlobDescriptor(
    string ObjectKey,
    long SizeBytes,
    string? Etag,
    string? Sha256,
    string? ProviderId,
    DateTimeOffset? ModifiedAt);

/// <summary>
/// Validates logical object keys against path traversal, backslashes, null bytes, and leading slashes.
/// </summary>
public static class BlobObjectKey
{
    public static void Validate(string objectKey)
    {
        if (string.IsNullOrWhiteSpace(objectKey))
            throw new ArgumentException("Object key is required.", nameof(objectKey));

        if (objectKey.Contains('\0'))
            throw new ArgumentException("Object key must not contain null characters.", nameof(objectKey));

        if (objectKey.Contains('\\'))
            throw new ArgumentException("Object key must not contain backslashes.", nameof(objectKey));

        if (objectKey.StartsWith('/'))
            throw new ArgumentException("Object key must not start with '/'.", nameof(objectKey));

        foreach (var segment in objectKey.Split('/'))
        {
            if (segment == "..")
                throw new ArgumentException("Object key must not contain '..' traversal segments.", nameof(objectKey));
        }
    }

    public static void ValidateOptionalPrefix(string? keyPrefix)
    {
        if (string.IsNullOrEmpty(keyPrefix))
            return;

        if (keyPrefix.Contains('\0'))
            throw new ArgumentException("Key prefix must not contain null characters.", nameof(keyPrefix));

        if (keyPrefix.Contains('\\'))
            throw new ArgumentException("Key prefix must not contain backslashes.", nameof(keyPrefix));

        foreach (var segment in keyPrefix.Split('/'))
        {
            if (segment == "..")
                throw new ArgumentException("Key prefix must not contain '..' traversal segments.", nameof(keyPrefix));
        }
    }
}

/// <summary>
/// Unified blob store contract mirroring macOS <c>BlobStore</c> across Google Drive, S3, and local directory backends.
/// </summary>
public interface IBlobStore
{
    string BackendKind { get; }

    Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId = null, CancellationToken ct = default);

    Task<BlobDescriptor> PutAsync(
        string localFilePath,
        string objectKey,
        string contentType,
        string sha256,
        CancellationToken ct = default);

    Task<BlobDescriptor> PutAsync(
        string localFilePath,
        string objectKey,
        string contentType,
        string sha256,
        long? expectedSizeBytes,
        CancellationToken ct = default) =>
        PutAsync(localFilePath, objectKey, contentType, sha256, ct);

    Task<BlobDescriptor> GetToFileAsync(
        string objectKey,
        string? providerId,
        string destinationPath,
        string? expectedSha256 = null,
        CancellationToken ct = default);

    Task<BlobDescriptor> MoveAsync(
        string oldKey,
        string? providerId,
        string newKey,
        CancellationToken ct = default);

    Task DeleteAsync(string objectKey, string? providerId = null, CancellationToken ct = default);
}

/// <summary>
/// Streaming SHA-256 hashing and atomic <c>.partial</c> file commit helpers.
/// </summary>
public static class BlobFileHelper
{
    private static readonly AsyncLocal<Action<string, long>?> s_fileHashObserver = new();

    internal static void SetFileHashObserver(Action<string, long>? observer)
    {
        s_fileHashObserver.Value = observer;
    }

    public static (string Sha256, long SizeBytes, long MtimeMillis) ComputeFileDigestAndMetadata(string filePath)
    {
        var info = new FileInfo(filePath);
        if (!info.Exists)
            throw new FileNotFoundException($"File not found: {filePath}", filePath);

        using var sha = SHA256.Create();
        using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read, 81920, FileOptions.SequentialScan);
        var hash = Convert.ToHexString(sha.ComputeHash(fs)).ToLowerInvariant();
        info.Refresh();
        var mtimeMs = new DateTimeOffset(info.LastWriteTimeUtc).ToUnixTimeMilliseconds();
        s_fileHashObserver.Value?.Invoke(filePath, info.Length);
        return (hash, info.Length, mtimeMs);
    }

    public static (long SizeBytes, long MtimeMillis) GetFileMetadata(string filePath)
    {
        var info = new FileInfo(filePath);
        if (!info.Exists)
            throw new FileNotFoundException($"File not found: {filePath}", filePath);
        return (info.Length, new DateTimeOffset(info.LastWriteTimeUtc).ToUnixTimeMilliseconds());
    }

    public static string ComputeBytesSha256Hex(byte[] data) =>
        Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();

    /// <summary>
    /// Streams <paramref name="sourceStream"/> into a sibling <c>.partial</c> file, computes SHA-256 incrementally,
    /// verifies against <paramref name="expectedSha256"/> (and optional <paramref name="remoteSha256"/>),
    /// and atomically moves the verified file into <paramref name="destinationPath"/>.
    /// Guarantees no <c>.partial</c> file or corrupted destination is left behind on failure.
    /// </summary>
    public static async Task<(string Sha256, long SizeBytes)> WriteVerifiedAtomicAsync(
        Stream sourceStream,
        string destinationPath,
        string objectKey,
        string? expectedSha256 = null,
        string? remoteSha256 = null,
        CancellationToken ct = default)
    {
        var fullDest = Path.GetFullPath(destinationPath);
        var parentDir = Path.GetDirectoryName(fullDest)!;
        Directory.CreateDirectory(parentDir);

        var fileName = Path.GetFileName(fullDest);
        var partialPath = Path.Combine(parentDir, $".{fileName}.{Guid.NewGuid():N}.partial");

        try
        {
            long totalBytes = 0;
            string actualSha256;
            using (var hasher = IncrementalHash.CreateHash(HashAlgorithmName.SHA256))
            using (var fs = new FileStream(partialPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, useAsync: true))
            {
                var buffer = new byte[81920];
                int read;
                while ((read = await sourceStream.ReadAsync(buffer, ct).ConfigureAwait(false)) > 0)
                {
                    await fs.WriteAsync(buffer.AsMemory(0, read), ct).ConfigureAwait(false);
                    hasher.AppendData(buffer, 0, read);
                    totalBytes += read;
                }
                await fs.FlushAsync(ct).ConfigureAwait(false);
                actualSha256 = Convert.ToHexString(hasher.GetHashAndReset()).ToLowerInvariant();
            }

            VerifyDigest(objectKey, actualSha256, remoteSha256);
            VerifyDigest(objectKey, actualSha256, expectedSha256);

            File.Move(partialPath, fullDest, overwrite: true);
            return (actualSha256, totalBytes);
        }
        catch
        {
            TryDeleteFile(partialPath);
            throw;
        }
    }

    public static void VerifyDigest(string objectKey, string actualSha256, string? expectedSha256)
    {
        var trimmed = expectedSha256?.Trim();
        if (string.IsNullOrEmpty(trimmed))
            return;
        if (!string.Equals(actualSha256, trimmed, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidDataException(
                $"Checksum mismatch for {objectKey}: expected {trimmed.ToLowerInvariant()}, got {actualSha256.ToLowerInvariant()}");
        }
    }

    internal static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path))
                File.Delete(path);
        }
        catch { }
    }
}

public sealed class GoogleDriveBlobStoreAdapter : IBlobStore
{
    private readonly GoogleDriveClient _client;

    public GoogleDriveBlobStoreAdapter(GoogleDriveClient client)
    {
        _client = client;
    }

    public string BackendKind => "gdrive";

    public Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId = null, CancellationToken ct = default) =>
        _client.StatFileAsync(objectKey, providerId, ct);

    public Task<BlobDescriptor> PutAsync(string localFilePath, string objectKey, string contentType, string sha256, CancellationToken ct = default) =>
        _client.UploadFileAsync(localFilePath, objectKey, contentType, sha256, expectedSizeBytes: null, ct);

    public Task<BlobDescriptor> PutAsync(string localFilePath, string objectKey, string contentType, string sha256, long? expectedSizeBytes, CancellationToken ct = default) =>
        _client.UploadFileAsync(localFilePath, objectKey, contentType, sha256, expectedSizeBytes, ct);

    public Task<BlobDescriptor> GetToFileAsync(string objectKey, string? providerId, string destinationPath, string? expectedSha256 = null, CancellationToken ct = default) =>
        _client.DownloadFileToPathAsync(providerId, objectKey, destinationPath, expectedSha256, ct);

    public Task<BlobDescriptor> MoveAsync(string oldKey, string? providerId, string newKey, CancellationToken ct = default) =>
        _client.MoveFileAsync(oldKey, providerId, newKey, ct);

    public Task DeleteAsync(string objectKey, string? providerId = null, CancellationToken ct = default) =>
        _client.DeleteFileAsync(objectKey, providerId, ct);
}

public sealed class S3BlobStoreAdapter : IBlobStore
{
    private readonly S3BlobClient _client;
    private readonly string _endpoint;
    private readonly string _region;
    private readonly string _bucket;
    private readonly string _accessKey;
    private readonly string _secretKey;
    private readonly string _keyPrefix;

    public S3BlobStoreAdapter(
        S3BlobClient client,
        string endpoint,
        string region,
        string bucket,
        string accessKey,
        string secretKey,
        string? keyPrefix = null)
    {
        _client = client;
        _endpoint = endpoint;
        _region = region;
        _bucket = bucket;
        _accessKey = accessKey;
        _secretKey = secretKey;
        _keyPrefix = keyPrefix ?? "";
    }

    public string BackendKind => "s3";

    public Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId = null, CancellationToken ct = default) =>
        _client.HeadObjectAsync(_endpoint, _region, _bucket, objectKey, _accessKey, _secretKey, _keyPrefix, ct);

    public Task<BlobDescriptor> PutAsync(string localFilePath, string objectKey, string contentType, string sha256, CancellationToken ct = default) =>
        _client.PutObjectAsync(_endpoint, _region, _bucket, objectKey, localFilePath, contentType, sha256, _accessKey, _secretKey, _keyPrefix, expectedSizeBytes: null, ct);

    public Task<BlobDescriptor> PutAsync(string localFilePath, string objectKey, string contentType, string sha256, long? expectedSizeBytes, CancellationToken ct = default) =>
        _client.PutObjectAsync(_endpoint, _region, _bucket, objectKey, localFilePath, contentType, sha256, _accessKey, _secretKey, _keyPrefix, expectedSizeBytes, ct);

    public Task<BlobDescriptor> GetToFileAsync(string objectKey, string? providerId, string destinationPath, string? expectedSha256 = null, CancellationToken ct = default) =>
        _client.GetObjectToFileAsync(_endpoint, _region, _bucket, objectKey, _accessKey, _secretKey, destinationPath, _keyPrefix, expectedSha256, ct);

    public Task<BlobDescriptor> MoveAsync(string oldKey, string? providerId, string newKey, CancellationToken ct = default) =>
        _client.MoveObjectAsync(_endpoint, _region, _bucket, oldKey, newKey, _accessKey, _secretKey, _keyPrefix, ct);

    public Task DeleteAsync(string objectKey, string? providerId = null, CancellationToken ct = default) =>
        _client.DeleteObjectAsync(_endpoint, _region, _bucket, objectKey, _accessKey, _secretKey, _keyPrefix, ct);
}

public sealed class LocalBlobStoreAdapter : IBlobStore
{
    private readonly S3BlobClient _client;
    private readonly string _localRoot;

    public LocalBlobStoreAdapter(S3BlobClient client, string localRoot)
    {
        _client = client;
        _localRoot = S3BlobClient.ValidateLocalRoot(localRoot);
    }

    public string BackendKind => "local";

    public Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId = null, CancellationToken ct = default) =>
        _client.StatLocalAsync(_localRoot, objectKey, ct);

    public Task<BlobDescriptor> PutAsync(string localFilePath, string objectKey, string contentType, string sha256, CancellationToken ct = default) =>
        _client.PutToLocalAsync(_localRoot, objectKey, localFilePath, sha256, ct);

    public Task<BlobDescriptor> GetToFileAsync(string objectKey, string? providerId, string destinationPath, string? expectedSha256 = null, CancellationToken ct = default) =>
        _client.GetFromLocalToFileAsync(_localRoot, objectKey, destinationPath, expectedSha256, ct);

    public Task<BlobDescriptor> MoveAsync(string oldKey, string? providerId, string newKey, CancellationToken ct = default) =>
        _client.MoveLocalAsync(_localRoot, oldKey, newKey, ct);

    public Task DeleteAsync(string objectKey, string? providerId = null, CancellationToken ct = default) =>
        _client.DeleteFromLocalAsync(_localRoot, objectKey, ct);
}
