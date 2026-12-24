using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Manages registering the bundled <c>cli\quillore.exe</c> directory in the current user's
/// Windows <c>PATH</c> environment variable (no admin privileges required).
/// </summary>
public static class CliPathInstaller
{
    private const string EnvironmentSubKey = "Environment";
    private const string PathValueName = "Path";
    private const uint HwndBroadcast = 0xFFFF;
    private const uint WmSettingChange = 0x001A;
    private const uint SmtoAbortIfHung = 0x0002;

    public const string ProtocolScheme = QuilloreDeepLink.Scheme;
    public const string ProtocolRegistrySubKey = @"Software\Classes\quillore";
    public const string ProtocolDescription = "URL:Quillore Protocol";

    public interface IProtocolRegistryStore
    {
        void SetValue(string subKeyPath, string? valueName, string value);
        string? GetValue(string subKeyPath, string? valueName);
        void DeleteSubKeyTree(string subKeyPath);
    }

    private sealed class WindowsCurrentUserRegistryStore : IProtocolRegistryStore
    {
        public static readonly WindowsCurrentUserRegistryStore Instance = new();

        public void SetValue(string subKeyPath, string? valueName, string value)
        {
            if (!OperatingSystem.IsWindows()) return;
            using var key = Registry.CurrentUser.CreateSubKey(subKeyPath, writable: true);
            key.SetValue(valueName ?? "", value, RegistryValueKind.String);
        }

        public string? GetValue(string subKeyPath, string? valueName)
        {
            if (!OperatingSystem.IsWindows()) return null;
            using var key = Registry.CurrentUser.OpenSubKey(subKeyPath, writable: false);
            return key?.GetValue(valueName ?? "") as string;
        }

        public void DeleteSubKeyTree(string subKeyPath)
        {
            if (!OperatingSystem.IsWindows()) return;
            Registry.CurrentUser.DeleteSubKeyTree(subKeyPath, throwOnMissingSubKey: false);
        }
    }

    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern IntPtr SendMessageTimeoutW(
        IntPtr hWnd,
        uint msg,
        UIntPtr wParam,
        string lParam,
        uint fuFlags,
        uint uTimeout,
        out UIntPtr lpdwResult);

    public static string GetBundledCliDir() =>
        Path.Combine(AppContext.BaseDirectory, "cli");

    public static string GetBundledCliPath() =>
        Path.Combine(GetBundledCliDir(), "quillore.exe");

    public static string GetBundledAppPath() =>
        Path.Combine(AppContext.BaseDirectory, "Quillore.exe");

    public static string BuildProtocolCommand(string appExePath) =>
        $"\"{Path.GetFullPath(appExePath)}\" \"%1\"";

    public static string BuildProtocolIcon(string appExePath) =>
        $"\"{Path.GetFullPath(appExePath)}\",0";

    /// <summary>
    /// Registers the per-user <c>quillore://</c> URI protocol under
    /// <c>HKCU\Software\Classes\quillore</c> (no administrator privileges required).
    /// </summary>
    public static void RegisterProtocol(string? appExePath = null, IProtocolRegistryStore? registryStore = null)
    {
        var resolvedApp = string.IsNullOrWhiteSpace(appExePath) ? GetBundledAppPath() : appExePath;
        var fullAppPath = Path.GetFullPath(resolvedApp);
        var store = registryStore ?? WindowsCurrentUserRegistryStore.Instance;

        store.SetValue(ProtocolRegistrySubKey, "", ProtocolDescription);
        store.SetValue(ProtocolRegistrySubKey, "URL Protocol", "");
        store.SetValue($@"{ProtocolRegistrySubKey}\DefaultIcon", "", BuildProtocolIcon(fullAppPath));
        store.SetValue($@"{ProtocolRegistrySubKey}\shell\open\command", "", BuildProtocolCommand(fullAppPath));
    }

