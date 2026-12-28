using System.Text.Json;
using System.Text.Json.Nodes;
using Quillore.Windows.Bridge;

namespace Quillore.Windows.Core;

public sealed record AutoExportBibRule(string collectionKey, string outputPath, bool enabled);

/// <summary>
/// Persists Windows auto-export BibTeX rules in user-local configuration
/// (<c>%LOCALAPPDATA%\Quillore\config.json</c>) keyed by normalized vault root path,
/// rather than inside the portable vault SQLite database.
///
/// Mirrors the vault trust boundary documented in <see cref="PostgresSyncSettings"/>
/// and the macOS implementation in <c>QuilloreUserConfigStore</c>: untrusted vaults
/// must never control arbitrary host filesystem writes.
/// </summary>
public sealed class AutoExportBibStore
{
    private const string RootKey = "autoExportBib";
    private static readonly StringComparison VaultKeyComparison =
        OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

    private readonly string _configPath;

    public AutoExportBibStore(string? configPath = null)
    {
        _configPath = string.IsNullOrWhiteSpace(configPath)
            ? VaultConfigStore.WindowsConfigPath()
            : Path.GetFullPath(configPath);
    }

    public string ConfigPath => _configPath;

    public List<AutoExportBibRule> GetRules(string vaultRoot)
    {
        var vaultKey = VaultConfigStore.NormalizeVaultKey(vaultRoot);
        if (string.IsNullOrEmpty(vaultKey))
        {
            return new List<AutoExportBibRule>();
        }

        var root = VaultConfigStore.ReadConfigObject(_configPath);
        if (root[RootKey] is not JsonObject map)
        {
            return new List<AutoExportBibRule>();
        }

        var existingKey = FindVaultPropertyKey(map, vaultKey);
        if (existingKey is null || map[existingKey] is not JsonArray arr)
        {
            return new List<AutoExportBibRule>();
        }

        return ParseRuleArray(arr);
    }

    public (AutoExportBibRule? Rule, List<AutoExportBibRule> Rules) SetRule(
        string vaultRoot,
        string collectionKey,
        string? outputPath,
        bool enabled)
    {
        var vaultKey = VaultConfigStore.NormalizeVaultKey(vaultRoot);
        if (string.IsNullOrEmpty(vaultKey))
        {
            throw new RpcException("Vault root path is required.", "invalidFormat");
        }

        string? validatedPath = null;
        if (enabled)
        {
            validatedPath = ValidateOutputPath(outputPath);
        }

        AutoExportBibRule? added = null;
        List<AutoExportBibRule> updatedRules = new();

        VaultConfigStore.MutateConfigObject(_configPath, root =>
        {
            if (root[RootKey] is not JsonObject map)
            {
                map = new JsonObject();
                root[RootKey] = map;
            }

            var existingKey = FindVaultPropertyKey(map, vaultKey);
            var rules = existingKey is not null && map[existingKey] is JsonArray existingArr
                ? ParseRuleArray(existingArr)
                : new List<AutoExportBibRule>();

            rules.RemoveAll(r => string.Equals(r.collectionKey, collectionKey, StringComparison.Ordinal));
            if (enabled)
            {
                added = new AutoExportBibRule(collectionKey, validatedPath!, true);
                rules.Add(added);
            }

            if (existingKey is not null && !string.Equals(existingKey, vaultKey, StringComparison.Ordinal))
            {
                map.Remove(existingKey);
            }

            if (rules.Count == 0)
            {
                map.Remove(vaultKey);
                if (map.Count == 0)
                {
                    root.Remove(RootKey);
                }
            }
            else
            {
                var serialized = JsonSerializer.SerializeToNode(rules) as JsonArray ?? new JsonArray();
                map[vaultKey] = serialized;
            }

            updatedRules = rules;
        });

        return (added, updatedRules);
    }

    /// <summary>
    /// Validates an auto-export BibTeX destination path and returns its normalized full path.
    /// Throws <see cref="RpcException"/> with category <c>invalidFormat</c> if invalid.
    /// </summary>
    public static string ValidateOutputPath(string? outputPath)
    {
        if (!TryValidateOutputPath(outputPath, out var normalizedPath, out var error))
        {
            throw new RpcException(error, "invalidFormat");
        }
        return normalizedPath;
    }

