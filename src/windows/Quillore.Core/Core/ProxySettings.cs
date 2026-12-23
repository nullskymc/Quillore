using System.Net;

namespace Quillore.Windows.Core;

/// <summary>
/// Process-wide HTTP/SOCKS proxy configuration for Windows HttpClient instances.
/// Supports empty string (system proxy / env vars), "direct" (bypass proxy),
/// or an explicit http://, https://, socks5://, or socks5h:// proxy URL.
/// Changes take effect immediately on the next request without restarting the app.
/// </summary>
public static class ProxySettings
{
    public const string Service = "com.nullskymc.quillore.network";
    public const string Account = "proxy_url";

    private static volatile string _current = "";

    public static string Current => _current;

    /// <summary>
    /// Validates and normalizes a proxy setting value.
    /// Throws <see cref="ArgumentException"/> for unsupported schemes or malformed URIs.
    /// </summary>
    public static string Validate(string? raw)
    {
        var trimmed = (raw ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            return "";
        }
        if (string.Equals(trimmed, "direct", StringComparison.OrdinalIgnoreCase))
        {
            return "direct";
        }

        // Accept socks5h:// as an alias for socks5:// (.NET 8 SocketsHttpHandler supports socks5 natively).
        var candidate = trimmed.StartsWith("socks5h://", StringComparison.OrdinalIgnoreCase)
            ? "socks5://" + trimmed["socks5h://".Length..]
            : trimmed;

        if (!Uri.TryCreate(candidate, UriKind.Absolute, out var uri) || string.IsNullOrWhiteSpace(uri.Host))
        {
            throw new ArgumentException($"Invalid proxy URL: {trimmed}");
        }

        var scheme = uri.Scheme.ToLowerInvariant();
        if (scheme is not ("http" or "https" or "socks5" or "socks4"))
        {
            throw new ArgumentException($"Unsupported proxy scheme '{uri.Scheme}'. Use http://, https://, socks5://, or 'direct'.");
        }

        return uri.ToString().TrimEnd('/');
    }

    public static void Configure(string? raw)
    {
        _current = Validate(raw);
    }

    public static HttpClient CreateHttpClient(TimeSpan timeout)
    {
        return new HttpClient(new DynamicProxyHandler(), disposeHandler: true)
        {
            Timeout = timeout,
        };
    }

    public static SocketsHttpHandler CreateHandler(string normalizedProxy)
    {
        var handler = new SocketsHttpHandler
        {
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli,
        };

        if (string.Equals(normalizedProxy, "direct", StringComparison.OrdinalIgnoreCase))
        {
            handler.UseProxy = false;
            handler.Proxy = null;
        }
        else if (!string.IsNullOrEmpty(normalizedProxy))
        {
            handler.UseProxy = true;
            handler.Proxy = new WebProxy(new Uri(normalizedProxy))
            {
                BypassProxyOnLocal = true,
            };
        }
        else
        {
            handler.UseProxy = true;
            handler.Proxy = HttpClient.DefaultProxy;
        }

        return handler;
    }

    private sealed class DynamicProxyHandler : HttpMessageHandler
    {
        private readonly object _lock = new();
        private string _activeKey;
        private HttpMessageInvoker _invoker;

        public DynamicProxyHandler()
        {
            _activeKey = Current;
            _invoker = new HttpMessageInvoker(CreateHandler(_activeKey), disposeHandler: true);
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            HttpMessageInvoker invoker;
            var desired = Current;
            lock (_lock)
            {
                if (!string.Equals(_activeKey, desired, StringComparison.Ordinal))
                {
                    _invoker = new HttpMessageInvoker(CreateHandler(desired), disposeHandler: true);
                    _activeKey = desired;
                }
                invoker = _invoker;
            }
            return invoker.SendAsync(request, cancellationToken);
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                lock (_lock)
                {
                    _invoker.Dispose();
                }
            }
            base.Dispose(disposing);
        }
    }
}
