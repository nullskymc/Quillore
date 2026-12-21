using System.Text.Json;

namespace Quillore.Windows.Core;

/// <summary>
/// Persists and resolves the active Quillore vault path shared by both the WinUI app
/// and the <c>quillore.exe</c> CLI.
/// </summary>
public static class VaultConfigStore
{
    public static string DefaultVaultDir() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Quillore",
            "Vault");

    public static string WindowsConfigPath() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Quillore",
            "config.json");

    public static string UnixStyleConfigPath() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            ".config",
            "quillore",
            "config.json");

    public static string ResolveVaultRoot(string? explicitVault)
    {
        if (!string.IsNullOrWhiteSpace(explicitVault))
        {
            return Path.GetFullPath(ExpandHome(explicitVault.Trim()));
        }

        var fromWin = ReadVaultRoot(WindowsConfigPath());
        if (!string.IsNullOrWhiteSpace(fromWin))
        {
            return Path.GetFullPath(ExpandHome(fromWin));
        }

        var fromUnix = ReadVaultRoot(UnixStyleConfigPath());
        if (!string.IsNullOrWhiteSpace(fromUnix))
        {
            return Path.GetFullPath(ExpandHome(fromUnix));
        }

        return DefaultVaultDir();
    }

    public static void SaveVaultRoot(string vaultRoot)
    {
        var full = Path.GetFullPath(vaultRoot);
        var configPath = WindowsConfigPath();
        var dir = Path.GetDirectoryName(configPath)!;
        Directory.CreateDirectory(dir);

        var tempPath = configPath + $".{Guid.NewGuid():N}.tmp";
        var payload = JsonSerializer.Serialize(
            new { vaultRoot = full },
            new JsonSerializerOptions { WriteIndented = true });
        File.WriteAllText(tempPath, payload);
        File.Move(tempPath, configPath, overwrite: true);
    }

    public static string ExpandHome(string path)
    {
        if (path == "~")
        {
            return Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        }
        if (path.StartsWith("~/", StringComparison.Ordinal) || path.StartsWith("~\\", StringComparison.Ordinal))
        {
            return Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                path[2..]);
        }
        return path;
    }

    private static string? ReadVaultRoot(string configPath)
    {
        try
        {
            if (!File.Exists(configPath)) return null;
            using var doc = JsonDocument.Parse(File.ReadAllText(configPath));
            if (doc.RootElement.ValueKind == JsonValueKind.Object
                && doc.RootElement.TryGetProperty("vaultRoot", out var vr)
                && vr.ValueKind == JsonValueKind.String)
            {
                var value = vr.GetString()?.Trim();
                return string.IsNullOrEmpty(value) ? null : value;
            }
        }
        catch { }
        return null;
    }
}