    /// <summary>
    /// Validates that <paramref name="outputPath"/> is a rooted local filesystem path with a
    /// <c>.bib</c> extension, rejects UNC/device paths and NTFS alternate data streams,
    /// and refuses symlinks or link reparse points (allowing non-link cloud-filter placeholders).
    /// </summary>
    public static bool TryValidateOutputPath(string? outputPath, out string normalizedPath, out string error)
    {
        normalizedPath = string.Empty;
        error = string.Empty;

        if (string.IsNullOrWhiteSpace(outputPath))
        {
            error = "Output path is required when enabling auto-export BibTeX.";
            return false;
        }

        var trimmed = outputPath.Trim();

        if (trimmed.IndexOf('\0') >= 0 || trimmed.IndexOfAny(Path.GetInvalidPathChars()) >= 0)
        {
            error = "Auto-export BibTeX path contains invalid characters.";
            return false;
        }

        // Reject UNC paths (\\server\share, //server/share) and Windows device/extended paths (\\?\, \\.\, //?/, //./).
        if (IsUncOrDevicePath(trimmed))
        {
            error = "Auto-export BibTeX path cannot be a UNC or device path.";
            return false;
        }

        // Reject NTFS alternate data streams (any colon after the drive prefix, e.g. C:\dir\refs.bib:stream).
        if (HasDisallowedColon(trimmed))
        {
            error = "Auto-export BibTeX path contains an invalid colon or alternate data stream.";
            return false;
        }

        if (!Path.IsPathFullyQualified(trimmed))
        {
            error = "Auto-export BibTeX path must be a rooted local filesystem path.";
            return false;
        }

        string fullPath;
        try
        {
            fullPath = Path.GetFullPath(trimmed);
        }
        catch (Exception)
        {
            error = "Auto-export BibTeX path is not a valid local filesystem path.";
            return false;
        }

        if (IsUncOrDevicePath(fullPath) || !Path.IsPathFullyQualified(fullPath))
        {
            error = "Auto-export BibTeX path must resolve to a rooted local filesystem path.";
            return false;
        }

        var ext = Path.GetExtension(fullPath);
        if (!string.Equals(ext, ".bib", StringComparison.OrdinalIgnoreCase))
        {
            error = "Auto-export BibTeX path must have a .bib file extension.";
            return false;
        }

        if (IsReparsePointOrSymlink(fullPath))
        {
            error = "Auto-export BibTeX path cannot target a symlink or reparse point.";
            return false;
        }

        normalizedPath = fullPath;
        return true;
    }

    private static bool IsUncOrDevicePath(string path)
    {
        if (path.StartsWith(@"\\", StringComparison.Ordinal)
            || path.StartsWith("//", StringComparison.Ordinal)
            || path.StartsWith(@"\/", StringComparison.Ordinal)
            || path.StartsWith(@"/\", StringComparison.Ordinal))
        {
            return true;
        }

        return false;
    }

    private static bool HasDisallowedColon(string path)
    {
        var firstColon = path.IndexOf(':');
        if (firstColon < 0) return false;

        // Allow Windows drive-letter prefix (e.g. C:\... or C:/...) only at index 1.
        if (firstColon == 1 && char.IsAsciiLetter(path[0]))
        {
            return path.IndexOf(':', 2) >= 0;
        }

        // On Windows, any other colon is invalid (ADS or malformed drive).
        return OperatingSystem.IsWindows();
    }

    private static bool IsReparsePointOrSymlink(string fullPath)
    {
        string? current = fullPath;
        while (!string.IsNullOrEmpty(current))
        {
            var isLeaf = string.Equals(current, fullPath, StringComparison.Ordinal);
            var isSystemAliasAncestor = !isLeaf
                && !OperatingSystem.IsWindows()
                && (string.Equals(current, "/var", StringComparison.Ordinal)
                    || string.Equals(current, "/tmp", StringComparison.Ordinal));

            if (!isSystemAliasAncestor)
            {
                try
                {
                    if (FileSystemSafety.IsLinkReparsePoint(current))
                    {
                        return true;
                    }
                }
                catch (UnauthorizedAccessException)
                {
                    if (isLeaf)
                    {
                        return true;
                    }

                    // Unreadable ancestor directory; stop walking up.
                    break;
                }
                catch (IOException)
                {
                    // Non-existent intermediate directory or leaf; continue checking existing ancestors.
                }
            }

            var parent = Path.GetDirectoryName(current);
            if (string.IsNullOrEmpty(parent) || string.Equals(parent, current, StringComparison.Ordinal))
            {
                break;
            }

            current = parent;
        }

        return false;
    }

    private static string? FindVaultPropertyKey(JsonObject map, string normalizedVaultKey)
    {
        foreach (var kvp in map)
        {
            if (string.Equals(kvp.Key, normalizedVaultKey, VaultKeyComparison))
            {
                return kvp.Key;
            }
        }
        return null;
    }

    private static List<AutoExportBibRule> ParseRuleArray(JsonArray arr)
    {
        var result = new List<AutoExportBibRule>();
        foreach (var item in arr)
        {
            if (item is null) continue;
            try
            {
                var rule = item.Deserialize<AutoExportBibRule>();
                if (rule is not null && !string.IsNullOrWhiteSpace(rule.collectionKey))
                {
                    result.Add(rule);
                }
            }
            catch
            {
                // Skip malformed rule entries.
            }
        }
        return result;
    }
}