    public static bool TryRegisterProtocol(string? appExePath = null, IProtocolRegistryStore? registryStore = null)
    {
        try
        {
            var resolvedApp = string.IsNullOrWhiteSpace(appExePath) ? GetBundledAppPath() : appExePath;
            if (registryStore is null && !OperatingSystem.IsWindows())
            {
                return false;
            }
            if (registryStore is null && !File.Exists(resolvedApp))
            {
                return false;
            }
            RegisterProtocol(resolvedApp, registryStore);
            return true;
        }
        catch
        {
            return false;
        }
    }

    public static void UnregisterProtocol(IProtocolRegistryStore? registryStore = null)
    {
        var store = registryStore ?? WindowsCurrentUserRegistryStore.Instance;
        store.DeleteSubKeyTree(ProtocolRegistrySubKey);
    }

    public static bool IsProtocolRegistered(string? appExePath = null, IProtocolRegistryStore? registryStore = null)
    {
        var store = registryStore ?? WindowsCurrentUserRegistryStore.Instance;
        var command = store.GetValue($@"{ProtocolRegistrySubKey}\shell\open\command", "");
        if (string.IsNullOrWhiteSpace(command)) return false;
        if (string.IsNullOrWhiteSpace(appExePath)) return true;
        return string.Equals(command.Trim(), BuildProtocolCommand(appExePath), StringComparison.OrdinalIgnoreCase);
    }

    public static object GetStatus()
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var bundledPath = GetBundledCliPath();
        bool bundled = File.Exists(bundledPath);

        var userEntries = SplitPath(ReadUserPath());
        var procEntries = SplitPath(Environment.GetEnvironmentVariable(PathValueName, EnvironmentVariableTarget.Process));

        bool inUser = ContainsDir(userEntries, cliDir);
        bool inProc = ContainsDir(procEntries, cliDir);
        string? otherCli = FindOtherQuilloreCli(userEntries, cliDir);

        string installed;
        string? target = null;
        if (inUser && bundled)
        {
            installed = "linked";
            target = bundledPath;
        }
        else if (otherCli is not null)
        {
            installed = "otherLink";
            target = otherCli;
        }
        else
        {
            installed = "none";
        }

