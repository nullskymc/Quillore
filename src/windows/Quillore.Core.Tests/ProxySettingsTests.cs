using System.Collections.Concurrent;
using System.IO.Compression;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Core;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

public sealed class ProxySettingsTests
{
    private readonly ITestOutputHelper _output;

    public ProxySettingsTests(ITestOutputHelper output)
    {
        _output = output;
    }

    [Theory]
    [InlineData(null, "")]
    [InlineData("", "")]
    [InlineData("   ", "")]
    [InlineData("direct", "direct")]
    [InlineData("DIRECT", "direct")]
    [InlineData("http://127.0.0.1:7890", "http://127.0.0.1:7890")]
    [InlineData("http://127.0.0.1:7890/", "http://127.0.0.1:7890")]
    [InlineData("https://proxy.example.com:8443", "https://proxy.example.com:8443")]
    [InlineData("socks5://127.0.0.1:7891", "socks5://127.0.0.1:7891")]
    [InlineData("socks5h://127.0.0.1:7891", "socks5://127.0.0.1:7891")]
    [InlineData("http://alice:p%40ss%3Aword@127.0.0.1:7890", "http://alice:p%40ss%3Aword@127.0.0.1:7890")]
    [InlineData("socks5h://alice:p%40ss@127.0.0.1:7891/", "socks5://alice:p%40ss@127.0.0.1:7891")]
    public void Validate_NormalizesSupportedValues(string? input, string expected)
    {
        Assert.Equal(expected, ProxySettings.Validate(input));
    }

    [Theory]
    [InlineData("ftp://127.0.0.1:2121")]
    [InlineData("127.0.0.1:7890")]
    [InlineData("not a url")]
    public void Validate_RejectsUnsupportedOrMalformedValues(string input)
    {
        Assert.Throws<ArgumentException>(() => ProxySettings.Validate(input));
    }

    [Fact]
    public void CreateHandler_ConfiguresDirectSystemAndExplicitProxy()
    {
        const DecompressionMethods expectedDecompression =
            DecompressionMethods.GZip | DecompressionMethods.Deflate | DecompressionMethods.Brotli;

        using var direct = ProxySettings.CreateHandler("direct");
        Assert.False(direct.UseProxy);
        Assert.Null(direct.Proxy);
        Assert.Equal(expectedDecompression, direct.AutomaticDecompression);

        using var system = ProxySettings.CreateHandler("");
        Assert.True(system.UseProxy);
        Assert.Same(HttpClient.DefaultProxy, system.Proxy);
        Assert.Equal(expectedDecompression, system.AutomaticDecompression);

        using var explicitProxy = ProxySettings.CreateHandler("http://127.0.0.1:7890");
        Assert.True(explicitProxy.UseProxy);
        var webProxy = Assert.IsType<WebProxy>(explicitProxy.Proxy);
        Assert.Equal(new Uri("http://127.0.0.1:7890"), webProxy.Address);
        Assert.True(webProxy.BypassProxyOnLocal);
        Assert.Equal(expectedDecompression, explicitProxy.AutomaticDecompression);
        Assert.Null(webProxy.Credentials);
    }

