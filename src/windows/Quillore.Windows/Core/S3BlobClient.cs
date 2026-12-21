using System.Security.Cryptography;
using System.Text;

namespace Quillore.Windows.Core;

/// <summary>
/// Minimal AWS SigV4 S3/R2 + local directory blob client for immutable PDF/figure downloads.
/// </summary>
public sealed class S3BlobClient
{
    private readonly HttpClient _http;

    public S3BlobClient(HttpClient? httpClient = null)
    {
        _http = httpClient ?? new HttpClient { Timeout = TimeSpan.FromMinutes(2) };
    }

    public Task<byte[]> GetFromLocalAsync(string localRoot, string objectKey, CancellationToken ct = default)
    {
        var full = Path.GetFullPath(Path.Combine(localRoot, objectKey.Replace('/', Path.DirectorySeparatorChar)));
        var rootSep = Path.EndsInDirectorySeparator(localRoot) ? localRoot : localRoot + Path.DirectorySeparatorChar;
        if (!full.StartsWith(rootSep, StringComparison.OrdinalIgnoreCase))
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
        var baseUri = new Uri(endpoint.TrimEnd('/') + "/");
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
