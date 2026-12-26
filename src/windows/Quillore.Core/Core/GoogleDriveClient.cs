using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Quillore.Windows.Bridge;

namespace Quillore.Windows.Core;

/// <summary>
/// Google Drive OAuth 2.0 (PKCE loopback) + /auth/google JWT exchange + Drive PDF download client.
/// Reuses the exact built-in desktop OAuth client and stateless relay as macOS QuilloreCore.
/// </summary>
public sealed class GoogleDriveClient : IDisposable
{
    public const string Service = "com.nullskymc.quillore.gdrive";
    public const string BuiltInClientId = ServiceDefaults.GoogleDriveBuiltInClientId;
    public const string BrokerTokenEndpoint = ServiceDefaults.GoogleDriveBrokerTokenEndpoint;
    public const string GoogleTokenEndpoint = "https://oauth2.googleapis.com/token";
    public const string GoogleAuthEndpoint = "https://accounts.google.com/o/oauth2/v2/auth";
    public const string DriveFileScope = "https://www.googleapis.com/auth/drive.file";
    public const string RelayHost = ServiceDefaults.GoogleDriveRelayHost;
    public const string RootFolderName = ServiceDefaults.GoogleDriveRootFolderName;
    /// Overrides only the built-in broker URL. Custom clients still talk to Google directly.
    public const string TokenEndpointEnvironmentVariable = "QUILLORE_GDRIVE_TOKEN_ENDPOINT";

    /// Built-in broker address, unless <c>QUILLORE_GDRIVE_TOKEN_ENDPOINT</c> names an absolute http(s) URL.
    public static string TokenEndpointForBuiltInMode(string? envOverride = null)
    {
        var raw = (envOverride ?? Environment.GetEnvironmentVariable(TokenEndpointEnvironmentVariable))?.Trim();
        if (!string.IsNullOrEmpty(raw)
            && Uri.TryCreate(raw, UriKind.Absolute, out var uri)
            && (uri.Scheme == Uri.UriSchemeHttp || uri.Scheme == Uri.UriSchemeHttps)
            && !string.IsNullOrEmpty(uri.Host))
        {
            return raw;
        }
        return BrokerTokenEndpoint;
    }

    private const int MaxAppPropertyBytes = 124;
    private const string ObjectKeyProperty = "quillore_object_key";
    private const string ObjectKeyHashProperty = "quillore_key_sha256";
    private const string Sha256Property = "quillore_sha256";
    private const string ZoteroKeyProperty = "quillore_zotero_key";
    private const string DriveFileFields = "id,name,size,md5Checksum,modifiedTime,appProperties,description,trashed";
    private const int ResumableUploadChunkBytes = 8 * 1024 * 1024;
    private const int MaxResumableUploadAttempts = 5;

    private const string AccAccessToken = "accessToken";
    private const string AccRefreshToken = "refreshToken";
    private const string AccExpiresAt = "accessTokenExpiresAt";
    private const string AccRootFolderId = "rootFolderId";
    private const string AccClientId = "clientId";
    private const string AccClientSecret = "clientSecret";
    private const string AccEmail = "accountEmail";
    private const string AccName = "accountName";
    internal const string AccSyncJwt = "syncJwt";

    private static readonly TimeSpan SyncJwtExpiryLeeway = TimeSpan.FromSeconds(120);

    private sealed record PersistedSyncJwt(
        [property: JsonPropertyName("endpoint")] string Endpoint,
        [property: JsonPropertyName("token")] string Token,
        [property: JsonPropertyName("expiresAt")] double ExpiresAt);

    public const string UnauthorizedClientMessage =
        "SyncServer rejected this Google OAuth client (client_id_not_allowed). To sync, switch to Quillore's built-in Google sign-in, add your custom client ID to ALLOWED_GOOGLE_CLIENT_IDS on a self-hosted SyncServer, or configure a static sync token.";

    private const string RootFolderFlightKey = "\0__root__";

    private sealed class InFlightFolderResolution
    {
        public long Generation { get; }
        public CancellationTokenSource Cts { get; }
        public TaskCompletionSource<string?> Completion { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public int ActiveWaiters;
        public bool Completed;

        public InFlightFolderResolution(long generation, CancellationTokenSource cts)
        {
            Generation = generation;
            Cts = cts;
        }
    }

    private readonly ICredentialStore _credentials;
    private readonly HttpClient _http;
    private readonly bool _ownsHttpClient;
    private readonly Action<string> _openBrowser;
    private readonly Func<TimeSpan, CancellationToken, Task> _delayAsync;
    private readonly SemaphoreSlim _tokenLock = new(1, 1);
    private readonly object _folderCacheLock = new();
    private readonly Dictionary<string, string> _folderCache = new(StringComparer.Ordinal);
    private readonly Dictionary<string, InFlightFolderResolution> _inFlightFolders = new(StringComparer.Ordinal);
    private long _folderCacheGeneration;
    private CancellationTokenSource? _loginCts;
    private int _disposed;

    private readonly Dictionary<string, (string Jwt, DateTimeOffset Expiry)> _cachedSyncJwts = new(StringComparer.Ordinal);

    public GoogleDriveClient(ICredentialStore credentials, HttpClient? httpClient = null)
        : this(credentials, httpClient, openBrowser: null, delayAsync: null)
    {
    }