    [Fact]
    public async Task CreateHttpClient_NegotiatesGzipAndReducesWireBytes_On500RecordSyncPull()
    {
        var items = Enumerable.Range(1, 500).Select(i => new
        {
            zotero_key = $"ITEM{i:D4}",
            item_type = "journalArticle",
            title = $"Scalable Synchronization Paper {i}: Evaluating Transport Compression for Research Libraries",
            creators_json = """[{"firstName":"Ada","lastName":"Lovelace"},{"firstName":"Grace","lastName":"Hopper"}]""",
            year = 2020 + (i % 6),
            date_raw = "2024-05-01",
            venue = "Journal of Distributed Knowledge Management",
            doi = $"10.1000/quillore.{i:D4}",
            arxiv_id = $"2405.{i:D5}",
            url = $"https://example.org/papers/{i}",
            @abstract = "This paper examines HTTP response compression and persistent JWT caching for desktop sync clients.",
            cite_key = $"lovelace2024paper{i}",
            folder_rel_path = $"library/paper-{i:D4}",
            extra = "synced-from-test",
            raw_zotero_json = JsonSerializer.Serialize(new
            {
                key = $"ITEM{i:D4}",
                version = i,
                itemType = "journalArticle",
                title = $"Scalable Synchronization Paper {i}",
                tags = new[] { new { tag = "sync" }, new { tag = "compression" } },
            }),
            starred = i % 2,
            read_status = "unread",
            trashed_at = (long?)null,
            cover_annotation_key = (string?)null,
            primary_attachment_key = (string?)null,
            seq = (long)i,
            created_at = 1_700_000_000L + i,
            updated_at = 1_700_000_100L + i,
            deleted = false,
            collection_keys = Array.Empty<string>(),
            tags = Array.Empty<object>(),
        }).ToArray();

        var pullPayload = JsonSerializer.Serialize(new
        {
            schemaVersion = 2,
            sinceSeq = 0L,
            nextSeq = 500L,
            hasMore = false,
            changes = new
            {
                collections = Array.Empty<object>(),
                items,
                attachments = Array.Empty<object>(),
                notes = Array.Empty<object>(),
                annotations = Array.Empty<object>(),
            },
        });
        var rawBytes = Encoding.UTF8.GetBytes(pullPayload);

        var port = FindFreePort();
        var baseUrl = $"http://127.0.0.1:{port}";
        using var listener = new HttpListener();
        listener.Prefixes.Add($"{baseUrl}/");
        listener.Start();

        var observedWireBytes = new List<(string AcceptEncoding, int WireBytes)>();
        using var serverCts = new CancellationTokenSource(TimeSpan.FromSeconds(15));
        var serverTask = Task.Run(async () =>
        {
            for (var i = 0; i < 2; i++)
            {
                var ctx = await listener.GetContextAsync().WaitAsync(serverCts.Token);
                var acceptEncoding = ctx.Request.Headers["Accept-Encoding"] ?? "";
                byte[] responseBytes;
                if (acceptEncoding.Contains("gzip", StringComparison.OrdinalIgnoreCase))
                {
                    using var ms = new MemoryStream();
                    using (var gzip = new GZipStream(ms, CompressionLevel.Optimal, leaveOpen: true))
                    {
                        gzip.Write(rawBytes, 0, rawBytes.Length);
                    }
                    responseBytes = ms.ToArray();
                    ctx.Response.AddHeader("Content-Encoding", "gzip");
                }
                else
                {
                    responseBytes = rawBytes;
                }

                observedWireBytes.Add((acceptEncoding, responseBytes.Length));
                ctx.Response.StatusCode = (int)HttpStatusCode.OK;
                ctx.Response.ContentType = "application/json";
                ctx.Response.ContentLength64 = responseBytes.Length;
                await ctx.Response.OutputStream.WriteAsync(responseBytes, serverCts.Token);
                ctx.Response.Close();
            }
        }, serverCts.Token);

        var tempDir = Path.Combine(Path.GetTempPath(), "quillore-proxy-gzip-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tempDir);
        var previousProxy = ProxySettings.Current;
        try
        {
            ProxySettings.Configure("direct");

            // Baseline: SocketsHttpHandler without AutomaticDecompression (pre-change behavior)
            using (var baselineHandler = new SocketsHttpHandler { AutomaticDecompression = DecompressionMethods.None, UseProxy = false })
            using (var baselineHttp = new HttpClient(baselineHandler))
            using (var baselineDb = new VaultDatabase(Path.Combine(tempDir, "baseline")))
            {
                var baselineSync = new PostgresSyncClient(baselineDb, baselineHttp);
                await baselineSync.SyncAsync(baseUrl, _ => Task.FromResult("jwt"), allowRetryOn401: false, serverCts.Token);
            }

            // Updated: ProxySettings.CreateHttpClient with AutomaticDecompression enabled
            using (var compressedHttp = ProxySettings.CreateHttpClient(TimeSpan.FromSeconds(30)))
            using (var compressedDb = new VaultDatabase(Path.Combine(tempDir, "compressed")))
            {
                var compressedSync = new PostgresSyncClient(compressedDb, compressedHttp);
                await compressedSync.SyncAsync(baseUrl, _ => Task.FromResult("jwt"), allowRetryOn401: false, serverCts.Token);

                lock (compressedDb.SyncRoot)
                {
                    using var cmd = compressedDb.Connection.CreateCommand();
                    cmd.CommandText = "SELECT COUNT(*) FROM items";
                    Assert.Equal(500L, Convert.ToInt64(cmd.ExecuteScalar()));
                }
            }

            await serverTask;

            Assert.Equal(2, observedWireBytes.Count);
            var (baselineHeader, baselineBytes) = observedWireBytes[0];
            var (compressedHeader, compressedBytes) = observedWireBytes[1];

            Assert.DoesNotContain("gzip", baselineHeader, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("gzip", compressedHeader, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("deflate", compressedHeader, StringComparison.OrdinalIgnoreCase);
            Assert.Contains("br", compressedHeader, StringComparison.OrdinalIgnoreCase);

            Assert.Equal(rawBytes.Length, baselineBytes);
            Assert.True(compressedBytes < baselineBytes / 2, $"Expected compressed bytes ({compressedBytes}) to be less than half of baseline ({baselineBytes}).");

            var reductionPct = (1.0 - (double)compressedBytes / baselineBytes) * 100.0;
            _output.WriteLine($"500-record rpc/sync_pull wire bytes: uncompressed={baselineBytes}, gzip={compressedBytes} ({reductionPct:F1}% reduction)");
        }
        finally
        {
            ProxySettings.Configure(previousProxy);
            listener.Stop();
            try { Directory.Delete(tempDir, recursive: true); } catch { }
        }
    }

    private static int FindFreePort()
    {
        using var tcp = new TcpListener(IPAddress.Loopback, 0);
        tcp.Start();
        var port = ((IPEndPoint)tcp.LocalEndpoint).Port;
        tcp.Stop();
        return port;
    }

    [Theory]
    [InlineData("http://alice:secret@127.0.0.1:7890", "http://127.0.0.1:7890", "alice", "secret")]
    [InlineData("socks5://bob:hunter2@127.0.0.1:7891", "socks5://127.0.0.1:7891", "bob", "hunter2")]
    [InlineData("socks5h://bob:hunter2@127.0.0.1:7891", "socks5://127.0.0.1:7891", "bob", "hunter2")]
    [InlineData("http://user%40corp:p%40ss%3A1%25@proxy.example.com:8080", "http://proxy.example.com:8080", "user@corp", "p@ss:1%")]
    [InlineData("http://alice:p:a:s:s@127.0.0.1:7890", "http://127.0.0.1:7890", "alice", "p:a:s:s")]
    [InlineData("http://tokenonly@127.0.0.1:7890", "http://127.0.0.1:7890", "tokenonly", "")]
    [InlineData("socks5://user%20name@127.0.0.1:1080", "socks5://127.0.0.1:1080", "user name", "")]
    public void CreateHandler_ExtractsCredentialsAndStripsUserInfoFromAddress(
        string rawProxy,
        string expectedAddress,
        string expectedUser,
        string expectedPassword)
    {
        var normalized = ProxySettings.Validate(rawProxy);
        using var handler = ProxySettings.CreateHandler(normalized);

        Assert.True(handler.UseProxy);
        var webProxy = Assert.IsType<WebProxy>(handler.Proxy);
        Assert.Equal(new Uri(expectedAddress), webProxy.Address);
        Assert.Equal(string.Empty, webProxy.Address?.UserInfo);
        Assert.True(webProxy.BypassProxyOnLocal);

        var cred = Assert.IsType<NetworkCredential>(webProxy.Credentials);
        Assert.Equal(expectedUser, cred.UserName);
        Assert.Equal(expectedPassword, cred.Password);
    }

    [Theory]
    [InlineData(null, "")]
    [InlineData("", "")]
    [InlineData("   ", "")]
    [InlineData("direct", "direct")]
    [InlineData("DIRECT", "direct")]
    [InlineData("http://127.0.0.1:7890", "http://127.0.0.1:7890")]
    [InlineData("socks5://127.0.0.1:7891", "socks5://127.0.0.1:7891")]
    [InlineData("http://alice:secret@127.0.0.1:7890", "http://***:***@127.0.0.1:7890")]
    [InlineData("https://alice:p%40ss%3A1@proxy.example.com:8443", "https://***:***@proxy.example.com:8443")]
    [InlineData("socks5://bob:hunter2@127.0.0.1:7891", "socks5://***:***@127.0.0.1:7891")]
    [InlineData("http://tokenonly@127.0.0.1:7890", "http://***:***@127.0.0.1:7890")]
    public void MaskCredentials_RedactsUserInfoAndPreservesNonAuthValues(string? input, string expected)
    {
        Assert.Equal(expected, ProxySettings.MaskCredentials(input));
    }

    [Fact]
    public async Task DynamicProxyHandler_DisposesReplacedHandlerOnlyAfterInFlightRequestsComplete()
    {
        var previous = ProxySettings.Current;
        var createdHandlers = new ConcurrentDictionary<string, BlockingTestHandler>();
        try
        {
            ProxySettings.Configure("http://127.0.0.1:7890");
            using var dynamicHandler = new ProxySettings.DynamicProxyHandler(key =>
            {
                var h = new BlockingTestHandler(key);
                createdHandlers[key] = h;
                return h;
            });
            using var client = new HttpClient(dynamicHandler, disposeHandler: false);

            var handlerA = createdHandlers["http://127.0.0.1:7890"];

            // Start two concurrent requests on handler A and wait until both are in-flight.
            var req1 = client.GetAsync("http://example.test/one");
            var req2 = client.GetAsync("http://example.test/two");
            await handlerA.WaitForInFlightCountAsync(2, TimeSpan.FromSeconds(5));

            // Reconfigure proxy while requests are still in-flight on handler A.
            ProxySettings.Configure("http://127.0.0.1:7891");

            // Send a request on handler B to trigger swapping out handler A.
            var req3 = client.GetAsync("http://example.test/three");
            await WaitUntilAsync(() => createdHandlers.ContainsKey("http://127.0.0.1:7891"), TimeSpan.FromSeconds(5));
            var handlerB = createdHandlers["http://127.0.0.1:7891"];
            await handlerB.WaitForInFlightCountAsync(1, TimeSpan.FromSeconds(5));

            // Handler A must NOT be disposed yet because req1 and req2 are still in-flight.
            Assert.Equal(0, handlerA.DisposeCount);

            // Release req1 and req2; they must complete without ObjectDisposedException, and handler A must then be disposed once.
            handlerA.ReleaseAll();
            var responsesA = await Task.WhenAll(req1, req2);
            Assert.All(responsesA, r => Assert.Equal(HttpStatusCode.OK, r.StatusCode));
            await handlerA.DisposedTask.WaitAsync(TimeSpan.FromSeconds(5));
            Assert.Equal(1, handlerA.DisposeCount);

            // Dispose DynamicProxyHandler while req3 is still in-flight on handler B.
            dynamicHandler.Dispose();
            Assert.Equal(0, handlerB.DisposeCount);

            // Subsequent requests on disposed handler fail with ObjectDisposedException.
            await Assert.ThrowsAsync<ObjectDisposedException>(() => client.GetAsync("http://example.test/after-dispose"));

            // Releasing req3 completes cleanly and disposes handler B exactly once.
            handlerB.ReleaseAll();
            var responseB = await req3;
            Assert.Equal(HttpStatusCode.OK, responseB.StatusCode);
            await handlerB.DisposedTask.WaitAsync(TimeSpan.FromSeconds(5));
            Assert.Equal(1, handlerB.DisposeCount);
        }
        finally
        {
            ProxySettings.Configure(previous);
        }
    }

    private static async Task WaitUntilAsync(Func<bool> predicate, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (!predicate())
        {
            if (DateTime.UtcNow >= deadline)
            {
                throw new TimeoutException("Timed out waiting for condition.");
            }
            await Task.Delay(10);
        }
    }

    private sealed class BlockingTestHandler : HttpMessageHandler
    {
        private readonly string _key;
        private readonly TaskCompletionSource _gate = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly TaskCompletionSource _disposed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        private int _inFlight;
        private int _disposeCount;

        public BlockingTestHandler(string key) => _key = key;

        public int DisposeCount => Volatile.Read(ref _disposeCount);
        public Task DisposedTask => _disposed.Task;

        public async Task WaitForInFlightCountAsync(int expected, TimeSpan timeout)
        {
            await WaitUntilAsync(() => Volatile.Read(ref _inFlight) >= expected, timeout);
        }

        public void ReleaseAll() => _gate.TrySetResult();

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeCount) > 0, this);
            Interlocked.Increment(ref _inFlight);
            await _gate.Task.WaitAsync(cancellationToken).ConfigureAwait(false);
            ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposeCount) > 0, this);
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(_key),
            };
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                Interlocked.Increment(ref _disposeCount);
                _disposed.TrySetResult();
            }
            base.Dispose(disposing);
        }
    }
}
