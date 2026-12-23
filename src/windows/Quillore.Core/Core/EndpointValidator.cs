namespace Quillore.Windows.Core;

internal static class EndpointValidator
{
    internal static Uri Validate(string endpoint, string label, string paramName)
    {
        if (string.IsNullOrWhiteSpace(endpoint))
            throw new ArgumentException($"{label} is required.", paramName);

        var trimmed = endpoint.Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) || string.IsNullOrEmpty(uri.Host))
            throw new ArgumentException($"{label} must be a valid absolute URL.", paramName);

        if (!string.IsNullOrEmpty(uri.UserInfo))
            throw new ArgumentException($"{label} must not contain userinfo credentials.", paramName);

        var isHttps = string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
        var isLocalHttp = string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
            && IsLoopbackHost(uri);

        if (!isHttps && !isLocalHttp)
            throw new ArgumentException($"{label} must use HTTPS (http is only permitted for localhost, 127.0.0.1, or ::1).", paramName);

        return uri;
    }

    internal static string ValidateNormalized(string endpoint, string label, string paramName) =>
        Validate(endpoint, label, paramName).ToString().TrimEnd('/');

    private static bool IsLoopbackHost(Uri uri) =>
        string.Equals(uri.Host, "localhost", StringComparison.OrdinalIgnoreCase)
        || string.Equals(uri.Host, "127.0.0.1", StringComparison.Ordinal)
        || string.Equals(uri.Host, "[::1]", StringComparison.Ordinal)
        || string.Equals(uri.DnsSafeHost, "::1", StringComparison.Ordinal);
}