    internal GoogleDriveClient(
        ICredentialStore credentials,
        HttpClient? httpClient,
        Action<string>? openBrowser,
        Func<TimeSpan, CancellationToken, Task>? delayAsync = null)
    {
        _credentials = credentials;
        _ownsHttpClient = httpClient is null;
        _http = httpClient ?? ProxySettings.CreateHttpClient(TimeSpan.FromMinutes(2));
        _openBrowser = openBrowser ?? (static url => Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }));
        _delayAsync = delayAsync ?? (static (delay, ct) => Task.Delay(delay, ct));
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        try { CancelLogin(); } catch (ObjectDisposedException) { }
        if (_ownsHttpClient)
        {
            _http.Dispose();
        }
        _tokenLock.Dispose();
    }

    public bool HasRefreshToken => !string.IsNullOrEmpty(_credentials.Get(Service, AccRefreshToken));

    public object GetStatus()
    {
        var customId = (_credentials.Get(Service, AccClientId) ?? "").Trim();
        var customSecret = (_credentials.Get(Service, AccClientSecret) ?? "").Trim();
        var isCustom = !string.IsNullOrEmpty(customId) && customId != BuiltInClientId;
        var hasRefresh = HasRefreshToken;
        var rootReady = !string.IsNullOrEmpty(_credentials.Get(Service, AccRootFolderId));
        var email = NonEmpty(_credentials.Get(Service, AccEmail));
        var displayName = NonEmpty(_credentials.Get(Service, AccName));

        return new
        {
            state = hasRefresh ? "signedIn" : "signedOut",
            rootFolderReady = rootReady,
            maskedClientId = isCustom ? Mask(customId) : null,
            maskedClientSecret = (string?)null,
            clientMode = isCustom ? "custom" : "builtIn",
            relayHost = isCustom ? null : RelayHost,
            clientSecretSet = isCustom && !string.IsNullOrEmpty(customSecret),
            reloginRequired = false,
            email,
            displayName,
        };
    }

    public object SaveCustomClient(string clientId, string? clientSecret)
    {
        var cid = clientId.Trim();
        if (string.IsNullOrEmpty(cid)) throw new ArgumentException("Client ID is required.");
        if (cid == BuiltInClientId) return ClearCustomClient();

        var secret = (clientSecret ?? "").Trim();
        var prev = (_credentials.Get(Service, AccClientId) ?? "").Trim();
        var existingSecret = _credentials.Get(Service, AccClientSecret) ?? "";
        if (string.IsNullOrEmpty(secret) && (string.IsNullOrEmpty(existingSecret) || prev != cid))
            throw new ArgumentException("Client Secret is required.");

        var relogin = prev != cid && HasRefreshToken;
        _credentials.Set(Service, AccClientId, cid);
        if (!string.IsNullOrEmpty(secret)) _credentials.Set(Service, AccClientSecret, secret);
        if (relogin) ClearSessionOnly();
        else if (prev != cid) ClearSyncJwtCache();

        return WithRelogin(relogin);
    }

    public object ClearCustomClient()
    {
        var prev = (_credentials.Get(Service, AccClientId) ?? "").Trim();
        var isCustom = !string.IsNullOrEmpty(prev) && prev != BuiltInClientId;
        var relogin = isCustom && HasRefreshToken;
        _credentials.Delete(Service, AccClientId);
        _credentials.Delete(Service, AccClientSecret);
        if (relogin) ClearSessionOnly();
        else if (isCustom) ClearSyncJwtCache();
        return WithRelogin(relogin);
    }

    private object WithRelogin(bool reloginRequired)
    {
        var customId = (_credentials.Get(Service, AccClientId) ?? "").Trim();
        var customSecret = (_credentials.Get(Service, AccClientSecret) ?? "").Trim();
        var isCustom = !string.IsNullOrEmpty(customId) && customId != BuiltInClientId;
        return new
        {
            state = HasRefreshToken ? "signedIn" : "signedOut",
            rootFolderReady = !string.IsNullOrEmpty(_credentials.Get(Service, AccRootFolderId)),
            maskedClientId = isCustom ? Mask(customId) : null,
            maskedClientSecret = (string?)null,
            clientMode = isCustom ? "custom" : "builtIn",
            relayHost = isCustom ? null : RelayHost,
            clientSecretSet = isCustom && !string.IsNullOrEmpty(customSecret),
            reloginRequired,
            email = NonEmpty(_credentials.Get(Service, AccEmail)),
            displayName = NonEmpty(_credentials.Get(Service, AccName)),
        };
    }

    public void CancelLogin()
    {
        _loginCts?.Cancel();
    }

    public void Logout()
    {
        ClearSessionOnly();
    }

    private void ClearAccountScopedState()
    {
        lock (_folderCacheLock)
        {
            _folderCacheGeneration++;
            _folderCache.Clear();
            _inFlightFolders.Clear();
            _credentials.Delete(Service, AccRootFolderId);
        }
        _credentials.Delete(Service, AccEmail);
        _credentials.Delete(Service, AccName);
    }

    private void ClearSessionOnly()
    {
        _credentials.Delete(Service, AccAccessToken);
        _credentials.Delete(Service, AccRefreshToken);
        _credentials.Delete(Service, AccExpiresAt);
        ClearAccountScopedState();
        _tokenLock.Wait();
        try
        {
            ClearSyncJwtCacheLocked();
        }
        finally
        {
            _tokenLock.Release();
        }
    }

    private void ClearSyncJwtCache()
    {
        _tokenLock.Wait();
        try
        {
            ClearSyncJwtCacheLocked();
        }
        finally
        {
            _tokenLock.Release();
        }
    }

    public async Task<object> LoginAsync(CancellationToken externalCt = default)
    {
        _loginCts?.Cancel();
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(externalCt);
        cts.CancelAfter(TimeSpan.FromMinutes(5));
        _loginCts = cts;

        try
        {
            var (clientId, clientSecret, tokenEndpoint, _) = ResolveOAuth();
            var verifier = Base64Url(RandomNumberGenerator.GetBytes(32));
            var challenge = Base64Url(SHA256.HashData(Encoding.ASCII.GetBytes(verifier)));
            var state = Base64Url(RandomNumberGenerator.GetBytes(24));

            var port = FindFreePort();
            var redirectUri = $"http://127.0.0.1:{port}/callback";

            using var listener = new HttpListener();
            listener.Prefixes.Add($"http://127.0.0.1:{port}/callback/");
            listener.Start();

            using var cancelReg = cts.Token.Register(() =>
            {
                try { listener.Stop(); } catch { }
            });

            var authUrl = $"{GoogleAuthEndpoint}?" + string.Join("&", new[]
            {
                $"client_id={Uri.EscapeDataString(clientId)}",
                $"redirect_uri={Uri.EscapeDataString(redirectUri)}",
                "response_type=code",
                $"scope={Uri.EscapeDataString(DriveFileScope)}",
                $"code_challenge={Uri.EscapeDataString(challenge)}",
                "code_challenge_method=S256",
                $"state={Uri.EscapeDataString(state)}",
                "access_type=offline",
                "prompt=consent",
            });

            _openBrowser(authUrl);

            var code = string.Empty;
            while (true)
            {
                HttpListenerContext ctx;
                try
                {
                    ctx = await listener.GetContextAsync().WaitAsync(cts.Token);
                }
                catch (OperationCanceledException)
                {
                    throw new OperationCanceledException("Google sign-in cancelled or timed out.");
                }
                catch (Exception) when (cts.IsCancellationRequested)
                {
                    throw new OperationCanceledException("Google sign-in cancelled or timed out.");
                }

                var path = ctx.Request.Url?.AbsolutePath;
                if (!IsCallbackPath(path))
                {
                    ctx.Response.StatusCode = (int)HttpStatusCode.NotFound;
                    ctx.Response.Close();
                    continue;
                }

                var query = ctx.Request.QueryString;
                var err = query["error"];
                var returnedState = query["state"];
                code = query["code"] ?? string.Empty;

                string? validationError = null;
                var statusCode = (int)HttpStatusCode.OK;
                if (!string.IsNullOrEmpty(err))
                {
                    validationError = $"Google authorization failed: {err}";
                    statusCode = (int)HttpStatusCode.BadRequest;
                }
                else if (!CryptographicOperations.FixedTimeEquals(
                    Encoding.UTF8.GetBytes(returnedState ?? string.Empty),
                    Encoding.UTF8.GetBytes(state)))
                {
                    validationError = "OAuth state mismatch.";
                    statusCode = (int)HttpStatusCode.BadRequest;
                }
                else if (string.IsNullOrEmpty(code))
                {
                    validationError = "Missing authorization code.";
                    statusCode = (int)HttpStatusCode.BadRequest;
                }

                string respHtml;
                if (validationError is not null)
                {
                    var safeMessage = WebUtility.HtmlEncode(validationError);
                    respHtml = $"<html><body style='font-family:sans-serif;padding:40px;text-align:center'><h2>Quillore</h2><p>Authorization failed: {safeMessage}</p></body></html>";
                }
                else
                {
                    respHtml = "<html><body style='font-family:sans-serif;padding:40px;text-align:center'><h2>Quillore</h2><p>Authorization complete. You may close this tab.</p></body></html>";
                }

                var respBytes = Encoding.UTF8.GetBytes(respHtml);
                ctx.Response.StatusCode = statusCode;
                ctx.Response.ContentType = "text/html; charset=utf-8";
                ctx.Response.ContentLength64 = respBytes.Length;
                await ctx.Response.OutputStream.WriteAsync(respBytes, cts.Token);
                ctx.Response.Close();
                listener.Stop();

                if (validationError is not null)
                    throw new InvalidOperationException(validationError);

                break;
            }

            var form = new Dictionary<string, string>
            {
                ["grant_type"] = "authorization_code",
                ["code"] = code,
                ["code_verifier"] = verifier,
                ["redirect_uri"] = redirectUri,
            };
            if (!string.IsNullOrEmpty(clientSecret))
            {
                form["client_id"] = clientId;
                form["client_secret"] = clientSecret;
            }

            using var resp = await _http.PostAsync(tokenEndpoint, new FormUrlEncodedContent(form), cts.Token);
            var body = await resp.Content.ReadAsStringAsync(cts.Token);
            if (!resp.IsSuccessStatusCode)
                throw new InvalidOperationException($"Token exchange failed (HTTP {(int)resp.StatusCode}): {body}");

            using var doc = JsonDocument.Parse(body);
            var accessToken = doc.RootElement.GetProperty("access_token").GetString() ?? "";
            var refreshToken = doc.RootElement.TryGetProperty("refresh_token", out var rt) ? rt.GetString() ?? "" : "";
            var expiresIn = doc.RootElement.TryGetProperty("expires_in", out var ex) ? ex.GetInt32() : 3600;
            if (string.IsNullOrEmpty(refreshToken))
                throw new InvalidOperationException("Google did not return a refresh token. Try revoking access and signing in again.");

            _credentials.Set(Service, AccAccessToken, accessToken);
            _credentials.Set(Service, AccRefreshToken, refreshToken);
            _credentials.Set(Service, AccExpiresAt, DateTimeOffset.UtcNow.AddSeconds(expiresIn).ToUnixTimeSeconds().ToString());
            ClearAccountScopedState();

            await _tokenLock.WaitAsync(cts.Token);
            try
            {
                ClearSyncJwtCacheLocked();
            }
            finally
            {
                _tokenLock.Release();
            }
            await EnsureRootFolderAsync(cts.Token);
            await RefreshUserProfileAsync(cts.Token);
            return GetStatus();
        }
        finally
        {
            if (ReferenceEquals(_loginCts, cts)) _loginCts = null;
        }
    }

    public async Task RefreshUserProfileAsync(CancellationToken ct = default)
    {
        try
        {
            var token = await GetValidAccessTokenAsync(false, ct);
            using var req = new HttpRequestMessage(HttpMethod.Get, "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress,displayName)");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var resp = await _http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return;
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
            if (!doc.RootElement.TryGetProperty("user", out var user)) return;
            if (user.TryGetProperty("emailAddress", out var em) && em.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(em.GetString()))
                _credentials.Set(Service, AccEmail, em.GetString()!.Trim());
            if (user.TryGetProperty("displayName", out var nm) && nm.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(nm.GetString()))
                _credentials.Set(Service, AccName, nm.GetString()!.Trim());
        }
        catch { }
    }

    public async Task<string> GetValidAccessTokenAsync(bool forceRefresh = false, CancellationToken ct = default)
    {
        await _tokenLock.WaitAsync(ct);
        try
        {
            return await GetValidAccessTokenCoreAsync(forceRefresh, ct);
        }
        finally
        {
            _tokenLock.Release();
        }
    }

    private async Task<string> GetValidAccessTokenCoreAsync(bool forceRefresh, CancellationToken ct)
    {
        if (!forceRefresh)
        {
            var cached = _credentials.Get(Service, AccAccessToken);
            var expRaw = _credentials.Get(Service, AccExpiresAt);
            if (!string.IsNullOrEmpty(cached) && long.TryParse(expRaw, out var expSec))
            {
                if (DateTimeOffset.FromUnixTimeSeconds(expSec) > DateTimeOffset.UtcNow.AddSeconds(60))
                    return cached;
            }
        }

        var refreshToken = _credentials.Get(Service, AccRefreshToken);
        if (string.IsNullOrEmpty(refreshToken))
            throw new InvalidOperationException("Google Drive is not signed in.");

        var (clientId, clientSecret, tokenEndpoint, _) = ResolveOAuth();
        var form = new Dictionary<string, string>
        {
            ["grant_type"] = "refresh_token",
            ["refresh_token"] = refreshToken,
        };
        if (!string.IsNullOrEmpty(clientSecret))
        {
            form["client_id"] = clientId;
            form["client_secret"] = clientSecret;
        }

        using var resp = await _http.PostAsync(tokenEndpoint, new FormUrlEncodedContent(form), ct);
        var body = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException($"Google token refresh failed (HTTP {(int)resp.StatusCode}): {body}");

        using var doc = JsonDocument.Parse(body);
        var newAccess = doc.RootElement.GetProperty("access_token").GetString() ?? "";
        var expiresIn = doc.RootElement.TryGetProperty("expires_in", out var ex) ? ex.GetInt32() : 3600;
        _credentials.Set(Service, AccAccessToken, newAccess);
        _credentials.Set(Service, AccExpiresAt, DateTimeOffset.UtcNow.AddSeconds(expiresIn).ToUnixTimeSeconds().ToString());
        if (doc.RootElement.TryGetProperty("refresh_token", out var rotatedRt)
            && rotatedRt.ValueKind == JsonValueKind.String
            && !string.IsNullOrWhiteSpace(rotatedRt.GetString()))
        {
            _credentials.Set(Service, AccRefreshToken, rotatedRt.GetString()!.Trim());
        }
        return newAccess;
    }

    public async Task<string> ExchangeForSyncJwtAsync(string syncEndpoint, bool forceRefresh = false, CancellationToken ct = default)
    {
        var normalized = ValidateSyncEndpoint(syncEndpoint);
        var origin = PostgresSyncSettings.NormalizeOrigin(normalized);

        await _tokenLock.WaitAsync(ct);
        try
        {
            if (!forceRefresh)
            {
                if (_cachedSyncJwts.TryGetValue(origin, out var cachedEntry)
                    && cachedEntry.Expiry > DateTimeOffset.UtcNow + SyncJwtExpiryLeeway)
                {
                    return cachedEntry.Jwt;
                }

                if (TryLoadPersistedSyncJwtLocked(origin, out var persistedJwt))
                    return persistedJwt;
            }
            else
            {
                ClearSyncJwtCacheLocked();
            }

            var googleToken = await GetValidAccessTokenCoreAsync(forceRefresh, ct);
            var (status, body) = await PostAuthExchangeAsync(normalized, googleToken, ct);
            if (IsUnauthorizedClientError(status, body))
                throw new InvalidOperationException(UnauthorizedClientMessage);
            if (status == HttpStatusCode.Unauthorized && !forceRefresh)
            {
                googleToken = await GetValidAccessTokenCoreAsync(true, ct);
                (status, body) = await PostAuthExchangeAsync(normalized, googleToken, ct);
                if (IsUnauthorizedClientError(status, body))
                    throw new InvalidOperationException(UnauthorizedClientMessage);
            }
            if ((int)status < 200 || (int)status > 299)
                throw new InvalidOperationException($"Google OAuth sync login failed (HTTP {(int)status}): {body}");

            using var doc = JsonDocument.Parse(body);
            var jwt = doc.RootElement.GetProperty("token").GetString() ?? "";
            var ttl = doc.RootElement.TryGetProperty("expiresIn", out var ex) ? Math.Max(60, ex.GetInt32()) : 3600;
            var expiry = DateTimeOffset.UtcNow.AddSeconds(ttl);
            _cachedSyncJwts[origin] = (jwt, expiry);
            if (!string.IsNullOrEmpty(jwt))
                TryPersistSyncJwtLocked(origin, jwt, expiry);
            return jwt;
        }
        finally
        {
            _tokenLock.Release();
        }
    }

    private bool TryLoadPersistedSyncJwtLocked(string origin, out string jwt)
    {
        jwt = "";
        try
        {
            var raw = _credentials.Get(Service, AccSyncJwt);
            if (string.IsNullOrWhiteSpace(raw))
                return false;

            var record = JsonSerializer.Deserialize<PersistedSyncJwt>(raw);
            if (record is null
                || string.IsNullOrWhiteSpace(record.Endpoint)
                || !string.Equals(PostgresSyncSettings.NormalizeOrigin(record.Endpoint), origin, StringComparison.Ordinal)
                || string.IsNullOrWhiteSpace(record.Token)
                || !TryParseUnixSeconds(record.ExpiresAt, out var expiry)
                || expiry <= DateTimeOffset.UtcNow + SyncJwtExpiryLeeway)
            {
                return false;
            }

            _cachedSyncJwts[origin] = (record.Token, expiry);
            jwt = record.Token;
            return true;
        }
        catch
        {
            return false;
        }
    }

    private void TryPersistSyncJwtLocked(string origin, string jwt, DateTimeOffset expiry)
    {
        try
        {
            var record = new PersistedSyncJwt(origin, jwt, expiry.ToUnixTimeSeconds());
            var json = JsonSerializer.Serialize(record);
            _credentials.Set(Service, AccSyncJwt, json);
        }
        catch
        {
        }
    }

    private void ClearSyncJwtCacheLocked()
    {
        _cachedSyncJwts.Clear();
        try
        {
            _credentials.Delete(Service, AccSyncJwt);
        }
        catch
        {
        }
    }

    private static bool TryParseUnixSeconds(double unixSeconds, out DateTimeOffset result)
    {
        if (double.IsNaN(unixSeconds) || double.IsInfinity(unixSeconds))
        {
            result = default;
            return false;
        }

        var msDouble = unixSeconds * 1000.0;
        if (msDouble < DateTimeOffset.MinValue.ToUnixTimeMilliseconds()
            || msDouble > DateTimeOffset.MaxValue.ToUnixTimeMilliseconds())
        {
            result = default;
            return false;
        }

        result = DateTimeOffset.FromUnixTimeMilliseconds((long)Math.Floor(msDouble));
        return true;
    }

    public static string ValidateSyncEndpoint(string syncEndpoint)
    {
        if (string.IsNullOrWhiteSpace(syncEndpoint))
            throw new ArgumentException("Sync endpoint is required.", nameof(syncEndpoint));

        var trimmed = syncEndpoint.Trim();
        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) || string.IsNullOrEmpty(uri.Host))
            throw new ArgumentException("Sync endpoint must be a valid absolute URL.", nameof(syncEndpoint));

        var schemeSep = trimmed.IndexOf("://", StringComparison.Ordinal);
        var authorityEnd = schemeSep >= 0 ? trimmed.IndexOfAny(['/', '?', '#'], schemeSep + 3) : -1;
        var rawAuthority = schemeSep >= 0
            ? (authorityEnd >= 0 ? trimmed[(schemeSep + 3)..authorityEnd] : trimmed[(schemeSep + 3)..])
            : "";

        if (!string.IsNullOrEmpty(uri.UserInfo) || rawAuthority.Contains('@'))
            throw new ArgumentException("Sync endpoint must not contain userinfo credentials.", nameof(syncEndpoint));

        var isHttps = string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
        var isLocalHttp = string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase)
            && (string.Equals(uri.Host, "localhost", StringComparison.OrdinalIgnoreCase)
                || string.Equals(uri.Host, "127.0.0.1", StringComparison.Ordinal)
                || string.Equals(uri.Host, "::1", StringComparison.Ordinal)
                || string.Equals(uri.Host, "[::1]", StringComparison.Ordinal));

        if (!isHttps && !isLocalHttp)
            throw new ArgumentException("Sync endpoint must use HTTPS (http is only permitted for localhost or 127.0.0.1).", nameof(syncEndpoint));

        return uri.ToString().TrimEnd('/');
    }

    private static bool IsCallbackPath(string? absolutePath) =>
        string.Equals(absolutePath, "/callback", StringComparison.OrdinalIgnoreCase)
        || string.Equals(absolutePath, "/callback/", StringComparison.OrdinalIgnoreCase);

    private async Task<(HttpStatusCode status, string body)> PostAuthExchangeAsync(string normalizedEndpoint, string googleToken, CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Post, normalizedEndpoint + "/auth/google")
        {
            Content = new StringContent("{}", Encoding.UTF8, "application/json"),
        };
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", googleToken);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        using var resp = await _http.SendAsync(req, ct);
        return (resp.StatusCode, await resp.Content.ReadAsStringAsync(ct));
    }

    internal static bool IsUnauthorizedClientError(HttpStatusCode status, string body)
    {
        if (status is not (HttpStatusCode.Forbidden or HttpStatusCode.Unauthorized))
            return false;
        if (string.IsNullOrWhiteSpace(body))
            return false;
        try
        {
            using var doc = JsonDocument.Parse(body);
            return doc.RootElement.ValueKind == JsonValueKind.Object
                && doc.RootElement.TryGetProperty("error", out var err)
                && err.ValueKind == JsonValueKind.String
                && err.GetString() == "client_id_not_allowed";
        }
        catch (JsonException)
        {
            return false;
        }
    }

    public async Task<byte[]> DownloadFileAsync(string? providerId, string? objectKey, CancellationToken ct = default)
    {
        if (!string.IsNullOrEmpty(objectKey))
            BlobObjectKey.Validate(objectKey);

        var fileId = NonEmpty(providerId);
        if (string.IsNullOrEmpty(fileId) && !string.IsNullOrEmpty(objectKey))
            fileId = await FindFileIdByObjectKeyAsync(objectKey, ct).ConfigureAwait(false);
        if (string.IsNullOrEmpty(fileId))
            throw new FileNotFoundException($"Google Drive file not found: {objectKey ?? providerId}");

        using var resp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(HttpMethod.Get, $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId)}?alt=media");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        if (resp.StatusCode == HttpStatusCode.NotFound)
            throw new FileNotFoundException($"Google Drive file not found: {objectKey ?? providerId}");
        resp.EnsureSuccessStatusCode();
        return await resp.Content.ReadAsByteArrayAsync(ct).ConfigureAwait(false);
    }

    public async Task<BlobDescriptor> DownloadFileToPathAsync(
        string? providerId,
        string objectKey,
        string destinationPath,
        string? expectedSha256 = null,
        CancellationToken ct = default)
    {
        BlobObjectKey.Validate(objectKey);

        var fileId = NonEmpty(providerId);
        var usedExplicitProviderId = !string.IsNullOrEmpty(fileId);
        string? remoteSha256 = null;
        if (!usedExplicitProviderId)
        {
            var found = await StatFileAsync(objectKey, null, ct).ConfigureAwait(false);
            if (found is null || string.IsNullOrWhiteSpace(found.ProviderId))
                throw new FileNotFoundException($"Google Drive file not found: {objectKey}");
            fileId = found.ProviderId;
            remoteSha256 = found.Sha256;
        }

        HttpResponseMessage? resp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(HttpMethod.Get, $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId!)}?alt=media");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseHeadersRead,
            ct).ConfigureAwait(false);

        try
        {
            if (resp.StatusCode == HttpStatusCode.NotFound && usedExplicitProviderId)
            {
                resp.Dispose();
                resp = null;

                var found = await StatFileAsync(objectKey, null, ct).ConfigureAwait(false);
                if (found is null
                    || string.IsNullOrWhiteSpace(found.ProviderId)
                    || string.Equals(found.ProviderId, fileId, StringComparison.Ordinal))
                {
                    throw new FileNotFoundException($"Google Drive file not found: {objectKey}");
                }

                fileId = found.ProviderId;
                remoteSha256 = found.Sha256;

                resp = await SendWithAuthRetryAsync(
                    token =>
                    {
                        var req = new HttpRequestMessage(HttpMethod.Get, $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId)}?alt=media");
                        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                        return req;
                    },
                    HttpCompletionOption.ResponseHeadersRead,
                    ct).ConfigureAwait(false);
            }

            if (resp.StatusCode == HttpStatusCode.NotFound)
                throw new FileNotFoundException($"Google Drive file not found: {objectKey}");
            resp.EnsureSuccessStatusCode();

            await using var stream = await resp.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
            var (actualSha256, sizeBytes) = await BlobFileHelper.WriteVerifiedAtomicAsync(
                stream,
                destinationPath,
                objectKey,
                expectedSha256: expectedSha256,
                remoteSha256: remoteSha256,
                ct: ct).ConfigureAwait(false);

            return new BlobDescriptor(
                ObjectKey: objectKey,
                SizeBytes: sizeBytes,
                Etag: null,
                Sha256: actualSha256,
                ProviderId: fileId!,
                ModifiedAt: null);
        }
        finally
        {
            resp?.Dispose();
        }
    }

    public async Task<BlobDescriptor?> StatFileAsync(string objectKey, string? providerId = null, CancellationToken ct = default)
    {
        BlobObjectKey.Validate(objectKey);

        var explicitId = NonEmpty(providerId);
        if (explicitId is not null)
        {
            using var resp = await SendWithAuthRetryAsync(
                token =>
                {
                    var req = new HttpRequestMessage(
                        HttpMethod.Get,
                        $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(explicitId)}?fields={Uri.EscapeDataString(DriveFileFields)}");
                    req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                    return req;
                },
                HttpCompletionOption.ResponseContentRead,
                ct).ConfigureAwait(false);

            if (resp.StatusCode == HttpStatusCode.NotFound)
                return null;
            resp.EnsureSuccessStatusCode();
            var body = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(body);
            if (IsTrashedDriveFile(doc.RootElement))
                return null;
            return ParseDriveDescriptor(objectKey, doc.RootElement);
        }

        var query = BuildAppPropertyQuery(objectKey);
        using var listResp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(
                    HttpMethod.Get,
                    $"https://www.googleapis.com/drive/v3/files?q={Uri.EscapeDataString(query)}&fields={Uri.EscapeDataString($"files({DriveFileFields})")}&pageSize=5&spaces=drive");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        listResp.EnsureSuccessStatusCode();
        var listBody = await listResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        using var listDoc = JsonDocument.Parse(listBody);
        if (!listDoc.RootElement.TryGetProperty("files", out var files)
            || files.ValueKind != JsonValueKind.Array
            || files.GetArrayLength() == 0)
        {
            return null;
        }
        foreach (var file in files.EnumerateArray())
        {
            if (IsTrashedDriveFile(file))
                continue;
            return ParseDriveDescriptor(objectKey, file);
        }
        return null;
    }

    public Task<BlobDescriptor> UploadFileAsync(
        string localFilePath,
        string objectKey,
        string contentType,
        string sha256,
        CancellationToken ct = default) =>
        UploadFileAsync(localFilePath, objectKey, contentType, sha256, expectedSizeBytes: null, ct);

    public async Task<BlobDescriptor> UploadFileAsync(
        string localFilePath,
        string objectKey,
        string contentType,
        string sha256,
        long? expectedSizeBytes,
        CancellationToken ct = default)
    {
        BlobObjectKey.Validate(objectKey);
        string computedSha;
        long totalBytes;
        long preMtimeMs;
        if (string.IsNullOrWhiteSpace(sha256))
        {
            (computedSha, totalBytes, preMtimeMs) = BlobFileHelper.ComputeFileDigestAndMetadata(localFilePath);
        }
        else
        {
            computedSha = sha256.Trim().ToLowerInvariant();
            (totalBytes, preMtimeMs) = BlobFileHelper.GetFileMetadata(localFilePath);
        }

        if (expectedSizeBytes.HasValue && totalBytes != expectedSizeBytes.Value)
        {
            throw new InvalidDataException(
                $"File size mismatch for {objectKey}: expected {expectedSizeBytes.Value}, got {totalBytes}");
        }

        var existing = await StatFileAsync(objectKey, null, ct).ConfigureAwait(false);
        string? parentFolderId = null;
        if (existing?.ProviderId is null)
        {
            parentFolderId = await EnsureParentFolderAsync(objectKey, ct).ConfigureAwait(false);
        }
        var fileName = objectKey.Split('/').LastOrDefault() ?? objectKey;
        var resolvedContentType = string.IsNullOrWhiteSpace(contentType) ? "application/octet-stream" : contentType.Trim();

        var (appProperties, description) = BuildFileMetadataProperties(objectKey, computedSha, clearOversizedObjectKey: existing is not null);
        var metadata = new Dictionary<string, object?>
        {
            ["name"] = fileName,
            ["appProperties"] = appProperties,
        };
        if (description is not null)
            metadata["description"] = description;
        if (existing?.ProviderId is null)
            metadata["parents"] = new[] { parentFolderId! };

        var metadataJson = JsonSerializer.Serialize(metadata);
        var initMethod = existing?.ProviderId is null ? HttpMethod.Post : HttpMethod.Patch;
        var initUrl = existing?.ProviderId is null
            ? $"https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields={Uri.EscapeDataString(DriveFileFields)}"
            : $"https://www.googleapis.com/upload/drive/v3/files/{Uri.EscapeDataString(existing.ProviderId)}?uploadType=resumable&fields={Uri.EscapeDataString(DriveFileFields)}";

        string sessionUri;
        using (var initResp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(initMethod, initUrl)
                {
                    Content = new StringContent(metadataJson, Encoding.UTF8, "application/json"),
                };
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                req.Headers.TryAddWithoutValidation("X-Upload-Content-Type", resolvedContentType);
                req.Headers.TryAddWithoutValidation("X-Upload-Content-Length", totalBytes.ToString());
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false))
        {
            initResp.EnsureSuccessStatusCode();
            sessionUri = initResp.Headers.Location?.ToString()
                ?? (initResp.Headers.TryGetValues("Location", out var locs) ? locs.FirstOrDefault() : null)
                ?? throw new InvalidOperationException("Google Drive resumable upload did not return a Location header.");
        }

        string finalResponseBody;
        if (totalBytes == 0)
        {
            using var putResp = await SendWithAuthRetryAsync(
                token =>
                {
                    var req = new HttpRequestMessage(HttpMethod.Put, sessionUri)
                    {
                        Content = new ByteArrayContent(Array.Empty<byte>()),
                    };
                    req.Content.Headers.ContentType = MediaTypeHeaderValue.Parse(resolvedContentType);
                    req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                    return req;
                },
                HttpCompletionOption.ResponseContentRead,
                ct).ConfigureAwait(false);
            putResp.EnsureSuccessStatusCode();
            finalResponseBody = await putResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        }
        else
        {
            finalResponseBody = await UploadChunksAsync(localFilePath, sessionUri, resolvedContentType, totalBytes, ct).ConfigureAwait(false);
        }

        var (postSize, postMtimeMs) = BlobFileHelper.GetFileMetadata(localFilePath);
        if (postSize != totalBytes || postMtimeMs != preMtimeMs)
        {
            throw new InvalidDataException(
                $"Local file modified during upload for {objectKey}: expected size {totalBytes} (mtime {preMtimeMs}), got size {postSize} (mtime {postMtimeMs})");
        }

        using var finalDoc = JsonDocument.Parse(finalResponseBody);
        return ParseDriveDescriptor(objectKey, finalDoc.RootElement, fallbackSha256: computedSha, fallbackSize: totalBytes);
    }

    public async Task<BlobDescriptor> MoveFileAsync(string oldKey, string? providerId, string newKey, CancellationToken ct = default)
    {
        BlobObjectKey.Validate(oldKey);
        BlobObjectKey.Validate(newKey);

        var existing = await StatFileAsync(oldKey, providerId, ct).ConfigureAwait(false);
        var fileId = NonEmpty(existing?.ProviderId) ?? NonEmpty(providerId);
        if (existing is null || fileId is null)
            throw new FileNotFoundException($"Google Drive file not found: {oldKey}");

        var newParentId = await EnsureParentFolderAsync(newKey, ct).ConfigureAwait(false);
        var newFileName = newKey.Split('/').LastOrDefault() ?? newKey;

        string? oldParentId = null;
        using (var infoResp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(
                    HttpMethod.Get,
                    $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId)}?fields=id,parents");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false))
        {
            infoResp.EnsureSuccessStatusCode();
            using var infoDoc = JsonDocument.Parse(await infoResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false));
            if (infoDoc.RootElement.TryGetProperty("parents", out var parentsEl)
                && parentsEl.ValueKind == JsonValueKind.Array
                && parentsEl.GetArrayLength() > 0)
            {
                oldParentId = parentsEl[0].GetString();
            }
        }

        var queryParts = new List<string>
        {
            $"addParents={Uri.EscapeDataString(newParentId)}",
            $"fields={Uri.EscapeDataString(DriveFileFields)}",
        };
        if (!string.IsNullOrEmpty(oldParentId) && !string.Equals(oldParentId, newParentId, StringComparison.Ordinal))
        {
            queryParts.Add($"removeParents={Uri.EscapeDataString(oldParentId)}");
        }
        var patchUrl = $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId)}?{string.Join("&", queryParts)}";

        var (appProperties, description) = BuildFileMetadataProperties(newKey, existing.Sha256, clearOversizedObjectKey: true);
        var patchMeta = new Dictionary<string, object?>
        {
            ["name"] = newFileName,
            ["appProperties"] = appProperties,
        };
        if (description is not null)
            patchMeta["description"] = description;
        var patchJson = JsonSerializer.Serialize(patchMeta);

        using var patchResp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(HttpMethod.Patch, patchUrl)
                {
                    Content = new StringContent(patchJson, Encoding.UTF8, "application/json"),
                };
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        patchResp.EnsureSuccessStatusCode();
        using var patchDoc = JsonDocument.Parse(await patchResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false));
        return ParseDriveDescriptor(newKey, patchDoc.RootElement, fallbackSha256: existing.Sha256, fallbackSize: existing.SizeBytes);
    }

    public async Task DeleteFileAsync(string objectKey, string? providerId = null, CancellationToken ct = default)
    {
        BlobObjectKey.Validate(objectKey);

        var fileId = NonEmpty(providerId);
        if (fileId is null)
        {
            var existing = await StatFileAsync(objectKey, null, ct).ConfigureAwait(false);
            fileId = NonEmpty(existing?.ProviderId);
            if (fileId is null)
                return;
        }

        using var resp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(HttpMethod.Delete, $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId)}");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        if (resp.StatusCode == HttpStatusCode.NotFound)
            return;
        resp.EnsureSuccessStatusCode();
    }

    private async Task<string?> FindFileIdByObjectKeyAsync(string objectKey, CancellationToken ct)
    {
        var descriptor = await StatFileAsync(objectKey, null, ct).ConfigureAwait(false);
        return descriptor?.ProviderId;
    }

    private async Task<string> UploadChunksAsync(
        string localFilePath,
        string sessionUri,
        string contentType,
        long totalBytes,
        CancellationToken ct)
    {
        var chunkSize = (int)Math.Min(ResumableUploadChunkBytes, totalBytes);
        var buffer = new byte[chunkSize];
        long offset = 0;
        int attempt = 0;

        await using var fs = new FileStream(localFilePath, FileMode.Open, FileAccess.Read, FileShare.Read, 81920, useAsync: true);
        while (offset < totalBytes)
        {
            if (fs.Position != offset)
                fs.Seek(offset, SeekOrigin.Begin);

            var toRead = (int)Math.Min(buffer.Length, totalBytes - offset);
            int bytesRead = 0;
            while (bytesRead < toRead)
            {
                var n = await fs.ReadAsync(buffer.AsMemory(bytesRead, toRead - bytesRead), ct).ConfigureAwait(false);
                if (n == 0) break;
                bytesRead += n;
            }
            if (bytesRead == 0)
                throw new EndOfStreamException($"Unexpected end of file while uploading {localFilePath}");

            var chunk = new byte[bytesRead];
            Buffer.BlockCopy(buffer, 0, chunk, 0, bytesRead);
            var start = offset;
            var end = offset + bytesRead - 1;

            HttpResponseMessage? resp = null;
            try
            {
                resp = await SendWithAuthRetryAsync(
                    token =>
                    {
                        var req = new HttpRequestMessage(HttpMethod.Put, sessionUri)
                        {
                            Content = new ByteArrayContent(chunk),
                        };
                        req.Content.Headers.ContentType = MediaTypeHeaderValue.Parse(contentType);
                        req.Content.Headers.TryAddWithoutValidation("Content-Range", $"bytes {start}-{end}/{totalBytes}");
                        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                        return req;
                    },
                    HttpCompletionOption.ResponseContentRead,
                    ct).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is HttpRequestException || (ex is TaskCanceledException && !ct.IsCancellationRequested))
            {
                var recovered = await RecoverUploadOffsetAsync(sessionUri, totalBytes, attempt, lastFailedStatus: null, lastRetryAfter: null, ct).ConfigureAwait(false);
                if (recovered.FinishedBody is not null)
                    return recovered.FinishedBody;

                attempt = recovered.Attempt;
                if (recovered.NextOffset > offset)
                {
                    offset = recovered.NextOffset;
                    attempt = 0;
                }
                else
                {
                    offset = recovered.NextOffset;
                    if (attempt >= MaxResumableUploadAttempts)
                        throw new InvalidOperationException("Google Drive resumable upload made no progress.");
                }
                continue;
            }

            using (resp)
            {
                if (resp.StatusCode is HttpStatusCode.OK or HttpStatusCode.Created)
                    return await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);

                if ((int)resp.StatusCode == 308)
                {
                    if (TryGetCommittedRangeNextOffset(resp, totalBytes, out var committedNext))
                    {
                        if (committedNext > offset)
                        {
                            offset = committedNext;
                            attempt = 0;
                        }
                        else
                        {
                            offset = committedNext;
                            attempt++;
                            if (attempt >= MaxResumableUploadAttempts)
                                throw new InvalidOperationException("Google Drive resumable upload made no progress.");
                        }
                        continue;
                    }

                    // HTTP 308 without a valid Range header: probe the session for the committed offset.
                    var probed = await ProbeAfterMissingRangeAsync(sessionUri, totalBytes, attempt, ct).ConfigureAwait(false);
                    if (probed.FinishedBody is not null)
                        return probed.FinishedBody;

                    attempt = probed.Attempt;
                    if (probed.NextOffset > offset)
                    {
                        offset = probed.NextOffset;
                        attempt = 0;
                    }
                    else
                    {
                        offset = probed.NextOffset;
                        attempt++;
                        if (attempt >= MaxResumableUploadAttempts)
                            throw new InvalidOperationException("Google Drive resumable upload made no progress.");
                        await _delayAsync(GetRetryDelay(attempt, retryAfter: null), ct).ConfigureAwait(false);
                    }
                    continue;
                }

                if (IsRetryableUploadStatus(resp.StatusCode))
                {
                    var recovered = await RecoverUploadOffsetAsync(
                        sessionUri,
                        totalBytes,
                        attempt,
                        resp.StatusCode,
                        resp.Headers.RetryAfter,
                        ct).ConfigureAwait(false);
                    if (recovered.FinishedBody is not null)
                        return recovered.FinishedBody;

                    attempt = recovered.Attempt;
                    if (recovered.NextOffset > offset)
                    {
                        offset = recovered.NextOffset;
                        attempt = 0;
                    }
                    else
                    {
                        offset = recovered.NextOffset;
                        if (attempt >= MaxResumableUploadAttempts)
                            throw new InvalidOperationException("Google Drive resumable upload made no progress.");
                    }
                    continue;
                }

                resp.EnsureSuccessStatusCode();
                return await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            }
        }

        // All bytes were committed via 308 Range responses; query final status for file metadata.
        using var tailResp = await SendUploadStatusProbeAsync(sessionUri, totalBytes, ct).ConfigureAwait(false);
        if (tailResp.StatusCode is HttpStatusCode.OK or HttpStatusCode.Created)
            return await tailResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);

        throw new InvalidOperationException("Google Drive resumable upload completed without final file metadata.");
    }

    private async Task<(string? FinishedBody, long NextOffset, int Attempt)> ProbeAfterMissingRangeAsync(
        string sessionUri,
        long totalBytes,
        int attempt,
        CancellationToken ct)
    {
        HttpResponseMessage? probeResp;
        try
        {
            probeResp = await SendUploadStatusProbeAsync(sessionUri, totalBytes, ct).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is HttpRequestException || (ex is TaskCanceledException && !ct.IsCancellationRequested))
        {
            return await RecoverUploadOffsetAsync(sessionUri, totalBytes, attempt, lastFailedStatus: null, lastRetryAfter: null, ct).ConfigureAwait(false);
        }

        using (probeResp)
        {
            if (probeResp.StatusCode is HttpStatusCode.OK or HttpStatusCode.Created)
                return (await probeResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false), totalBytes, attempt);

            if ((int)probeResp.StatusCode == 308)
            {
                var next = TryGetCommittedRangeNextOffset(probeResp, totalBytes, out var parsed) ? parsed : 0;
                return (null, next, attempt);
            }

            if (IsRetryableUploadStatus(probeResp.StatusCode))
            {
                return await RecoverUploadOffsetAsync(
                    sessionUri,
                    totalBytes,
                    attempt,
                    probeResp.StatusCode,
                    probeResp.Headers.RetryAfter,
                    ct).ConfigureAwait(false);
            }

            probeResp.EnsureSuccessStatusCode();
            return (await probeResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false), totalBytes, attempt);
        }
    }

    private async Task<(string? FinishedBody, long NextOffset, int Attempt)> RecoverUploadOffsetAsync(
        string sessionUri,
        long totalBytes,
        int attempt,
        HttpStatusCode? lastFailedStatus,
        RetryConditionHeaderValue? lastRetryAfter,
        CancellationToken ct)
    {
        var currentStatus = lastFailedStatus;
        var currentRetryAfter = lastRetryAfter;

        while (true)
        {
            attempt++;
            if (attempt > MaxResumableUploadAttempts)
            {
                if (currentStatus is not null)
                {
                    throw new HttpRequestException(
                        $"Google Drive resumable upload failed after {MaxResumableUploadAttempts} attempts (HTTP {(int)currentStatus.Value}).",
                        inner: null,
                        statusCode: currentStatus.Value);
                }
                throw new InvalidOperationException($"Google Drive resumable upload failed after {MaxResumableUploadAttempts} attempts.");
            }

            await _delayAsync(GetRetryDelay(attempt, currentRetryAfter), ct).ConfigureAwait(false);

            HttpResponseMessage? probeResp;
            try
            {
                probeResp = await SendUploadStatusProbeAsync(sessionUri, totalBytes, ct).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is HttpRequestException || (ex is TaskCanceledException && !ct.IsCancellationRequested))
            {
                currentStatus = null;
                currentRetryAfter = null;
                continue;
            }

            using (probeResp)
            {
                if (probeResp.StatusCode is HttpStatusCode.OK or HttpStatusCode.Created)
                    return (await probeResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false), totalBytes, attempt);

                if ((int)probeResp.StatusCode == 308)
                {
                    var next = TryGetCommittedRangeNextOffset(probeResp, totalBytes, out var parsed) ? parsed : 0;
                    return (null, next, attempt);
                }

                if (IsRetryableUploadStatus(probeResp.StatusCode))
                {
                    currentStatus = probeResp.StatusCode;
                    currentRetryAfter = probeResp.Headers.RetryAfter;
                    continue;
                }

                probeResp.EnsureSuccessStatusCode();
                return (await probeResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false), totalBytes, attempt);
            }
        }
    }

    private Task<HttpResponseMessage> SendUploadStatusProbeAsync(string sessionUri, long totalBytes, CancellationToken ct) =>
        SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(HttpMethod.Put, sessionUri)
                {
                    Content = new ByteArrayContent(Array.Empty<byte>()),
                };
                req.Content.Headers.TryAddWithoutValidation("Content-Range", $"bytes */{totalBytes}");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct);

    private static bool TryGetCommittedRangeNextOffset(HttpResponseMessage response, long totalBytes, out long nextOffset)
    {
        nextOffset = 0;
        if (!response.Headers.TryGetValues("Range", out var values))
            return false;

        foreach (var value in values)
        {
            if (TryParseRangeNextOffset(value, out var parsed))
            {
                nextOffset = Math.Clamp(parsed, 0, totalBytes);
                return true;
            }
        }
        return false;
    }

    internal static bool TryParseRangeNextOffset(string? rangeHeader, out long nextOffset)
    {
        nextOffset = 0;
        if (string.IsNullOrWhiteSpace(rangeHeader))
            return false;

        var trimmed = rangeHeader.Trim();
        string value;
        var equalsIdx = trimmed.IndexOf('=');
        if (equalsIdx >= 0)
        {
            value = trimmed[(equalsIdx + 1)..];
        }
        else if (trimmed.StartsWith("bytes ", StringComparison.OrdinalIgnoreCase))
        {
            value = trimmed["bytes ".Length..];
        }
        else
        {
            value = trimmed;
        }

        var commaIdx = value.IndexOf(',');
        var first = commaIdx >= 0 ? value[..commaIdx] : value;
        var bounds = first.Split('-');
        if (bounds.Length != 2)
            return false;

        var endText = bounds[1].Trim();
        if (string.IsNullOrEmpty(endText) || !long.TryParse(endText, out var end) || end < 0 || end == long.MaxValue)
            return false;

        nextOffset = end + 1;
        return true;
    }

    private static bool IsRetryableUploadStatus(HttpStatusCode statusCode) =>
        statusCode is HttpStatusCode.TooManyRequests
            or HttpStatusCode.InternalServerError
            or HttpStatusCode.BadGateway
            or HttpStatusCode.ServiceUnavailable
            or HttpStatusCode.GatewayTimeout;

    private static TimeSpan GetRetryDelay(int attempt, RetryConditionHeaderValue? retryAfter)
    {
        if (retryAfter?.Delta is TimeSpan delta && delta > TimeSpan.Zero)
            return delta;
        if (retryAfter?.Date is DateTimeOffset date)
        {
            var remaining = date - DateTimeOffset.UtcNow;
            if (remaining > TimeSpan.Zero)
                return remaining;
        }
        var shift = Math.Clamp(attempt - 1, 0, 5);
        return TimeSpan.FromSeconds(Math.Min(1 << shift, 32));
    }

    private async Task<string?> ResolveFolderSingleFlightAsync(
        string flightKey,
        Func<string?> tryGetCachedLocked,
        Func<CancellationToken, Task<string?>> resolveAsync,
        Action<string> storeResultLocked,
        CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();

        InFlightFolderResolution flight;
        bool isOwner = false;
        lock (_folderCacheLock)
        {
            var cached = tryGetCachedLocked();
            if (cached is not null)
                return cached;

            if (!_inFlightFolders.TryGetValue(flightKey, out flight!))
            {
                flight = new InFlightFolderResolution(_folderCacheGeneration, new CancellationTokenSource());
                _inFlightFolders[flightKey] = flight;
                isOwner = true;
            }

            flight.ActiveWaiters++;
        }

        if (isOwner)
        {
            _ = ExecuteFolderFlightAsync(flightKey, flight, resolveAsync, storeResultLocked);
        }

        try
        {
            return await flight.Completion.Task.WaitAsync(ct).ConfigureAwait(false);
        }
        finally
        {
            CancellationTokenSource? ctsToCancel = null;
            bool shouldDisposeCts = false;
            lock (_folderCacheLock)
            {
                flight.ActiveWaiters--;
                if (flight.ActiveWaiters == 0)
                {
                    if (flight.Completed)
                    {
                        shouldDisposeCts = true;
                    }
                    else
                    {
                        if (_inFlightFolders.TryGetValue(flightKey, out var current) && ReferenceEquals(current, flight))
                        {
                            _inFlightFolders.Remove(flightKey);
                        }
                        ctsToCancel = flight.Cts;
                    }
                }
            }

            if (ctsToCancel is not null)
            {
                try { ctsToCancel.Cancel(); } catch (ObjectDisposedException) { }
            }
            if (shouldDisposeCts)
            {
                flight.Cts.Dispose();
            }
        }
    }

    private async Task ExecuteFolderFlightAsync(
        string flightKey,
        InFlightFolderResolution flight,
        Func<CancellationToken, Task<string?>> resolveAsync,
        Action<string> storeResultLocked)
    {
        bool shouldDisposeCts = false;
        try
        {
            var resolved = await resolveAsync(flight.Cts.Token).ConfigureAwait(false);
            lock (_folderCacheLock)
            {
                if (resolved is not null && _folderCacheGeneration == flight.Generation)
                {
                    storeResultLocked(resolved);
                }
                flight.Completed = true;
                if (_inFlightFolders.TryGetValue(flightKey, out var current) && ReferenceEquals(current, flight))
                {
                    _inFlightFolders.Remove(flightKey);
                }
                shouldDisposeCts = flight.ActiveWaiters == 0;
            }
            flight.Completion.TrySetResult(resolved);
        }
        catch (OperationCanceledException oce)
        {
            lock (_folderCacheLock)
            {
                flight.Completed = true;
                if (_inFlightFolders.TryGetValue(flightKey, out var current) && ReferenceEquals(current, flight))
                {
                    _inFlightFolders.Remove(flightKey);
                }
                shouldDisposeCts = flight.ActiveWaiters == 0;
            }
            flight.Completion.TrySetCanceled(oce.CancellationToken);
        }
        catch (Exception ex)
        {
            lock (_folderCacheLock)
            {
                flight.Completed = true;
                if (_inFlightFolders.TryGetValue(flightKey, out var current) && ReferenceEquals(current, flight))
                {
                    _inFlightFolders.Remove(flightKey);
                }
                shouldDisposeCts = flight.ActiveWaiters == 0;
            }
            flight.Completion.TrySetException(ex);
            _ = flight.Completion.Task.Exception;
        }
        finally
        {
            if (shouldDisposeCts)
            {
                flight.Cts.Dispose();
            }
        }
    }

    private async Task<string> EnsureParentFolderAsync(string objectKey, CancellationToken ct)
    {
        var rootFolderId = await EnsureRootFolderAsync(ct).ConfigureAwait(false)
            ?? throw new InvalidOperationException("Unable to resolve Google Drive root folder.");

        var segments = objectKey.Split('/', StringSplitOptions.RemoveEmptyEntries);
        if (segments.Length <= 1)
            return rootFolderId;

        var parentId = rootFolderId;
        var walked = new List<string>(segments.Length - 1);
        for (int i = 0; i < segments.Length - 1; i++)
        {
            var part = segments[i];
            walked.Add(part);
            var relative = string.Join("/", walked);
            var currentParentId = parentId;

            var foundId = await ResolveFolderSingleFlightAsync(
                flightKey: relative,
                tryGetCachedLocked: () => _folderCache.TryGetValue(relative, out var cached) ? cached : null,
                resolveAsync: flightCt => FindOrCreateFolderSegmentAsync(part, currentParentId, flightCt),
                storeResultLocked: id => _folderCache[relative] = id,
                ct: ct).ConfigureAwait(false);

            parentId = foundId ?? throw new InvalidOperationException($"Failed to resolve Google Drive folder '{part}'.");
        }

        return parentId;
    }

    private async Task<string?> FindOrCreateFolderSegmentAsync(string part, string parentId, CancellationToken ct)
    {
        var folderQuery = $"name = '{EscapeDriveQueryLiteral(part)}' and mimeType = 'application/vnd.google-apps.folder' and '{EscapeDriveQueryLiteral(parentId)}' in parents and trashed = false";
        string? searchedId = null;
        using (var searchResp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(
                    HttpMethod.Get,
                    $"https://www.googleapis.com/drive/v3/files?q={Uri.EscapeDataString(folderQuery)}&fields=files(id)&pageSize=1&spaces=drive");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false))
        {
            searchResp.EnsureSuccessStatusCode();
            using var doc = JsonDocument.Parse(await searchResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false));
            if (doc.RootElement.TryGetProperty("files", out var files)
                && files.ValueKind == JsonValueKind.Array
                && files.GetArrayLength() > 0)
            {
                searchedId = NonEmpty(files[0].GetProperty("id").GetString());
            }
        }

        if (searchedId is null)
        {
            var createBody = JsonSerializer.Serialize(new
            {
                name = part,
                mimeType = "application/vnd.google-apps.folder",
                parents = new[] { parentId },
            });
            using var createResp = await SendWithAuthRetryAsync(
                token =>
                {
                    var req = new HttpRequestMessage(HttpMethod.Post, "https://www.googleapis.com/drive/v3/files?fields=id")
                    {
                        Content = new StringContent(createBody, Encoding.UTF8, "application/json"),
                    };
                    req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                    return req;
                },
                HttpCompletionOption.ResponseContentRead,
                ct).ConfigureAwait(false);

            createResp.EnsureSuccessStatusCode();
            using var doc = JsonDocument.Parse(await createResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false));
            searchedId = NonEmpty(doc.RootElement.GetProperty("id").GetString())
                ?? throw new InvalidOperationException($"Failed to create Google Drive folder '{part}'.");
        }

        return searchedId;
    }

    private async Task<HttpResponseMessage> SendWithAuthRetryAsync(
        Func<string, HttpRequestMessage> requestFactory,
        HttpCompletionOption completionOption,
        CancellationToken ct)
    {
        var token = await GetValidAccessTokenAsync(false, ct).ConfigureAwait(false);
        using var firstReq = requestFactory(token);
        var firstResp = await _http.SendAsync(firstReq, completionOption, ct).ConfigureAwait(false);
        if (firstResp.StatusCode != HttpStatusCode.Unauthorized)
            return firstResp;

        firstResp.Dispose();
        var refreshedToken = await GetValidAccessTokenAsync(true, ct).ConfigureAwait(false);
        using var retryReq = requestFactory(refreshedToken);
        return await _http.SendAsync(retryReq, completionOption, ct).ConfigureAwait(false);
    }

    private static bool IsTrashedDriveFile(JsonElement fileEl) =>
        fileEl.ValueKind == JsonValueKind.Object
        && fileEl.TryGetProperty("trashed", out var trashedEl)
        && trashedEl.ValueKind == JsonValueKind.True;

    private static BlobDescriptor ParseDriveDescriptor(
        string objectKey,
        JsonElement fileEl,
        string? fallbackSha256 = null,
        long? fallbackSize = null)
    {
        var id = fileEl.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String
            ? idEl.GetString()
            : null;
        long size = fallbackSize ?? 0;
        if (fileEl.TryGetProperty("size", out var sizeEl))
        {
            if (sizeEl.ValueKind == JsonValueKind.String && long.TryParse(sizeEl.GetString(), out var parsedSize))
                size = parsedSize;
            else if (sizeEl.ValueKind == JsonValueKind.Number && sizeEl.TryGetInt64(out var numSize))
                size = numSize;
        }
        var etag = fileEl.TryGetProperty("md5Checksum", out var md5El) && md5El.ValueKind == JsonValueKind.String
            ? md5El.GetString()
            : null;
        string? sha256 = fallbackSha256;
        if (string.IsNullOrEmpty(sha256)
            && fileEl.TryGetProperty("appProperties", out var propsEl)
            && propsEl.ValueKind == JsonValueKind.Object
            && propsEl.TryGetProperty(Sha256Property, out var shaEl)
            && shaEl.ValueKind == JsonValueKind.String)
        {
            sha256 = shaEl.GetString();
        }
        DateTimeOffset? modifiedAt = null;
        if (fileEl.TryGetProperty("modifiedTime", out var modEl)
            && modEl.ValueKind == JsonValueKind.String
            && DateTimeOffset.TryParse(modEl.GetString(), out var parsedMod))
        {
            modifiedAt = parsedMod;
        }

        return new BlobDescriptor(
            ObjectKey: objectKey,
            SizeBytes: size,
            Etag: etag,
            Sha256: sha256,
            ProviderId: id,
            ModifiedAt: modifiedAt);
    }

    internal static bool FitsAppProperty(string key, string value) =>
        Encoding.UTF8.GetByteCount(key) + Encoding.UTF8.GetByteCount(value) <= MaxAppPropertyBytes;

    internal static string ComputeObjectKeyHash(string objectKey) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(objectKey))).ToLowerInvariant();

    internal static string BuildAppPropertyQuery(string objectKey)
    {
        if (FitsAppProperty(ObjectKeyProperty, objectKey))
        {
            return $"appProperties has {{ key='{ObjectKeyProperty}' and value='{EscapeDriveQueryLiteral(objectKey)}' }} and trashed = false";
        }
        return $"appProperties has {{ key='{ObjectKeyHashProperty}' and value='{ComputeObjectKeyHash(objectKey)}' }} and trashed = false";
    }

    internal static (Dictionary<string, object?> AppProperties, string? Description) BuildFileMetadataProperties(
        string objectKey,
        string? sha256,
        bool clearOversizedObjectKey = false)
    {
        var props = new Dictionary<string, object?>
        {
            [ObjectKeyHashProperty] = ComputeObjectKeyHash(objectKey),
        };
        if (!string.IsNullOrWhiteSpace(sha256))
        {
            props[Sha256Property] = sha256.Trim().ToLowerInvariant();
        }
        var zoteroKey = ExtractZoteroKey(objectKey);
        if (zoteroKey is not null && FitsAppProperty(ZoteroKeyProperty, zoteroKey))
        {
            props[ZoteroKeyProperty] = zoteroKey;
        }
        if (FitsAppProperty(ObjectKeyProperty, objectKey))
        {
            props[ObjectKeyProperty] = objectKey;
            return (props, null);
        }
        if (clearOversizedObjectKey)
        {
            props[ObjectKeyProperty] = null;
        }
        return (props, objectKey);
    }

    private static string? ExtractZoteroKey(string objectKey)
    {
        var open = objectKey.LastIndexOf('[');
        var close = objectKey.LastIndexOf(']');
        if (open < 0 || close <= open + 1)
            return null;
        var candidate = objectKey[(open + 1)..close];
        if (candidate.Length != 8)
            return null;
        foreach (var ch in candidate)
        {
            if (!char.IsAsciiLetterUpper(ch) && !char.IsAsciiDigit(ch))
                return null;
        }
        return candidate;
    }

    internal static string EscapeDriveQueryLiteral(string value) =>
        value.Replace("\\", "\\\\").Replace("'", "\\'");

    internal static string BuildDriveFileQuery(string fileName, string? rootFolderId)
    {
        var escapedName = EscapeDriveQueryLiteral(fileName);
        var q = $"name = '{escapedName}' and trashed = false";
        var folderId = NonEmpty(rootFolderId);
        if (folderId is not null)
        {
            var escapedFolderId = EscapeDriveQueryLiteral(folderId);
            q = $"'{escapedFolderId}' in parents and {q}";
        }
        return q;
    }

    private Task<string?> EnsureRootFolderAsync(CancellationToken ct) =>
        ResolveFolderSingleFlightAsync(
            flightKey: RootFolderFlightKey,
            tryGetCachedLocked: () => NonEmpty(_credentials.Get(Service, AccRootFolderId)),
            resolveAsync: FindOrCreateRootFolderAsync,
            storeResultLocked: id => _credentials.Set(Service, AccRootFolderId, id),
            ct: ct);

    private async Task<string?> FindOrCreateRootFolderAsync(CancellationToken ct)
    {
        var q = $"mimeType = 'application/vnd.google-apps.folder' and name = '{RootFolderName}' and trashed = false";
        var searchUrl = $"https://www.googleapis.com/drive/v3/files?q={Uri.EscapeDataString(q)}&fields=files(id)&pageSize=1";
        using (var resp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(HttpMethod.Get, searchUrl);
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false))
        {
            if (!resp.IsSuccessStatusCode)
                return null;

            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false));
            if (doc.RootElement.TryGetProperty("files", out var files)
                && files.ValueKind == JsonValueKind.Array
                && files.GetArrayLength() > 0
                && files[0].TryGetProperty("id", out var existingIdEl)
                && existingIdEl.ValueKind == JsonValueKind.String)
            {
                var id = NonEmpty(existingIdEl.GetString());
                if (id is not null)
                    return id;
            }
        }

        var meta = JsonSerializer.Serialize(new
        {
            name = RootFolderName,
            mimeType = "application/vnd.google-apps.folder",
            appProperties = new { quillore_root = "1" },
        });
        using var createResp = await SendWithAuthRetryAsync(
            token =>
            {
                var req = new HttpRequestMessage(HttpMethod.Post, "https://www.googleapis.com/drive/v3/files?fields=id")
                {
                    Content = new StringContent(meta, Encoding.UTF8, "application/json"),
                };
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                return req;
            },
            HttpCompletionOption.ResponseContentRead,
            ct).ConfigureAwait(false);

        if (createResp.IsSuccessStatusCode)
        {
            using var doc = JsonDocument.Parse(await createResp.Content.ReadAsStringAsync(ct).ConfigureAwait(false));
            if (doc.RootElement.TryGetProperty("id", out var createdIdEl)
                && createdIdEl.ValueKind == JsonValueKind.String)
            {
                var id = NonEmpty(createdIdEl.GetString());
                if (id is not null)
                    return id;
            }
        }

        return null;
    }

    private (string clientId, string? clientSecret, string tokenEndpoint, bool isCustom) ResolveOAuth()
    {
        var storedId = (_credentials.Get(Service, AccClientId) ?? "").Trim();
        var storedSecret = (_credentials.Get(Service, AccClientSecret) ?? "").Trim();
        if (!string.IsNullOrEmpty(storedId) && storedId != BuiltInClientId)
            return (storedId, string.IsNullOrEmpty(storedSecret) ? null : storedSecret, GoogleTokenEndpoint, true);
        return (BuiltInClientId, null, TokenEndpointForBuiltInMode(), false);
    }

    private static int FindFreePort()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        listener.Stop();
        return port;
    }

    private static string Base64Url(byte[] bytes) =>
        Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    private static string? NonEmpty(string? value) =>
        string.IsNullOrWhiteSpace(value) ? null : value.Trim();

    private static string Mask(string value) =>
        value.Length <= 4 ? "••••" : "••••••••" + value[^4..];
}
