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
        private readonly Dictionary<(string Service, string Account), string> _items = new();

        public void Set(string service, string account, string secret) => _items[(service, account)] = secret;
        public string? Get(string service, string account) => _items.TryGetValue((service, account), out var val) ? val : null;
        public void Delete(string service, string account) => _items.Remove((service, account));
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
}
