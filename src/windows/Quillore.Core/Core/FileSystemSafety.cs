using System.Runtime.InteropServices;

namespace Quillore.Windows.Core;

/// <summary>
/// Shared filesystem safety helpers for distinguishing link reparse points
/// (symbolic links, NTFS junctions, and mount points) from non-link reparse
/// points such as Windows cloud-filter placeholders (e.g. OneDrive).
/// </summary>
internal static class FileSystemSafety
{
    /// <summary>Windows reparse tag for symbolic links (<c>IO_REPARSE_TAG_SYMLINK</c>).</summary>
    internal const uint IoReparseTagSymlink = 0xA000000C;

    /// <summary>Windows reparse tag for NTFS junctions and mount points (<c>IO_REPARSE_TAG_MOUNT_POINT</c>).</summary>
    internal const uint IoReparseTagMountPoint = 0xA0000003;

    /// <summary>Windows reparse tag for cloud-filter placeholders (<c>IO_REPARSE_TAG_CLOUD</c>).</summary>
    internal const uint IoReparseTagCloud = 0x9000001A;

    private static readonly IntPtr InvalidHandleValue = new(-1);

    private static readonly AsyncLocal<ReparsePointProbe?> TestProbe = new();

    internal readonly record struct ReparseTagLookupResult(bool Succeeded, uint Tag)
    {
        public static ReparseTagLookupResult FromTag(uint tag) => new(true, tag);
        public static ReparseTagLookupResult Failed => new(false, 0);
    }

    private sealed record ReparsePointProbe(
        Func<string, FileAttributes?>? GetAttributes,
        Func<string, ReparseTagLookupResult?>? ReadReparseTag);

    private sealed class TestProbeScope : IDisposable
    {
        private readonly ReparsePointProbe? _previous;
        private int _disposed;

