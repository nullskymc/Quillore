using System.Text.Json;
using System.Text.Json.Nodes;

namespace Quillore.Windows.Core;

/// <summary>
/// Persists and resolves the active Quillore vault path shared by both the WinUI app
/// and the <c>quillore.exe</c> CLI.
/// </summary>
public static class VaultConfigStore
{
    private static readonly object ConfigLock = new();
    private static readonly JsonSerializerOptions WriteJsonOptions = new() { WriteIndented = true };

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

    public static string NormalizeVaultKey(string vaultRoot)
    {
        var trimmed = vaultRoot.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            return string.Empty;
        }

        try
        {
            var full = Path.GetFullPath(ExpandHome(trimmed));
            return Path.TrimEndingDirectorySeparator(full);
        }
        catch
        {
            return trimmed;
        }
    }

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

    public static void SaveVaultRoot(string vaultRoot) =>
        SaveVaultRoot(vaultRoot, WindowsConfigPath());

    public static void SaveVaultRoot(string vaultRoot, string configPath)
    {
        var full = Path.GetFullPath(vaultRoot);
        MutateConfigObject(configPath, root =>
        {
            root["vaultRoot"] = full;
        });
    }

    internal static JsonObject ReadConfigObject(string configPath)
    {
        lock (ConfigLock)
        {
            return ReadConfigObjectUnlocked(configPath);
        }
    }

    internal static void MutateConfigObject(string configPath, Action<JsonObject> mutate)
    {
        lock (ConfigLock)
        {
            var root = ReadConfigObjectUnlocked(configPath);
            mutate(root);
            WriteConfigObjectUnlocked(configPath, root);
        }
    }

    private static JsonObject ReadConfigObjectUnlocked(string configPath)
    {
        try
        {
            if (!File.Exists(configPath)) return new JsonObject();
            var raw = File.ReadAllText(configPath);
            if (string.IsNullOrWhiteSpace(raw)) return new JsonObject();
            var node = JsonNode.Parse(raw);
            return node as JsonObject ?? new JsonObject();
        }
        catch
        {
            return new JsonObject();
        }
    }

    private static void WriteConfigObjectUnlocked(string configPath, JsonObject root)
    {
        var dir = Path.GetDirectoryName(configPath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        var tempPath = configPath + $".{Guid.NewGuid():N}.tmp";
        try
        {
            var payload = root.ToJsonString(WriteJsonOptions);
            File.WriteAllText(tempPath, payload);
            File.Move(tempPath, configPath, overwrite: true);
        }
        catch
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            throw;
        }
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
