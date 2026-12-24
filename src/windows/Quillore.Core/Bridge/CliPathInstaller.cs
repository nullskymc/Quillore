using System.Runtime.InteropServices;
using Microsoft.Win32;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Status snapshot returned by <see cref="CliPathInstaller"/> for the desktop CLI settings UI.
/// </summary>
public sealed record CliPathStatus(
    bool bundled,
    string bundledPath,
    string linkPath,
    string installed,
    string? target,
    bool pathContainsBin);

/// <summary>
/// Manages registering the bundled <c>cli\quillore.exe</c> directory in the current user's
/// Windows <c>PATH</c> environment variable (no admin privileges required) while evaluating
/// effective Windows <c>PATH</c> lookup precedence (Machine <c>PATH</c> before User <c>PATH</c>).
/// </summary>
/// <remarks>
/// On Windows, Machine <c>PATH</c> (<c>HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment\Path</c>)
/// always precedes User <c>PATH</c> (<c>HKCU\Environment\Path</c>). Because updating Machine <c>PATH</c>
/// requires administrator privileges, User <c>PATH</c> updates cannot override a <c>quillore.exe</c>
/// present in Machine <c>PATH</c>.
/// </remarks>
public static class CliPathInstaller
{
    private const string UserEnvironmentSubKey = "Environment";
    private const string MachineEnvironmentSubKey = @"SYSTEM\CurrentControlSet\Control\Session Manager\Environment";
    private const string PathValueName = "Path";
    private const uint HwndBroadcast = 0xFFFF;
    private const uint WmSettingChange = 0x001A;
    private const uint SmtoAbortIfHung = 0x0002;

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

    public static CliPathStatus GetStatus()
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var bundledPath = GetBundledCliPath();
        bool bundled = File.Exists(bundledPath);

