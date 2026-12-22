using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class GoogleDriveClientTests
{
    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _items = new();

        public void Set(string service, string account, string secret) => _items[(service, account)] = secret;
        public string? Get(string service, string account) => _items.TryGetValue((service, account), out var val) ? val : null;
        public void Delete(string service, string account) => _items.Remove((service, account));
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _handler;

        public StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> handler) => _handler = handler;

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
            => Task.FromResult(_handler(request));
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
}
