using System.Diagnostics;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;

namespace Quillore.Windows.Core;

/// <summary>
/// Google Drive OAuth 2.0 (PKCE loopback) + /auth/google JWT exchange + Drive PDF download client.
/// Reuses the exact built-in desktop OAuth client and stateless relay as macOS QuilloreCore.
/// </summary>
public sealed class GoogleDriveClient
{
    public const string Service = "com.nullskymc.quillore.gdrive";
    public const string BuiltInClientId = "337142059975-ci82cnocq9vj7b4knk4lebjnv4368l9v.apps.googleusercontent.com";
    public const string BrokerTokenEndpoint = "https://quillore.nullskymc.site/oauth/google/token";
    public const string GoogleTokenEndpoint = "https://oauth2.googleapis.com/token";
    public const string GoogleAuthEndpoint = "https://accounts.google.com/o/oauth2/v2/auth";
    public const string DriveFileScope = "https://www.googleapis.com/auth/drive.file";
    public const string RelayHost = "quillore.nullskymc.site";
    public const string RootFolderName = "QuilloreLibrary";

    private const string AccAccessToken = "accessToken";
    private const string AccRefreshToken = "refreshToken";
    private const string AccExpiresAt = "accessTokenExpiresAt";
    private const string AccRootFolderId = "rootFolderId";
    private const string AccClientId = "clientId";
    private const string AccClientSecret = "clientSecret";
    private const string AccEmail = "accountEmail";
    private const string AccName = "accountName";

    public const string UnauthorizedClientMessage =
        "SyncServer rejected this Google OAuth client (client_id_not_allowed). To sync, switch to Quillore's built-in Google sign-in, add your custom client ID to ALLOWED_GOOGLE_CLIENT_IDS on a self-hosted SyncServer, or configure a static sync token.";

    private readonly ICredentialStore _credentials;
    private readonly HttpClient _http;
    private readonly SemaphoreSlim _tokenLock = new(1, 1);
    private CancellationTokenSource? _loginCts;

    private string? _cachedSyncJwt;
    private string? _cachedSyncEndpoint;
    private DateTimeOffset _cachedSyncExpiry = DateTimeOffset.MinValue;

    public GoogleDriveClient(ICredentialStore credentials, HttpClient? httpClient = null)
    {
        _credentials = credentials;
        _http = httpClient ?? new HttpClient { Timeout = TimeSpan.FromMinutes(2) };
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

    private void ClearSessionOnly()
    {
        _credentials.Delete(Service, AccAccessToken);
        _credentials.Delete(Service, AccRefreshToken);
        _credentials.Delete(Service, AccExpiresAt);
        _credentials.Delete(Service, AccRootFolderId);
        _credentials.Delete(Service, AccEmail);
        _credentials.Delete(Service, AccName);
        _cachedSyncJwt = null;
        _cachedSyncEndpoint = null;
        _cachedSyncExpiry = DateTimeOffset.MinValue;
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
            listener.Prefixes.Add($"http://127.0.0.1:{port}/");
            listener.Start();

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

            Process.Start(new ProcessStartInfo(authUrl) { UseShellExecute = true });

            var ctxTask = listener.GetContextAsync();
            var completed = await Task.WhenAny(ctxTask, Task.Delay(Timeout.Infinite, cts.Token));
            if (completed != ctxTask)
                throw new OperationCanceledException("Google sign-in cancelled or timed out.");

            var ctx = await ctxTask;
            var query = ctx.Request.QueryString;
            var respHtml = "<html><body style='font-family:sans-serif;padding:40px;text-align:center'><h2>Quillore</h2><p>Authorization complete. You may close this tab.</p></body></html>";
            var respBytes = Encoding.UTF8.GetBytes(respHtml);
            ctx.Response.ContentType = "text/html; charset=utf-8";
            ctx.Response.ContentLength64 = respBytes.Length;
            await ctx.Response.OutputStream.WriteAsync(respBytes, cts.Token);
            ctx.Response.Close();
            listener.Stop();

            var err = query["error"];
            if (!string.IsNullOrEmpty(err))
                throw new InvalidOperationException($"Google authorization failed: {err}");
            if (query["state"] != state)
                throw new InvalidOperationException("OAuth state mismatch.");
            var code = query["code"];
            if (string.IsNullOrEmpty(code))
                throw new InvalidOperationException("Missing authorization code.");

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

            _cachedSyncJwt = null;
            await EnsureRootFolderAsync(accessToken, cts.Token);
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
            return newAccess;
        }
        finally
        {
            _tokenLock.Release();
        }
    }

