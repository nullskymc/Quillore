using Quillore.Windows.Bridge;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class WebViewStartupScriptTests
{
    [Fact]
    public void BuildStartupScript_SetsAssetBaseAndGuardsNullDocumentElement()
    {
        var script = WebViewStartupScript.BuildStartupScript("quillore-asset.local", nativeVibrancySupported: true);

        Assert.Contains("window.__QUILLORE_ASSET_BASE__ = \"https://quillore-asset.local\";", script);
        Assert.Contains("var root = document.documentElement;", script);
        Assert.Contains("if (!root || !root.dataset)", script);
        Assert.Contains("document.addEventListener('readystatechange', apply);", script);
        Assert.Contains("document.addEventListener('DOMContentLoaded', apply, { once: true });", script);
        Assert.Contains("typeof MutationObserver === 'function'", script);
        Assert.Contains("root.dataset.platform = 'windows';", script);
        Assert.DoesNotContain("document.documentElement.dataset.", script);
    }

    [Fact]
    public void BuildStartupScript_SetsNativeVibrancyTrueWhenMicaSupported()
    {
        var script = WebViewStartupScript.BuildStartupScript("quillore-asset.local", nativeVibrancySupported: true);

        Assert.Contains("root.dataset.nativeVibrancy = 'true';", script);
        Assert.DoesNotContain("root.dataset.nativeVibrancy = 'false';", script);
    }

    [Fact]
    public void BuildStartupScript_SetsNativeVibrancyFalseWhenMicaUnsupported()
    {
        var script = WebViewStartupScript.BuildStartupScript("quillore-asset.local", nativeVibrancySupported: false);

        Assert.Contains("root.dataset.nativeVibrancy = 'false';", script);
        Assert.DoesNotContain("root.dataset.nativeVibrancy = 'true';", script);
    }

    [Fact]
    public void BuildStartupScript_CleansUpListenersAndObserverAfterApplying()
    {
        var script = WebViewStartupScript.BuildStartupScript("quillore-asset.local", nativeVibrancySupported: true);

        Assert.Contains("document.removeEventListener('readystatechange', apply);", script);
        Assert.Contains("document.removeEventListener('DOMContentLoaded', apply);", script);
        Assert.Contains("observer.disconnect();", script);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public void BuildStartupScript_ThrowsOnMissingAssetHost(string? assetHost)
    {
        Assert.ThrowsAny<ArgumentException>(() =>
            WebViewStartupScript.BuildStartupScript(assetHost!, nativeVibrancySupported: true));
    }

    [Fact]
    public void BuildStartupScript_TrimsAndSafelyEncodesAssetHost()
    {
        var script = WebViewStartupScript.BuildStartupScript("  quillore-asset.local  ", nativeVibrancySupported: false);

        Assert.Contains("window.__QUILLORE_ASSET_BASE__ = \"https://quillore-asset.local\";", script);
    }
}
