using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Xml;
using System.Xml.Linq;

namespace Quillore.Windows.Core;

/// <summary>
/// AWS SigV4 S3/R2 + local directory blob client supporting stat, upload, download, move, and delete.
/// </summary>
public sealed class S3BlobClient : IDisposable
{
    private readonly HttpClient _http;
    private readonly bool _ownsHttpClient;
    private int _disposed;

    public S3BlobClient(HttpClient? httpClient = null)
    {
        _ownsHttpClient = httpClient is null;
        _http = httpClient ?? ProxySettings.CreateHttpClient(TimeSpan.FromMinutes(2));
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        if (_ownsHttpClient)
        {
            _http.Dispose();
        }
    }

    // ── Local directory blob backend ────────────────────────────────────────────

    public Task<byte[]> GetFromLocalAsync(string localRoot, string objectKey, CancellationToken ct = default)
    {
        var full = ResolveLocalBlobPath(localRoot, objectKey);
        return File.ReadAllBytesAsync(full, ct);
    }

    public Task<BlobDescriptor?> StatLocalAsync(string localRoot, string objectKey, CancellationToken ct = default)
    {
        var full = ResolveLocalBlobPath(localRoot, objectKey);
        if (!File.Exists(full))
            return Task.FromResult<BlobDescriptor?>(null);

        var (sha256, sizeBytes, mtimeMs) = BlobFileHelper.ComputeFileDigestAndMetadata(full);
        return Task.FromResult<BlobDescriptor?>(new BlobDescriptor(
            ObjectKey: objectKey,
            SizeBytes: sizeBytes,
            Etag: sha256,
            Sha256: sha256,
            ProviderId: null,
            ModifiedAt: DateTimeOffset.FromUnixTimeMilliseconds(mtimeMs)));
    }

    public async Task<BlobDescriptor> PutToLocalAsync(
        string localRoot,
        string objectKey,
        string sourceFilePath,
        string sha256,
        CancellationToken ct = default)
    {
        var full = ResolveLocalBlobPath(localRoot, objectKey);
        var (computedSha, _, _) = BlobFileHelper.ComputeFileDigestAndMetadata(sourceFilePath);
        BlobFileHelper.VerifyDigest(objectKey, computedSha, sha256);

        await using var src = new FileStream(sourceFilePath, FileMode.Open, FileAccess.Read, FileShare.Read, 81920, useAsync: true);
        var (actualSha, sizeBytes) = await BlobFileHelper.WriteVerifiedAtomicAsync(
            src,
            full,
            objectKey,
            expectedSha256: computedSha,
            ct: ct).ConfigureAwait(false);

        return new BlobDescriptor(
            ObjectKey: objectKey,
            SizeBytes: sizeBytes,
            Etag: actualSha,
            Sha256: actualSha,
            ProviderId: null,
            ModifiedAt: DateTimeOffset.UtcNow);
    }

    public async Task<BlobDescriptor> GetFromLocalToFileAsync(
        string localRoot,
        string objectKey,
        string destinationPath,
        string? expectedSha256 = null,
        CancellationToken ct = default)
    {
        var full = ResolveLocalBlobPath(localRoot, objectKey);
        if (!File.Exists(full))
            throw new FileNotFoundException($"Local blob not found: {objectKey}", full);

        await using var src = new FileStream(full, FileMode.Open, FileAccess.Read, FileShare.Read, 81920, useAsync: true);
        var (actualSha, sizeBytes) = await BlobFileHelper.WriteVerifiedAtomicAsync(
            src,
            destinationPath,
            objectKey,
            expectedSha256: expectedSha256,
            ct: ct).ConfigureAwait(false);

        return new BlobDescriptor(
            ObjectKey: objectKey,
            SizeBytes: sizeBytes,
            Etag: actualSha,
            Sha256: actualSha,
            ProviderId: null,
            ModifiedAt: DateTimeOffset.UtcNow);
    }