    public async Task<string> ExchangeForSyncJwtAsync(string syncEndpoint, bool forceRefresh = false, CancellationToken ct = default)
    {
        var normalized = syncEndpoint.TrimEnd('/');
        if (!forceRefresh && _cachedSyncJwt is not null && _cachedSyncEndpoint == normalized && _cachedSyncExpiry > DateTimeOffset.UtcNow.AddSeconds(120))
            return _cachedSyncJwt;

        var googleToken = await GetValidAccessTokenAsync(forceRefresh, ct);
        var (status, body) = await PostAuthExchangeAsync(normalized, googleToken, ct);
        if (IsUnauthorizedClientError(status, body))
            throw new InvalidOperationException(UnauthorizedClientMessage);
        if (status == HttpStatusCode.Unauthorized && !forceRefresh)
        {
            googleToken = await GetValidAccessTokenAsync(true, ct);
            (status, body) = await PostAuthExchangeAsync(normalized, googleToken, ct);
            if (IsUnauthorizedClientError(status, body))
                throw new InvalidOperationException(UnauthorizedClientMessage);
        }
        if ((int)status < 200 || (int)status > 299)
            throw new InvalidOperationException($"Google OAuth sync login failed (HTTP {(int)status}): {body}");

        using var doc = JsonDocument.Parse(body);
        var jwt = doc.RootElement.GetProperty("token").GetString() ?? "";
        var ttl = doc.RootElement.TryGetProperty("expiresIn", out var ex) ? Math.Max(60, ex.GetInt32()) : 3600;
        _cachedSyncJwt = jwt;
        _cachedSyncEndpoint = normalized;
        _cachedSyncExpiry = DateTimeOffset.UtcNow.AddSeconds(ttl);
        return jwt;
    }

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
        var token = await GetValidAccessTokenAsync(false, ct);
        var fileId = providerId;
        if (string.IsNullOrEmpty(fileId) && !string.IsNullOrEmpty(objectKey))
            fileId = await FindFileIdByObjectKeyAsync(token, objectKey, ct);
        if (string.IsNullOrEmpty(fileId))
            throw new FileNotFoundException($"Google Drive file not found: {objectKey ?? providerId}");

        using var req = new HttpRequestMessage(HttpMethod.Get, $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId)}?alt=media");
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        using var resp = await _http.SendAsync(req, ct);
        if (resp.StatusCode == HttpStatusCode.Unauthorized)
        {
            token = await GetValidAccessTokenAsync(true, ct);
            using var retry = new HttpRequestMessage(HttpMethod.Get, $"https://www.googleapis.com/drive/v3/files/{Uri.EscapeDataString(fileId)}?alt=media");
            retry.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var retryResp = await _http.SendAsync(retry, ct);
            retryResp.EnsureSuccessStatusCode();
            return await retryResp.Content.ReadAsByteArrayAsync(ct);
        }
        resp.EnsureSuccessStatusCode();
        return await resp.Content.ReadAsByteArrayAsync(ct);
    }

    private async Task<string?> FindFileIdByObjectKeyAsync(string token, string objectKey, CancellationToken ct)
    {
        var name = Path.GetFileName(objectKey);
        var escaped = name.Replace("'", "\\'");
        var q = $"name = '{escaped}' and trashed = false";
        using var req = new HttpRequestMessage(HttpMethod.Get, $"https://www.googleapis.com/drive/v3/files?q={Uri.EscapeDataString(q)}&fields=files(id,name)&pageSize=5");
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        using var resp = await _http.SendAsync(req, ct);
        if (!resp.IsSuccessStatusCode) return null;
        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
        if (!doc.RootElement.TryGetProperty("files", out var files) || files.GetArrayLength() == 0) return null;
        return files[0].GetProperty("id").GetString();
    }

    private async Task EnsureRootFolderAsync(string accessToken, CancellationToken ct)
    {
        var q = $"mimeType = 'application/vnd.google-apps.folder' and name = '{RootFolderName}' and trashed = false";
        using (var req = new HttpRequestMessage(HttpMethod.Get, $"https://www.googleapis.com/drive/v3/files?q={Uri.EscapeDataString(q)}&fields=files(id)&pageSize=1"))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken);
            using var resp = await _http.SendAsync(req, ct);
            if (resp.IsSuccessStatusCode)
            {
                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync(ct));
                if (doc.RootElement.TryGetProperty("files", out var files) && files.GetArrayLength() > 0)
                {
                    var id = files[0].GetProperty("id").GetString();
                    if (!string.IsNullOrEmpty(id))
                    {
                        _credentials.Set(Service, AccRootFolderId, id);
                        return;
                    }
                }
            }
        }

        var meta = JsonSerializer.Serialize(new
        {
            name = RootFolderName,
            mimeType = "application/vnd.google-apps.folder",
            appProperties = new { quillore_root = "1" },
        });
        using var createReq = new HttpRequestMessage(HttpMethod.Post, "https://www.googleapis.com/drive/v3/files?fields=id")
        {
            Content = new StringContent(meta, Encoding.UTF8, "application/json"),
        };
        createReq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken);
        using var createResp = await _http.SendAsync(createReq, ct);
        if (createResp.IsSuccessStatusCode)
        {
            using var doc = JsonDocument.Parse(await createResp.Content.ReadAsStringAsync(ct));
            var id = doc.RootElement.GetProperty("id").GetString();
            if (!string.IsNullOrEmpty(id)) _credentials.Set(Service, AccRootFolderId, id);
        }
    }

    private (string clientId, string? clientSecret, string tokenEndpoint, bool isCustom) ResolveOAuth()
    {
        var storedId = (_credentials.Get(Service, AccClientId) ?? "").Trim();
        var storedSecret = (_credentials.Get(Service, AccClientSecret) ?? "").Trim();
        if (!string.IsNullOrEmpty(storedId) && storedId != BuiltInClientId)
            return (storedId, string.IsNullOrEmpty(storedSecret) ? null : storedSecret, GoogleTokenEndpoint, true);
        return (BuiltInClientId, null, BrokerTokenEndpoint, false);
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
