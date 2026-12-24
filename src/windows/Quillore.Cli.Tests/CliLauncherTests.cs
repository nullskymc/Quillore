using System.Diagnostics;
using Quillore.Cli.Launcher;
using Xunit;

namespace Quillore.Cli.Tests;

public sealed class CliLauncherTests : IDisposable
{
    private readonly string _tempDir;

    public CliLauncherTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"quillore-launcher-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    [Theory]
    [InlineData("\"C:\\Program Files\\Quillore\\cli\\quillore.exe\" search \"deep learning\" --json", "search \"deep learning\" --json")]
    [InlineData("quillore.exe --version --json", "--version --json")]
    [InlineData("   \"C:\\cli\\quillore.exe\"   \t doctor --vault \"D:\\My Vault\" --json", "doctor --vault \"D:\\My Vault\" --json")]
    [InlineData("\"C:\\Program Files\\Quillore\\cli\\quillore.exe\"", "")]
    [InlineData("quillore.exe   \t  ", "")]
    [InlineData("", "")]
    [InlineData("   \t  ", "")]
    public void ExtractArguments_StripsExecutableAndPreservesRemainder(string rawCommandLine, string expected)
    {
        Assert.Equal(expected, LauncherRunner.ExtractArguments(rawCommandLine));
    }

    [Fact]
    public void Run_WhenTargetCliBinaryIsMissing_ReturnsNonZeroAndWritesErrorMessage()
    {
        var cliDir = Path.Combine(_tempDir, "cli");
        Directory.CreateDirectory(cliDir);

        using var stderr = new StringWriter();
        int exitCode = LauncherRunner.Run(cliDir, "quillore.exe --version --json", stderr);

        var expectedTarget = Path.GetFullPath(Path.Combine(cliDir, "..", "quillore-cli.exe"));
        Assert.Equal(1, exitCode);
        Assert.Contains("Quillore CLI runtime binary not found at:", stderr.ToString());
        Assert.Contains(expectedTarget, stderr.ToString());
    }

    [Fact]
    public void ChildProcessJob_DefaultLimitFlags_IncludesKillOnCloseAndBreakawayFlags()
    {
        Assert.True((ChildProcessJob.DefaultLimitFlags & ChildProcessJob.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE) != 0);
        Assert.True((ChildProcessJob.DefaultLimitFlags & ChildProcessJob.JOB_OBJECT_LIMIT_BREAKAWAY_OK) != 0);
        Assert.True((ChildProcessJob.DefaultLimitFlags & ChildProcessJob.JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK) != 0);
    }

    [Fact]
    public void ChildProcessJob_OnWindows_TerminatesAssignedChildWhenJobCloses()
    {
        if (!OperatingSystem.IsWindows())
        {
            return;
        }

        using var child = Process.Start(new ProcessStartInfo
        {
            FileName = "cmd.exe",
            Arguments = "/c ping -n 30 127.0.0.1 >nul",
            UseShellExecute = false,
            CreateNoWindow = true,
        });
        Assert.NotNull(child);

        try
        {
            using (var job = ChildProcessJob.TryCreate())
            {
                Assert.NotNull(job);
                Assert.Equal(ChildProcessJob.DefaultLimitFlags, job!.LimitFlags);
                Assert.True(job.TryAssign(child!));
                Assert.False(child!.HasExited);
            }

            // Disposing the Job Object closes the handle, which triggers JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE.
            Assert.True(child!.WaitForExit(5000), "Expected child process to terminate when Job Object closed.");
        }
        finally
        {
            if (!child!.HasExited)
            {
                try { child.Kill(entireProcessTree: true); } catch { }
            }
        }
    }
}
