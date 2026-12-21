using System.Runtime.InteropServices;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Manages registering the bundled <c>cli\quillore.exe</c> directory in the current user's
/// Windows <c>PATH</c> environment variable (no admin privileges required).
/// </summary>
public static class CliPathInstaller
{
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

    public static object GetStatus()
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var bundledPath = GetBundledCliPath();
        bool bundled = File.Exists(bundledPath);

        var userEntries = SplitPath(Environment.GetEnvironmentVariable("Path", EnvironmentVariableTarget.User));
        var procEntries = SplitPath(Environment.GetEnvironmentVariable("Path", EnvironmentVariableTarget.Process));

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

        var userEntries = SplitPath(Environment.GetEnvironmentVariable("Path", EnvironmentVariableTarget.User));
        var otherCli = FindOtherQuilloreCli(userEntries, cliDir);
        if (otherCli is not null && !force)
        {
            throw new InvalidOperationException($"Another quillore.exe already exists in PATH: {otherCli}");
        }

        var updated = new List<string>();
        foreach (var entry in userEntries)
        {
            var norm = NormalizeDir(entry);
            if (string.Equals(norm, cliDir, StringComparison.OrdinalIgnoreCase)) continue;
            if (force && otherCli is not null && File.Exists(Path.Combine(norm, "quillore.exe"))) continue;
            updated.Add(entry);
        }
        updated.Add(cliDir);

        var newPath = string.Join(';', updated);
        Environment.SetEnvironmentVariable("Path", newPath, EnvironmentVariableTarget.User);
        BroadcastEnvironmentChange();
        return GetStatus();
    }

    public static object Uninstall()
    {
        var cliDir = NormalizeDir(GetBundledCliDir());
        var userEntries = SplitPath(Environment.GetEnvironmentVariable("Path", EnvironmentVariableTarget.User));
        var updated = userEntries
            .Where(e => !string.Equals(NormalizeDir(e), cliDir, StringComparison.OrdinalIgnoreCase))
            .ToList();

        Environment.SetEnvironmentVariable("Path", string.Join(';', updated), EnvironmentVariableTarget.User);
        BroadcastEnvironmentChange();
        return GetStatus();
    }

    private static List<string> SplitPath(string? raw) =>
        (raw ?? "")
            .Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .ToList();

    private static string NormalizeDir(string dir) =>
        Path.GetFullPath(dir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

    private static bool ContainsDir(IEnumerable<string> entries, string targetDir) =>
        entries.Any(e =>
        {
            try { return string.Equals(NormalizeDir(e), targetDir, StringComparison.OrdinalIgnoreCase); }
            catch { return false; }
        });

    private static string? FindOtherQuilloreCli(IEnumerable<string> entries, string currentCliDir)
    {
        foreach (var entry in entries)
        {
            try
            {
                var norm = NormalizeDir(entry);
                if (string.Equals(norm, currentCliDir, StringComparison.OrdinalIgnoreCase)) continue;
                var candidate = Path.Combine(norm, "quillore.exe");
                if (File.Exists(candidate)) return candidate;
            }
            catch { }
        }
        return null;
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
                "Environment",
                SmtoAbortIfHung,
                2000,
                out _);
        }
        catch { }
    }
}
