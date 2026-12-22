using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;

namespace Quillore.Cli.Launcher
{
    /// <summary>
    /// Minimal Windows launcher placed at <c>cli\quillore.exe</c> (registered on user PATH)
    /// that delegates directly to <c>..\quillore-cli.exe</c>, sharing the desktop app's
    /// self-contained .NET 8 and ONNX Runtime installation without duplicating runtime DLLs.
    /// </summary>
    internal static class Program
    {
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr GetCommandLineW();

        private static int Main()
        {
            string baseDir = AppDomain.CurrentDomain.BaseDirectory;
            string targetExe = Path.GetFullPath(Path.Combine(baseDir, "..", "quillore-cli.exe"));
            if (!File.Exists(targetExe))
            {
                Console.Error.WriteLine($"Quillore CLI runtime binary not found at: {targetExe}");
                return 1;
            }

            string rawCommandLine = Marshal.PtrToStringUni(GetCommandLineW()) ?? string.Empty;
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
                using var process = Process.Start(startInfo);
                if (process is null)
                {
                    Console.Error.WriteLine($"Failed to start: {targetExe}");
                    return 1;
                }
                process.WaitForExit();
                return process.ExitCode;
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"Failed to launch Quillore CLI: {ex.Message}");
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
}
