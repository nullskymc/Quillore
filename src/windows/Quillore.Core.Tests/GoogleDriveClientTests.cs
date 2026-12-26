using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Web;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class GoogleDriveClientTests : IDisposable
{
    private readonly string _tempDir;

    public GoogleDriveClientTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "quillore-gdrive-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly object _lock = new();
        private readonly Dictionary<(string Service, string Account), string> _items = new();
        private readonly List<(string Service, string Account)> _deletedKeys = new();

        public IReadOnlyList<(string Service, string Account)> DeletedKeys
        {
            get
            {
                lock (_lock)
                    return _deletedKeys.ToList();
            }
        }

        public void Set(string service, string account, string secret)
        {
            lock (_lock)
                _items[(service, account)] = secret;
        }

        public string? Get(string service, string account)
        {
            lock (_lock)
                return _items.TryGetValue((service, account), out var val) ? val : null;
        }

        public void Delete(string service, string account)
        {
            lock (_lock)
            {
                _deletedKeys.Add((service, account));
                _items.Remove((service, account));
            }
        }
    }

    private DpapiCredentialStore CreateStore()
    {
        var path = Path.Combine(_tempDir, "creds-" + Guid.NewGuid().ToString("N") + ".dpapi.json");
        return new DpapiCredentialStore(
            path,
            protect: static (plain, entropy) =>
            {
                var tag = SHA256.HashData(entropy ?? Array.Empty<byte>());
                var output = new byte[tag.Length + plain.Length];
                Buffer.BlockCopy(tag, 0, output, 0, tag.Length);
                for (var i = 0; i < plain.Length; i++)
                    output[tag.Length + i] = (byte)(plain[i] ^ tag[i % tag.Length]);
                return output;
            },
            unprotect: static (cipher, entropy) =>
            {
                var tag = SHA256.HashData(entropy ?? Array.Empty<byte>());
                if (cipher.Length < tag.Length || !CryptographicOperations.FixedTimeEquals(cipher.AsSpan(0, tag.Length), tag))
                    throw new CryptographicException("Entropy mismatch");
                var plain = new byte[cipher.Length - tag.Length];
                for (var i = 0; i < plain.Length; i++)
                    plain[i] = (byte)(cipher[tag.Length + i] ^ tag[i % tag.Length]);
                return plain;
            });
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _handler;

        public StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> handler)
            : this((req, _) => Task.FromResult(handler(req)))
        {
        }

        public StubHttpMessageHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        {
            _handler = handler;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
            => _handler(request, cancellationToken);
    }

    private static InMemoryCredentialStore CreateSignedInStore()
    {
        var store = new InMemoryCredentialStore();
        store.Set(GoogleDriveClient.Service, "accessToken", "ya29.initial-access-token");
        store.Set(GoogleDriveClient.Service, "refreshToken", "1//refresh-token");
        store.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());
        return store;
    }

    [Theory]
    [InlineData(HttpStatusCode.Forbidden)]
    [InlineData(HttpStatusCode.Unauthorized)]
    public async Task ExchangeForSyncJwtAsync_SkipsRefreshAndRetry_OnUnauthorizedClient(HttpStatusCode statusCode)
    {
        var store = CreateSignedInStore();
        int authExchangeCalls = 0;
        int tokenRefreshCalls = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/auth/google"))
            {
                authExchangeCalls++;
                return new HttpResponseMessage(statusCode)
                {
                    Content = new StringContent("{\"error\":\"client_id_not_allowed\"}", Encoding.UTF8, "application/json"),
                };
            }
            tokenRefreshCalls++;
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("{\"access_token\":\"ya29.refreshed\",\"expires_in\":3600}", Encoding.UTF8, "application/json"),
            };
        }));

        var client = new GoogleDriveClient(store, http);
        var ex = await Assert.ThrowsAsync<InvalidOperationException>(
            () => client.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site"));

        Assert.Equal(GoogleDriveClient.UnauthorizedClientMessage, ex.Message);
        Assert.Contains("built-in", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("ALLOWED_GOOGLE_CLIENT_IDS", ex.Message, StringComparison.Ordinal);
        Assert.Contains("static sync token", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(1, authExchangeCalls);
        Assert.Equal(0, tokenRefreshCalls);
    }

    [Fact]
    public async Task ExchangeForSyncJwtAsync_RefreshesAndRetriesOnce_OnExpiredToken401()
    {
        var store = CreateSignedInStore();
        int authExchangeCalls = 0;
        int tokenRefreshCalls = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/auth/google"))
            {
                authExchangeCalls++;
                if (authExchangeCalls == 1)
                {
                    return new HttpResponseMessage(HttpStatusCode.Unauthorized)
                    {
                        Content = new StringContent("{\"error\":\"expired_google_token\"}", Encoding.UTF8, "application/json"),
                    };
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new { token = "minted-jwt", expiresIn = 3600 }), Encoding.UTF8, "application/json"),
                };
            }

            tokenRefreshCalls++;
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("{\"access_token\":\"ya29.refreshed\",\"expires_in\":3600}", Encoding.UTF8, "application/json"),
            };
        }));

        var client = new GoogleDriveClient(store, http);
        var jwt = await client.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site");

        Assert.Equal("minted-jwt", jwt);
        Assert.Equal(2, authExchangeCalls);
        Assert.Equal(1, tokenRefreshCalls);
    }

    [Theory]
    [InlineData("http://sync.example.com")]
    [InlineData("http://sync.example.com:8443/api")]
    [InlineData("http://127.0.0.1.evil.invalid")]
    [InlineData("http://localhost.evil.invalid")]
    [InlineData("ftp://sync.example.com")]
    [InlineData("file:///C:/temp/sync")]
    [InlineData("https://user:pass@sync.example.com")]
    [InlineData("not-a-url")]
    [InlineData("")]
    [InlineData("   ")]
    public async Task ExchangeForSyncJwtAsync_RejectsNonHttpsOrInvalidRemoteEndpoints(string endpoint)
    {
        var store = CreateStore();
        store.Set(GoogleDriveClient.Service, "accessToken", "valid-google-token");
        store.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        var requestSent = false;
        using var http = new HttpClient(new StubHttpMessageHandler((_, _) =>
        {
            requestSent = true;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
        }));

        var client = new GoogleDriveClient(store, http);
        await Assert.ThrowsAsync<ArgumentException>(() => client.ExchangeForSyncJwtAsync(endpoint));
        Assert.False(requestSent);
    }

    [Theory]
    [InlineData("https://sync.example.com")]
    [InlineData("https://sync.example.com/")]
    [InlineData("http://localhost:8787")]
    [InlineData("http://127.0.0.1:8787/")]
    public async Task ExchangeForSyncJwtAsync_AllowsHttpsAndLoopbackHttp(string endpoint)
    {
        var store = CreateStore();
        store.Set(GoogleDriveClient.Service, "accessToken", "valid-google-token");
        store.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            Assert.EndsWith("/auth/google", req.RequestUri!.AbsolutePath);
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("""{"token":"sync-jwt-123","expiresIn":3600}""", Encoding.UTF8, "application/json"),
            });
        }));

        var client = new GoogleDriveClient(store, http);
        var jwt = await client.ExchangeForSyncJwtAsync(endpoint);
        Assert.Equal("sync-jwt-123", jwt);
    }

    [Fact]
    public async Task ExchangeForSyncJwtAsync_SerializesConcurrentCacheReadsAndWritesUnderTokenLock()
    {
        var store = CreateStore();
        store.Set(GoogleDriveClient.Service, "accessToken", "valid-google-token");
        store.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        var exchangeCount = 0;
        var inFlight = 0;
        var maxConcurrent = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(async (_, ct) =>
        {
            var current = Interlocked.Increment(ref inFlight);
            int observedMax;
            do
            {
                observedMax = maxConcurrent;
                if (current <= observedMax) break;
            } while (Interlocked.CompareExchange(ref maxConcurrent, current, observedMax) != observedMax);

            try
            {
                Interlocked.Increment(ref exchangeCount);
                await Task.Delay(50, ct);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"token":"shared-jwt","expiresIn":3600}""", Encoding.UTF8, "application/json"),
                };
            }
            finally
            {
                Interlocked.Decrement(ref inFlight);
            }
        }));

        var client = new GoogleDriveClient(store, http);
        var tasks = Enumerable.Range(0, 8)
            .Select(_ => client.ExchangeForSyncJwtAsync("https://sync.example.com"))
            .ToArray();

        var results = await Task.WhenAll(tasks);
        Assert.All(results, jwt => Assert.Equal("shared-jwt", jwt));
        Assert.Equal(1, exchangeCount);
        Assert.Equal(1, maxConcurrent);
    }

    [Fact]
    public async Task LoginAsync_IgnoresFaviconAndStrayPaths_AndSucceedsOnValidCallback()
    {
        var store = CreateStore();
        var authUrlTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);

        using var stubHttp = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsoluteUri == GoogleDriveClient.BrokerTokenEndpoint)
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"access_token":"acc-1","refresh_token":"ref-1","expires_in":3600}""",
                        Encoding.UTF8,
                        "application/json"),
                });
            }

            if (req.RequestUri.AbsoluteUri.StartsWith("https://www.googleapis.com/drive/v3/files", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[{"id":"root-folder-42"}]}""", Encoding.UTF8, "application/json"),
                });
            }

            if (req.RequestUri.AbsoluteUri.StartsWith("https://www.googleapis.com/drive/v3/about", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"user":{"emailAddress":"user@example.com","displayName":"Test User"}}""", Encoding.UTF8, "application/json"),
                });
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, stubHttp, url => authUrlTcs.TrySetResult(url));
        var loginTask = client.LoginAsync();

        var authUrl = await authUrlTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var authParams = HttpUtility.ParseQueryString(new Uri(authUrl).Query);
        var redirectUri = new Uri(authParams["redirect_uri"]!);
        var state = authParams["state"]!;
        var baseUrl = $"http://127.0.0.1:{redirectUri.Port}";

        using var browserHttp = new HttpClient();

        // 1. Stray /favicon.ico request must NOT abort login.
        using (var favResp = await browserHttp.GetAsync($"{baseUrl}/favicon.ico"))
        {
            Assert.False(favResp.IsSuccessStatusCode);
        }
        Assert.False(loginTask.IsCompleted);

        // 2. Stray sub-path under /callback/ must return 404 and NOT abort login.
        using (var subFavResp = await browserHttp.GetAsync($"{baseUrl}/callback/favicon.ico"))
        {
            Assert.Equal(HttpStatusCode.NotFound, subFavResp.StatusCode);
        }
        Assert.False(loginTask.IsCompleted);

        // 3. Valid /callback request must return 200 success page and complete login.
        using var cbResp = await browserHttp.GetAsync($"{baseUrl}/callback?state={Uri.EscapeDataString(state)}&code=valid-auth-code");
        var cbHtml = await cbResp.Content.ReadAsStringAsync();
        Assert.Equal(HttpStatusCode.OK, cbResp.StatusCode);
        Assert.Contains("Authorization complete", cbHtml);

        await loginTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.True(client.HasRefreshToken);
        Assert.Equal("root-folder-42", store.Get(GoogleDriveClient.Service, "rootFolderId"));
    }

    [Fact]
    public async Task LoginAsync_ReturnsErrorPageAndThrows_WhenStateMismatches()
    {
        var store = CreateStore();
        var authUrlTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);

        using var stubHttp = new HttpClient(new StubHttpMessageHandler((_, _) =>
            throw new InvalidOperationException("Token exchange must not be called on state mismatch.")));

        var client = new GoogleDriveClient(store, stubHttp, url => authUrlTcs.TrySetResult(url));
        var loginTask = client.LoginAsync();

        var authUrl = await authUrlTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var authParams = HttpUtility.ParseQueryString(new Uri(authUrl).Query);
        var redirectUri = new Uri(authParams["redirect_uri"]!);

        using var browserHttp = new HttpClient();
        using var cbResp = await browserHttp.GetAsync($"{redirectUri}?state=wrong-state&code=some-code");
        var cbHtml = await cbResp.Content.ReadAsStringAsync();

        Assert.Equal(HttpStatusCode.BadRequest, cbResp.StatusCode);
        Assert.Contains("Authorization failed", cbHtml);
        Assert.DoesNotContain("Authorization complete", cbHtml);

        var ex = await Assert.ThrowsAsync<InvalidOperationException>(() => loginTask.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Contains("state mismatch", ex.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task LoginAsync_ReturnsErrorPageAndThrows_WhenOAuthErrorIsReturned()
    {
        var store = CreateStore();
        var authUrlTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);

        using var stubHttp = new HttpClient(new StubHttpMessageHandler((_, _) =>
            throw new InvalidOperationException("Token exchange must not be called on OAuth error.")));

        var client = new GoogleDriveClient(store, stubHttp, url => authUrlTcs.TrySetResult(url));
        var loginTask = client.LoginAsync();

        var authUrl = await authUrlTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var authParams = HttpUtility.ParseQueryString(new Uri(authUrl).Query);
        var redirectUri = new Uri(authParams["redirect_uri"]!);
        var state = authParams["state"]!;

        using var browserHttp = new HttpClient();
        using var cbResp = await browserHttp.GetAsync($"{redirectUri}?error=access_denied&state={Uri.EscapeDataString(state)}");
        var cbHtml = await cbResp.Content.ReadAsStringAsync();

        Assert.Equal(HttpStatusCode.BadRequest, cbResp.StatusCode);
        Assert.Contains("Authorization failed", cbHtml);
        Assert.Contains("access_denied", cbHtml);
        Assert.DoesNotContain("Authorization complete", cbHtml);

        var ex = await Assert.ThrowsAsync<InvalidOperationException>(() => loginTask.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Contains("access_denied", ex.Message);
    }

    [Fact]
    public async Task LoginAsync_ReturnsErrorPageAndThrows_WhenCodeIsMissing()
    {
        var store = CreateStore();
        var authUrlTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);

        using var stubHttp = new HttpClient(new StubHttpMessageHandler((_, _) =>
            throw new InvalidOperationException("Token exchange must not be called when code is missing.")));

        var client = new GoogleDriveClient(store, stubHttp, url => authUrlTcs.TrySetResult(url));
        var loginTask = client.LoginAsync();

        var authUrl = await authUrlTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var authParams = HttpUtility.ParseQueryString(new Uri(authUrl).Query);
        var redirectUri = new Uri(authParams["redirect_uri"]!);
        var state = authParams["state"]!;

        using var browserHttp = new HttpClient();
        using var cbResp = await browserHttp.GetAsync($"{redirectUri}?state={Uri.EscapeDataString(state)}");
        var cbHtml = await cbResp.Content.ReadAsStringAsync();

        Assert.Equal(HttpStatusCode.BadRequest, cbResp.StatusCode);
        Assert.Contains("Authorization failed", cbHtml);
        Assert.DoesNotContain("Authorization complete", cbHtml);

        var ex = await Assert.ThrowsAsync<InvalidOperationException>(() => loginTask.WaitAsync(TimeSpan.FromSeconds(5)));
        Assert.Contains("Missing authorization code", ex.Message);
    }

    [Fact]
    public void BuildDriveFileQuery_EscapesBackslashesBeforeSingleQuotes_AndFiltersByRootFolderId()
    {
        var query = GoogleDriveClient.BuildDriveFileQuery(@"a\b'c\'d.pdf", "folder-123");
        Assert.Equal(@"'folder-123' in parents and name = 'a\\b\'c\\\'d.pdf' and trashed = false", query);
    }

    [Fact]
    public async Task DownloadFileAsync_ByObjectKey_QueriesAppPropertiesAndEscapesQuotes()
    {
        var store = CreateStore();
        store.Set(GoogleDriveClient.Service, "accessToken", "valid-google-token");
        store.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-folder-xyz");

        string? observedQuery = null;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath == "/drive/v3/files")
            {
                var qs = HttpUtility.ParseQueryString(req.RequestUri.Query);
                observedQuery = qs["q"];
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[{"id":"file-99","name":"o'reilly.pdf"}]}""", Encoding.UTF8, "application/json"),
                });
            }

            if (req.RequestUri.AbsolutePath == "/drive/v3/files/file-99")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Encoding.UTF8.GetBytes("pdf-bytes")),
                });
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, http);
        var bytes = await client.DownloadFileAsync(providerId: null, objectKey: "blobs/o'reilly.pdf");

        Assert.Equal("pdf-bytes", Encoding.UTF8.GetString(bytes));
        Assert.Equal("appProperties has { key='quillore_object_key' and value='blobs/o\\'reilly.pdf' } and trashed = false", observedQuery);
    }

    [Fact]
    public async Task DownloadFileAsync_OversizedObjectKey_QueriesKeySha256_AndRetriesOn401()
    {
        var store = CreateSignedInStore();
        var longKey = "library/ITEM1234/" + new string('a', 130) + ".pdf";
        var expectedKeyHash = GoogleDriveClient.ComputeObjectKeyHash(longKey);

        int listCalls = 0;
        int refreshCalls = 0;
        string? observedQuery = null;

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsoluteUri == GoogleDriveClient.BrokerTokenEndpoint)
            {
                refreshCalls++;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"access_token":"ya29.fresh-token","refresh_token":"1//rotated-rt","expires_in":3600}""", Encoding.UTF8, "application/json"),
                });
            }

            if (req.RequestUri.AbsolutePath == "/drive/v3/files")
            {
                listCalls++;
                if (listCalls == 1)
                {
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.Unauthorized));
                }
                Assert.Equal("Bearer ya29.fresh-token", req.Headers.Authorization?.ToString());
                var qs = HttpUtility.ParseQueryString(req.RequestUri.Query);
                observedQuery = qs["q"];
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[{"id":"nested-file-7","name":"long.pdf"}]}""", Encoding.UTF8, "application/json"),
                });
            }

            if (req.RequestUri.AbsolutePath == "/drive/v3/files/nested-file-7")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Encoding.UTF8.GetBytes("macos-nested-pdf")),
                });
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, http);
        var bytes = await client.DownloadFileAsync(providerId: null, objectKey: longKey);

        Assert.Equal("macos-nested-pdf", Encoding.UTF8.GetString(bytes));
        Assert.Equal(2, listCalls);
        Assert.Equal(1, refreshCalls);
        Assert.Equal($"appProperties has {{ key='quillore_key_sha256' and value='{expectedKeyHash}' }} and trashed = false", observedQuery);
        // Rotated refresh_token must be persisted in credential store.
        Assert.Equal("1//rotated-rt", store.Get(GoogleDriveClient.Service, "refreshToken"));
    }

    [Fact]
    public async Task UploadMoveAndDeleteFileAsync_CreateNestedFoldersAndSetAppProperties()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var localFile = Path.Combine(_tempDir, "paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\nhello drive\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var createdFolders = new List<string>();
        string? uploadInitBody = null;
        string? movePatchBody = null;
        string? deletedFileId = null;
        int folderSeq = 1;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var query = req.RequestUri.Query;

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                var q = HttpUtility.ParseQueryString(query)["q"] ?? "";
                if (q.Contains("quillore_object_key") && q.Contains("library/ITEM1/paper.pdf") && uploadInitBody is not null)
                {
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent(
                            JsonSerializer.Serialize(new
                            {
                                files = new[]
                                {
                                    new
                                    {
                                        id = "drv-file-1",
                                        name = "paper.pdf",
                                        size = payload.Length.ToString(),
                                        appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                                    },
                                },
                            }),
                            Encoding.UTF8,
                            "application/json"),
                    };
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var name = doc.RootElement.GetProperty("name").GetString()!;
                createdFolders.Add(name);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent($"{{\"id\":\"folder-{folderSeq++}\"}}", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                uploadInitBody = await req.Content!.ReadAsStringAsync(ct);
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/abc");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path == "/upload/session/abc")
            {
                var uploadedBytes = await req.Content!.ReadAsByteArrayAsync(ct);
                Assert.Equal(payload, uploadedBytes);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            id = "drv-file-1",
                            name = "paper.pdf",
                            size = payload.Length.ToString(),
                            md5Checksum = "etag-md5",
                            appProperties = new Dictionary<string, string>
                            {
                                ["quillore_object_key"] = "library/ITEM1/paper.pdf",
                                ["quillore_sha256"] = sha,
                            },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/drv-file-1")
            {
                if (query.Contains("parents"))
                {
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"id":"drv-file-1","parents":["folder-2"]}""", Encoding.UTF8, "application/json"),
                    };
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            id = "drv-file-1",
                            name = "paper.pdf",
                            size = payload.Length.ToString(),
                            appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            if (req.Method == HttpMethod.Patch && path == "/drive/v3/files/drv-file-1")
            {
                movePatchBody = await req.Content!.ReadAsStringAsync(ct);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            id = "drv-file-1",
                            name = "renamed.pdf",
                            size = payload.Length.ToString(),
                            md5Checksum = "etag-md5",
                            appProperties = new Dictionary<string, string>
                            {
                                ["quillore_object_key"] = "library/ITEM2/renamed.pdf",
                                ["quillore_sha256"] = sha,
                            },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            if (req.Method == HttpMethod.Delete && path == "/drive/v3/files/drv-file-1")
            {
                deletedFileId = "drv-file-1";
                return new HttpResponseMessage(HttpStatusCode.NoContent);
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);

        var uploaded = await client.UploadFileAsync(localFile, "library/ITEM1/paper.pdf", "application/pdf", sha);
        Assert.Equal("drv-file-1", uploaded.ProviderId);
        Assert.Equal(sha, uploaded.Sha256);
        Assert.Contains("library", createdFolders);
        Assert.Contains("ITEM1", createdFolders);
        Assert.NotNull(uploadInitBody);
        Assert.Contains("quillore_object_key", uploadInitBody);
        Assert.Contains("quillore_key_sha256", uploadInitBody);
        Assert.Contains("quillore_sha256", uploadInitBody);

        var moved = await client.MoveFileAsync("library/ITEM1/paper.pdf", "drv-file-1", "library/ITEM2/renamed.pdf");
        Assert.Equal("library/ITEM2/renamed.pdf", moved.ObjectKey);
        Assert.Equal("drv-file-1", moved.ProviderId);
        Assert.NotNull(movePatchBody);
        Assert.Contains("renamed.pdf", movePatchBody);
        Assert.Contains("library/ITEM2/renamed.pdf", movePatchBody);

        await client.DeleteFileAsync("library/ITEM2/renamed.pdf", "drv-file-1");
        Assert.Equal("drv-file-1", deletedFileId);
    }

    [Fact]
    public async Task ExchangeForSyncJwtAsync_ReusesPersistedJwtAcrossInstances_WithZeroAuthExchangeCalls()
    {
        var store = CreateStore();
        store.Set(GoogleDriveClient.Service, "accessToken", "valid-google-token");
        store.Set(GoogleDriveClient.Service, "refreshToken", "1//refresh-token");
        store.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());

        var authExchangeCalls = 0;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/auth/google"))
            {
                authExchangeCalls++;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"token":"persisted-sync-jwt","expiresIn":3600}""", Encoding.UTF8, "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var firstClient = new GoogleDriveClient(store, http);
        var firstJwt = await firstClient.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site/");
        Assert.Equal("persisted-sync-jwt", firstJwt);
        Assert.Equal(1, authExchangeCalls);

        var rawPersisted = store.Get(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt);
        Assert.False(string.IsNullOrWhiteSpace(rawPersisted));
        using (var doc = JsonDocument.Parse(rawPersisted!))
        {
            Assert.Equal("https://quillore-sync.nullskymc.site", doc.RootElement.GetProperty("endpoint").GetString());
            Assert.Equal("persisted-sync-jwt", doc.RootElement.GetProperty("token").GetString());
            Assert.True(doc.RootElement.GetProperty("expiresAt").GetDouble() > DateTimeOffset.UtcNow.AddSeconds(120).ToUnixTimeSeconds());
        }

        // Cold-start second instance sharing the same encrypted credential store must make zero /auth/google calls.
        var secondClient = new GoogleDriveClient(store, http);
        var secondJwt = await secondClient.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site");
        Assert.Equal("persisted-sync-jwt", secondJwt);
        Assert.Equal(1, authExchangeCalls);

        // Cold-start PostgresSyncClient.SyncAsync using a third GoogleDriveClient instance also makes zero /auth/google calls.
        var syncPullCalls = 0;
        using var syncHttp = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/rpc/sync_pull"))
            {
                syncPullCalls++;
                Assert.Equal("Bearer", req.Headers.Authorization?.Scheme);
                Assert.Equal("persisted-sync-jwt", req.Headers.Authorization?.Parameter);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"schemaVersion":2,"sinceSeq":0,"nextSeq":0,"hasMore":false,"changes":{"collections":[],"items":[],"attachments":[],"notes":[],"annotations":[]}}""",
                        Encoding.UTF8,
                        "application/json"),
                });
            }
            throw new InvalidOperationException($"Unexpected request during warm-token cold sync: {req.RequestUri}");
        }));

        using var db = new VaultDatabase(Path.Combine(_tempDir, "cold-sync-vault"));
        var thirdClient = new GoogleDriveClient(store, http);
        var syncClient = new PostgresSyncClient(db, syncHttp);
        await syncClient.SyncAsync(
            "https://quillore-sync.nullskymc.site",
            force => thirdClient.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site", force),
            allowRetryOn401: true);

        Assert.Equal(1, syncPullCalls);
        Assert.Equal(1, authExchangeCalls);
    }

    [Fact]
    public async Task ExchangeForSyncJwtAsync_ForceRefresh_DeletesPersistedJwtAndExchangesFreshToken()
    {
        var store = CreateSignedInStore();
        store.Set(
            GoogleDriveClient.Service,
            GoogleDriveClient.AccSyncJwt,
            JsonSerializer.Serialize(new
            {
                endpoint = "https://quillore-sync.nullskymc.site",
                token = "stale-jwt",
                expiresAt = DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds(),
            }));

        string? persistedDuringExchange = "sentinel";
        var authExchangeCalls = 0;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/auth/google"))
            {
                authExchangeCalls++;
                persistedDuringExchange = store.Get(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"token":"fresh-jwt","expiresIn":3600}""", Encoding.UTF8, "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("""{"access_token":"ya29.refreshed","expires_in":3600}""", Encoding.UTF8, "application/json"),
            });
        }));

        var client = new GoogleDriveClient(store, http);
        var jwt = await client.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site", forceRefresh: true);

        Assert.Null(persistedDuringExchange);
        Assert.Equal("fresh-jwt", jwt);
        Assert.Equal(1, authExchangeCalls);

        var secondClient = new GoogleDriveClient(store, http);
        var reused = await secondClient.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site");
        Assert.Equal("fresh-jwt", reused);
        Assert.Equal(1, authExchangeCalls);
    }

    [Theory]
    [InlineData("expired")]
    [InlineData("within-leeway")]
    [InlineData("mismatched-endpoint")]
    [InlineData("empty-token")]
    [InlineData("corrupt-json")]
    public async Task ExchangeForSyncJwtAsync_FallsBackToAuthExchange_WhenPersistedJwtIsInvalid(string scenario)
    {
        var store = CreateSignedInStore();
        var endpoint = "https://quillore-sync.nullskymc.site";
        var payload = scenario switch
        {
            "expired" => JsonSerializer.Serialize(new
            {
                endpoint,
                token = "old-jwt",
                expiresAt = DateTimeOffset.UtcNow.AddMinutes(-5).ToUnixTimeSeconds(),
            }),
            "within-leeway" => JsonSerializer.Serialize(new
            {
                endpoint,
                token = "soon-expiring-jwt",
                expiresAt = DateTimeOffset.UtcNow.AddSeconds(90).ToUnixTimeSeconds(),
            }),
            "mismatched-endpoint" => JsonSerializer.Serialize(new
            {
                endpoint = "https://other-sync.example.com",
                token = "other-endpoint-jwt",
                expiresAt = DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds(),
            }),
            "empty-token" => JsonSerializer.Serialize(new
            {
                endpoint,
                token = "",
                expiresAt = DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds(),
            }),
            "corrupt-json" => "{not valid json",
            _ => throw new ArgumentOutOfRangeException(nameof(scenario)),
        };
        store.Set(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt, payload);

        var authExchangeCalls = 0;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/auth/google"))
            {
                authExchangeCalls++;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"token":"re-exchanged-jwt","expiresIn":3600}""", Encoding.UTF8, "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, http);
        var jwt = await client.ExchangeForSyncJwtAsync(endpoint);

        Assert.Equal("re-exchanged-jwt", jwt);
        Assert.Equal(1, authExchangeCalls);
    }

    private sealed class ThrowingSyncJwtReadStore : ICredentialStore
    {
        private readonly InMemoryCredentialStore _inner;

        public ThrowingSyncJwtReadStore(InMemoryCredentialStore inner) => _inner = inner;

        public void Set(string service, string account, string secret) => _inner.Set(service, account, secret);

        public string? Get(string service, string account)
        {
            if (service == GoogleDriveClient.Service && account == GoogleDriveClient.AccSyncJwt)
                throw new CryptographicException("Simulated DPAPI corruption");
            return _inner.Get(service, account);
        }

        public void Delete(string service, string account) => _inner.Delete(service, account);
    }

    [Fact]
    public async Task ExchangeForSyncJwtAsync_TreatsUnreadableCredentialStoreEntryAsCacheMiss()
    {
        var inner = CreateSignedInStore();
        var store = new ThrowingSyncJwtReadStore(inner);

        var authExchangeCalls = 0;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath.EndsWith("/auth/google"))
            {
                authExchangeCalls++;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"token":"recovered-jwt","expiresIn":3600}""", Encoding.UTF8, "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, http);
        var jwt = await client.ExchangeForSyncJwtAsync("https://quillore-sync.nullskymc.site");

        Assert.Equal("recovered-jwt", jwt);
        Assert.Equal(1, authExchangeCalls);
    }

    [Fact]
    public void LogoutAndSwitchingOAuthClientIds_RemovePersistedSyncJwt()
    {
        const string persistedJson = """{"endpoint":"https://quillore-sync.nullskymc.site","token":"cached-jwt","expiresAt":9999999999}""";

        // 1. Logout() clears persisted JWT.
        var logoutStore = CreateSignedInStore();
        logoutStore.Set(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt, persistedJson);
        var logoutClient = new GoogleDriveClient(logoutStore);
        logoutClient.Logout();
        Assert.Null(logoutStore.Get(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt));

        // 2. SaveCustomClient() switching to a custom OAuth client ID clears persisted JWT.
        var customStore = CreateSignedInStore();
        customStore.Set(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt, persistedJson);
        var customClient = new GoogleDriveClient(customStore);
        customClient.SaveCustomClient("custom-client-id.apps.googleusercontent.com", "custom-secret");
        Assert.Null(customStore.Get(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt));

        // 3. ClearCustomClient() switching back to built-in OAuth client clears persisted JWT.
        customStore.Set(GoogleDriveClient.Service, "refreshToken", "1//new-refresh-token");
        customStore.Set(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt, persistedJson);
        customClient.ClearCustomClient();
        Assert.Null(customStore.Get(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt));
    }

    [Fact]
    public async Task LoginAsync_RemovesPersistedSyncJwtFromPreviousSession()
    {
        var store = CreateStore();
        store.Set(
            GoogleDriveClient.Service,
            GoogleDriveClient.AccSyncJwt,
            """{"endpoint":"https://quillore-sync.nullskymc.site","token":"previous-account-jwt","expiresAt":9999999999}""");

        var authUrlTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var stubHttp = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsoluteUri == GoogleDriveClient.BrokerTokenEndpoint)
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"access_token":"acc-new","refresh_token":"ref-new","expires_in":3600}""",
                        Encoding.UTF8,
                        "application/json"),
                });
            }
            if (req.RequestUri.AbsoluteUri.StartsWith("https://www.googleapis.com/drive/v3/files", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[{"id":"root-folder-new"}]}""", Encoding.UTF8, "application/json"),
                });
            }
            if (req.RequestUri.AbsoluteUri.StartsWith("https://www.googleapis.com/drive/v3/about", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"user":{"emailAddress":"new@example.com","displayName":"New User"}}""", Encoding.UTF8, "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, stubHttp, url => authUrlTcs.TrySetResult(url));
        var loginTask = client.LoginAsync();

        var authUrl = await authUrlTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var authParams = HttpUtility.ParseQueryString(new Uri(authUrl).Query);
        var redirectUri = new Uri(authParams["redirect_uri"]!);
        var state = authParams["state"]!;

        using var browserHttp = new HttpClient();
        using var cbResp = await browserHttp.GetAsync($"{redirectUri}?state={Uri.EscapeDataString(state)}&code=valid-auth-code");
        Assert.Equal(HttpStatusCode.OK, cbResp.StatusCode);

        await loginTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Null(store.Get(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt));
    }

    [Fact]
    public async Task UploadFileAsync_Partial308RangeCommit_SeeksAndUploadsRemainingBytesAccurately()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        const int eightMiB = 8 * 1024 * 1024;
        const int totalLength = eightMiB + 4096;
        var payload = new byte[totalLength];
        new Random(42).NextBytes(payload);

        var localFile = Path.Combine(_tempDir, "large-partial.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var received = new byte[totalLength];
        var observedRanges = new List<string>();
        int putCall = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-1"}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var initResp = new HttpResponseMessage(HttpStatusCode.OK);
                initResp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/partial-308");
                return initResp;
            }
            if (req.Method == HttpMethod.Put && path == "/upload/session/partial-308")
            {
                putCall++;
                var contentRange = req.Content!.Headers.GetValues("Content-Range").Single();
                observedRanges.Add(contentRange);
                var bodyBytes = await req.Content.ReadAsByteArrayAsync(ct);

                if (putCall == 1)
                {
                    Assert.Equal($"bytes 0-{eightMiB - 1}/{totalLength}", contentRange);
                    Assert.Equal(eightMiB, bodyBytes.Length);
                    // Simulate Drive committing only the first 1024 bytes of the 8 MiB chunk.
                    Buffer.BlockCopy(bodyBytes, 0, received, 0, 1024);
                    var r = new HttpResponseMessage((HttpStatusCode)308);
                    r.Headers.TryAddWithoutValidation("Range", "bytes=0-1023");
                    return r;
                }
                if (putCall == 2)
                {
                    var expectedEnd = 1024 + eightMiB - 1;
                    Assert.Equal($"bytes 1024-{expectedEnd}/{totalLength}", contentRange);
                    Assert.Equal(eightMiB, bodyBytes.Length);
                    Buffer.BlockCopy(bodyBytes, 0, received, 1024, bodyBytes.Length);
                    var r = new HttpResponseMessage((HttpStatusCode)308);
                    r.Headers.TryAddWithoutValidation("Range", $"bytes=0-{expectedEnd}");
                    return r;
                }
                if (putCall == 3)
                {
                    var start = 1024 + eightMiB;
                    Assert.Equal($"bytes {start}-{totalLength - 1}/{totalLength}", contentRange);
                    Assert.Equal(totalLength - start, bodyBytes.Length);
                    Buffer.BlockCopy(bodyBytes, 0, received, start, bodyBytes.Length);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent(
                            JsonSerializer.Serialize(new
                            {
                                id = "drv-large-1",
                                name = "large-partial.pdf",
                                size = totalLength.ToString(),
                                appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                            }),
                            Encoding.UTF8,
                            "application/json"),
                    };
                }
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http, openBrowser: null, delayAsync: (_, _) => Task.CompletedTask);
        var uploaded = await client.UploadFileAsync(localFile, "library/ITEM1/large-partial.pdf", "application/pdf", sha);

        Assert.Equal("drv-large-1", uploaded.ProviderId);
        Assert.Equal(3, putCall);
        Assert.Equal(3, observedRanges.Count);
        Assert.Equal(payload, received);
    }

    [Fact]
    public async Task UploadFileAsync_308WithoutRange_ProbesCommittedOffsetAndResumes()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var payload = new byte[4096];
        new Random(7).NextBytes(payload);
        var localFile = Path.Combine(_tempDir, "missing-range.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var received = new byte[payload.Length];
        var observedRanges = new List<string>();
        int putCall = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-1"}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var initResp = new HttpResponseMessage(HttpStatusCode.OK);
                initResp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/missing-range");
                return initResp;
            }
            if (req.Method == HttpMethod.Put && path == "/upload/session/missing-range")
            {
                putCall++;
                var contentRange = req.Content!.Headers.GetValues("Content-Range").Single();
                observedRanges.Add(contentRange);
                var bodyBytes = await req.Content.ReadAsByteArrayAsync(ct);

                if (putCall == 1)
                {
                    Assert.Equal("bytes 0-4095/4096", contentRange);
                    Buffer.BlockCopy(bodyBytes, 0, received, 0, 1024);
                    // Return 308 without a Range header.
                    return new HttpResponseMessage((HttpStatusCode)308);
                }
                if (putCall == 2)
                {
                    // Must probe with Content-Range: bytes */4096 and empty body.
                    Assert.Equal("bytes */4096", contentRange);
                    Assert.Empty(bodyBytes);
                    var probeResp = new HttpResponseMessage((HttpStatusCode)308);
                    probeResp.Headers.TryAddWithoutValidation("Range", "bytes=0-1023");
                    return probeResp;
                }
                if (putCall == 3)
                {
                    Assert.Equal("bytes 1024-4095/4096", contentRange);
                    Buffer.BlockCopy(bodyBytes, 0, received, 1024, bodyBytes.Length);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent(
                            JsonSerializer.Serialize(new
                            {
                                id = "drv-probe-1",
                                name = "missing-range.pdf",
                                size = payload.Length.ToString(),
                                appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                            }),
                            Encoding.UTF8,
                            "application/json"),
                    };
                }
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http, openBrowser: null, delayAsync: (_, _) => Task.CompletedTask);
        var uploaded = await client.UploadFileAsync(localFile, "library/ITEM1/missing-range.pdf", "application/pdf", sha);

        Assert.Equal("drv-probe-1", uploaded.ProviderId);
        Assert.Equal(new[] { "bytes 0-4095/4096", "bytes */4096", "bytes 1024-4095/4096" }, observedRanges);
        Assert.Equal(payload, received);
    }

    [Fact]
    public async Task UploadFileAsync_Transient503_ProbesCommittedOffsetAndResumes()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var payload = new byte[4096];
        new Random(99).NextBytes(payload);
        var localFile = Path.Combine(_tempDir, "transient-503.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var received = new byte[payload.Length];
        var observedRanges = new List<string>();
        var delays = new List<TimeSpan>();
        int putCall = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-1"}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var initResp = new HttpResponseMessage(HttpStatusCode.OK);
                initResp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/transient-503");
                return initResp;
            }
            if (req.Method == HttpMethod.Put && path == "/upload/session/transient-503")
            {
                putCall++;
                var contentRange = req.Content!.Headers.GetValues("Content-Range").Single();
                observedRanges.Add(contentRange);
                var bodyBytes = await req.Content.ReadAsByteArrayAsync(ct);

                if (putCall == 1)
                {
                    Assert.Equal("bytes 0-4095/4096", contentRange);
                    Buffer.BlockCopy(bodyBytes, 0, received, 0, 512);
                    return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
                }
                if (putCall == 2)
                {
                    Assert.Equal("bytes */4096", contentRange);
                    Assert.Empty(bodyBytes);
                    var probeResp = new HttpResponseMessage((HttpStatusCode)308);
                    probeResp.Headers.TryAddWithoutValidation("Range", "bytes=0-511");
                    return probeResp;
                }
                if (putCall == 3)
                {
                    Assert.Equal("bytes 512-4095/4096", contentRange);
                    Buffer.BlockCopy(bodyBytes, 0, received, 512, bodyBytes.Length);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent(
                            JsonSerializer.Serialize(new
                            {
                                id = "drv-503-1",
                                name = "transient-503.pdf",
                                size = payload.Length.ToString(),
                                appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                            }),
                            Encoding.UTF8,
                            "application/json"),
                    };
                }
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(
            store,
            http,
            openBrowser: null,
            delayAsync: (d, _) =>
            {
                delays.Add(d);
                return Task.CompletedTask;
            });

        var uploaded = await client.UploadFileAsync(localFile, "library/ITEM1/transient-503.pdf", "application/pdf", sha);

        Assert.Equal("drv-503-1", uploaded.ProviderId);
        Assert.Equal(new[] { "bytes 0-4095/4096", "bytes */4096", "bytes 512-4095/4096" }, observedRanges);
        Assert.Single(delays);
        Assert.Equal(payload, received);
    }

    [Fact]
    public async Task UploadFileAsync_Persistent503_FailsAfterBoundedAttempts()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var payload = Encoding.UTF8.GetBytes("bounded-503-test");
        var localFile = Path.Combine(_tempDir, "persistent-503.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        int putCalls = 0;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                });
            }
            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-1"}""", Encoding.UTF8, "application/json"),
                });
            }
            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var initResp = new HttpResponseMessage(HttpStatusCode.OK);
                initResp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/always-503");
                return Task.FromResult(initResp);
            }
            if (req.Method == HttpMethod.Put && path == "/upload/session/always-503")
            {
                putCalls++;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, http, openBrowser: null, delayAsync: (_, _) => Task.CompletedTask);
        var ex = await Assert.ThrowsAsync<HttpRequestException>(
            () => client.UploadFileAsync(localFile, "library/ITEM1/persistent-503.pdf", "application/pdf", sha));

        Assert.Equal(HttpStatusCode.ServiceUnavailable, ex.StatusCode);
        Assert.Equal(6, putCalls); // 1 initial chunk PUT + 5 recovery probes
    }

    [Fact]
    public async Task UploadFileAsync_ZeroProgress308_AbortsAfterBoundedAttempts()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var payload = new byte[2048];
        new Random(123).NextBytes(payload);
        var localFile = Path.Combine(_tempDir, "zero-progress.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        int putCalls = 0;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                });
            }
            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-1"}""", Encoding.UTF8, "application/json"),
                });
            }
            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var initResp = new HttpResponseMessage(HttpStatusCode.OK);
                initResp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/zero-progress");
                return Task.FromResult(initResp);
            }
            if (req.Method == HttpMethod.Put && path == "/upload/session/zero-progress")
            {
                putCalls++;
                // Always report the same Range: bytes=0-511 so after the first advance, no further progress is made.
                var r = new HttpResponseMessage((HttpStatusCode)308);
                r.Headers.TryAddWithoutValidation("Range", "bytes=0-511");
                return Task.FromResult(r);
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, http, openBrowser: null, delayAsync: (_, _) => Task.CompletedTask);
        var ex = await Assert.ThrowsAsync<InvalidOperationException>(
            () => client.UploadFileAsync(localFile, "library/ITEM1/zero-progress.pdf", "application/pdf", sha));

        Assert.Contains("no progress", ex.Message, StringComparison.OrdinalIgnoreCase);
        Assert.Equal(6, putCalls); // 1 advancing PUT (0 -> 512) + 5 zero-progress PUTs
    }

    [Fact]
    public async Task StatFileAsync_ExplicitProviderId_ReturnsNullWhenTrashed_AndRequestsTrashedField()
    {
        var store = CreateSignedInStore();
        string? observedFields = null;

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.Method == HttpMethod.Get && req.RequestUri!.AbsolutePath == "/drive/v3/files/drv-trashed-1")
            {
                observedFields = HttpUtility.ParseQueryString(req.RequestUri.Query)["fields"];
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"id":"drv-trashed-1","name":"paper.pdf","size":"128","trashed":true}""",
                        Encoding.UTF8,
                        "application/json"),
                });
            }
            if (req.Method == HttpMethod.Get && req.RequestUri!.AbsolutePath == "/drive/v3/files/drv-live-1")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"id":"drv-live-1","name":"paper.pdf","size":"128","trashed":false}""",
                        Encoding.UTF8,
                        "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, http);

        var trashedResult = await client.StatFileAsync("library/ITEM1/paper.pdf", "drv-trashed-1");
        Assert.Null(trashedResult);
        Assert.NotNull(observedFields);
        Assert.Contains("trashed", observedFields.Split(','));

        var liveResult = await client.StatFileAsync("library/ITEM1/paper.pdf", "drv-live-1");
        Assert.NotNull(liveResult);
        Assert.Equal("drv-live-1", liveResult!.ProviderId);
    }

    [Fact]
    public async Task LoginAsync_SwitchingAccount_ClearsFolderCacheRootFolderAndProfileBeforeRefresh_AndPreservesCustomClient()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-account-A");
        store.Set(GoogleDriveClient.Service, "accountEmail", "alice@example.com");
        store.Set(GoogleDriveClient.Service, "accountName", "Alice");
        store.Set(GoogleDriveClient.Service, "clientId", "custom-client-id.apps.googleusercontent.com");
        store.Set(GoogleDriveClient.Service, "clientSecret", "custom-client-secret");
        store.Set(
            GoogleDriveClient.Service,
            GoogleDriveClient.AccSyncJwt,
            """{"endpoint":"https://quillore-sync.nullskymc.site","token":"alice-jwt","expiresAt":9999999999}""");

        var localFile = Path.Combine(_tempDir, "switch-account.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\naccount-switch\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var authUrlTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        bool inAccountBLogin = false;
        string? rootIdDuringRootLookup = "sentinel";
        string? emailDuringRootLookup = "sentinel";
        string? nameDuringRootLookup = "sentinel";
        string? syncJwtDuringRootLookup = "sentinel";
        var accountBFolderQueries = new List<string>();
        var accountBFileParents = new List<string>();

        using var stubHttp = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var uri = req.RequestUri!;
            var path = uri.AbsolutePath;

            if (uri.AbsoluteUri == GoogleDriveClient.GoogleTokenEndpoint)
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"access_token":"acc-account-B","refresh_token":"ref-account-B","expires_in":3600}""",
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                var q = HttpUtility.ParseQueryString(uri.Query)["q"] ?? "";
                if (inAccountBLogin && q.Contains($"name = '{GoogleDriveClient.RootFolderName}'"))
                {
                    // Account A's rootFolderId, email, name, and syncJwt must already be cleared before EnsureRootFolderAsync runs.
                    rootIdDuringRootLookup = store.Get(GoogleDriveClient.Service, "rootFolderId");
                    emailDuringRootLookup = store.Get(GoogleDriveClient.Service, "accountEmail");
                    nameDuringRootLookup = store.Get(GoogleDriveClient.Service, "accountName");
                    syncJwtDuringRootLookup = store.Get(GoogleDriveClient.Service, GoogleDriveClient.AccSyncJwt);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"files":[{"id":"root-account-B"}]}""", Encoding.UTF8, "application/json"),
                    };
                }

                if (inAccountBLogin && q.Contains("application/vnd.google-apps.folder"))
                {
                    accountBFolderQueries.Add(q);
                    if (q.Contains("'root-account-B' in parents") && q.Contains("name = 'library'"))
                    {
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"folder-B-library"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    if (q.Contains("'folder-B-library' in parents") && q.Contains("name = 'ITEM1'"))
                    {
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"folder-B-item1"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                }
                else if (!inAccountBLogin && q.Contains("application/vnd.google-apps.folder"))
                {
                    if (q.Contains("'root-account-A' in parents") && q.Contains("name = 'library'"))
                    {
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"folder-A-library"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    if (q.Contains("'folder-A-library' in parents") && q.Contains("name = 'ITEM1'"))
                    {
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"folder-A-item1"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Get && path == "/drive/v3/about")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"user":{"emailAddress":"bob@example.com","displayName":"Bob"}}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                if (inAccountBLogin)
                {
                    using var doc = JsonDocument.Parse(body);
                    foreach (var parent in doc.RootElement.GetProperty("parents").EnumerateArray())
                        accountBFileParents.Add(parent.GetString()!);
                }
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/switch-test");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path == "/upload/session/switch-test")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            id = inAccountBLogin ? "file-B-1" : "file-A-1",
                            name = "switch-account.pdf",
                            size = payload.Length.ToString(),
                            appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, stubHttp, url => authUrlTcs.TrySetResult(url));

        // 1. Upload under Account A to populate _folderCache with Account A's folder IDs.
        var uploadedA = await client.UploadFileAsync(localFile, "library/ITEM1/switch-account.pdf", "application/pdf", sha);
        Assert.Equal("file-A-1", uploadedA.ProviderId);

        // 2. Re-login directly as Account B without calling Logout().
        inAccountBLogin = true;
        var loginTask = client.LoginAsync();

        var authUrl = await authUrlTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var authParams = HttpUtility.ParseQueryString(new Uri(authUrl).Query);
        var redirectUri = new Uri(authParams["redirect_uri"]!);
        var state = authParams["state"]!;

        using var browserHttp = new HttpClient();
        using var cbResp = await browserHttp.GetAsync($"{redirectUri}?state={Uri.EscapeDataString(state)}&code=account-b-code");
        Assert.Equal(HttpStatusCode.OK, cbResp.StatusCode);

        await loginTask.WaitAsync(TimeSpan.FromSeconds(5));

        // Verify Account A state was cleared before EnsureRootFolderAsync ran.
        Assert.Null(rootIdDuringRootLookup);
        Assert.Null(emailDuringRootLookup);
        Assert.Null(nameDuringRootLookup);
        Assert.Null(syncJwtDuringRootLookup);

        // Verify Account B state is now stored and custom OAuth client settings were preserved.
        Assert.Equal("root-account-B", store.Get(GoogleDriveClient.Service, "rootFolderId"));
        Assert.Equal("bob@example.com", store.Get(GoogleDriveClient.Service, "accountEmail"));
        Assert.Equal("Bob", store.Get(GoogleDriveClient.Service, "accountName"));
        Assert.Equal("custom-client-id.apps.googleusercontent.com", store.Get(GoogleDriveClient.Service, "clientId"));
        Assert.Equal("custom-client-secret", store.Get(GoogleDriveClient.Service, "clientSecret"));

        // 3. Upload under Account B must resolve folders under root-account-B rather than reusing Account A's _folderCache.
        var uploadedB = await client.UploadFileAsync(localFile, "library/ITEM1/switch-account.pdf", "application/pdf", sha);
        Assert.Equal("file-B-1", uploadedB.ProviderId);
        Assert.Equal(new[] { "folder-B-item1" }, accountBFileParents);
        Assert.Contains(accountBFolderQueries, q => q.Contains("'root-account-B' in parents"));
    }

    [Fact]
    public async Task LoginAsync_WhenEnsureRootFolderReturnsNon2xx_DoesNotLeaveStaleRootFolderIdBehind()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "stale-root-A");
        store.Set(GoogleDriveClient.Service, "accountEmail", "alice@example.com");
        store.Set(GoogleDriveClient.Service, "accountName", "Alice");

        var authUrlTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        bool createFolderCalled = false;

        using var stubHttp = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsoluteUri == GoogleDriveClient.BrokerTokenEndpoint)
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"access_token":"acc-new","refresh_token":"ref-new","expires_in":3600}""",
                        Encoding.UTF8,
                        "application/json"),
                });
            }
            if (req.Method == HttpMethod.Get && req.RequestUri.AbsolutePath == "/drive/v3/files")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.InternalServerError));
            }
            if (req.Method == HttpMethod.Post && req.RequestUri.AbsolutePath == "/drive/v3/files")
            {
                createFolderCalled = true;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.InternalServerError));
            }
            if (req.Method == HttpMethod.Get && req.RequestUri.AbsolutePath == "/drive/v3/about")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.InternalServerError));
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new GoogleDriveClient(store, stubHttp, url => authUrlTcs.TrySetResult(url));
        var loginTask = client.LoginAsync();

        var authUrl = await authUrlTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var authParams = HttpUtility.ParseQueryString(new Uri(authUrl).Query);
        var redirectUri = new Uri(authParams["redirect_uri"]!);
        var state = authParams["state"]!;

        using var browserHttp = new HttpClient();
        using var cbResp = await browserHttp.GetAsync($"{redirectUri}?state={Uri.EscapeDataString(state)}&code=valid-code");
        Assert.Equal(HttpStatusCode.OK, cbResp.StatusCode);

        await loginTask.WaitAsync(TimeSpan.FromSeconds(5));

        Assert.False(createFolderCalled);
        Assert.Null(store.Get(GoogleDriveClient.Service, "rootFolderId"));
        Assert.Null(store.Get(GoogleDriveClient.Service, "accountEmail"));
        Assert.Null(store.Get(GoogleDriveClient.Service, "accountName"));
    }

    [Fact]
    public void TokenEndpointForBuiltInMode_RespectsValidHttpOverrideAndFallsBackOtherwise()
    {
        Assert.Equal(
            "https://broker.example.test/oauth/google/token",
            GoogleDriveClient.TokenEndpointForBuiltInMode("  https://broker.example.test/oauth/google/token  "));
        Assert.Equal(
            GoogleDriveClient.BrokerTokenEndpoint,
            GoogleDriveClient.TokenEndpointForBuiltInMode("ftp://invalid.example.test/token"));
        Assert.Equal(
            GoogleDriveClient.BrokerTokenEndpoint,
            GoogleDriveClient.TokenEndpointForBuiltInMode("not-a-url"));
        Assert.Equal(
            GoogleDriveClient.BrokerTokenEndpoint,
            GoogleDriveClient.TokenEndpointForBuiltInMode("   "));
        Assert.Equal(
            GoogleDriveClient.BrokerTokenEndpoint,
            GoogleDriveClient.TokenEndpointForBuiltInMode(""));
    }

    [Fact]
    public async Task UploadFileAsync_FourParallelUploadsWithoutCachedRoot_CreatesSingleRootFolder()
    {
        var store = CreateSignedInStore();
        int rootSearchCount = 0;
        int rootCreateCount = 0;
        int libraryFolderCreateCount = 0;
        var uploadParents = new System.Collections.Concurrent.ConcurrentBag<string>();
        var folderQueries = new System.Collections.Concurrent.ConcurrentBag<string>();

        using var stubHttp = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var query = HttpUtility.ParseQueryString(req.RequestUri.Query);

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                var q = query["q"] ?? "";
                if (q.Contains("name = 'QuilloreLibrary'"))
                {
                    Interlocked.Increment(ref rootSearchCount);
                    await Task.Delay(50, ct);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                    };
                }

                if (q.Contains("mimeType = 'application/vnd.google-apps.folder'"))
                {
                    folderQueries.Add(q);
                    if (q.Contains("'root-single' in parents") && q.Contains("name = 'library'"))
                    {
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    if (q.Contains("'folder-library' in parents"))
                    {
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"folder-item"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var name = doc.RootElement.GetProperty("name").GetString();
                if (name == "QuilloreLibrary")
                {
                    Interlocked.Increment(ref rootCreateCount);
                    await Task.Delay(50, ct);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"id":"root-single"}""", Encoding.UTF8, "application/json"),
                    };
                }
                if (name == "library")
                {
                    Interlocked.Increment(ref libraryFolderCreateCount);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"id":"folder-library"}""", Encoding.UTF8, "application/json"),
                    };
                }
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var fileName = doc.RootElement.GetProperty("name").GetString()!;
                foreach (var parent in doc.RootElement.GetProperty("parents").EnumerateArray())
                    uploadParents.Add(parent.GetString()!);

                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri($"https://www.googleapis.com/upload/session/{Uri.EscapeDataString(fileName)}");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path.StartsWith("/upload/session/", StringComparison.Ordinal))
            {
                var fileName = Uri.UnescapeDataString(path["/upload/session/".Length..]);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            id = "file-" + fileName,
                            name = fileName,
                            size = "10",
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, stubHttp);
        var uploadTasks = new List<Task<BlobDescriptor>>();
        for (int i = 0; i < 4; i++)
        {
            var payload = Encoding.UTF8.GetBytes($"parallel-payload-{i}");
            var localFile = Path.Combine(_tempDir, $"parallel-{i}.pdf");
            await File.WriteAllBytesAsync(localFile, payload);
            var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();
            uploadTasks.Add(client.UploadFileAsync(localFile, $"library/ITEM{i}/parallel-{i}.pdf", "application/pdf", sha));
        }

        var results = await Task.WhenAll(uploadTasks);

        Assert.Equal(4, results.Length);
        Assert.Equal(1, rootSearchCount);
        Assert.Equal(1, rootCreateCount);
        Assert.Equal(1, libraryFolderCreateCount);
        Assert.Equal("root-single", store.Get(GoogleDriveClient.Service, "rootFolderId"));
        Assert.Contains(folderQueries, q => q.Contains("'root-single' in parents"));
        Assert.All(uploadParents, p => Assert.Equal("folder-item", p));
    }

    [Fact]
    public async Task UploadFileAsync_RootFolderLookup401_RefreshesTokenAndRetries()
    {
        var store = CreateSignedInStore();
        int rootSearchCount = 0;
        int rootCreateCount = 0;
        int tokenRefreshCount = 0;
        string? uploadParent = null;

        var payload = Encoding.UTF8.GetBytes("lookup-401-payload");
        var localFile = Path.Combine(_tempDir, "lookup-401.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

        using var stubHttp = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            if (req.RequestUri!.AbsoluteUri == GoogleDriveClient.BrokerTokenEndpoint)
            {
                Interlocked.Increment(ref tokenRefreshCount);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"access_token":"ya29.refreshed-lookup-token","expires_in":3600}""",
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            var path = req.RequestUri.AbsolutePath;
            var query = HttpUtility.ParseQueryString(req.RequestUri.Query);

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                var q = query["q"] ?? "";
                if (q.Contains("name = 'QuilloreLibrary'"))
                {
                    Interlocked.Increment(ref rootSearchCount);
                    if (req.Headers.Authorization?.Parameter == "ya29.initial-access-token")
                        return new HttpResponseMessage(HttpStatusCode.Unauthorized);

                    Assert.Equal("ya29.refreshed-lookup-token", req.Headers.Authorization?.Parameter);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"files":[{"id":"root-after-401-lookup"}]}""", Encoding.UTF8, "application/json"),
                    };
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                Interlocked.Increment(ref rootCreateCount);
                return new HttpResponseMessage(HttpStatusCode.InternalServerError);
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                uploadParent = doc.RootElement.GetProperty("parents")[0].GetString();
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/lookup-401");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path == "/upload/session/lookup-401")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            id = "file-lookup-401",
                            name = "lookup-401.pdf",
                            size = payload.Length.ToString(),
                            appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, stubHttp);
        var result = await client.UploadFileAsync(localFile, "lookup-401.pdf", "application/pdf", sha);

        Assert.Equal("file-lookup-401", result.ProviderId);
        Assert.Equal(2, rootSearchCount);
        Assert.Equal(0, rootCreateCount);
        Assert.Equal(1, tokenRefreshCount);
        Assert.Equal("root-after-401-lookup", store.Get(GoogleDriveClient.Service, "rootFolderId"));
        Assert.Equal("root-after-401-lookup", uploadParent);
    }

    [Fact]
    public async Task UploadFileAsync_RootFolderCreation401_RefreshesTokenAndRetries()
    {
        var store = CreateSignedInStore();
        int rootSearchCount = 0;
        int rootCreateCount = 0;
        int tokenRefreshCount = 0;
        string? uploadParent = null;

        var payload = Encoding.UTF8.GetBytes("create-401-payload");
        var localFile = Path.Combine(_tempDir, "create-401.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

        using var stubHttp = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            if (req.RequestUri!.AbsoluteUri == GoogleDriveClient.BrokerTokenEndpoint)
            {
                Interlocked.Increment(ref tokenRefreshCount);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        """{"access_token":"ya29.refreshed-create-token","expires_in":3600}""",
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            var path = req.RequestUri.AbsolutePath;
            var query = HttpUtility.ParseQueryString(req.RequestUri.Query);

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                var q = query["q"] ?? "";
                if (q.Contains("name = 'QuilloreLibrary'"))
                {
                    Interlocked.Increment(ref rootSearchCount);
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                Interlocked.Increment(ref rootCreateCount);
                if (req.Headers.Authorization?.Parameter == "ya29.initial-access-token")
                    return new HttpResponseMessage(HttpStatusCode.Unauthorized);

                Assert.Equal("ya29.refreshed-create-token", req.Headers.Authorization?.Parameter);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"root-created-after-401"}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                uploadParent = doc.RootElement.GetProperty("parents")[0].GetString();
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/create-401");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path == "/upload/session/create-401")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            id = "file-create-401",
                            name = "create-401.pdf",
                            size = payload.Length.ToString(),
                            appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, stubHttp);
        var result = await client.UploadFileAsync(localFile, "create-401.pdf", "application/pdf", sha);

        Assert.Equal("file-create-401", result.ProviderId);
        Assert.Equal(1, rootSearchCount);
        Assert.Equal(2, rootCreateCount);
        Assert.Equal(1, tokenRefreshCount);
        Assert.Equal("root-created-after-401", store.Get(GoogleDriveClient.Service, "rootFolderId"));
        Assert.Equal("root-created-after-401", uploadParent);
    }

    [Fact]
    public async Task UploadFileAsync_OnHttp500_PreservesRootFolderIdAndDoesNotCreateOnLookupFailure()
    {
        var payload = Encoding.UTF8.GetBytes("http-500-payload");
        var localFile = Path.Combine(_tempDir, "http-500.pdf");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

        // 1. Root lookup returns HTTP 500: must not attempt folder creation or delete rootFolderId.
        var lookupStore = CreateSignedInStore();
        int lookupCreateCalls = 0;
        using (var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("name = 'QuilloreLibrary'"))
                    return new HttpResponseMessage(HttpStatusCode.InternalServerError);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                Interlocked.Increment(ref lookupCreateCalls);
                return new HttpResponseMessage(HttpStatusCode.OK);
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        })))
        {
            var client = new GoogleDriveClient(lookupStore, http);
            await Assert.ThrowsAsync<InvalidOperationException>(() =>
                client.UploadFileAsync(localFile, "http-500.pdf", "application/pdf", sha));
        }

        Assert.Equal(0, lookupCreateCalls);
        Assert.DoesNotContain((GoogleDriveClient.Service, "rootFolderId"), lookupStore.DeletedKeys);

        // 2. Root creation returns HTTP 500: must not delete rootFolderId.
        var createStore = CreateSignedInStore();
        using (var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.InternalServerError);
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        })))
        {
            var client = new GoogleDriveClient(createStore, http);
            await Assert.ThrowsAsync<InvalidOperationException>(() =>
                client.UploadFileAsync(localFile, "http-500.pdf", "application/pdf", sha));
        }

        Assert.DoesNotContain((GoogleDriveClient.Service, "rootFolderId"), createStore.DeletedKeys);

        // 3. Cached rootFolderId is preserved when a subsequent Drive request returns HTTP 500.
        var cachedStore = CreateSignedInStore();
        cachedStore.Set(GoogleDriveClient.Service, "rootFolderId", "root-cached-500");
        using (var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("mimeType = 'application/vnd.google-apps.folder'"))
                    return new HttpResponseMessage(HttpStatusCode.InternalServerError);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        })))
        {
            var client = new GoogleDriveClient(cachedStore, http);
            await Assert.ThrowsAsync<HttpRequestException>(() =>
                client.UploadFileAsync(localFile, "library/http-500.pdf", "application/pdf", sha));
        }

        Assert.Equal("root-cached-500", cachedStore.Get(GoogleDriveClient.Service, "rootFolderId"));
        Assert.DoesNotContain((GoogleDriveClient.Service, "rootFolderId"), cachedStore.DeletedKeys);
    }

    [Fact]
    public async Task DownloadFileToPathAsync_WhenExplicitProviderIdReturns404_FallsBackOnceToObjectKeyAndReturnsRefreshedProviderId()
    {
        var store = CreateSignedInStore();
        var payload = Encoding.UTF8.GetBytes("refreshed-drive-content");
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();
        var objectKey = "library/ITEM1/paper.pdf";
        var destPath = Path.Combine(_tempDir, "fallback-success.pdf");
        var requestLog = new List<string>();

        using var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            requestLog.Add($"{req.Method} {path}");

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/stale-drive-id")
                return new HttpResponseMessage(HttpStatusCode.NotFound);

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        JsonSerializer.Serialize(new
                        {
                            files = new[]
                            {
                                new
                                {
                                    id = "fresh-drive-id",
                                    name = "paper.pdf",
                                    size = payload.Length.ToString(),
                                    appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                                },
                            },
                        }),
                        Encoding.UTF8,
                        "application/json"),
                };
            }

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/fresh-drive-id")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(payload),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.InternalServerError);
        }));

        var client = new GoogleDriveClient(store, http);
        var descriptor = await client.DownloadFileToPathAsync("stale-drive-id", objectKey, destPath, expectedSha256: sha);

        Assert.Equal("fresh-drive-id", descriptor.ProviderId);
        Assert.Equal(sha, descriptor.Sha256);
        Assert.Equal(payload.Length, descriptor.SizeBytes);
        Assert.Equal(payload, await File.ReadAllBytesAsync(destPath));
        Assert.Equal(
            new[]
            {
                "GET /drive/v3/files/stale-drive-id",
                "GET /drive/v3/files",
                "GET /drive/v3/files/fresh-drive-id",
            },
            requestLog);
    }

    [Theory]
    [InlineData("empty")]
    [InlineData("same_id")]
    [InlineData("retry_404")]
    public async Task DownloadFileToPathAsync_WhenFallbackCannotRecover_ThrowsFileNotFoundException(string scenario)
    {
        var store = CreateSignedInStore();
        var objectKey = "library/ITEM2/missing.pdf";
        var destPath = Path.Combine(_tempDir, $"fallback-fail-{scenario}.pdf");
        var listCalls = 0;
        var freshDownloadCalls = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/stale-id")
                return new HttpResponseMessage(HttpStatusCode.NotFound);

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                listCalls++;
                object filesPayload = scenario switch
                {
                    "empty" => new { files = Array.Empty<object>() },
                    "same_id" => new { files = new[] { new { id = "stale-id", name = "missing.pdf" } } },
                    "retry_404" => new { files = new[] { new { id = "fresh-but-404", name = "missing.pdf" } } },
                    _ => throw new ArgumentOutOfRangeException(nameof(scenario)),
                };
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(filesPayload), Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/fresh-but-404")
            {
                freshDownloadCalls++;
                return new HttpResponseMessage(HttpStatusCode.NotFound);
            }

            return new HttpResponseMessage(HttpStatusCode.InternalServerError);
        }));

        var client = new GoogleDriveClient(store, http);
        await Assert.ThrowsAsync<FileNotFoundException>(
            () => client.DownloadFileToPathAsync("stale-id", objectKey, destPath));

        Assert.Equal(1, listCalls);
        Assert.Equal(scenario == "retry_404" ? 1 : 0, freshDownloadCalls);
        Assert.False(File.Exists(destPath));
    }

    [Fact]
    public async Task DownloadFileToPathAsync_WhenProviderIdIsNullAndDownloadReturns404_DoesNotRunSecondStatLookup()
    {
        var store = CreateSignedInStore();
        var objectKey = "library/ITEM3/gone.pdf";
        var destPath = Path.Combine(_tempDir, "null-provider-404.pdf");
        var listCalls = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            var path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                listCalls++;
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[{"id":"resolved-id","name":"gone.pdf"}]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Get && path == "/drive/v3/files/resolved-id")
                return new HttpResponseMessage(HttpStatusCode.NotFound);

            return new HttpResponseMessage(HttpStatusCode.InternalServerError);
        }));

        var client = new GoogleDriveClient(store, http);
        await Assert.ThrowsAsync<FileNotFoundException>(
            () => client.DownloadFileToPathAsync(null, objectKey, destPath));

        Assert.Equal(1, listCalls);
    }

    [Fact]
    public async Task DownloadFileToPathAsync_WhenExplicitProviderIdReturnsNon404OrIntegrityError_DoesNotFallback()
    {
        var store = CreateSignedInStore();
        var objectKey = "library/ITEM4/err.pdf";
        var listCalls = 0;

        using var errorHttp = new HttpClient(new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsolutePath == "/drive/v3/files")
                listCalls++;
            return new HttpResponseMessage(HttpStatusCode.InternalServerError);
        }));

        var errorClient = new GoogleDriveClient(store, errorHttp);
        await Assert.ThrowsAsync<HttpRequestException>(
            () => errorClient.DownloadFileToPathAsync("file-500", objectKey, Path.Combine(_tempDir, "err-500.pdf")));
        Assert.Equal(0, listCalls);

        using var corruptHttp = new HttpClient(new StubHttpMessageHandler(req =>
        {
            if (req.RequestUri!.AbsolutePath == "/drive/v3/files")
                listCalls++;
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(Encoding.UTF8.GetBytes("corrupted-bytes")),
            };
        }));

        var corruptClient = new GoogleDriveClient(store, corruptHttp);
        await Assert.ThrowsAsync<InvalidDataException>(
            () => corruptClient.DownloadFileToPathAsync(
                "file-corrupt",
                objectKey,
                Path.Combine(_tempDir, "err-corrupt.pdf"),
                expectedSha256: new string('0', 64)));
        Assert.Equal(0, listCalls);
    }

    private static string ExtractFolderNameFromQuery(string query)
    {
        const string marker = "name = '";
        var start = query.IndexOf(marker, StringComparison.Ordinal);
        if (start < 0) return string.Empty;
        start += marker.Length;
        var end = query.IndexOf('\'', start);
        return end < 0 ? string.Empty : query[start..end];
    }

    [Fact]
    public async Task UploadFileAsync_ConcurrentDistinctFolders_ResolvesLeafFoldersInParallel()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var localFile = Path.Combine(_tempDir, "parallel-paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\nparallel\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        int librarySearches = 0, libraryCreates = 0;
        int leafInFlight = 0, maxLeafInFlight = 0;
        var allFourLeafLookupsStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int folderSeq = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("application/vnd.google-apps.folder", StringComparison.Ordinal))
                {
                    var name = ExtractFolderNameFromQuery(q);
                    if (name == "library")
                    {
                        Interlocked.Increment(ref librarySearches);
                        await Task.Delay(20, ct);
                    }
                    else if (name.StartsWith("ITEM", StringComparison.Ordinal))
                    {
                        var current = Interlocked.Increment(ref leafInFlight);
                        while (true)
                        {
                            var prev = Volatile.Read(ref maxLeafInFlight);
                            if (current <= prev || Interlocked.CompareExchange(ref maxLeafInFlight, current, prev) == prev)
                                break;
                        }
                        if (current == 4)
                            allFourLeafLookupsStarted.TrySetResult();
                        try
                        {
                            // Deterministic barrier: only releases once all 4 distinct leaf lookups overlap.
                            await allFourLeafLookupsStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                        }
                        finally
                        {
                            Interlocked.Decrement(ref leafInFlight);
                        }
                    }
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var name = doc.RootElement.GetProperty("name").GetString()!;
                if (name == "library")
                    Interlocked.Increment(ref libraryCreates);
                var id = $"fld-{name}-{Interlocked.Increment(ref folderSeq)}";
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent($"{{\"id\":\"{id}\"}}", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri($"https://www.googleapis.com/upload/session/{Guid.NewGuid():N}");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path.StartsWith("/upload/session/", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        id = "file-" + Guid.NewGuid().ToString("N")[..8],
                        name = "paper.pdf",
                        size = payload.Length.ToString(),
                        appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                    }), Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);
        var tasks = Enumerable.Range(1, 4)
            .Select(i => client.UploadFileAsync(localFile, $"library/ITEM{i}/paper.pdf", "application/pdf", sha))
            .ToArray();

        var results = await Task.WhenAll(tasks);
        Assert.Equal(4, results.Length);
        Assert.Equal(4, maxLeafInFlight);
        Assert.Equal(1, librarySearches);
        Assert.Equal(1, libraryCreates);
    }

    [Fact]
    public async Task UploadFileAsync_ConcurrentSameColdFolder_CoalescesFolderSearchAndCreate()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var localFile = Path.Combine(_tempDir, "shared-paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\nshared\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        int statCount = 0;
        var allFourStatsArrived = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int librarySearches = 0, libraryCreates = 0;
        int itemSearches = 0, itemCreates = 0;
        var observedParents = new System.Collections.Concurrent.ConcurrentBag<string>();

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("application/vnd.google-apps.folder", StringComparison.Ordinal))
                {
                    var name = ExtractFolderNameFromQuery(q);
                    if (name == "library")
                    {
                        Interlocked.Increment(ref librarySearches);
                        await Task.Delay(30, ct);
                    }
                    else if (name == "SHARED_ITEM")
                    {
                        Interlocked.Increment(ref itemSearches);
                        await Task.Delay(30, ct);
                    }
                }
                else
                {
                    if (Interlocked.Increment(ref statCount) == 4)
                        allFourStatsArrived.TrySetResult();
                    await allFourStatsArrived.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                }
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var name = doc.RootElement.GetProperty("name").GetString()!;
                if (name == "library")
                {
                    Interlocked.Increment(ref libraryCreates);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"id":"fld-library"}""", Encoding.UTF8, "application/json"),
                    };
                }
                if (name == "SHARED_ITEM")
                {
                    Interlocked.Increment(ref itemCreates);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"id":"fld-shared-item"}""", Encoding.UTF8, "application/json"),
                    };
                }
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                observedParents.Add(doc.RootElement.GetProperty("parents")[0].GetString()!);
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri($"https://www.googleapis.com/upload/session/{Guid.NewGuid():N}");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path.StartsWith("/upload/session/", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        id = "file-" + Guid.NewGuid().ToString("N")[..8],
                        name = "paper.pdf",
                        size = payload.Length.ToString(),
                        appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                    }), Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);
        var tasks = Enumerable.Range(1, 4)
            .Select(i => client.UploadFileAsync(localFile, $"library/SHARED_ITEM/file{i}.pdf", "application/pdf", sha))
            .ToArray();

        var results = await Task.WhenAll(tasks);
        Assert.Equal(4, results.Length);
        Assert.Equal(1, librarySearches);
        Assert.Equal(1, libraryCreates);
        Assert.Equal(1, itemSearches);
        Assert.Equal(1, itemCreates);
        Assert.Equal(4, observedParents.Count);
        Assert.All(observedParents, p => Assert.Equal("fld-shared-item", p));
    }

    [Fact]
    public async Task UploadFileAsync_WhenRemoteFileExists_SkipsParentFolderResolution()
    {
        var store = CreateSignedInStore();
        // Deliberately leave rootFolderId unset so any folder resolution would trigger Drive API calls.
        var localFile = Path.Combine(_tempDir, "existing-paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\nupdated content\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        int folderSearches = 0, folderCreates = 0;
        HttpMethod? uploadInitMethod = null;
        string? uploadInitPath = null;
        string? uploadInitBody = null;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("application/vnd.google-apps.folder", StringComparison.Ordinal))
                {
                    Interlocked.Increment(ref folderSearches);
                    return new HttpResponseMessage(HttpStatusCode.InternalServerError);
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        files = new[]
                        {
                            new
                            {
                                id = "existing-file-42",
                                name = "paper.pdf",
                                size = payload.Length.ToString(),
                                appProperties = new Dictionary<string, string> { ["quillore_sha256"] = "old-sha" },
                            },
                        },
                    }), Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                Interlocked.Increment(ref folderCreates);
                return new HttpResponseMessage(HttpStatusCode.InternalServerError);
            }

            if (req.Method == HttpMethod.Patch && path == "/upload/drive/v3/files/existing-file-42")
            {
                uploadInitMethod = req.Method;
                uploadInitPath = path;
                uploadInitBody = await req.Content!.ReadAsStringAsync(ct);
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/session/update-42");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path == "/upload/session/update-42")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        id = "existing-file-42",
                        name = "paper.pdf",
                        size = payload.Length.ToString(),
                        appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                    }), Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);
        var updated = await client.UploadFileAsync(localFile, "library/EXISTING_ITEM/paper.pdf", "application/pdf", sha);

        Assert.Equal("existing-file-42", updated.ProviderId);
        Assert.Equal(0, folderSearches);
        Assert.Equal(0, folderCreates);
        Assert.Equal(HttpMethod.Patch, uploadInitMethod);
        Assert.Equal("/upload/drive/v3/files/existing-file-42", uploadInitPath);
        Assert.NotNull(uploadInitBody);
        Assert.DoesNotContain("\"parents\"", uploadInitBody, StringComparison.Ordinal);
    }

    [Fact]
    public async Task EnsureRootFolderAsync_ConcurrentColdRoot_CoalescesAndDoesNotBlockSiblingFolders()
    {
        var store = CreateSignedInStore();
        // Cold rootFolderId (not present in store).
        var localFile = Path.Combine(_tempDir, "cold-root-paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\ncold root\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        int statCount = 0;
        var allFourStatsArrived = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int rootSearches = 0, rootCreates = 0;
        int leafInFlight = 0, maxLeafInFlight = 0;
        var allFourLeafLookupsStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int folderSeq = 0;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("application/vnd.google-apps.folder", StringComparison.Ordinal))
                {
                    var name = ExtractFolderNameFromQuery(q);
                    if (name == GoogleDriveClient.RootFolderName)
                    {
                        Interlocked.Increment(ref rootSearches);
                        await Task.Delay(30, ct);
                    }
                    else if (name.StartsWith("LEAF", StringComparison.Ordinal))
                    {
                        var current = Interlocked.Increment(ref leafInFlight);
                        while (true)
                        {
                            var prev = Volatile.Read(ref maxLeafInFlight);
                            if (current <= prev || Interlocked.CompareExchange(ref maxLeafInFlight, current, prev) == prev)
                                break;
                        }
                        if (current == 4)
                            allFourLeafLookupsStarted.TrySetResult();
                        try
                        {
                            await allFourLeafLookupsStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                        }
                        finally
                        {
                            Interlocked.Decrement(ref leafInFlight);
                        }
                    }
                }
                else
                {
                    if (Interlocked.Increment(ref statCount) == 4)
                        allFourStatsArrived.TrySetResult();
                    await allFourStatsArrived.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var name = doc.RootElement.GetProperty("name").GetString()!;
                if (name == GoogleDriveClient.RootFolderName)
                {
                    Interlocked.Increment(ref rootCreates);
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"id":"root-created-1"}""", Encoding.UTF8, "application/json"),
                    };
                }
                var id = $"fld-{name}-{Interlocked.Increment(ref folderSeq)}";
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent($"{{\"id\":\"{id}\"}}", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri($"https://www.googleapis.com/upload/session/{Guid.NewGuid():N}");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path.StartsWith("/upload/session/", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        id = "file-" + Guid.NewGuid().ToString("N")[..8],
                        name = "paper.pdf",
                        size = payload.Length.ToString(),
                        appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                    }), Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);
        var tasks = Enumerable.Range(1, 4)
            .Select(i => client.UploadFileAsync(localFile, $"library/LEAF{i}/paper.pdf", "application/pdf", sha))
            .ToArray();

        await Task.WhenAll(tasks);
        Assert.Equal(1, rootSearches);
        Assert.Equal(1, rootCreates);
        Assert.Equal("root-created-1", store.Get(GoogleDriveClient.Service, "rootFolderId"));
        Assert.Equal(4, maxLeafInFlight);
    }

    [Fact]
    public async Task UploadFileAsync_LogoutDuringInFlightFolderResolution_DoesNotPolluteNewSessionCache()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "old-root");

        var localFile = Path.Combine(_tempDir, "logout-paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\nlogout\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var firstLibrarySearchEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirstLibrarySearch = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int librarySearches = 0;
        var observedParentsByFile = new System.Collections.Concurrent.ConcurrentDictionary<string, string>(StringComparer.Ordinal);

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("application/vnd.google-apps.folder", StringComparison.Ordinal))
                {
                    var name = ExtractFolderNameFromQuery(q);
                    if (name == "library")
                    {
                        var call = Interlocked.Increment(ref librarySearches);
                        if (call == 1)
                        {
                            firstLibrarySearchEntered.TrySetResult();
                            await releaseFirstLibrarySearch.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                            return new HttpResponseMessage(HttpStatusCode.OK)
                            {
                                Content = new StringContent("""{"files":[{"id":"old-account-library-id"}]}""", Encoding.UTF8, "application/json"),
                            };
                        }
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"new-account-library-id"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    if (name == "ITEM_NEW")
                    {
                        Assert.Contains("'new-account-library-id' in parents", q, StringComparison.Ordinal);
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"new-account-item-id"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    return new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new StringContent("""{"files":[{"id":"old-account-item-id"}]}""", Encoding.UTF8, "application/json"),
                    };
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var body = await req.Content!.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                var key = doc.RootElement.GetProperty("appProperties").GetProperty("quillore_object_key").GetString()!;
                observedParentsByFile[key] = doc.RootElement.GetProperty("parents")[0].GetString()!;
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri($"https://www.googleapis.com/upload/session/{Guid.NewGuid():N}");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path.StartsWith("/upload/session/", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        id = "file-" + Guid.NewGuid().ToString("N")[..8],
                        name = "paper.pdf",
                        size = payload.Length.ToString(),
                        appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                    }), Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);
        var oldSessionUpload = client.UploadFileAsync(localFile, "library/ITEM_OLD/paper.pdf", "application/pdf", sha);

        await firstLibrarySearchEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));

        // Logout clears account-scoped state and increments cache generation while old flight is in-flight.
        client.Logout();
        // Sign in as a new account.
        store.Set(GoogleDriveClient.Service, "accessToken", "ya29.new-account");
        store.Set(GoogleDriveClient.Service, "refreshToken", "1//new-refresh");
        store.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());
        store.Set(GoogleDriveClient.Service, "rootFolderId", "new-root");

        // Let the old session's in-flight lookup finish and verify it does NOT pollute the new session's cache.
        releaseFirstLibrarySearch.TrySetResult();
        await oldSessionUpload;

        await client.UploadFileAsync(localFile, "library/ITEM_NEW/paper.pdf", "application/pdf", sha);

        Assert.Equal(2, librarySearches);
        Assert.Equal("new-account-item-id", observedParentsByFile["library/ITEM_NEW/paper.pdf"]);
    }

    [Fact]
    public async Task UploadFileAsync_InFlightFolderFailureAndCancellation_AllowsRetryAndProtectsOtherWaiters()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-0");

        var localFile = Path.Combine(_tempDir, "retry-cancel-paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\nretry-cancel\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        int failItemSearches = 0;
        int sharedCancelSearches = 0;
        int soleCancelSearches = 0;
        int sharedStatCount = 0;
        var bothSharedStatsDone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var sharedSearchEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSharedSearch = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var soleSearchEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var soleUnderlyingCanceled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            var path = req.RequestUri!.AbsolutePath;
            var q = HttpUtility.ParseQueryString(req.RequestUri.Query)["q"] ?? "";

            if (req.Method == HttpMethod.Get && path == "/drive/v3/files")
            {
                if (q.Contains("application/vnd.google-apps.folder", StringComparison.Ordinal))
                {
                    var name = ExtractFolderNameFromQuery(q);
                    if (name == "library")
                    {
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"fld-library"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    if (name == "FAIL_ONCE")
                    {
                        if (Interlocked.Increment(ref failItemSearches) == 1)
                            return new HttpResponseMessage(HttpStatusCode.InternalServerError);
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"fld-fail-recovered"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    if (name == "CANCEL_SHARED")
                    {
                        Interlocked.Increment(ref sharedCancelSearches);
                        sharedSearchEntered.TrySetResult();
                        await releaseSharedSearch.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"fld-cancel-shared"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                    if (name == "CANCEL_SOLE")
                    {
                        if (Interlocked.Increment(ref soleCancelSearches) == 1)
                        {
                            soleSearchEntered.TrySetResult();
                            try
                            {
                                await Task.Delay(Timeout.InfiniteTimeSpan, ct);
                            }
                            catch (OperationCanceledException)
                            {
                                soleUnderlyingCanceled.TrySetResult();
                                throw;
                            }
                        }
                        return new HttpResponseMessage(HttpStatusCode.OK)
                        {
                            Content = new StringContent("""{"files":[{"id":"fld-cancel-sole-recovered"}]}""", Encoding.UTF8, "application/json"),
                        };
                    }
                }
                else if (q.Contains("CANCEL_SHARED", StringComparison.Ordinal))
                {
                    if (Interlocked.Increment(ref sharedStatCount) == 2)
                        bothSharedStatsDone.TrySetResult();
                    await bothSharedStatsDone.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
                }

                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }

            if (req.Method == HttpMethod.Post && path == "/upload/drive/v3/files")
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri($"https://www.googleapis.com/upload/session/{Guid.NewGuid():N}");
                return resp;
            }

            if (req.Method == HttpMethod.Put && path.StartsWith("/upload/session/", StringComparison.Ordinal))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(JsonSerializer.Serialize(new
                    {
                        id = "file-" + Guid.NewGuid().ToString("N")[..8],
                        name = "paper.pdf",
                        size = payload.Length.ToString(),
                        appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha },
                    }), Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);

        // 1. Failure removes in-flight entry so subsequent caller retries cleanly.
        await Assert.ThrowsAsync<HttpRequestException>(() =>
            client.UploadFileAsync(localFile, "library/FAIL_ONCE/paper.pdf", "application/pdf", sha));
        var recovered = await client.UploadFileAsync(localFile, "library/FAIL_ONCE/paper.pdf", "application/pdf", sha);
        Assert.NotNull(recovered.ProviderId);
        Assert.Equal(2, failItemSearches);

        // 2. Canceling one waiter does not cancel a shared in-flight request while another waiter is active.
        using var waiter1Cts = new CancellationTokenSource();
        var waiter1 = client.UploadFileAsync(localFile, "library/CANCEL_SHARED/a.pdf", "application/pdf", sha, waiter1Cts.Token);
        var waiter2 = client.UploadFileAsync(localFile, "library/CANCEL_SHARED/b.pdf", "application/pdf", sha);

        await sharedSearchEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(30); // Allow the second waiter to attach to the shared flight.
        waiter1Cts.Cancel();

        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => waiter1);
        releaseSharedSearch.TrySetResult();
        var waiter2Result = await waiter2;
        Assert.NotNull(waiter2Result.ProviderId);
        Assert.Equal(1, sharedCancelSearches);

        // 3. Canceling the sole waiter cancels and removes the flight so a later caller can retry cleanly.
        using var soleCts = new CancellationTokenSource();
        var soleTask = client.UploadFileAsync(localFile, "library/CANCEL_SOLE/a.pdf", "application/pdf", sha, soleCts.Token);
        await soleSearchEntered.Task.WaitAsync(TimeSpan.FromSeconds(5));
        soleCts.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => soleTask);
        await soleUnderlyingCanceled.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var afterSoleCancel = await client.UploadFileAsync(localFile, "library/CANCEL_SOLE/b.pdf", "application/pdf", sha);
        Assert.NotNull(afterSoleCancel.ProviderId);
        Assert.Equal(2, soleCancelSearches);
    }

    [Fact]
    public async Task UploadFileAsync_ReusesCallerSha256_WithoutRehashingFile()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-folder");

        var localFile = Path.Combine(_tempDir, "paper.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.7\nreuse-sha256-drive\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var expectedSha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        using var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            if (req.Method == HttpMethod.Get && req.RequestUri!.AbsolutePath == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && req.RequestUri!.AbsolutePath == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-1","name":"library"}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && req.RequestUri!.AbsolutePath == "/upload/drive/v3/files")
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/drive/v3/files?upload_id=reuse-1");
                return resp;
            }
            if (req.Method == HttpMethod.Put)
            {
                var json = JsonSerializer.Serialize(new
                {
                    id = "drive-file-1",
                    name = "paper.pdf",
                    size = payload.Length.ToString(),
                    appProperties = new Dictionary<string, string> { ["quillore_sha256"] = expectedSha },
                });
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(json, Encoding.UTF8, "application/json"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var hashCalls = 0;
        BlobFileHelper.SetFileHashObserver((_, _) => Interlocked.Increment(ref hashCalls));
        try
        {
            var client = new GoogleDriveClient(store, http);
            var desc = await client.UploadFileAsync(
                localFile,
                "library/paper.pdf",
                "application/pdf",
                expectedSha,
                expectedSizeBytes: payload.LongLength);

            Assert.Equal("drive-file-1", desc.ProviderId);
            Assert.Equal(expectedSha, desc.Sha256);
            Assert.Equal(0, hashCalls);
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }
    }

    [Fact]
    public async Task UploadFileAsync_WithoutPrecomputedSha_HashesOnce_AndSizeMismatchFailsBeforeNetwork()
    {
        var store = CreateSignedInStore();
        store.Set(GoogleDriveClient.Service, "rootFolderId", "root-folder");

        var localFile = Path.Combine(_tempDir, "fallback-drive.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.7\nfallback-drive\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var expectedSha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var networkCalls = 0;
        using var http = new HttpClient(new StubHttpMessageHandler(req =>
        {
            Interlocked.Increment(ref networkCalls);
            if (req.Method == HttpMethod.Get && req.RequestUri!.AbsolutePath == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && req.RequestUri!.AbsolutePath == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-1","name":"library"}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && req.RequestUri!.AbsolutePath == "/upload/drive/v3/files")
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/drive/v3/files?upload_id=fallback-1");
                return resp;
            }
            if (req.Method == HttpMethod.Put)
            {
                var json = JsonSerializer.Serialize(new
                {
                    id = "drive-file-2",
                    name = "fallback-drive.pdf",
                    size = payload.Length.ToString(),
                    appProperties = new Dictionary<string, string> { ["quillore_sha256"] = expectedSha },
                });
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(json, Encoding.UTF8, "application/json"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        var client = new GoogleDriveClient(store, http);
        await Assert.ThrowsAsync<InvalidDataException>(() => client.UploadFileAsync(
            localFile,
            "library/fallback-drive.pdf",
            "application/pdf",
            expectedSha,
            expectedSizeBytes: payload.LongLength + 1));
        Assert.Equal(0, networkCalls);

        var hashCalls = 0;
        BlobFileHelper.SetFileHashObserver((_, _) => Interlocked.Increment(ref hashCalls));
        try
        {
            var desc = await client.UploadFileAsync(localFile, "library/fallback-drive.pdf", "application/pdf", sha256: "");
            Assert.Equal(1, hashCalls);
            Assert.Equal(expectedSha, desc.Sha256);
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }
    }
}
