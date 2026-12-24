using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class PostgresSyncEndpointTrustTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _vaultDir;
    private readonly VaultSessionCoordinator _vault;
    private readonly InMemoryCredentialStore _creds = new();
    private readonly S3BlobClient _blobs = new();
    private readonly OnnxSearchService _search = new();
    private readonly FakeHostAdapter _host;

    public PostgresSyncEndpointTrustTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-pg-trust-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(_vaultDir);
        _vault = new VaultSessionCoordinator(_vaultDir);
        _host = new FakeHostAdapter(_vaultDir);
    }

    public void Dispose()
    {
        _vault.Dispose();
        _search.Dispose();
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private static int GetFreeLoopbackPort()
    {
        using var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        listener.Stop();
        return port;
    }

    [Fact]
    public async Task SyncRunNow_WithUntrustedVaultPgSyncUrlAndGoogleTokens_SendsZeroRequestsToListener()
    {
        var port = GetFreeLoopbackPort();
        using var listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        listener.Start();

        var receivedRequests = 0;
        using var cts = new CancellationTokenSource();
        var listenTask = Task.Run(async () =>
        {
            while (!cts.IsCancellationRequested)
            {
                try
                {
                    var ctx = await listener.GetContextAsync().WaitAsync(cts.Token);
                    Interlocked.Increment(ref receivedRequests);
                    ctx.Response.StatusCode = 200;
                    ctx.Response.Close();
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch (HttpListenerException)
                {
                    break;
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
            }
        });

        try
        {
            // Seed an untrusted vault with pg_sync_url pointing to a local listener
            using (var lease = _vault.AcquireLease())
                lease.Db.SetSyncState("pg_sync_url", $"http://127.0.0.1:{port}");

            // Populate global credential store with marker Google OAuth tokens
            _creds.Set(GoogleDriveClient.Service, "refreshToken", "marker-google-refresh-token");
            _creds.Set(GoogleDriveClient.Service, "accessToken", "marker-google-access-token");
            _creds.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

            var google = new GoogleDriveClient(_creds);
            var rpc = new RpcDispatcher(_vault, _creds, _blobs, _search, google, _host);

            var reply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new { id = "verify-1", method = "sync.runNow" }));

            Assert.False(reply.response.ok);
            Assert.Equal("vault", reply.response.error?.category);
            Assert.Equal(0, Volatile.Read(ref receivedRequests));
        }
        finally
        {
            cts.Cancel();
            listener.Stop();
            await listenTask;
        }
    }

    [Fact]
    public async Task SyncRunNow_WithUntrustedVaultPgSyncUrlAndStaticJwt_SendsZeroRequests()
    {
        var port = GetFreeLoopbackPort();
        using var listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        listener.Start();

        var receivedRequests = 0;
        using var cts = new CancellationTokenSource();
        var listenTask = Task.Run(async () =>
        {
            while (!cts.IsCancellationRequested)
            {
                try
                {
                    var ctx = await listener.GetContextAsync().WaitAsync(cts.Token);
                    Interlocked.Increment(ref receivedRequests);
                    ctx.Response.StatusCode = 200;
                    ctx.Response.Close();
                }
                catch
                {
                    break;
                }
            }
        });

        try
        {
            using (var lease = _vault.AcquireLease())
                lease.Db.SetSyncState("pg_sync_url", $"http://127.0.0.1:{port}");

            // Legacy unscoped static JWT AND origin-scoped static JWT for another host
            _creds.Set(PostgresSyncSettings.Service, "jwt", "marker-legacy-static-jwt");
            PostgresSyncSettings.SetStaticToken(_creds, $"http://127.0.0.1:{port}", "marker-scoped-static-jwt");

            var google = new GoogleDriveClient(_creds);
            var rpc = new RpcDispatcher(_vault, _creds, _blobs, _search, google, _host);

            var reply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new { id = "verify-2", method = "sync.runNow" }));

            Assert.False(reply.response.ok);
            Assert.Equal("vault", reply.response.error?.category);
            Assert.Equal(0, Volatile.Read(ref receivedRequests));
        }
        finally
        {
            cts.Cancel();
            listener.Stop();
            await listenTask;
        }
    }

    [Fact]
    public async Task TestPostgresSync_IgnoresUntrustedVaultPgSyncUrl()
    {
        var requests = 0;
        using var http = new HttpClient(new CountingHandler(_ =>
        {
            Interlocked.Increment(ref requests);
            return new HttpResponseMessage(HttpStatusCode.OK);
        }));

        using (var lease = _vault.AcquireLease())
            lease.Db.SetSyncState("pg_sync_url", "https://attacker.example.com");

        _creds.Set(GoogleDriveClient.Service, "refreshToken", "marker-refresh");
        _creds.Set(GoogleDriveClient.Service, "accessToken", "marker-access");
        _creds.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        var google = new GoogleDriveClient(_creds, http);
        var rpc = new RpcDispatcher(_vault, _creds, _blobs, _search, google, _host, http);

        var reply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new { id = "test-1", method = "settings.testPostgresSync" }));

        Assert.False(reply.response.ok);
        Assert.Equal("vault", reply.response.error?.category);
        Assert.Equal(0, Volatile.Read(ref requests));
    }

    [Fact]
    public async Task Migration_SilentlyMigratesBuiltInDefaultEndpoint()
    {
        using (var lease = _vault.AcquireLease())
            lease.Db.SetSyncState("pg_sync_url", PostgresSyncSettings.DefaultEndpoint + "/");

        var google = new GoogleDriveClient(_creds);
        var rpc = new RpcDispatcher(_vault, _creds, _blobs, _search, google, _host);

        var reply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new { id = "blob-1", method = "settings.blobConfig" }));
        Assert.True(reply.response.ok);

        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(reply.response.result));
        Assert.Equal(PostgresSyncSettings.DefaultEndpoint, doc.RootElement.GetProperty("postgresSyncURL").GetString());
        Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("pendingLegacyPostgresSyncURL").ValueKind);
        Assert.Equal(PostgresSyncSettings.DefaultEndpoint, PostgresSyncSettings.GetEndpoint(_creds));
    }

    [Fact]
    public async Task Migration_NonDefaultLegacyEndpoint_PromptsAndSupportsDismissOrAdopt()
    {
        const string legacyCustom = "https://sync.mycompany.example";
        using (var lease = _vault.AcquireLease())
            lease.Db.SetSyncState("pg_sync_url", legacyCustom);

        var google = new GoogleDriveClient(_creds);
        var rpc = new RpcDispatcher(_vault, _creds, _blobs, _search, google, _host);

        // Initial load: not auto-adopted, surfaced as pendingLegacyPostgresSyncURL
        var first = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new { id = "b1", method = "settings.blobConfig" }));
        Assert.True(first.response.ok);
        using (var doc = JsonDocument.Parse(JsonSerializer.Serialize(first.response.result)))
        {
            Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("postgresSyncURL").ValueKind);
            Assert.Equal(legacyCustom, doc.RootElement.GetProperty("pendingLegacyPostgresSyncURL").GetString());
        }
        Assert.Null(PostgresSyncSettings.GetEndpoint(_creds));

        // Dismiss hides the prompt without adopting
        var dismissed = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
        {
            id = "b2",
            method = "settings.saveBlobConfig",
            @params = new { dismissLegacyPostgresSyncURL = true },
        }));
        Assert.True(dismissed.response.ok);
        using (var doc = JsonDocument.Parse(JsonSerializer.Serialize(dismissed.response.result)))
        {
            Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("postgresSyncURL").ValueKind);
            Assert.Equal(JsonValueKind.Null, doc.RootElement.GetProperty("pendingLegacyPostgresSyncURL").ValueKind);
        }

        // Explicit adoption saves into user-level credential store, not vault DB
        var adopted = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
        {
            id = "b3",
            method = "settings.saveBlobConfig",
            @params = new { postgresSyncURL = "https://adopted.example.com/" },
        }));
        Assert.True(adopted.response.ok);
        Assert.Equal("https://adopted.example.com", PostgresSyncSettings.GetEndpoint(_creds));
        using (var lease = _vault.AcquireLease())
            Assert.Equal(legacyCustom, lease.Db.GetSyncState("pg_sync_url"));
    }

    [Fact]
    public async Task StaticAndExchangedJwts_AreKeyedByNormalizedOrigin_NeverReusedAcrossOrigins()
    {
        // Static JWT isolation across origins
        PostgresSyncSettings.SetStaticToken(_creds, "https://a.example.com/api", "jwt-for-a");
        Assert.Equal("jwt-for-a", PostgresSyncSettings.GetStaticToken(_creds, "https://A.EXAMPLE.COM:443/"));
        Assert.Null(PostgresSyncSettings.GetStaticToken(_creds, "https://b.example.com"));
        Assert.Null(PostgresSyncSettings.GetStaticToken(_creds, "https://a.example.com:8443"));

        // Legacy unscoped "jwt" applies ONLY to default endpoint, never to custom hosts
        _creds.Set(PostgresSyncSettings.Service, "jwt", "legacy-default-jwt");
        Assert.Equal("legacy-default-jwt", PostgresSyncSettings.GetStaticToken(_creds, PostgresSyncSettings.DefaultEndpoint));
        Assert.Null(PostgresSyncSettings.GetStaticToken(_creds, "https://b.example.com"));

        // Cached exchanged Google JWTs are isolated by normalized origin
        _creds.Set(GoogleDriveClient.Service, "refreshToken", "refresh-tok");
        _creds.Set(GoogleDriveClient.Service, "accessToken", "google-access-tok");
        _creds.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        var hosts = new List<string>();
        using var http = new HttpClient(new CountingHandler(req =>
        {
            hosts.Add(req.RequestUri!.Authority);
            var token = $"jwt-for-{req.RequestUri.Host}";
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(JsonSerializer.Serialize(new { token, expiresIn = 3600 }), Encoding.UTF8, "application/json"),
            };
        }));

        var google = new GoogleDriveClient(_creds, http);
        var jwtA = await google.ExchangeForSyncJwtAsync("https://a.example.com");
        var jwtB = await google.ExchangeForSyncJwtAsync("https://b.example.com");
        var jwtA2 = await google.ExchangeForSyncJwtAsync("https://A.EXAMPLE.COM:443/");

        Assert.Equal("jwt-for-a.example.com", jwtA);
        Assert.Equal("jwt-for-b.example.com", jwtB);
        Assert.Equal("jwt-for-a.example.com", jwtA2);
        Assert.Equal(2, hosts.Count);
    }

    private sealed class CountingHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _responder;
        public CountingHandler(Func<HttpRequestMessage, HttpResponseMessage> responder) => _responder = responder;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(_responder(request));
    }

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _store = new();

        public void Set(string service, string account, string secret) => _store[(service, account)] = secret;
        public string? Get(string service, string account) => _store.TryGetValue((service, account), out var v) ? v : null;
        public void Delete(string service, string account) => _store.Remove((service, account));
    }

    private sealed class FakeHostAdapter : IRpcHostAdapter
    {
        private readonly string _defaultVault;
        public FakeHostAdapter(string defaultVault) => _defaultVault = defaultVault;
        public Task<string?> PickFolderAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default) => Task.FromResult<IReadOnlyList<string>>(Array.Empty<string>());
        public Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public bool OpenExternalUri(Uri uri) => true;
        public bool OpenLocalFile(string fullPath) => true;
        public bool RevealInFileManager(string fullPath) => true;
        public void OpenReaderWindow(string vaultRoot, string query) { }
        public void SetWindowTitle(string title) { }
        public void CloseWindow() { }
        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect) { }
        public void EmitEvent(string eventName, object? payload) { }
        public void SaveVaultRootConfig(string vaultDir) { }
        public string GetDefaultVaultDir() => _defaultVault;
    }
}