        return EvaluateStatus(
            cliDir,
            bundledPath,
            bundled,
            ReadMachinePath(),
            ReadUserPath(),
            Environment.GetEnvironmentVariable(PathValueName, EnvironmentVariableTarget.Process));
    }

    public static CliPathStatus EvaluateStatus(
        string cliDir,
        string bundledPath,
        bool bundled,
        string? rawMachinePath,
        string? rawUserPath,
        string? rawProcessPath = null,
        Func<string, string>? expandEnvironmentVariables = null,
        Func<string, bool>? fileExists = null)
    {
        var normalizedCliDir = TryNormalizeDir(cliDir, expandEnvironmentVariables) ?? cliDir;
        var machineEntries = SplitPath(rawMachinePath);
        var userEntries = SplitPath(rawUserPath);
        var procEntries = SplitPath(rawProcessPath);

        bool inMachine = ContainsDir(machineEntries, normalizedCliDir, expandEnvironmentVariables);
        bool inUser = ContainsDir(userEntries, normalizedCliDir, expandEnvironmentVariables);
        bool inProc = ContainsDir(procEntries, normalizedCliDir, expandEnvironmentVariables);

        var exists = fileExists ?? File.Exists;
        string installed = "none";
        string? target = null;

        // Effective Windows PATH order evaluates Machine PATH entries before User PATH entries.
        foreach (var entry in machineEntries.Concat(userEntries))
        {
            var norm = TryNormalizeDir(entry, expandEnvironmentVariables);
            if (norm is null) continue;

            if (string.Equals(norm, normalizedCliDir, StringComparison.OrdinalIgnoreCase))
            {
                if (bundled)
                {
                    installed = "linked";
                    target = bundledPath;
                    break;
                }
                continue;
            }

            try
            {
                var candidate = Path.Combine(norm, "quillore.exe");
                if (exists(candidate))
                {
                    installed = "otherLink";
                    target = candidate;
                    break;
                }
            }
            catch { }
        }

        return new CliPathStatus(
            bundled,
            bundledPath,
            normalizedCliDir,
            installed,
            target,
            inMachine || inUser || inProc);
    }

    public static CliPathStatus Install(bool force = false)
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var bundledPath = GetBundledCliPath();
        if (!File.Exists(bundledPath))
        {
            throw new FileNotFoundException($"Bundled CLI not found at {bundledPath}");
        }

        var rawMachinePath = ReadMachinePath();
        var rawUserPath = ReadUserPath();
        var newPath = ValidateAndBuildInstalledPath(rawMachinePath, rawUserPath, cliDir, force);

        WriteUserPath(newPath);
        BroadcastEnvironmentChange();
        return GetStatus();
    }

    public static string ValidateAndBuildInstalledPath(
        string? rawMachinePath,
        string? rawUserPath,
        string cliDir,
        bool force,
        Func<string, string>? expandEnvironmentVariables = null,
        Func<string, bool>? fileExists = null)
    {
        var machineEntries = SplitPath(rawMachinePath);
        var machineShadow = FindShadowingQuilloreCli(machineEntries, cliDir, expandEnvironmentVariables, fileExists);
        if (machineShadow is not null)
        {
            // User PATH is evaluated after Machine PATH on Windows, so modifying HKCU\Environment\Path
            // cannot override a shadowing quillore.exe in Machine PATH without admin privileges.
            throw new InvalidOperationException(
                force
                    ? $"Cannot override quillore.exe in Machine PATH ({machineShadow}) from User PATH. User PATH cannot override Machine PATH on Windows; remove or update the Machine PATH entry with administrator privileges."
                    : $"Another quillore.exe already exists in Machine PATH ({machineShadow}). User PATH cannot override Machine PATH on Windows.");
        }

        var userEntries = SplitPath(rawUserPath);
        var otherUserCli = FindOtherQuilloreCli(userEntries, cliDir, expandEnvironmentVariables, fileExists);
        if (otherUserCli is not null && !force)
        {
            throw new InvalidOperationException($"Another quillore.exe already exists in PATH: {otherUserCli}");
        }

        return BuildInstalledPath(rawUserPath, cliDir, force, expandEnvironmentVariables);
    }

    public static CliPathStatus Uninstall()
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var rawUserPath = ReadUserPath();
        var newPath = BuildUninstalledPath(rawUserPath, cliDir);

        WriteUserPath(newPath);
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
        Func<string, string>? expandEnvironmentVariables = null,
        Func<string, bool>? fileExists = null)
    {
        var normalizedCurrent = TryNormalizeDir(currentCliDir, expandEnvironmentVariables) ?? currentCliDir;
        var exists = fileExists ?? File.Exists;
        foreach (var entry in entries)
        {
            var norm = TryNormalizeDir(entry, expandEnvironmentVariables);
            if (norm is null || string.Equals(norm, normalizedCurrent, StringComparison.OrdinalIgnoreCase)) continue;
            try
            {
                var candidate = Path.Combine(norm, "quillore.exe");
                if (exists(candidate)) return candidate;
            }
            catch { }
        }
        return null;
    }

    public static string? FindShadowingQuilloreCli(
        IEnumerable<string> entries,
        string currentCliDir,
        Func<string, string>? expandEnvironmentVariables = null,
        Func<string, bool>? fileExists = null)
    {
        var normalizedCurrent = TryNormalizeDir(currentCliDir, expandEnvironmentVariables) ?? currentCliDir;
        var exists = fileExists ?? File.Exists;
        foreach (var entry in entries)
        {
            var norm = TryNormalizeDir(entry, expandEnvironmentVariables);
            if (norm is null) continue;
            if (string.Equals(norm, normalizedCurrent, StringComparison.OrdinalIgnoreCase))
            {
                return null;
            }
            try
            {
                var candidate = Path.Combine(norm, "quillore.exe");
                if (exists(candidate)) return candidate;
            }
            catch { }
        }
        return null;
    }

    private static string NormalizeDir(string dir) =>
        TryNormalizeDir(dir) ?? Path.GetFullPath(dir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

    private static string? ReadMachinePath()
    {
        if (!OperatingSystem.IsWindows())
        {
            return Environment.GetEnvironmentVariable(PathValueName, EnvironmentVariableTarget.Machine);
        }

        try
        {
            using var key = Registry.LocalMachine.OpenSubKey(MachineEnvironmentSubKey, writable: false);
            return key?.GetValue(PathValueName, null, RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
        }
        catch
        {
            return null;
        }
    }

    private static string? ReadUserPath()
    {
        if (!OperatingSystem.IsWindows())
        {
            return Environment.GetEnvironmentVariable(PathValueName, EnvironmentVariableTarget.User);
        }

        using var key = Registry.CurrentUser.OpenSubKey(UserEnvironmentSubKey, writable: false);
        return key?.GetValue(PathValueName, null, RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
    }

    private static void WriteUserPath(string value)
    {
        if (!OperatingSystem.IsWindows())
        {
            Environment.SetEnvironmentVariable(PathValueName, value, EnvironmentVariableTarget.User);
            return;
        }

        using var key = Registry.CurrentUser.CreateSubKey(UserEnvironmentSubKey, writable: true);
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
                UserEnvironmentSubKey,
                SmtoAbortIfHung,
                2000,
                out _);
        }
        catch { }
    }
}