        return new
        {
            bundled,
            bundledPath,
            linkPath = cliDir,
            installed,
            target,
            pathContainsBin = inUser || inProc,
        };
    }

    public static object Install(bool force = false)
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var bundledPath = GetBundledCliPath();
        if (!File.Exists(bundledPath))
        {
            throw new FileNotFoundException($"Bundled CLI not found at {bundledPath}");
        }

        var rawUserPath = ReadUserPath();
        var userEntries = SplitPath(rawUserPath);
        var otherCli = FindOtherQuilloreCli(userEntries, cliDir);
        if (otherCli is not null && !force)
        {
            throw new InvalidOperationException($"Another quillore.exe already exists in PATH: {otherCli}");
        }

        var newPath = BuildInstalledPath(rawUserPath, cliDir, force);
        WriteUserPath(newPath);
        TryRegisterProtocol();
        BroadcastEnvironmentChange();
        return GetStatus();
    }

    public static object Uninstall()
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var rawUserPath = ReadUserPath();
        var newPath = BuildUninstalledPath(rawUserPath, cliDir);

        WriteUserPath(newPath);
        try { UnregisterProtocol(); } catch { }
        BroadcastEnvironmentChange();
        return GetStatus();
    }

    public static List<string> SplitPath(string? raw) =>
        (raw ?? "")
            .Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .ToList();

    public static string? TryNormalizeDir(string? dir, Func<string, string>? expandEnvironmentVariables = null)
    {
        if (string.IsNullOrWhiteSpace(dir)) return null;

        var trimmed = dir.Trim();
        while (trimmed.Length >= 2 && trimmed[0] == '"' && trimmed[^1] == '"')
        {
            trimmed = trimmed[1..^1].Trim();
        }

        if (string.IsNullOrWhiteSpace(trimmed) || trimmed.IndexOf('\0') >= 0) return null;

        try
        {
            var expanded = (expandEnvironmentVariables ?? Environment.ExpandEnvironmentVariables)(trimmed);
            if (string.IsNullOrWhiteSpace(expanded) || expanded.IndexOf('\0') >= 0) return null;
            return Path.GetFullPath(expanded).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }
        catch
        {
            return null;
        }
    }

    public static string BuildInstalledPath(
        string? rawUserPath,
        string cliDir,
        bool force,
        Func<string, string>? expandEnvironmentVariables = null)
    {
        var normalizedCliDir = TryNormalizeDir(cliDir, expandEnvironmentVariables) ?? cliDir;
        var updated = new List<string>();
        foreach (var entry in SplitPath(rawUserPath))
        {
            var norm = TryNormalizeDir(entry, expandEnvironmentVariables);
            if (norm is not null && string.Equals(norm, normalizedCliDir, StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }
            updated.Add(entry);
        }

        if (force)
        {
            updated.Insert(0, normalizedCliDir);
        }
        else
        {
            updated.Add(normalizedCliDir);
        }

        return string.Join(';', updated);
    }

    public static string BuildUninstalledPath(
        string? rawUserPath,
        string cliDir,
        Func<string, string>? expandEnvironmentVariables = null)
    {
        var normalizedCliDir = TryNormalizeDir(cliDir, expandEnvironmentVariables) ?? cliDir;
        var updated = SplitPath(rawUserPath)
            .Where(e =>
            {
                var norm = TryNormalizeDir(e, expandEnvironmentVariables);
                return norm is null || !string.Equals(norm, normalizedCliDir, StringComparison.OrdinalIgnoreCase);
            })
            .ToList();

        return string.Join(';', updated);
    }

    public static bool ContainsDir(
        IEnumerable<string> entries,
        string targetDir,
        Func<string, string>? expandEnvironmentVariables = null)
    {
        var normalizedTarget = TryNormalizeDir(targetDir, expandEnvironmentVariables) ?? targetDir;
        return entries.Any(e =>
        {
            var norm = TryNormalizeDir(e, expandEnvironmentVariables);
            return norm is not null && string.Equals(norm, normalizedTarget, StringComparison.OrdinalIgnoreCase);
        });
    }

    public static string? FindOtherQuilloreCli(
        IEnumerable<string> entries,
        string currentCliDir,
        Func<string, string>? expandEnvironmentVariables = null)
    {
        var normalizedCurrent = TryNormalizeDir(currentCliDir, expandEnvironmentVariables) ?? currentCliDir;
        foreach (var entry in entries)
        {
            var norm = TryNormalizeDir(entry, expandEnvironmentVariables);
            if (norm is null || string.Equals(norm, normalizedCurrent, StringComparison.OrdinalIgnoreCase)) continue;
            try
            {
                var candidate = Path.Combine(norm, "quillore.exe");
                if (File.Exists(candidate)) return candidate;
            }
            catch { }
        }
        return null;
    }

    private static string NormalizeDir(string dir) =>
        TryNormalizeDir(dir) ?? Path.GetFullPath(dir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

    private static string? ReadUserPath()
    {
        if (!OperatingSystem.IsWindows())
        {
            return Environment.GetEnvironmentVariable(PathValueName, EnvironmentVariableTarget.User);
        }

        using var key = Registry.CurrentUser.OpenSubKey(EnvironmentSubKey, writable: false);
        return key?.GetValue(PathValueName, null, RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
    }

    private static void WriteUserPath(string value)
    {
        if (!OperatingSystem.IsWindows())
        {
            Environment.SetEnvironmentVariable(PathValueName, value, EnvironmentVariableTarget.User);
            return;
        }

        using var key = Registry.CurrentUser.CreateSubKey(EnvironmentSubKey, writable: true);
        key.SetValue(PathValueName, value, RegistryValueKind.ExpandString);
    }

    private static void BroadcastEnvironmentChange()
    {
        try
        {
            if (!OperatingSystem.IsWindows()) return;
            SendMessageTimeoutW(
                new IntPtr(HwndBroadcast),
                WmSettingChange,
                UIntPtr.Zero,
                EnvironmentSubKey,
                SmtoAbortIfHung,
                2000,
                out _);
        }
        catch { }
    }
}
