namespace Quillore.Windows.Bridge;

public enum WebViewNavigationDecision
{
    Allow,
    Cancel,
    CancelAndOpenExternal,
}

/// <summary>
/// Enforces the Windows WebView2 origin boundary so only the trusted
/// https://quillore.local application origin can navigate in-place or
/// exchange messages with the native RPC bridge.
/// </summary>
public static class WebViewOriginPolicy
{
    public const string DefaultAppHost = "quillore.local";

    public static bool IsTrustedAppOrigin(string? uriString, string appHost = DefaultAppHost)
    {
        if (string.IsNullOrWhiteSpace(uriString))
        {
            return false;
        }

        return Uri.TryCreate(uriString, UriKind.Absolute, out var uri)
            && IsTrustedAppOrigin(uri, appHost);
    }

    public static bool IsTrustedAppOrigin(Uri? uri, string appHost = DefaultAppHost)
    {
        if (uri is null || !uri.IsAbsoluteUri)
        {
            return false;
        }

        return uri.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            && uri.Host.Equals(appHost, StringComparison.OrdinalIgnoreCase)
            && uri.IsDefaultPort
            && string.IsNullOrEmpty(uri.UserInfo);
    }

    public static bool TryGetExternalBrowserUri(string? uriString, out Uri? uri, string appHost = DefaultAppHost)
    {
        uri = null;
        if (string.IsNullOrWhiteSpace(uriString))
        {
            return false;
        }

        if (!Uri.TryCreate(uriString, UriKind.Absolute, out var parsed))
        {
            return false;
        }

        var isHttp = parsed.Scheme.Equals(Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase)
            || parsed.Scheme.Equals(Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase);

        if (!isHttp || string.IsNullOrEmpty(parsed.Host) || IsTrustedAppOrigin(parsed, appHost))
        {
            return false;
        }

        uri = parsed;
        return true;
    }

    public static WebViewNavigationDecision EvaluateNavigation(
        string? uriString,
        bool isUserInitiated,
        out Uri? externalUri,
        string appHost = DefaultAppHost)
    {
        externalUri = null;

        if (IsTrustedAppOrigin(uriString, appHost))
        {
            return WebViewNavigationDecision.Allow;
        }

        if (isUserInitiated && TryGetExternalBrowserUri(uriString, out externalUri, appHost))
        {
            return WebViewNavigationDecision.CancelAndOpenExternal;
        }

        return WebViewNavigationDecision.Cancel;
    }

    public static bool TryEvaluateNewWindow(string? uriString, out Uri? externalUri, string appHost = DefaultAppHost) =>
        TryGetExternalBrowserUri(uriString, out externalUri, appHost);
}
