namespace Quillore.Windows.Bridge;

/// <summary>
/// Resolves the per-user WebView2 user data folder for unpackaged Windows installs so
/// WebView2 never attempts to write profile data beside <c>Quillore.exe</c>.
/// </summary>
public static class WebViewUserDataFolder
{
    public const string EnvironmentVariableName = "WEBVIEW2_USER_DATA_FOLDER";

    public static string Resolve() =>
        Resolve(
            Environment.GetEnvironmentVariable(EnvironmentVariableName),
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            Path.GetTempPath());

    public static string Resolve(
        string? overrideFolder,
        string? localApplicationData,
        string? tempPath = null)
    {
        if (!string.IsNullOrWhiteSpace(overrideFolder))
        {
            return overrideFolder.Trim();
        }

        if (!string.IsNullOrWhiteSpace(localApplicationData))
        {
            return Path.Combine(localApplicationData.Trim(), "Quillore", "WebView2");
        }

        var fallbackRoot = string.IsNullOrWhiteSpace(tempPath)
            ? Path.GetTempPath()
            : tempPath.Trim();

        return Path.Combine(fallbackRoot, "Quillore", "WebView2");
    }
}
