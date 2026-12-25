using System.Security;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Classifies local attachment files before external launch using an explicit
/// allowlist of passive document and media formats so unknown, active, or
/// executable files, unsafe symlink targets, and alternate data streams are
/// revealed in File Explorer instead of shell-executed.
/// </summary>
public static class SafeFileOpenPolicy
{
    public static readonly HashSet<string> SafeExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        // Passive documents, academic text, and structured data formats
        "pdf",
        "txt",
        "md",
        "markdown",
        "rst",
        "tex",
        "bib",
        "ris",
        "csv",
        "tsv",
        "json",
        "yaml",
        "yml",
        "epub",
        "djvu",
        "rtf",

        // Passive Office and OpenDocument formats (macro-enabled formats intentionally excluded)
        "docx",
        "xlsx",
        "pptx",
        "odt",
        "ods",
        "odp",

        // Raster images (SVG intentionally excluded to avoid active script execution)
        "png",
        "jpg",
        "jpeg",
        "gif",
        "webp",
        "bmp",
        "tif",
        "tiff",

        // Audio
        "mp3",
        "wav",
        "flac",
        "m4a",
        "ogg",

        // Video
        "mp4",
        "mov",
        "webm",
        "mkv",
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
        return string.IsNullOrEmpty(extension) || !SafeExtensions.Contains(extension);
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
