using System.Text.RegularExpressions;
using Quillore.Windows.Core;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Pure validation and path-confinement helpers for Windows WebView2 asset serving
/// and static web bundle discovery.
/// </summary>
public static partial class WebViewAssetPolicy
{
    [GeneratedRegex(@"\A[A-Za-z0-9_-]+\z", RegexOptions.CultureInvariant)]
    private static partial Regex FigureKeyRegex();

    /// <summary>
    /// Returns true only when <paramref name="annKey"/> matches the strict allowlist
    /// <c>^[A-Za-z0-9_-]+$</c> (no path separators, dot segments, drive letters, or whitespace).
    /// </summary>
    public static bool IsValidFigureKey(string? annKey) =>
        !string.IsNullOrEmpty(annKey) && FigureKeyRegex().IsMatch(annKey);

    private static StringComparison PathComparison =>
        OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    /// <summary>
    /// Resolves a figure PNG path strictly under <c>&lt;vaultRoot&gt;/.quillore/figures/</c>.
    /// Throws <see cref="UnauthorizedAccessException"/> if <paramref name="annKey"/> is invalid
    /// or if the resolved path traverses a symlink/reparse point or escapes the figures directory.
    /// </summary>
    public static string ResolveSafeFigurePath(string vaultRoot, string? annKey)
    {
        if (string.IsNullOrWhiteSpace(vaultRoot))
        {
            throw new UnauthorizedAccessException("Vault root cannot be empty.");
        }

        if (!IsValidFigureKey(annKey))
        {
            throw new UnauthorizedAccessException($"Invalid figure key: {annKey}");
        }

        var canonicalVaultRoot = ResolveCanonicalPath(vaultRoot);
        return ResolveSafeFigurePathFromCanonicalRoot(canonicalVaultRoot, annKey);
    }

    /// <summary>
    /// Resolves a figure PNG path strictly under an already-canonicalized
    /// <c>&lt;canonicalVaultRoot&gt;/.quillore/figures/</c> without re-walking vault ancestors.
    /// </summary>
    internal static string ResolveSafeFigurePathFromCanonicalRoot(string canonicalVaultRoot, string? annKey)
    {
        if (string.IsNullOrWhiteSpace(canonicalVaultRoot))
        {
            throw new UnauthorizedAccessException("Vault root cannot be empty.");
        }

        if (!IsValidFigureKey(annKey))
        {
            throw new UnauthorizedAccessException($"Invalid figure key: {annKey}");
        }

        var figuresSubpath = Path.Combine(".quillore", "figures", $"{annKey}.png");
        var resolved = ResolveConfinedSubpath(canonicalVaultRoot, figuresSubpath, annKey!);

        var figuresRoot = NormalizePath(Path.Combine(canonicalVaultRoot, ".quillore", "figures"));
        var figuresRootWithSep = EnsureTrailingSeparator(figuresRoot);
        if (!resolved.StartsWith(figuresRootWithSep, PathComparison))
        {
            throw new UnauthorizedAccessException($"Figure path escapes figures root: {annKey}");
        }

        return resolved;
    }

    /// <summary>
    /// Normalizes <paramref name="path"/> to a full path, stripping any Windows extended-length
    /// prefix (<c>\\?\</c> or <c>\\?\UNC\</c>) and trimming non-root trailing directory separators.
    /// </summary>
    internal static string NormalizePath(string path)
    {
        var stripped = StripExtendedLengthPrefix(path);
        var full = Path.GetFullPath(stripped);
        var root = Path.GetPathRoot(full);
        if (!string.IsNullOrEmpty(root) && string.Equals(full, root, PathComparison))
        {
            return full;
        }
        return full.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
    }

    internal static string EnsureTrailingSeparator(string normalizedPath) =>
        Path.EndsInDirectorySeparator(normalizedPath)
            ? normalizedPath
            : normalizedPath + Path.DirectorySeparatorChar;

    /// <summary>
    /// Canonicalizes <paramref name="path"/> by resolving symbolic links and reparse points
    /// along all existing components from the filesystem root down to the deepest existing segment.
    /// </summary>
    internal static string ResolveCanonicalPath(string path)
    {
        var normalized = NormalizePath(path);
        var root = Path.GetPathRoot(normalized);
        if (string.IsNullOrEmpty(root))
        {
            return normalized;
        }

        var remainder = normalized.Length > root.Length
            ? normalized[root.Length..]
            : string.Empty;
        if (string.IsNullOrEmpty(remainder))
        {
            return root;
        }

        var segments = remainder.Split(
            [Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar],
            StringSplitOptions.RemoveEmptyEntries);

        var current = root;
        var stillExists = true;
        foreach (var segment in segments)
        {
            current = Path.Combine(current, segment);
            if (!stillExists)
            {
                continue;
            }

            var inspection = FileSystemSafety.InspectPath(current);
            if (!inspection.Exists)
            {
                stillExists = false;
                continue;
            }

            if (inspection.IsLinkReparsePoint)
            {
                FileSystemInfo? target = (inspection.Attributes & FileAttributes.Directory) != 0
                    ? new DirectoryInfo(current).ResolveLinkTarget(returnFinalTarget: true)
                    : new FileInfo(current).ResolveLinkTarget(returnFinalTarget: true);
                if (target is not null)
                {
                    current = NormalizePath(target.FullName);
                }
            }
        }

        return NormalizePath(current);
    }

