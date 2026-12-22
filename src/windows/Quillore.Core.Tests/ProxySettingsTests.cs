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
    }
}
