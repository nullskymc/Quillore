using System.Security.Cryptography;
using System.Text;

namespace Quillore.Windows.Core;

/// <summary>
/// Minimal AWS SigV4 S3/R2 + local directory blob client for immutable PDF/figure downloads.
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

    public Task<byte[]> GetFromLocalAsync(string localRoot, string objectKey, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(localRoot))
            throw new ArgumentException("Local root is required.", nameof(localRoot));
        ValidateObjectKey(objectKey);

        var normalizedRoot = Path.GetFullPath(localRoot);
        var rootSep = Path.EndsInDirectorySeparator(normalizedRoot)
            ? normalizedRoot
            : normalizedRoot + Path.DirectorySeparatorChar;
        var full = Path.GetFullPath(Path.Combine(normalizedRoot, objectKey.Replace('/', Path.DirectorySeparatorChar)));
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        if (!full.StartsWith(rootSep, comparison))
            throw new UnauthorizedAccessException($"Blob key escapes local root: {objectKey}");
        return File.ReadAllBytesAsync(full, ct);
    }

    public async Task<byte[]> GetObjectAsync(
        string endpoint,
        string region,
        string bucket,
        string objectKey,
        string accessKey,
        string secretKey,
        CancellationToken ct = default)
    {
        var baseUri = ValidateRemoteEndpoint(endpoint);
        ValidateObjectKey(objectKey);

        var escapedKey = string.Join("/", objectKey.TrimStart('/').Split('/').Select(Uri.EscapeDataString));
        var targetUri = new Uri(baseUri, $"{Uri.EscapeDataString(bucket)}/{escapedKey}");

        var now = DateTime.UtcNow;
        var amzDate = now.ToString("yyyyMMddTHHmmssZ");
        var dateStamp = now.ToString("yyyyMMdd");
        var emptyHash = HexHash(Array.Empty<byte>());
        var host = targetUri.IsDefaultPort ? targetUri.Host : $"{targetUri.Host}:{targetUri.Port}";

        var canonicalHeaders = $"host:{host}\nx-amz-content-sha256:{emptyHash}\nx-amz-date:{amzDate}\n";
        const string signedHeaders = "host;x-amz-content-sha256;x-amz-date";
        var canonicalRequest = $"GET\n{targetUri.AbsolutePath}\n\n{canonicalHeaders}\n{signedHeaders}\n{emptyHash}";
        var scope = $"{dateStamp}/{region}/s3/aws4_request";
        var stringToSign = $"AWS4-HMAC-SHA256\n{amzDate}\n{scope}\n{HexHash(Encoding.UTF8.GetBytes(canonicalRequest))}";

        var signingKey = DeriveSigningKey(secretKey, dateStamp, region, "s3");
        var signature = Convert.ToHexString(Hmac(signingKey, stringToSign)).ToLowerInvariant();
        var auth = $"AWS4-HMAC-SHA256 Credential={accessKey}/{scope}, SignedHeaders={signedHeaders}, Signature={signature}";

        using var req = new HttpRequestMessage(HttpMethod.Get, targetUri);
        req.Headers.TryAddWithoutValidation("x-amz-date", amzDate);
        req.Headers.TryAddWithoutValidation("x-amz-content-sha256", emptyHash);
        req.Headers.TryAddWithoutValidation("Authorization", auth);

        using var resp = await _http.SendAsync(req, ct);
        resp.EnsureSuccessStatusCode();
        return await resp.Content.ReadAsByteArrayAsync(ct);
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

    internal static void ValidateObjectKey(string objectKey)
    {
        if (string.IsNullOrWhiteSpace(objectKey))
            throw new ArgumentException("Object key is required.", nameof(objectKey));

        if (objectKey.Contains('\0'))
            throw new ArgumentException("Object key must not contain null characters.", nameof(objectKey));

        if (objectKey.Contains('\\'))
            throw new ArgumentException("Object key must not contain backslashes.", nameof(objectKey));

        foreach (var segment in objectKey.Split('/'))
        {
            if (segment == "..")
                throw new ArgumentException("Object key must not contain '..' traversal segments.", nameof(objectKey));
        }
    }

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
