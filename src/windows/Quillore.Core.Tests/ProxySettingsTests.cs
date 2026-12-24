using System.Collections.Concurrent;
using System.Net;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class ProxySettingsTests
{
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
        using var direct = ProxySettings.CreateHandler("direct");
        Assert.False(direct.UseProxy);
        Assert.Null(direct.Proxy);

        using var system = ProxySettings.CreateHandler("");
        Assert.True(system.UseProxy);
        Assert.Same(HttpClient.DefaultProxy, system.Proxy);

        using var explicitProxy = ProxySettings.CreateHandler("http://127.0.0.1:7890");
        Assert.True(explicitProxy.UseProxy);
        var webProxy = Assert.IsType<WebProxy>(explicitProxy.Proxy);
        Assert.Equal(new Uri("http://127.0.0.1:7890"), webProxy.Address);
        Assert.True(webProxy.BypassProxyOnLocal);
        Assert.Null(webProxy.Credentials);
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
