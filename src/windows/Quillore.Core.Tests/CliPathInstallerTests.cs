using Quillore.Windows.Bridge;
using Xunit;

namespace Quillore.Core.Tests;

public class CliPathInstallerTests : IDisposable
{
    private readonly string _tempRoot;

    public CliPathInstallerTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-cli-path-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_tempRoot))
                Directory.Delete(_tempRoot, recursive: true);
        }
        catch { }
    }

    [Fact]
    public void BuildInstalledPath_PreservesUnexpandedEnvironmentVariables()
    {
        var userProfile = Path.Combine(_tempRoot, "Users", "alice");
        var localAppData = Path.Combine(userProfile, "AppData", "Local");
        var cliDir = Path.Combine(localAppData, "Quillore", "cli");
        var rawPath = "%USERPROFILE%/bin;%LOCALAPPDATA%/Tools";

        string Expand(string s) => s
            .Replace("%USERPROFILE%", userProfile, StringComparison.OrdinalIgnoreCase)
            .Replace("%LOCALAPPDATA%", localAppData, StringComparison.OrdinalIgnoreCase);

        var installed = CliPathInstaller.BuildInstalledPath(rawPath, cliDir, force: false, Expand);

        Assert.Equal($"%USERPROFILE%/bin;%LOCALAPPDATA%/Tools;{cliDir}", installed);
    }

    [Fact]
    public void BuildInstalledPath_HandlesMissingOrEmptyPath()
    {
        var cliDir = Path.Combine(_tempRoot, "Quillore", "cli");

        Assert.Equal(cliDir, CliPathInstaller.BuildInstalledPath(null, cliDir, force: false));
        Assert.Equal(cliDir, CliPathInstaller.BuildInstalledPath("", cliDir, force: true));
        Assert.Equal(cliDir, CliPathInstaller.BuildInstalledPath(" ;  ; ", cliDir, force: false));
    }

    [Fact]
    public void BuildInstalledPath_HandlesQuotedAndMalformedSegmentsSafely()
    {
        var toolsDir = Path.Combine(_tempRoot, "Program Files", "Tools");
        var cliDir = Path.Combine(_tempRoot, "Program Files", "Quillore", "cli");
        var malformed = "bad\0segment";
        var rawPath = $"\"{toolsDir}\";{malformed};\"{cliDir}{Path.DirectorySeparatorChar}\";\"\"";

        var installed = CliPathInstaller.BuildInstalledPath(rawPath, cliDir, force: false);

        Assert.Equal($"\"{toolsDir}\";{malformed};\"\";{cliDir}", installed);
    }

    [Fact]
    public void BuildUninstalledPath_RemovesQuotedAndEnvVarCliEntriesWhilePreservingMalformed()
    {
        var localAppData = Path.Combine(_tempRoot, "LocalAppData");
        var cliDir = Path.Combine(localAppData, "Quillore", "cli");
        var toolsDir = Path.Combine(_tempRoot, "Tools");
        var malformed = "bad\0entry";
        var rawPath = $"%LOCALAPPDATA%/Tools;\"%LOCALAPPDATA%/Quillore/cli\";\"{cliDir}\";{malformed};{toolsDir}";

        string Expand(string s) => s.Replace("%LOCALAPPDATA%", localAppData, StringComparison.OrdinalIgnoreCase);

        var uninstalled = CliPathInstaller.BuildUninstalledPath(rawPath, cliDir, Expand);

        Assert.Equal($"%LOCALAPPDATA%/Tools;{malformed};{toolsDir}", uninstalled);
    }

    [Fact]
    public void BuildInstalledPath_ForcePrependsCliDirWithoutDeletingSharedDirectories()
    {
        var sharedToolsDir = Path.Combine(_tempRoot, "SharedTools");
        var otherToolsDir = Path.Combine(_tempRoot, "OtherTools");
        var cliDir = Path.Combine(_tempRoot, "Quillore", "cli");
        Directory.CreateDirectory(sharedToolsDir);
        File.WriteAllText(Path.Combine(sharedToolsDir, "quillore.exe"), "stub");

        var rawPath = $"{sharedToolsDir};{otherToolsDir}";
        var installed = CliPathInstaller.BuildInstalledPath(rawPath, cliDir, force: true);

        Assert.Equal($"{cliDir};{sharedToolsDir};{otherToolsDir}", installed);
        Assert.Contains(sharedToolsDir, CliPathInstaller.SplitPath(installed));
    }

    [Fact]
    public void InstallAndUninstall_AreIdempotent()
    {
        var toolsDir = Path.Combine(_tempRoot, "Tools");
        var cliDir = Path.Combine(_tempRoot, "Quillore", "cli");
        var initial = $"%USERPROFILE%/bin;{toolsDir}";

        var installedOnce = CliPathInstaller.BuildInstalledPath(initial, cliDir, force: false);
        var installedTwice = CliPathInstaller.BuildInstalledPath(installedOnce, cliDir, force: false);
        Assert.Equal(installedOnce, installedTwice);

        var forcedOnce = CliPathInstaller.BuildInstalledPath(installedOnce, cliDir, force: true);
        var forcedTwice = CliPathInstaller.BuildInstalledPath(forcedOnce, cliDir, force: true);
        Assert.Equal($"{cliDir};%USERPROFILE%/bin;{toolsDir}", forcedOnce);
        Assert.Equal(forcedOnce, forcedTwice);

        var uninstalledOnce = CliPathInstaller.BuildUninstalledPath(forcedOnce, cliDir);
        var uninstalledTwice = CliPathInstaller.BuildUninstalledPath(uninstalledOnce, cliDir);
        Assert.Equal(initial, uninstalledOnce);
        Assert.Equal(uninstalledOnce, uninstalledTwice);
    }

    [Fact]
    public void TryNormalizeDir_TrimsQuotesExpandsEnvVarsAndReturnsNullOnInvalidPaths()
    {
        var baseDir = Path.Combine(_tempRoot, "Users", "alice");
        var expected = Path.GetFullPath(Path.Combine(baseDir, "bin"));

        string Expand(string s) => s.Replace("%USERPROFILE%", baseDir, StringComparison.OrdinalIgnoreCase);

        Assert.Equal(expected, CliPathInstaller.TryNormalizeDir($"\"%USERPROFILE%{Path.DirectorySeparatorChar}bin{Path.DirectorySeparatorChar}\"", Expand));
        Assert.Null(CliPathInstaller.TryNormalizeDir(null));
        Assert.Null(CliPathInstaller.TryNormalizeDir("   "));
        Assert.Null(CliPathInstaller.TryNormalizeDir("\"\""));
        Assert.Null(CliPathInstaller.TryNormalizeDir("invalid\0path"));
    }

    [Fact]
    public void ContainsDir_MatchesQuotedAndEnvVarEntriesInMemory()
    {
        var baseDir = Path.Combine(_tempRoot, "AppData");
        var cliDir = Path.Combine(baseDir, "Quillore", "cli");
        var entries = new[] { "invalid\0entry", $"\"%LOCALAPPDATA%{Path.DirectorySeparatorChar}Quillore{Path.DirectorySeparatorChar}cli\"" };

        string Expand(string s) => s.Replace("%LOCALAPPDATA%", baseDir, StringComparison.OrdinalIgnoreCase);

        Assert.True(CliPathInstaller.ContainsDir(entries, cliDir, Expand));
    }

    [Fact]
    public void FindOtherQuilloreCli_FindsQuotedOrExpandedConflictAndSkipsBundledAndMalformed()
    {
        var baseDir = Path.Combine(_tempRoot, "Apps");
        var bundledCliDir = Path.Combine(baseDir, "Quillore", "cli");
        var otherDir = Path.Combine(baseDir, "SharedBin");
        Directory.CreateDirectory(bundledCliDir);
        Directory.CreateDirectory(otherDir);
        File.WriteAllText(Path.Combine(bundledCliDir, "quillore.exe"), "bundled");
        var otherExe = Path.Combine(otherDir, "quillore.exe");
        File.WriteAllText(otherExe, "other");

        string Expand(string s) => s.Replace("%APPS%", baseDir, StringComparison.OrdinalIgnoreCase);

        var entries = new[]
        {
            "bad\0path",
            $"\"{bundledCliDir}\"",
            $"\"%APPS%{Path.DirectorySeparatorChar}SharedBin\""
        };

        var found = CliPathInstaller.FindOtherQuilloreCli(entries, bundledCliDir, Expand);

        Assert.Equal(Path.GetFullPath(otherExe), found);
    }

    [Fact]
    public void EvaluateStatus_MachinePathShadowingBundledUserEntry_ReportsOtherLink()
    {
        var machineBin = Path.Combine(_tempRoot, "ProgramFiles", "OldQuillore");
        var bundledCliDir = Path.Combine(_tempRoot, "Users", "alice", "Quillore", "cli");
        Directory.CreateDirectory(machineBin);
        Directory.CreateDirectory(bundledCliDir);
        var machineExe = Path.Combine(machineBin, "quillore.exe");
        var bundledExe = Path.Combine(bundledCliDir, "quillore.exe");
        File.WriteAllText(machineExe, "machine");
        File.WriteAllText(bundledExe, "bundled");

        var status = CliPathInstaller.EvaluateStatus(
            cliDir: bundledCliDir,
            bundledPath: bundledExe,
            bundled: true,
            rawMachinePath: machineBin,
            rawUserPath: bundledCliDir);

        Assert.Equal("otherLink", status.installed);
        Assert.Equal(Path.GetFullPath(machineExe), status.target);
        Assert.True(status.pathContainsBin);
    }

    [Fact]
    public void EvaluateStatus_EarlierUserPathEntryShadowingBundledCliDir_ReportsOtherLink()
    {
        var earlierUserBin = Path.Combine(_tempRoot, "Users", "alice", "bin");
        var bundledCliDir = Path.Combine(_tempRoot, "Users", "alice", "Quillore", "cli");
        Directory.CreateDirectory(earlierUserBin);
        Directory.CreateDirectory(bundledCliDir);
        var earlierExe = Path.Combine(earlierUserBin, "quillore.exe");
        var bundledExe = Path.Combine(bundledCliDir, "quillore.exe");
        File.WriteAllText(earlierExe, "earlier");
        File.WriteAllText(bundledExe, "bundled");

        var status = CliPathInstaller.EvaluateStatus(
            cliDir: bundledCliDir,
            bundledPath: bundledExe,
            bundled: true,
            rawMachinePath: "",
            rawUserPath: $"{earlierUserBin};{bundledCliDir}");

        Assert.Equal("otherLink", status.installed);
        Assert.Equal(Path.GetFullPath(earlierExe), status.target);
        Assert.True(status.pathContainsBin);
    }

    [Fact]
    public void EvaluateStatus_BundledCliDirPrecedingLaterUserShadow_ReportsLinked()
    {
        var laterUserBin = Path.Combine(_tempRoot, "Users", "alice", "bin");
        var bundledCliDir = Path.Combine(_tempRoot, "Users", "alice", "Quillore", "cli");
        Directory.CreateDirectory(laterUserBin);
        Directory.CreateDirectory(bundledCliDir);
        var laterExe = Path.Combine(laterUserBin, "quillore.exe");
        var bundledExe = Path.Combine(bundledCliDir, "quillore.exe");
        File.WriteAllText(laterExe, "later");
        File.WriteAllText(bundledExe, "bundled");

        var status = CliPathInstaller.EvaluateStatus(
            cliDir: bundledCliDir,
            bundledPath: bundledExe,
            bundled: true,
            rawMachinePath: "",
            rawUserPath: $"{bundledCliDir};{laterUserBin}");

        Assert.Equal("linked", status.installed);
        Assert.Equal(bundledExe, status.target);
        Assert.True(status.pathContainsBin);
    }

    [Fact]
    public void ValidateAndBuildInstalledPath_RejectsMachinePathConflictForBothForceFalseAndForceTrue()
    {
        var machineBin = Path.Combine(_tempRoot, "ProgramFiles", "OldQuillore");
        var bundledCliDir = Path.Combine(_tempRoot, "Users", "alice", "Quillore", "cli");
        Directory.CreateDirectory(machineBin);
        Directory.CreateDirectory(bundledCliDir);
        var machineExe = Path.Combine(machineBin, "quillore.exe");
        File.WriteAllText(machineExe, "machine");

        var exFalse = Assert.Throws<InvalidOperationException>(() =>
            CliPathInstaller.ValidateAndBuildInstalledPath(
                rawMachinePath: machineBin,
                rawUserPath: "",
                cliDir: bundledCliDir,
                force: false));
        Assert.Contains("Machine PATH", exFalse.Message);
        Assert.Contains(Path.GetFullPath(machineExe), exFalse.Message);

        var exTrue = Assert.Throws<InvalidOperationException>(() =>
            CliPathInstaller.ValidateAndBuildInstalledPath(
                rawMachinePath: machineBin,
                rawUserPath: "",
                cliDir: bundledCliDir,
                force: true));
        Assert.Contains("Machine PATH", exTrue.Message);
        Assert.Contains("cannot override Machine PATH", exTrue.Message, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ValidateAndBuildInstalledPath_RejectsEarlierUserPathConflictWhenForceFalse_AndPrependsWhenForceTrue()
    {
        var earlierUserBin = Path.Combine(_tempRoot, "Users", "alice", "bin");
        var bundledCliDir = Path.Combine(_tempRoot, "Users", "alice", "Quillore", "cli");
        Directory.CreateDirectory(earlierUserBin);
        Directory.CreateDirectory(bundledCliDir);
        var earlierExe = Path.Combine(earlierUserBin, "quillore.exe");
        File.WriteAllText(earlierExe, "earlier");

        var ex = Assert.Throws<InvalidOperationException>(() =>
            CliPathInstaller.ValidateAndBuildInstalledPath(
                rawMachinePath: "",
                rawUserPath: earlierUserBin,
                cliDir: bundledCliDir,
                force: false));
        Assert.Contains(Path.GetFullPath(earlierExe), ex.Message);

        var forced = CliPathInstaller.ValidateAndBuildInstalledPath(
            rawMachinePath: "",
            rawUserPath: earlierUserBin,
            cliDir: bundledCliDir,
            force: true);
        Assert.Equal($"{bundledCliDir};{earlierUserBin}", forced);
    }
}
