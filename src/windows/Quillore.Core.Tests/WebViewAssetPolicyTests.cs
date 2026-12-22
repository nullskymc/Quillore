using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class WebViewAssetPolicyTests : IDisposable
{
    private readonly string _tempRoot;

    public WebViewAssetPolicyTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-asset-policy-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Theory]
    [InlineData("ABCD1234")]
    [InlineData("ann_1-2")]
    [InlineData("a")]
    [InlineData("Z9_-0")]
    [InlineData("fig-2026_01_01")]
    public void IsValidFigureKey_AllowsStrictAllowlistKeys(string key)
    {
        Assert.True(WebViewAssetPolicy.IsValidFigureKey(key));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData(".")]
    [InlineData("..")]
    [InlineData("../secret")]
    [InlineData(@"..\secret")]
    [InlineData("../../secret")]
    [InlineData("sub/key")]
    [InlineData(@"sub\key")]
    [InlineData(@"C:\Windows\win")]
    [InlineData("C:/Windows/win")]
    [InlineData(@"\\server\share\img")]
    [InlineData("key.png")]
    [InlineData("key with space")]
    [InlineData("key\n")]
    [InlineData("key\r\n")]
    [InlineData("key\0")]
    [InlineData("%2E%2E")]
    [InlineData("foo%2Fbar")]
    public void IsValidFigureKey_RejectsInvalidAndTraversalKeys(string? key)
    {
        Assert.False(WebViewAssetPolicy.IsValidFigureKey(key));
    }

    [Theory]
    [InlineData("ABCD1234")]
    [InlineData("ann_key-01")]
    public void ResolveSafeFigurePath_ConfinesValidKeysToFiguresDirectory(string key)
    {
        var resolved = WebViewAssetPolicy.ResolveSafeFigurePath(_tempRoot, key);
        var expected = Path.GetFullPath(Path.Combine(_tempRoot, ".quillore", "figures", $"{key}.png"));

        Assert.Equal(expected, resolved);
    }

    [Theory]
    [InlineData("../secret")]
    [InlineData("../../secret")]
    [InlineData(@"..\secret")]
    [InlineData(@"..\..\secret")]
    [InlineData("sub/nested")]
    [InlineData(@"sub\nested")]
    [InlineData(@"C:\Windows\System32\calc")]
    [InlineData("C:/Windows/System32/calc")]
    [InlineData(@"\\server\share\secret")]
    [InlineData("..")]
    [InlineData(".")]
    [InlineData("")]
    [InlineData(null)]
    public void ResolveSafeFigurePath_ThrowsUnauthorizedForTraversalAndInvalidKeys(string? key)
    {
        Assert.Throws<UnauthorizedAccessException>(() =>
            WebViewAssetPolicy.ResolveSafeFigurePath(_tempRoot, key));
    }

    [Theory]
    [InlineData("%2E%2E%2Fsecret")]
    [InlineData("%2E%2E%5Csecret")]
    [InlineData("%2e%2e%2f%2e%2e%2fsecret")]
    [InlineData("foo%2Fbar")]
    [InlineData("foo%5Cbar")]
    [InlineData("%2E%2E")]
    [InlineData("C%3A%5CWindows%5Cwin")]
    [InlineData("foo%252Fbar")]
    public void ResolveSafeFigurePath_RejectsPercentEncodedEscapesAfterUnescaping(string rawSegment)
    {
        var unescaped = Uri.UnescapeDataString(rawSegment);

        Assert.Throws<UnauthorizedAccessException>(() =>
            WebViewAssetPolicy.ResolveSafeFigurePath(_tempRoot, unescaped));
    }

    [Fact]
    public void VaultDatabase_ResolveSafeFigurePath_ConfinesToFiguresDirectory()
    {
        using var db = new VaultDatabase(_tempRoot);

        var valid = db.ResolveSafeFigurePath("FIG_123-abc");
        Assert.Equal(
            Path.GetFullPath(Path.Combine(db.VaultRoot, ".quillore", "figures", "FIG_123-abc.png")),
            valid);

        // Intra-vault traversal (would stay inside VaultRoot, but must NOT escape .quillore/figures)
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafeFigurePath("../../library"));
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafeFigurePath("../library"));
        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafeFigurePath(@"C:\secret"));
    }

    [Theory]
    [InlineData("../outside.pdf")]
    [InlineData(@"..\outside.pdf")]
    [InlineData("library/../../outside.pdf")]
    [InlineData(@"library\..\..\outside.pdf")]
    [InlineData(@"C:\Windows\win.ini")]
    [InlineData("C:/Windows/win.ini")]
    [InlineData(@"\\server\share\file.pdf")]
    [InlineData("//server/share/file.pdf")]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData(".")]
    public void VaultDatabase_ResolveSafePath_ThrowsUnauthorizedOnEscapeOrAbsolutePaths(string relPath)
    {
        using var db = new VaultDatabase(_tempRoot);

        Assert.Throws<UnauthorizedAccessException>(() => db.ResolveSafePath(relPath));
    }

    [Fact]
    public void VaultDatabase_ResolveSafePath_AllowsValidRelativePathsInsideVault()
    {
        using var db = new VaultDatabase(_tempRoot);

        var resolved = db.ResolveSafePath("library/ITEM1/paper.pdf");
        var expected = Path.GetFullPath(Path.Combine(db.VaultRoot, "library", "ITEM1", "paper.pdf"));

        Assert.Equal(expected, resolved);
    }

    [Fact]
    public void AssetRangeResponse_Forbidden_Returns403WithOriginHeaderAndNoStream()
    {
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        using var response = AssetRangeResponse.Forbidden(origin);

        Assert.Equal(403, response.StatusCode);
        Assert.Equal("Forbidden", response.ReasonPhrase);
        Assert.Equal(origin, response.Headers);
        Assert.Null(response.Stream);
        Assert.Equal(0, response.ContentLength);
    }

    [Fact]
    public void TryFindWebDist_ReturnsNullWhenNeitherWebDistNorSrcWebDistExists()
    {
        var isolatedBase = Path.Combine(_tempRoot, "isolated", "bin");
        Directory.CreateDirectory(isolatedBase);

        var found = WebViewAssetPolicy.TryFindWebDist(isolatedBase);

        Assert.Null(found);
    }

    [Fact]
    public void TryFindWebDist_FindsBundledWebDistFirst()
    {
        var repoRoot = Path.Combine(_tempRoot, "repo");
        var devDist = Path.Combine(repoRoot, "src", "web", "dist");
        var binDir = Path.Combine(repoRoot, "bin");
        var bundled = Path.Combine(binDir, "WebDist");
        Directory.CreateDirectory(devDist);
        Directory.CreateDirectory(bundled);

        var found = WebViewAssetPolicy.TryFindWebDist(binDir);

        Assert.Equal(Path.GetFullPath(bundled), Path.GetFullPath(found!));
    }

    [Fact]
    public void TryFindWebDist_WalksAncestorsForSrcWebDist()
    {
        var repoRoot = Path.Combine(_tempRoot, "repo-walk");
        var devDist = Path.Combine(repoRoot, "src", "web", "dist");
        var binDir = Path.Combine(repoRoot, "src", "windows", "Quillore.Windows", "bin", "Debug");
        Directory.CreateDirectory(devDist);
        Directory.CreateDirectory(binDir);

        var found = WebViewAssetPolicy.TryFindWebDist(binDir);

        Assert.Equal(Path.GetFullPath(devDist), Path.GetFullPath(found!));
    }
}
