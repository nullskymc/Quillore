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

        return uri.AbsoluteUri.TrimEnd('/');
    }

    public static void Configure(string? raw)
    {
        _current = Validate(raw);
    }

    /// <summary>
    /// Replaces embedded URI credentials with a redacted placeholder for safe display
    /// over the bridge/UI, while preserving unauthenticated URLs, "direct", and empty values.
    /// </summary>
    public static string MaskCredentials(string? raw)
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

        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri))
        {
            if (string.IsNullOrEmpty(uri.UserInfo))
            {
                return trimmed;
            }

            var masked = new UriBuilder(uri)
            {
                UserName = "***",
                Password = "***",
            };
            return masked.Uri.AbsoluteUri.TrimEnd('/');
        }

        // Fallback for malformed values: avoid leaking anything before '@'.
        var atIndex = trimmed.IndexOf('@');
        if (atIndex >= 0)
        {
            var schemeIndex = trimmed.IndexOf("://", StringComparison.Ordinal);
            if (schemeIndex >= 0 && schemeIndex + 3 <= atIndex)
            {
                return trimmed[..(schemeIndex + 3)] + "***:***" + trimmed[atIndex..];
            }
            return "***:***" + trimmed[atIndex..];
        }

        return trimmed;
    }

    public static HttpClient CreateHttpClient(TimeSpan timeout, bool allowAutoRedirect = true)
    {
        Func<string, HttpMessageHandler> factory = allowAutoRedirect
            ? CreateHandler
            : proxy => CreateHandler(proxy, allowAutoRedirect: false);
        return new HttpClient(new DynamicProxyHandler(factory), disposeHandler: true)
        {
            Timeout = timeout,
        };
    }

    public static SocketsHttpHandler CreateHandler(string normalizedProxy) =>
        CreateHandler(normalizedProxy, allowAutoRedirect: true);

    public static SocketsHttpHandler CreateHandler(string normalizedProxy, bool allowAutoRedirect)
    {
        var handler = new SocketsHttpHandler
        {
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli,
            AllowAutoRedirect = allowAutoRedirect,
        };

        if (string.Equals(normalizedProxy, "direct", StringComparison.OrdinalIgnoreCase))
        {
            handler.UseProxy = false;
            handler.Proxy = null;
        }
        else if (!string.IsNullOrEmpty(normalizedProxy))
        {
            var proxyUri = new Uri(normalizedProxy);
            ICredentials? credentials = null;
            Uri addressUri = proxyUri;

            if (!string.IsNullOrEmpty(proxyUri.UserInfo))
            {
                var colonIndex = proxyUri.UserInfo.IndexOf(':');
                var user = colonIndex >= 0
                    ? Uri.UnescapeDataString(proxyUri.UserInfo[..colonIndex])
                    : Uri.UnescapeDataString(proxyUri.UserInfo);
                var pass = colonIndex >= 0
                    ? Uri.UnescapeDataString(proxyUri.UserInfo[(colonIndex + 1)..])
                    : string.Empty;
                credentials = new NetworkCredential(user, pass);
                addressUri = new UriBuilder(proxyUri)
                {
                    UserName = string.Empty,
                    Password = string.Empty,
                }.Uri;
            }

            handler.UseProxy = true;
            handler.Proxy = new WebProxy(addressUri)
            {
                BypassProxyOnLocal = true,
                Credentials = credentials,
            };
        }
        else
        {
            handler.UseProxy = true;
            handler.Proxy = HttpClient.DefaultProxy;
        }

        return handler;
    }

    internal sealed class DynamicProxyHandler : HttpMessageHandler
    {
        private sealed class InvokerLease
        {
            private readonly HttpMessageInvoker _invoker;
            // Starts at 1 for DynamicProxyHandler ownership.
            private int _refCount = 1;

            public InvokerLease(HttpMessageHandler handler)
            {
                _invoker = new HttpMessageInvoker(handler, disposeHandler: true);
            }

            public bool TryAddRef()
            {
                while (true)
                {
                    var current = Volatile.Read(ref _refCount);
                    if (current <= 0)
                    {
                        return false;
                    }
                    if (Interlocked.CompareExchange(ref _refCount, current + 1, current) == current)
                    {
                        return true;
                    }
                }
            }

            public void Release()
            {
                if (Interlocked.Decrement(ref _refCount) == 0)
                {
                    _invoker.Dispose();
                }
            }

            public Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
                => _invoker.SendAsync(request, cancellationToken);
        }

        private readonly object _lock = new();
        private readonly Func<string, HttpMessageHandler> _handlerFactory;
        private string _activeKey;
        private InvokerLease? _activeLease;
        private bool _disposed;

        public DynamicProxyHandler(Func<string, HttpMessageHandler>? handlerFactory = null)
        {
            _handlerFactory = handlerFactory ?? CreateHandler;
            _activeKey = Current;
            _activeLease = new InvokerLease(_handlerFactory(_activeKey));
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            InvokerLease lease;
            InvokerLease? replaced = null;
            var desired = Current;
            lock (_lock)
            {
                ObjectDisposedException.ThrowIf(_disposed, this);
                if (!string.Equals(_activeKey, desired, StringComparison.Ordinal))
                {
                    var nextLease = new InvokerLease(_handlerFactory(desired));
                    replaced = _activeLease;
                    _activeLease = nextLease;
                    _activeKey = desired;
                }

                lease = _activeLease ?? throw new ObjectDisposedException(nameof(DynamicProxyHandler));
                if (!lease.TryAddRef())
                {
                    throw new ObjectDisposedException(nameof(DynamicProxyHandler));
                }
            }

            // Release replaced lease outside _lock so handler disposal does not block other requests.
            replaced?.Release();

            try
            {
                return await lease.SendAsync(request, cancellationToken).ConfigureAwait(false);
            }
            finally
            {
                lease.Release();
            }
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                InvokerLease? toRelease = null;
                lock (_lock)
                {
                    if (!_disposed)
                    {
                        _disposed = true;
                        toRelease = _activeLease;
                        _activeLease = null;
                    }
                }

                toRelease?.Release();
            }
            base.Dispose(disposing);
        }
    }
}