        public TestProbeScope(ReparsePointProbe? previous)
        {
            _previous = previous;
        }

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) == 0)
            {
                TestProbe.Value = _previous;
            }
        }
    }

    /// <summary>
    /// Installs an <see cref="AsyncLocal{T}"/> test seam for simulating file attributes
    /// and Windows reparse tag lookups without affecting parallel tests.
    /// </summary>
    internal static IDisposable UseTestProbe(
        Func<string, FileAttributes?>? getAttributes = null,
        Func<string, ReparseTagLookupResult?>? readReparseTag = null)
    {
        var previous = TestProbe.Value;
        TestProbe.Value = new ReparsePointProbe(getAttributes, readReparseTag);
        return new TestProbeScope(previous);
    }

    /// <summary>
    /// Returns <see langword="true"/> if <paramref name="reparseTag"/> identifies a link
    /// reparse point (<see cref="IoReparseTagSymlink"/> or <see cref="IoReparseTagMountPoint"/>).
    /// Non-link reparse tags (such as <see cref="IoReparseTagCloud"/>) return <see langword="false"/>.
    /// </summary>
    internal static bool IsLinkReparseTag(uint reparseTag) =>
        reparseTag is IoReparseTagSymlink or IoReparseTagMountPoint;

    internal readonly record struct PathInspection(
        bool Exists,
        FileAttributes Attributes,
        bool IsLinkReparsePoint);

    /// <summary>
    /// Inspects <paramref name="path"/> with a single attribute lookup on regular paths,
    /// returning whether it exists, its <see cref="FileAttributes"/>, and whether it is a
    /// link reparse point (symbolic link, NTFS junction, mount point, or unreadable reparse tag).
    /// </summary>
    internal static PathInspection InspectPath(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return new PathInspection(Exists: false, Attributes: default, IsLinkReparsePoint: false);
        }

        var probe = TestProbe.Value;
        FileAttributes attrs;
        var overriddenAttrs = probe?.GetAttributes?.Invoke(path);
        if (overriddenAttrs.HasValue)
        {
            attrs = overriddenAttrs.Value;
        }
        else
        {
            try
            {
                attrs = File.GetAttributes(path);
            }
            catch (FileNotFoundException)
            {
                // On non-Windows hosts, File.GetAttributes can throw FileNotFoundException for
                // dangling symlinks; fall back to LinkTarget only on that missing-file path.
                if (!OperatingSystem.IsWindows() && HasLinkTarget(path))
                {
                    return new PathInspection(
                        Exists: true,
                        Attributes: FileAttributes.ReparsePoint,
                        IsLinkReparsePoint: true);
                }

                return new PathInspection(Exists: false, Attributes: default, IsLinkReparsePoint: false);
            }
            catch (DirectoryNotFoundException)
            {
                return new PathInspection(Exists: false, Attributes: default, IsLinkReparsePoint: false);
            }
        }

        if ((attrs & FileAttributes.ReparsePoint) == 0)
        {
            return new PathInspection(Exists: true, Attributes: attrs, IsLinkReparsePoint: false);
        }

        if (!TryReadReparseTag(path, probe, out var reparseTag))
        {
            // Fail closed when an existing reparse point's tag cannot be read.
            return new PathInspection(Exists: true, Attributes: attrs, IsLinkReparsePoint: true);
        }

        return new PathInspection(Exists: true, Attributes: attrs, IsLinkReparsePoint: IsLinkReparseTag(reparseTag));
    }

    /// <summary>
    /// Returns <see langword="true"/> if <paramref name="path"/> is a symbolic link, NTFS junction,
    /// mount point, or an existing reparse point whose tag cannot be verified (fail closed).
    /// Returns <see langword="false"/> for non-existent paths, regular files/directories, and
    /// non-link reparse points such as cloud-filter placeholders (<see cref="IoReparseTagCloud"/>).
    /// </summary>
    /// <remarks>
    /// On Windows, reparse tags are read from directory metadata via <c>FindFirstFileW</c>
    /// (<c>WIN32_FIND_DATAW.dwReserved0</c>) without opening file content handles, avoiding
    /// OneDrive/cloud-placeholder hydration.
    /// </remarks>
    internal static bool IsLinkReparsePoint(string path) =>
        InspectPath(path).IsLinkReparsePoint;

    private static bool HasLinkTarget(string path)
    {
        try
        {
            if (new FileInfo(path).LinkTarget is not null)
            {
                return true;
            }
        }
        catch (IOException)
        {
            // Fall through to directory check.
        }

        try
        {
            if (new DirectoryInfo(path).LinkTarget is not null)
            {
                return true;
            }
        }
        catch (IOException)
        {
            // Not a readable symlink.
        }

        return false;
    }

    private static bool TryReadReparseTag(string path, ReparsePointProbe? probe, out uint reparseTag)
    {
        if (probe?.ReadReparseTag is not null)
        {
            var mocked = probe.ReadReparseTag(path);
            if (mocked.HasValue)
            {
                reparseTag = mocked.Value.Tag;
                return mocked.Value.Succeeded && reparseTag != 0;
            }
        }

        if (!OperatingSystem.IsWindows())
        {
            reparseTag = 0;
            return false;
        }

        return TryReadWindowsReparseTag(path, out reparseTag);
    }

    private static bool TryReadWindowsReparseTag(string path, out uint reparseTag)
    {
        reparseTag = 0;
        var queryPath = TrimTrailingSeparatorsForFindFirstFile(path);
        if (string.IsNullOrEmpty(queryPath))
        {
            return false;
        }

        var handle = FindFirstFileW(queryPath, out var findData);
        if (handle == InvalidHandleValue)
        {
            return false;
        }

        try
        {
            if ((findData.dwFileAttributes & (uint)FileAttributes.ReparsePoint) == 0
                || findData.dwReserved0 == 0)
            {
                return false;
            }

            reparseTag = findData.dwReserved0;
            return true;
        }
        finally
        {
            FindClose(handle);
        }
    }

    private static string TrimTrailingSeparatorsForFindFirstFile(string path) =>
        path.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

    [StructLayout(LayoutKind.Sequential)]
    private struct FILETIME
    {
        public uint dwLowDateTime;
        public uint dwHighDateTime;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WIN32_FIND_DATAW
    {
        public uint dwFileAttributes;
        public FILETIME ftCreationTime;
        public FILETIME ftLastAccessTime;
        public FILETIME ftLastWriteTime;
        public uint nFileSizeHigh;
        public uint nFileSizeLow;
        public uint dwReserved0;
        public uint dwReserved1;

        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        public string cFileName;

        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 14)]
        public string cAlternateFileName;
    }

    [DllImport("kernel32.dll", EntryPoint = "FindFirstFileW", CharSet = CharSet.Unicode, SetLastError = true, ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern IntPtr FindFirstFileW(string lpFileName, out WIN32_FIND_DATAW lpFindFileData);

    [DllImport("kernel32.dll", EntryPoint = "FindClose", SetLastError = true, ExactSpelling = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool FindClose(IntPtr hFindFile);
}
