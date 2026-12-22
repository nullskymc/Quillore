using Quillore.Windows.Bridge;
using Xunit;

namespace Quillore.Core.Tests;

public class WebViewOriginPolicyTests
{
    [Theory]
    [InlineData("https://quillore.local")]
    [InlineData("https://quillore.local/")]
    [InlineData("https://quillore.local/index.html")]
    [InlineData("https://quillore.local/index.html?standalone=1&item=ABC123&page=4")]
    [InlineData("https://QUILLORE.LOCAL/index.html")]
    [InlineData("https://quillore.local:443/index.html")]
    public void IsTrustedAppOrigin_AllowsExactAppOrigin(string uri)
    {
        Assert.True(WebViewOriginPolicy.IsTrustedAppOrigin(uri));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("/index.html")]
    [InlineData("about:blank")]
    [InlineData("about:srcdoc")]
    [InlineData("blob:https://quillore.local/550e8400-e29b-41d4-a716-446655440000")]
    [InlineData("data:text/html,<h1>hi</h1>")]
    [InlineData("file:///C:/Users/test/index.html")]
    [InlineData("javascript:alert(1)")]
    [InlineData("http://quillore.local/index.html")]
    [InlineData("https://quillore.local:8443/index.html")]
    [InlineData("https://quillore.local.evil.invalid/index.html")]
    [InlineData("https://evil.invalid/quillore.local")]
    [InlineData("https://user@quillore.local/index.html")]
    [InlineData("https://quillore-asset.local/pdf/ABC")]
    [InlineData("https://example.invalid/")]
    public void IsTrustedAppOrigin_RejectsUntrustedOrigins(string? uri)
    {
        Assert.False(WebViewOriginPolicy.IsTrustedAppOrigin(uri));
    }

    [Theory]
    [InlineData("https://quillore.local/index.html", false)]
    [InlineData("https://quillore.local/index.html?standalone=1&item=KEY", true)]
    public void EvaluateNavigation_AllowsTrustedAppOrigin(string uri, bool userInitiated)
    {
        var decision = WebViewOriginPolicy.EvaluateNavigation(uri, userInitiated, out var externalUri);

        Assert.Equal(WebViewNavigationDecision.Allow, decision);
        Assert.Null(externalUri);
    }

    [Theory]
    [InlineData("https://example.invalid/paper")]
    [InlineData("http://example.invalid/paper?q=1")]
    public void EvaluateNavigation_CancelsAndOpensExternalForUserInitiatedHttpLinks(string uri)
    {
        var decision = WebViewOriginPolicy.EvaluateNavigation(uri, isUserInitiated: true, out var externalUri);

        Assert.Equal(WebViewNavigationDecision.CancelAndOpenExternal, decision);
        Assert.NotNull(externalUri);
        Assert.Equal(new Uri(uri), externalUri);
    }

    [Theory]
    [InlineData("https://example.invalid/paper")]
    [InlineData("http://example.invalid/paper")]
    public void EvaluateNavigation_CancelsWithoutOpeningForNonUserInitiatedExternalNavigation(string uri)
    {
        var decision = WebViewOriginPolicy.EvaluateNavigation(uri, isUserInitiated: false, out var externalUri);

        Assert.Equal(WebViewNavigationDecision.Cancel, decision);
        Assert.Null(externalUri);
    }

    [Theory]
    [InlineData("file:///C:/Windows/System32/calc.exe")]
    [InlineData("javascript:alert(1)")]
    [InlineData("data:text/html,<h1>x</h1>")]
    [InlineData("mailto:test@example.invalid")]
    [InlineData("about:blank")]
    [InlineData("quillore://open?item=123")]
    [InlineData("ms-settings:windowsupdate")]
    [InlineData("not a uri")]
    public void EvaluateNavigation_CancelsWithoutOpeningDisallowedSchemes(string uri)
    {
        var decision = WebViewOriginPolicy.EvaluateNavigation(uri, isUserInitiated: true, out var externalUri);

        Assert.Equal(WebViewNavigationDecision.Cancel, decision);
        Assert.Null(externalUri);
    }

    [Theory]
    [InlineData("https://arxiv.org/abs/2401.00001")]
    [InlineData("http://example.invalid/docs")]
    public void TryEvaluateNewWindow_OpensValidatedHttpAndHttpsUris(string uri)
    {
        var shouldOpen = WebViewOriginPolicy.TryEvaluateNewWindow(uri, out var externalUri);

        Assert.True(shouldOpen);
        Assert.Equal(new Uri(uri), externalUri);
    }

    [Theory]
    [InlineData("https://quillore.local/index.html")]
    [InlineData("file:///C:/temp/test.html")]
    [InlineData("javascript:alert(1)")]
    [InlineData("data:text/html,hi")]
    [InlineData("mailto:user@example.invalid")]
    [InlineData("about:blank")]
    [InlineData("custom-scheme://launch")]
    [InlineData("")]
    [InlineData(null)]
    public void TryEvaluateNewWindow_RejectsAppOriginAndNonHttpSchemes(string? uri)
    {
        var shouldOpen = WebViewOriginPolicy.TryEvaluateNewWindow(uri, out var externalUri);

        Assert.False(shouldOpen);
        Assert.Null(externalUri);
    }
}