    public Task<BlobDescriptor> MoveLocalAsync(
        string localRoot,
        string oldKey,
        string newKey,
        CancellationToken ct = default)
    {
        var oldPath = ResolveLocalBlobPath(localRoot, oldKey);
        var newPath = ResolveLocalBlobPath(localRoot, newKey);
        if (!File.Exists(oldPath))
            throw new FileNotFoundException($"Local blob not found: {oldKey}", oldPath);

        if (!string.Equals(oldPath, newPath, OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal))
        {
            Directory.CreateDirectory(Path.GetDirectoryName(newPath)!);
            File.Move(oldPath, newPath, overwrite: true);
        }

        var (sha256, sizeBytes, mtimeMs) = BlobFileHelper.ComputeFileDigestAndMetadata(newPath);
        return Task.FromResult(new BlobDescriptor(
            ObjectKey: newKey,
            SizeBytes: sizeBytes,
            Etag: sha256,
            Sha256: sha256,
            ProviderId: null,
            ModifiedAt: DateTimeOffset.FromUnixTimeMilliseconds(mtimeMs)));
    }

    public Task DeleteFromLocalAsync(string localRoot, string objectKey, CancellationToken ct = default)
    {
        var full = ResolveLocalBlobPath(localRoot, objectKey);
        if (File.Exists(full))
            File.Delete(full);
        return Task.CompletedTask;
    }

    internal static string ValidateLocalRoot(string localRoot)
    {
        if (string.IsNullOrWhiteSpace(localRoot))
            throw new ArgumentException("Local blob directory is required.", nameof(localRoot));

        var trimmed = localRoot.Trim();

        // Reject UNC shares (\\server\share, //server/share) and Windows device paths (\\?\, \\.\, //?/, //./)
        if (trimmed.StartsWith(@"\\", StringComparison.Ordinal)
            || trimmed.StartsWith("//", StringComparison.Ordinal))
        {
            throw new ArgumentException("Local blob directory cannot be a UNC or device path.", nameof(localRoot));
        }

        if (!Path.IsPathFullyQualified(trimmed))
            throw new ArgumentException("Local blob directory must be an absolute path.", nameof(localRoot));

        var fullPath = Path.GetFullPath(trimmed);
        var normalized = TrimTrailingSeparatorsPreservingRoot(fullPath);

        if (File.Exists(normalized))
            throw new ArgumentException("Local blob directory cannot be a regular file.", nameof(localRoot));

        RejectSymlinkPath(normalized, nameof(localRoot));
        return normalized;
    }