    /// <summary>
    /// Resolves <paramref name="relativeSubpath"/> strictly under <paramref name="canonicalRoot"/>
    /// and walks every existing component below <paramref name="canonicalRoot"/>, throwing
    /// <see cref="UnauthorizedAccessException"/> if any existing component is a symbolic link,
    /// NTFS reparse point, or resolves outside <paramref name="canonicalRoot"/>.
    /// </summary>
    internal static string ResolveConfinedSubpath(
        string canonicalRoot,
        string relativeSubpath,
        string originalInput)
    {
        var normalizedRoot = NormalizePath(canonicalRoot);
        var rootWithSep = EnsureTrailingSeparator(normalizedRoot);

        var candidate = NormalizePath(Path.Combine(normalizedRoot, relativeSubpath));
        if (!candidate.StartsWith(rootWithSep, PathComparison))
        {
            throw new UnauthorizedAccessException($"Path escapes allowed root: {originalInput}");
        }

        var relative = Path.GetRelativePath(normalizedRoot, candidate);
        var segments = relative.Split(
            [Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar],
            StringSplitOptions.RemoveEmptyEntries);

        if (segments.Length == 0)
        {
            throw new UnauthorizedAccessException($"Path escapes allowed root: {originalInput}");
        }

        var current = normalizedRoot;
        foreach (var segment in segments)
        {
            if (segment is "." or "..")
            {
                throw new UnauthorizedAccessException($"Path escapes allowed root: {originalInput}");
            }

            current = Path.Combine(current, segment);
            if (!ValidateComponentNoReparsePoint(current, rootWithSep, originalInput))
            {
                break;
            }
        }

        return candidate;
    }

    /// <summary>
    /// Validates a single existing path component below the confined root.
    /// Returns <see langword="true"/> if the component exists and is safe to traverse,
    /// <see langword="false"/> if the component does not exist yet, or throws
    /// <see cref="UnauthorizedAccessException"/> if it is a symlink or link reparse point.
    /// </summary>
    private static bool ValidateComponentNoReparsePoint(
        string componentPath,
        string canonicalRootWithSep,
        string originalInput)
    {
        var inspection = FileSystemSafety.InspectPath(componentPath);
        if (inspection.IsLinkReparsePoint)
        {
            throw new UnauthorizedAccessException($"Path traverses a symbolic link or link reparse point: {originalInput}");
        }

        if (!inspection.Exists)
        {
            return false;
        }

        if ((inspection.Attributes & FileAttributes.ReparsePoint) == 0)
        {
            return true;
        }

        FileSystemInfo? target;
        try
        {
            target = (inspection.Attributes & FileAttributes.Directory) != 0
                ? new DirectoryInfo(componentPath).ResolveLinkTarget(returnFinalTarget: true)
                : new FileInfo(componentPath).ResolveLinkTarget(returnFinalTarget: true);
        }
        catch (FileNotFoundException)
        {
            return false;
        }
        catch (DirectoryNotFoundException)
        {
            return false;
        }
        if (target is not null)
        {
            var resolvedTarget = NormalizePath(target.FullName);
            if (!resolvedTarget.StartsWith(canonicalRootWithSep, PathComparison))
            {
                throw new UnauthorizedAccessException($"Path target escapes allowed root: {originalInput}");
            }
        }

        return true;
    }

    private static string StripExtendedLengthPrefix(string path)
    {
        if (path.StartsWith(@"\\?\UNC\", StringComparison.OrdinalIgnoreCase))
        {
            return @"\\" + path[8..];
        }
        if (path.StartsWith(@"\\?\", StringComparison.Ordinal))
        {
            return path[4..];
        }
        return path;
    }

    /// <summary>
    /// Locates the bundled <c>WebDist</c> folder or an ancestor <c>src/web/dist</c> folder.
    /// Returns <see langword="null"/> when neither exists instead of falling back to the
    /// application binary directory.
    /// </summary>
    public static string? TryFindWebDist(string? baseDirectory)
    {
        if (string.IsNullOrWhiteSpace(baseDirectory))
        {
            return null;
        }

        var dir = new DirectoryInfo(baseDirectory);
        var bundled = Path.Combine(dir.FullName, "WebDist");
        if (Directory.Exists(bundled))
        {
            return bundled;
        }

        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "src", "web", "dist");
            if (Directory.Exists(candidate))
            {
                return candidate;
            }
            dir = dir.Parent;
        }

        return null;
    }
}
