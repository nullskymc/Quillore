using System.Security;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Classifies local attachment files before external launch so Windows scripts,
/// executables, shortcuts, installers, disk images, and alternate data streams
/// are revealed in File Explorer instead of shell-executed.
/// </summary>
public static class SafeFileOpenPolicy
{
    public static readonly HashSet<string> UnsafeExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        // Windows executables, batch scripts, and shell/script host handlers
        "exe",
        "bat",
        "cmd",
        "com",
        "ps1",
        "psm1",
        "psd1",
        "ps1xml",
        "vbs",
        "vbe",
        "vb",
        "vba",
        "js",
        "jse",
        "wsf",
        "wsh",
        "wsc",
        "hta",
        "lnk",
        "scr",
        "pif",
        "cpl",
        "reg",
        "inf",
        "msc",
        "scf",
        "sct",
        "shb",
        "shs",
        "url",
        "website",
        "appref-ms",
        "settingcontent-ms",
        "library-ms",
        "searchconnector-ms",
        "application",
        "gadget",
        "chm",

        // Windows installers, packages, and native binaries
        "msi",
        "msp",
        "mst",
        "msu",
        "appx",
        "appxbundle",
        "msix",
        "msixbundle",
        "cab",
        "diagcab",
        "dll",
        "ocx",
        "sys",
        "drv",

        // Disk images
        "iso",
        "img",
        "vhd",
        "vhdx",
        "dmg",

        // Cross-platform scripts, runtimes, and executable packages
        "jar",
        "jnlp",
        "sh",
        "command",
        "bash",
        "zsh",
        "csh",
        "tcsh",
        "fish",
        "ksh",
        "py",
        "pyw",
        "rb",
        "pl",
        "php",
        "app",
        "pkg",
        "mpkg",
        "run",
        "bin",
        "out",
    };

    /// <summary>
    /// Returns <see langword="true"/> when <paramref name="fullPath"/> should be revealed
    /// in File Explorer rather than launched directly via shell execution.
    /// </summary>
    public static bool ShouldRevealInsteadOfOpen(string? fullPath)
    {
        if (string.IsNullOrWhiteSpace(fullPath))
        {
            return true;
        }

        if (IsPathUnsafe(fullPath))
        {
            return true;
        }

        try
        {
            var fileInfo = new FileInfo(fullPath);
            if (fileInfo.Exists || fileInfo.LinkTarget is not null)
            {
                if (fileInfo.LinkTarget is not null && IsPathUnsafe(fileInfo.LinkTarget))
                {
                    return true;
                }

                var resolvedTarget = File.ResolveLinkTarget(fullPath, returnFinalTarget: true);
                if (resolvedTarget is not null && IsPathUnsafe(resolvedTarget.FullName))
                {
                    return true;
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or SecurityException)
        {
            // Fail closed when link target inspection or resolution fails.
            return true;
        }

        return false;
    }

    private static bool IsPathUnsafe(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return true;
        }

        if (HasAlternateDataStream(path))
        {
            return true;
        }

        var lastSeparator = path.LastIndexOfAny(['\\', '/']);
        var fileName = lastSeparator >= 0 ? path[(lastSeparator + 1)..] : path;

        // Windows strips trailing dots and spaces when resolving file associations.
        var normalizedName = fileName.TrimEnd('.', ' ');
        if (string.IsNullOrEmpty(normalizedName))
        {
            return true;
        }

        var lastDot = normalizedName.LastIndexOf('.');
        if (lastDot <= 0)
        {
            return true;
        }

        var extension = normalizedName[(lastDot + 1)..];
        return string.IsNullOrEmpty(extension) || UnsafeExtensions.Contains(extension);
    }

    private static bool HasAlternateDataStream(string path)
    {
        var span = path.AsSpan();
        if (span.StartsWith(@"\\?\".AsSpan(), StringComparison.Ordinal)
            || span.StartsWith(@"\\.\".AsSpan(), StringComparison.Ordinal))
        {
            span = span[4..];
        }

        if (span.Length >= 2 && char.IsAsciiLetter(span[0]) && span[1] == ':')
        {
            span = span[2..];
        }

        return span.IndexOf(':') >= 0;
    }
}
