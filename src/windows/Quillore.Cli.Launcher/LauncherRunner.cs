using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;

namespace Quillore.Cli.Launcher
{
    /// <summary>
    /// Core launch, argument extraction, and Windows Job Object lifecycle logic
    /// for the thin <c>cli\quillore.exe</c> launcher.
    /// </summary>
    internal static class LauncherRunner
    {
        internal static string ResolveTargetExe(string baseDir)
        {
            return Path.GetFullPath(Path.Combine(baseDir, "..", "quillore-cli.exe"));
        }

        internal static int Run(string baseDir, string rawCommandLine, TextWriter errorOut)
        {
            string targetExe = ResolveTargetExe(baseDir);
            if (!File.Exists(targetExe))
            {
                errorOut.WriteLine($"Quillore CLI runtime binary not found at: {targetExe}");
                return 1;
            }

            string forwardArgs = ExtractArguments(rawCommandLine);

            Console.CancelKeyPress += (_, e) => e.Cancel = true;

            var startInfo = new ProcessStartInfo
            {
                FileName = targetExe,
                Arguments = forwardArgs,
                UseShellExecute = false,
            };

            try
            {
                using var job = ChildProcessJob.TryCreate();
                using var process = Process.Start(startInfo);
                if (process is null)
                {
                    errorOut.WriteLine($"Failed to start: {targetExe}");
                    return 1;
                }

                job?.TryAssign(process);
                process.WaitForExit();
                return process.ExitCode;
            }
            catch (Exception ex)
            {
                errorOut.WriteLine($"Failed to launch Quillore CLI: {ex.Message}");
                return 1;
            }
        }

        internal static string ExtractArguments(string rawCommandLine)
        {
            if (string.IsNullOrEmpty(rawCommandLine))
            {
                return string.Empty;
            }

            int i = 0;
            int len = rawCommandLine.Length;

            while (i < len && (rawCommandLine[i] == ' ' || rawCommandLine[i] == '\t'))
            {
                i++;
            }

            if (i < len && rawCommandLine[i] == '"')
            {
                i++;
                while (i < len && rawCommandLine[i] != '"')
                {
                    i++;
                }
                if (i < len && rawCommandLine[i] == '"')
                {
                    i++;
                }
            }
            else
            {
                while (i < len && rawCommandLine[i] != ' ' && rawCommandLine[i] != '\t')
                {
                    i++;
                }
            }

            while (i < len && (rawCommandLine[i] == ' ' || rawCommandLine[i] == '\t'))
            {
                i++;
            }

            return i < len ? rawCommandLine.Substring(i) : string.Empty;
        }
    }

    /// <summary>
    /// Wraps a Windows Job Object configured with <c>JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE</c>
    /// plus breakaway flags so terminating the launcher cleans up <c>quillore-cli.exe</c>
    /// without killing detached protocol handlers (such as <c>Quillore.Windows</c>) or OAuth browsers.
    /// </summary>
    internal sealed class ChildProcessJob : IDisposable
    {
        private const int JobObjectExtendedLimitInformation = 9;
        internal const uint JOB_OBJECT_LIMIT_BREAKAWAY_OK = 0x00000800;
        internal const uint JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK = 0x00001000;
        internal const uint JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x00002000;

        internal const uint DefaultLimitFlags =
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            | JOB_OBJECT_LIMIT_BREAKAWAY_OK
            | JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK;

        [StructLayout(LayoutKind.Sequential)]
        private struct IO_COUNTERS
        {
            public ulong ReadOperationCount;
            public ulong WriteOperationCount;
            public ulong OtherOperationCount;
            public ulong ReadTransferCount;
            public ulong WriteTransferCount;
            public ulong OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
        {
            public long PerProcessUserTimeLimit;
            public long PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize;
            public UIntPtr MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass;
            public uint SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
        {
            public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
            public IO_COUNTERS IoInfo;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string? lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool SetInformationJobObject(
            IntPtr hJob,
            int infoType,
            ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION lpJobObjectInfo,
            uint cbJobObjectInfoLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool CloseHandle(IntPtr hObject);

        private IntPtr _handle;
        internal uint LimitFlags { get; }

        private ChildProcessJob(IntPtr handle, uint limitFlags)
        {
            _handle = handle;
            LimitFlags = limitFlags;
        }

        internal static ChildProcessJob? TryCreate()
        {
            IntPtr handle = CreateJobObject(IntPtr.Zero, null);
            if (handle == IntPtr.Zero)
            {
                return null;
            }

            const uint limitFlags = DefaultLimitFlags;
            var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION
            {
                BasicLimitInformation = new JOBOBJECT_BASIC_LIMIT_INFORMATION
                {
                    LimitFlags = limitFlags,
                },
            };

            uint length = (uint)Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
            if (!SetInformationJobObject(handle, JobObjectExtendedLimitInformation, ref info, length))
            {
                CloseHandle(handle);
                return null;
            }

            return new ChildProcessJob(handle, limitFlags);
        }

        internal bool TryAssign(Process process)
        {
            if (_handle == IntPtr.Zero || process is null)
            {
                return false;
            }

            try
            {
                return AssignProcessToJobObject(_handle, process.Handle);
            }
            catch
            {
                // Process may have already exited before assignment.
                return false;
            }
        }

        public void Dispose()
        {
            if (_handle != IntPtr.Zero)
            {
                CloseHandle(_handle);
                _handle = IntPtr.Zero;
            }
        }
    }
}
