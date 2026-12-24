using System;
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
            string rawCommandLine = Marshal.PtrToStringUni(GetCommandLineW()) ?? string.Empty;
            return LauncherRunner.Run(baseDir, rawCommandLine, Console.Error);
        }
    }
}
