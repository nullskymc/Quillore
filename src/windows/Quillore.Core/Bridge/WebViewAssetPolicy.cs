using System.Text.RegularExpressions;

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

    /// <summary>
    /// Resolves a figure PNG path strictly under <c>&lt;vaultRoot&gt;/.quillore/figures/</c>.
    /// Throws <see cref="UnauthorizedAccessException"/> if <paramref name="annKey"/> is invalid
    /// or if the resolved path escapes the figures directory.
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

        var figuresRoot = Path.GetFullPath(Path.Combine(vaultRoot, ".quillore", "figures"));
        var figuresRootWithSep = Path.EndsInDirectorySeparator(figuresRoot)
            ? figuresRoot
            : figuresRoot + Path.DirectorySeparatorChar;

        var fullPath = Path.GetFullPath(Path.Combine(figuresRoot, $"{annKey}.png"));
        if (!fullPath.StartsWith(figuresRootWithSep, StringComparison.OrdinalIgnoreCase))
        {
            throw new UnauthorizedAccessException($"Figure path escapes figures root: {annKey}");
        }

        return fullPath;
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
