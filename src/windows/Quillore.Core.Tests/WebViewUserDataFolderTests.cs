using Quillore.Windows.Bridge;
using Xunit;

namespace Quillore.Core.Tests;

public class WebViewUserDataFolderTests
{
    [Fact]
    public void Resolve_UsesLocalApplicationDataByDefault()
    {
        var localAppData = Path.Combine("C:", "Users", "alice", "AppData", "Local");

        var resolved = WebViewUserDataFolder.Resolve(
            overrideFolder: null,
            localApplicationData: localAppData,
            tempPath: Path.Combine("C:", "Temp"));

        Assert.Equal(Path.Combine(localAppData, "Quillore", "WebView2"), resolved);
    }

    [Fact]
    public void Resolve_HonorsEnvironmentOverride()
    {
        var overrideDir = Path.Combine("D:", "Portable", "QuilloreProfile");

        var resolved = WebViewUserDataFolder.Resolve(
            overrideFolder: overrideDir,
            localApplicationData: Path.Combine("C:", "Users", "alice", "AppData", "Local"),
            tempPath: Path.Combine("C:", "Temp"));

        Assert.Equal(overrideDir, resolved);
    }

    [Fact]
    public void Resolve_TrimsWhitespaceFromOverrideAndBasePaths()
    {
        var overrideDir = Path.Combine("D:", "Custom", "WebView2");
        var localAppData = Path.Combine("C:", "Users", "alice", "AppData", "Local");
        var tempDir = Path.Combine("C:", "Temp");

        Assert.Equal(
            overrideDir,
            WebViewUserDataFolder.Resolve($"  {overrideDir}\t\n", localAppData, tempDir));

        Assert.Equal(
            Path.Combine(localAppData, "Quillore", "WebView2"),
            WebViewUserDataFolder.Resolve("   ", $"  {localAppData}  ", tempDir));

        Assert.Equal(
            Path.Combine(tempDir, "Quillore", "WebView2"),
            WebViewUserDataFolder.Resolve(null, "   ", $"  {tempDir}  "));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    public void Resolve_FallsBackToTempPathWhenLocalApplicationDataIsEmpty(string? localAppData)
    {
        var tempDir = Path.Combine("C:", "Temp");

        var resolved = WebViewUserDataFolder.Resolve(
            overrideFolder: null,
            localApplicationData: localAppData,
            tempPath: tempDir);

        Assert.Equal(Path.Combine(tempDir, "Quillore", "WebView2"), resolved);
    }

    [Fact]
    public void Resolve_FallsBackToSystemTempPathWhenBothLocalApplicationDataAndTempPathAreEmpty()
    {
        var resolved = WebViewUserDataFolder.Resolve(
            overrideFolder: " ",
            localApplicationData: "",
            tempPath: " ");

        Assert.Equal(Path.Combine(Path.GetTempPath(), "Quillore", "WebView2"), resolved);
    }
}