    private static string TrimTrailingSeparatorsPreservingRoot(string fullPath)
    {
        var root = Path.GetPathRoot(fullPath) ?? string.Empty;
        var trimmed = fullPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        if (string.IsNullOrEmpty(trimmed) || trimmed.Length < root.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar).Length)
            return root;
        // Preserve Windows drive root trailing separator (e.g. "C:\")
        if (trimmed.Length == 2 && trimmed[1] == ':' && root.Length == 3)
            return root;
        return trimmed;
    }

    private static void RejectSymlinkPath(string normalizedPath, string paramName)
    {
        string? current = normalizedPath;
        while (!string.IsNullOrEmpty(current))
        {
            var isTarget = string.Equals(current, normalizedPath, StringComparison.Ordinal);
            var isSystemAliasAncestor = !isTarget
                && !OperatingSystem.IsWindows()
                && (string.Equals(current, "/var", StringComparison.Ordinal)
                    || string.Equals(current, "/tmp", StringComparison.Ordinal));

            if (!isSystemAliasAncestor)
            {
                try
                {
                    if (FileSystemSafety.IsLinkReparsePoint(current))
                        throw new ArgumentException("Local blob directory cannot be or traverse a symbolic link.", paramName);
                }
                catch (ArgumentException)
                {
                    throw;
                }
                catch (IOException)
                {
                    // Non-existent intermediate directory; continue checking existing ancestors.
                }
                catch (UnauthorizedAccessException)
                {
                    // Unreadable ancestor directory; stop walking up.
                    break;
                }
            }

            var parent = Path.GetDirectoryName(current);
            if (string.IsNullOrEmpty(parent) || string.Equals(parent, current, StringComparison.Ordinal))
                break;
            current = parent;
        }
    }

    private static string ResolveLocalBlobPath(string localRoot, string objectKey)
    {
        var normalizedRoot = ValidateLocalRoot(localRoot);
        ValidateObjectKey(objectKey);

        var rootSep = Path.EndsInDirectorySeparator(normalizedRoot)
            ? normalizedRoot
            : normalizedRoot + Path.DirectorySeparatorChar;
        var full = Path.GetFullPath(Path.Combine(normalizedRoot, objectKey.Replace('/', Path.DirectorySeparatorChar)));
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        if (!full.StartsWith(rootSep, comparison))
            throw new UnauthorizedAccessException($"Blob key escapes local root: {objectKey}");
        return full;
    }

    // ── S3 / R2 SigV4 backend ───────────────────────────────────────────────────

    public Task<byte[]> GetObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string accessKey,
        string secretKey,
        CancellationToken ct = default) =>
        GetObjectAsync(endpoint, region, bucket, objectKey, accessKey, secretKey, keyPrefix: null, ct);

    public async Task<byte[]> GetObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string accessKey,
        string secretKey,
        string? keyPrefix,
        CancellationToken ct = default)
    {
        var baseUri = ValidateRemoteEndpoint(endpoint);
        ValidateObjectKey(objectKey);
        var fullKey = ApplyKeyPrefix(keyPrefix, objectKey);

        using var resp = await SendSignedAsync(
            HttpMethod.Get,
            baseUri,
            region,
            bucket,
            fullKey,
            accessKey,
            secretKey,
            extraHeaders: null,
            bodyBytes: null,
            contentType: null,
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        if (resp.StatusCode == HttpStatusCode.NotFound)
            throw new FileNotFoundException($"S3 object not found: {objectKey}");
        resp.EnsureSuccessStatusCode();
        var bytes = await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
        var remoteSha = GetHeader(resp, "x-amz-meta-sha256");
        if (!string.IsNullOrWhiteSpace(remoteSha))
        {
            var actual = BlobFileHelper.ComputeBytesSha256Hex(bytes);
            BlobFileHelper.VerifyDigest(objectKey, actual, remoteSha);
        }
        return bytes;
    }

    public async Task<BlobDescriptor> GetObjectToFileAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string accessKey,
        string secretKey,
        string destinationPath,
        string? keyPrefix = null,
        string? expectedSha256 = null,
        CancellationToken ct = default)
    {
        var baseUri = ValidateRemoteEndpoint(endpoint);
        ValidateObjectKey(objectKey);
        var fullKey = ApplyKeyPrefix(keyPrefix, objectKey);

        using var resp = await SendSignedAsync(
            HttpMethod.Get,
            baseUri,
            region,
            bucket,
            fullKey,
            accessKey,
            secretKey,
            extraHeaders: null,
            bodyBytes: null,
            contentType: null,
            HttpCompletionOption.ResponseHeadersRead,
            ct).ConfigureAwait(false);

        if (resp.StatusCode == HttpStatusCode.NotFound)
            throw new FileNotFoundException($"S3 object not found: {objectKey}");
        resp.EnsureSuccessStatusCode();

        var remoteSha = GetHeader(resp, "x-amz-meta-sha256");
        await using var stream = await resp.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        var (actualSha, sizeBytes) = await BlobFileHelper.WriteVerifiedAtomicAsync(
            stream,
            destinationPath,
            objectKey,
            expectedSha256: expectedSha256,
            remoteSha256: remoteSha,
            ct: ct).ConfigureAwait(false);

        return new BlobDescriptor(
            ObjectKey: objectKey,
            SizeBytes: sizeBytes,
            Etag: StripQuotes(GetHeader(resp, "ETag")),
            Sha256: actualSha,
            ProviderId: null,
            ModifiedAt: resp.Content.Headers.LastModified);
    }

    public async Task<BlobDescriptor?> HeadObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string accessKey,
        string secretKey,
        string? keyPrefix = null,
        CancellationToken ct = default)
    {
        var baseUri = ValidateRemoteEndpoint(endpoint);
        ValidateObjectKey(objectKey);
        var fullKey = ApplyKeyPrefix(keyPrefix, objectKey);

        using var resp = await SendSignedAsync(
            HttpMethod.Head,
            baseUri,
            region,
            bucket,
            fullKey,
            accessKey,
            secretKey,
            extraHeaders: null,
            bodyBytes: null,
            contentType: null,
            HttpCompletionOption.ResponseHeadersRead,
            ct).ConfigureAwait(false);

        if (resp.StatusCode == HttpStatusCode.NotFound)
            return null;
        resp.EnsureSuccessStatusCode();

        var size = resp.Content.Headers.ContentLength ?? 0;
        return new BlobDescriptor(
            ObjectKey: objectKey,
            SizeBytes: size,
            Etag: StripQuotes(GetHeader(resp, "ETag")),
            Sha256: GetHeader(resp, "x-amz-meta-sha256"),
            ProviderId: null,
            ModifiedAt: resp.Content.Headers.LastModified);
    }

    public Task<BlobDescriptor> PutObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string localFilePath,
        string contentType,
        string sha256,
        string accessKey,
        string secretKey,
        string? keyPrefix = null,
        CancellationToken ct = default) =>
        PutObjectAsync(
            endpoint,
            region,
            bucket,
            objectKey,
            localFilePath,
            contentType,
            sha256,
            accessKey,
            secretKey,
            keyPrefix,
            expectedSizeBytes: null,
            ct);

    public async Task<BlobDescriptor> PutObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string localFilePath,
        string contentType,
        string sha256,
        string accessKey,
        string secretKey,
        string? keyPrefix,
        long? expectedSizeBytes,
        CancellationToken ct = default)
    {
        var baseUri = ValidateRemoteEndpoint(endpoint);
        ValidateObjectKey(objectKey);
        var fullKey = ApplyKeyPrefix(keyPrefix, objectKey);

        string resolvedSha;
        long fileSize;
        long preMtimeMs;
        if (string.IsNullOrWhiteSpace(sha256))
        {
            var (computedSha, computedSize, computedMtime) = BlobFileHelper.ComputeFileDigestAndMetadata(localFilePath);
            resolvedSha = computedSha;
            fileSize = computedSize;
            preMtimeMs = computedMtime;
        }
        else
        {
            resolvedSha = sha256.Trim().ToLowerInvariant();
            (fileSize, preMtimeMs) = BlobFileHelper.GetFileMetadata(localFilePath);
        }

        if (expectedSizeBytes.HasValue && fileSize != expectedSizeBytes.Value)
        {
            throw new InvalidDataException(
                $"File size mismatch for {objectKey}: expected {expectedSizeBytes.Value}, got {fileSize}");
        }

        var resolvedContentType = string.IsNullOrWhiteSpace(contentType) ? "application/octet-stream" : contentType.Trim();
        var extraHeaders = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["content-type"] = resolvedContentType,
            ["x-amz-meta-sha256"] = resolvedSha,
        };

        await using var fileStream = new FileStream(
            localFilePath,
            FileMode.Open,
            FileAccess.Read,
            FileShare.Read,
            bufferSize: 81920,
            useAsync: true);

        if (fileStream.Length != fileSize)
        {
            throw new InvalidDataException(
                $"File size changed before upload for {objectKey}: expected {fileSize}, got {fileStream.Length}");
        }

        using var resp = await SendSignedAsync(
            HttpMethod.Put,
            baseUri,
            region,
            bucket,
            fullKey,
            accessKey,
            secretKey,
            extraHeaders,
            bodyBytes: null,
            contentType: resolvedContentType,
            HttpCompletionOption.ResponseContentRead,
            ct,
            bodyStream: fileStream,
            contentLength: fileSize,
            payloadHash: resolvedSha).ConfigureAwait(false);

        resp.EnsureSuccessStatusCode();

        var (postSize, postMtimeMs) = BlobFileHelper.GetFileMetadata(localFilePath);
        if (postSize != fileSize || postMtimeMs != preMtimeMs)
        {
            throw new InvalidDataException(
                $"Local file modified during upload for {objectKey}: expected size {fileSize} (mtime {preMtimeMs}), got size {postSize} (mtime {postMtimeMs})");
        }

        return new BlobDescriptor(
            ObjectKey: objectKey,
            SizeBytes: fileSize,
            Etag: StripQuotes(GetHeader(resp, "ETag")),
            Sha256: resolvedSha,
            ProviderId: null,
            ModifiedAt: DateTimeOffset.UtcNow);
    }

    public async Task<BlobDescriptor> MoveObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string oldKey,
        string newKey,
        string accessKey,
        string secretKey,
        string? keyPrefix = null,
        CancellationToken ct = default)
    {
        var baseUri = ValidateRemoteEndpoint(endpoint);
        ValidateObjectKey(oldKey);
        ValidateObjectKey(newKey);

        var source = await HeadObjectAsync(endpoint, region, bucket, oldKey, accessKey, secretKey, keyPrefix, ct).ConfigureAwait(false);
        if (source is null)
            throw new FileNotFoundException($"S3 object not found: {oldKey}");

        var fullOldKey = ApplyKeyPrefix(keyPrefix, oldKey);
        var fullNewKey = ApplyKeyPrefix(keyPrefix, newKey);
        var copySource = $"/{Uri.EscapeDataString(bucket)}/{EncodeKey(fullOldKey)}";
        var extraHeaders = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["x-amz-copy-source"] = copySource,
        };

        using var copyResp = await SendSignedAsync(
            HttpMethod.Put,
            baseUri,
            region,
            bucket,
            fullNewKey,
            accessKey,
            secretKey,
            extraHeaders,
            bodyBytes: Array.Empty<byte>(),
            contentType: null,
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        copyResp.EnsureSuccessStatusCode();
        var copyBody = await copyResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        var etag = ParseCopyObjectResultEtag(copyBody);

        await DeleteObjectAsync(endpoint, region, bucket, oldKey, accessKey, secretKey, keyPrefix, ct).ConfigureAwait(false);

        return new BlobDescriptor(
            ObjectKey: newKey,
            SizeBytes: source.SizeBytes,
            Etag: etag,
            Sha256: source.Sha256,
            ProviderId: null,
            ModifiedAt: DateTimeOffset.UtcNow);
    }

    public async Task DeleteObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string accessKey,
        string secretKey,
        string? keyPrefix = null,
        CancellationToken ct = default)
    {
        var baseUri = ValidateRemoteEndpoint(endpoint);
        ValidateObjectKey(objectKey);
        var fullKey = ApplyKeyPrefix(keyPrefix, objectKey);

        using var resp = await SendSignedAsync(
            HttpMethod.Delete,
            baseUri,
            region,
            bucket,
            fullKey,
            accessKey,
            secretKey,
            extraHeaders: null,
            bodyBytes: null,
            contentType: null,
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        if (resp.StatusCode == HttpStatusCode.NotFound)
            return;
        resp.EnsureSuccessStatusCode();
    }

    private async Task<HttpResponseMessage> SendSignedAsync(
        HttpMethod method,
        Uri baseUri,
        string region,
        string bucket,
        string fullObjectKey,
        string accessKey,
        string secretKey,
        IReadOnlyDictionary<string, string>? extraHeaders,
        byte[]? bodyBytes,
        string? contentType,
        HttpCompletionOption completionOption,
        CancellationToken ct,
        Stream? bodyStream = null,
        long? contentLength = null,
        string? payloadHash = null)
    {
        var escapedKey = EncodeKey(fullObjectKey);
        var targetUri = new Uri(baseUri, $"{Uri.EscapeDataString(bucket)}/{escapedKey}");

        var now = DateTime.UtcNow;
        var amzDate = now.ToString("yyyyMMddTHHmmssZ", CultureInfo.InvariantCulture);
        var dateStamp = now.ToString("yyyyMMdd", CultureInfo.InvariantCulture);
        var resolvedPayloadHash = !string.IsNullOrWhiteSpace(payloadHash)
            ? payloadHash.Trim().ToLowerInvariant()
            : HexHash(bodyBytes ?? Array.Empty<byte>());
        var host = targetUri.IsDefaultPort ? targetUri.Host : $"{targetUri.Host}:{targetUri.Port}";

        var headersToSign = new SortedDictionary<string, string>(StringComparer.Ordinal)
        {
            ["host"] = host,
            ["x-amz-content-sha256"] = resolvedPayloadHash,
            ["x-amz-date"] = amzDate,
        };
        if (extraHeaders is not null)
        {
            foreach (var kv in extraHeaders)
            {
                headersToSign[kv.Key.ToLowerInvariant()] = kv.Value.Trim();
            }
        }

        var canonicalHeadersBuilder = new StringBuilder();
        var signedHeaderNames = new List<string>(headersToSign.Count);
        foreach (var kv in headersToSign)
        {
            canonicalHeadersBuilder.Append(kv.Key).Append(':').Append(kv.Value).Append('\n');
            signedHeaderNames.Add(kv.Key);
        }

        var signedHeaders = string.Join(";", signedHeaderNames);
        var canonicalRequest = $"{method.Method}\n{targetUri.AbsolutePath}\n\n{canonicalHeadersBuilder}\n{signedHeaders}\n{resolvedPayloadHash}";
        var scope = $"{dateStamp}/{region}/s3/aws4_request";
        var stringToSign = $"AWS4-HMAC-SHA256\n{amzDate}\n{scope}\n{HexHash(Encoding.UTF8.GetBytes(canonicalRequest))}";

        var signingKey = DeriveSigningKey(secretKey, dateStamp, region, "s3");
        var signature = Convert.ToHexString(Hmac(signingKey, stringToSign)).ToLowerInvariant();
        var auth = $"AWS4-HMAC-SHA256 Credential={accessKey}/{scope}, SignedHeaders={signedHeaders}, Signature={signature}";

        using var req = new HttpRequestMessage(method, targetUri);
        if (bodyStream is not null)
        {
            var streamContent = new StreamContent(bodyStream, bufferSize: 81920);
            if (contentLength.HasValue)
            {
                streamContent.Headers.ContentLength = contentLength.Value;
            }
            if (!string.IsNullOrWhiteSpace(contentType))
            {
                streamContent.Headers.ContentType = MediaTypeHeaderValue.Parse(contentType);
            }
            req.Content = streamContent;
        }
        else if (bodyBytes is not null)
        {
            req.Content = new ByteArrayContent(bodyBytes);
            if (!string.IsNullOrWhiteSpace(contentType))
            {
                req.Content.Headers.ContentType = MediaTypeHeaderValue.Parse(contentType);
            }
        }

        req.Headers.TryAddWithoutValidation("x-amz-date", amzDate);
        req.Headers.TryAddWithoutValidation("x-amz-content-sha256", resolvedPayloadHash);
        req.Headers.TryAddWithoutValidation("Authorization", auth);
        if (extraHeaders is not null)
        {
            foreach (var kv in extraHeaders)
            {
                if (string.Equals(kv.Key, "content-type", StringComparison.OrdinalIgnoreCase))
                    continue;
                req.Headers.TryAddWithoutValidation(kv.Key, kv.Value);
            }
        }

        return await _http.SendAsync(req, completionOption, ct).ConfigureAwait(false);
    }

    internal static string ApplyKeyPrefix(string? keyPrefix, string objectKey)
    {
        BlobObjectKey.ValidateOptionalPrefix(keyPrefix);
        var trimmedPrefix = keyPrefix?.Trim('/');
        if (string.IsNullOrEmpty(trimmedPrefix))
            return objectKey;
        if (string.IsNullOrEmpty(objectKey))
            return trimmedPrefix;
        return $"{trimmedPrefix}/{objectKey.TrimStart('/')}";
    }

    private static string EncodeKey(string key) =>
        string.Join("/", key.TrimStart('/').Split('/').Select(Uri.EscapeDataString));

    private static string? GetHeader(HttpResponseMessage resp, string name)
    {
        if (resp.Headers.TryGetValues(name, out var values))
            return values.FirstOrDefault();
        if (resp.Content.Headers.TryGetValues(name, out var contentValues))
            return contentValues.FirstOrDefault();
        return null;
    }

    private static string? StripQuotes(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return null;
        var trimmed = value.Trim();
        if (trimmed.Length >= 2 && trimmed.StartsWith('"') && trimmed.EndsWith('"'))
            trimmed = trimmed[1..^1].Trim();
        return string.IsNullOrWhiteSpace(trimmed) ? null : trimmed;
    }

    private static string ParseCopyObjectResultEtag(string copyBody)
    {
        var trimmed = copyBody?.Trim();
        if (string.IsNullOrEmpty(trimmed))
            throw new HttpRequestException("S3 CopyObject returned an empty response body.");

        XDocument doc;
        try
        {
            doc = XDocument.Parse(trimmed);
        }
        catch (XmlException ex)
        {
            throw new HttpRequestException($"S3 CopyObject returned malformed XML: {ex.Message}", ex);
        }

        var root = doc.Root
            ?? throw new HttpRequestException("S3 CopyObject returned an XML document without a root element.");

        if (string.Equals(root.Name.LocalName, "Error", StringComparison.Ordinal))
        {
            var code = root.Elements()
                .FirstOrDefault(e => string.Equals(e.Name.LocalName, "Code", StringComparison.Ordinal))
                ?.Value?.Trim();
            var message = root.Elements()
                .FirstOrDefault(e => string.Equals(e.Name.LocalName, "Message", StringComparison.Ordinal))
                ?.Value?.Trim();
            var detail = !string.IsNullOrEmpty(code) && !string.IsNullOrEmpty(message)
                ? $"{code}: {message}"
                : !string.IsNullOrEmpty(code)
                    ? code
                    : !string.IsNullOrEmpty(message)
                        ? message
                        : "Unknown S3 error";
            throw new HttpRequestException($"S3 CopyObject failed with Error response ({detail}).");
        }

        if (!string.Equals(root.Name.LocalName, "CopyObjectResult", StringComparison.Ordinal))
            throw new HttpRequestException($"S3 CopyObject returned unexpected XML root element '<{root.Name.LocalName}>'.");

        var etagElement = root.Elements()
            .FirstOrDefault(e => string.Equals(e.Name.LocalName, "ETag", StringComparison.Ordinal));
        var etag = StripQuotes(etagElement?.Value);
        if (string.IsNullOrEmpty(etag))
            throw new HttpRequestException("S3 CopyObjectResult response is missing a non-empty <ETag> element.");

        return etag;
    }

    internal static Uri ValidateRemoteEndpoint(string endpoint)
    {
        if (string.IsNullOrWhiteSpace(endpoint))
            throw new ArgumentException("S3 endpoint is required.", nameof(endpoint));

        var trimmed = endpoint.Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) || string.IsNullOrEmpty(uri.Host))
            throw new ArgumentException("S3 endpoint must be a valid absolute URL.", nameof(endpoint));

        if (!string.IsNullOrEmpty(uri.UserInfo))
            throw new ArgumentException("S3 endpoint must not contain userinfo credentials.", nameof(endpoint));

        var isHttps = string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
        var isLocalHttp = string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
            && (string.Equals(uri.Host, "localhost", StringComparison.OrdinalIgnoreCase)
                || string.Equals(uri.Host, "127.0.0.1", StringComparison.Ordinal));

        if (!isHttps && !isLocalHttp)
            throw new ArgumentException("S3 endpoint must use HTTPS (http is only permitted for localhost or 127.0.0.1).", nameof(endpoint));

        var normalized = uri.ToString().TrimEnd('/') + "/";
        return new Uri(normalized);
    }

    internal static void ValidateObjectKey(string objectKey) => BlobObjectKey.Validate(objectKey);

    private static byte[] DeriveSigningKey(string secretKey, string dateStamp, string region, string service)
    {
        var kDate = Hmac(Encoding.UTF8.GetBytes("AWS4" + secretKey), dateStamp);
        var kRegion = Hmac(kDate, region);
        var kService = Hmac(kRegion, service);
        return Hmac(kService, "aws4_request");
    }

    private static byte[] Hmac(byte[] key, string data)
    {
        using var hmac = new HMACSHA256(key);
        return hmac.ComputeHash(Encoding.UTF8.GetBytes(data));
    }

    private static string HexHash(byte[] data) => Convert.ToHexString(SHA256.HashData(data)).ToLowerInvariant();
}
