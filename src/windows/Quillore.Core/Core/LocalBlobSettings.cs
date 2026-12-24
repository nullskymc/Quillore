using System.Text.Json;
using Quillore.Windows.Bridge;

namespace Quillore.Windows.Core;

/// <summary>
/// Manages per-vault user-local mirror directory (<c>local_blob_path</c>) configuration
/// and one-time migration from legacy vault <c>sync_state['local_blob_path']</c>.
///
/// Authoritative local blob directory paths are stored exclusively in the user-local
/// <see cref="ICredentialStore"/> (DPAPI on Windows) rather than inside vault files,
/// preventing untrusted vaults from redirecting local blob reads, writes, or deletes
/// to arbitrary directories or UNC shares.
/// </summary>
public static class LocalBlobSettings
{
    public const string Service = "com.nullskymc.quillore.local-blob";

    private const string AccountPathsMap = "paths";
    private const string AccountDismissedLegacyMap = "dismissed_legacy_paths";

    /// <summary>
    /// Reads the saved user-local blob directory for <paramref name="vaultRoot"/>
    /// without touching vault storage. Returns <c>null</c> when unset or invalid.
    /// </summary>
    public static string? GetPath(ICredentialStore credentials, string vaultRoot)
    {
        if (string.IsNullOrWhiteSpace(vaultRoot))
            return null;

        var map = LoadMap(credentials, AccountPathsMap);
        var key = NormalizeVaultKey(vaultRoot);
        if (!map.TryGetValue(key, out var raw) || string.IsNullOrWhiteSpace(raw))
            return null;

        try
        {
            return S3BlobClient.ValidateLocalRoot(raw);
        }
        catch (ArgumentException)
        {
            return null;
        }
    }

    /// <summary>
    /// Validates and saves (or clears) the user-local blob directory for <paramref name="vaultRoot"/>.
    /// </summary>
    public static string? SetPath(ICredentialStore credentials, string vaultRoot, string? path)
    {
        if (string.IsNullOrWhiteSpace(vaultRoot))
            throw new ArgumentException("Vault root is required.", nameof(vaultRoot));

        var key = NormalizeVaultKey(vaultRoot);
        var map = LoadMap(credentials, AccountPathsMap);
        var trimmed = path?.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            if (map.Remove(key))
                SaveMap(credentials, AccountPathsMap, map);
            return null;
        }

        var normalized = S3BlobClient.ValidateLocalRoot(trimmed);
        map[key] = normalized;
        SaveMap(credentials, AccountPathsMap, map);
        return normalized;
    }

    /// <summary>
    /// Returns a legacy vault <c>sync_state['local_blob_path']</c> that has not been
    /// adopted or dismissed yet, so the UI can prompt the user before trusting it.
    /// </summary>
    public static string? GetPendingLegacyPath(ICredentialStore credentials, VaultDatabase db)
    {
        if (!string.IsNullOrEmpty(GetPath(credentials, db.VaultRoot)))
            return null;

        var legacy = db.GetSyncState("local_blob_path")?.Trim();
        if (string.IsNullOrEmpty(legacy))
            return null;

        var dismissed = LoadMap(credentials, AccountDismissedLegacyMap);
        var vaultKey = NormalizeVaultKey(db.VaultRoot);
        if (dismissed.TryGetValue(vaultKey, out var dismissedPath)
            && string.Equals(dismissedPath, legacy, StringComparison.Ordinal))
        {
            return null;
        }

        return legacy;
    }

    /// <summary>
    /// Records that the user chose to ignore the legacy vault <c>local_blob_path</c> for this vault.
    /// </summary>
    public static void DismissLegacyPath(ICredentialStore credentials, VaultDatabase db)
    {
        var legacy = db.GetSyncState("local_blob_path")?.Trim();
        if (string.IsNullOrEmpty(legacy))
            return;

        var dismissed = LoadMap(credentials, AccountDismissedLegacyMap);
        dismissed[NormalizeVaultKey(db.VaultRoot)] = legacy;
        SaveMap(credentials, AccountDismissedLegacyMap, dismissed);
    }

    private static Dictionary<string, string> LoadMap(ICredentialStore credentials, string account)
    {
        var raw = credentials.Get(Service, account);
        if (string.IsNullOrWhiteSpace(raw))
            return new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        try
        {
            var parsed = JsonSerializer.Deserialize<Dictionary<string, string>>(raw);
            return parsed is not null
                ? new Dictionary<string, string>(parsed, StringComparer.OrdinalIgnoreCase)
                : new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        }
        catch (JsonException)
        {
            return new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        }
    }

    private static void SaveMap(ICredentialStore credentials, string account, Dictionary<string, string> map)
    {
        if (map.Count == 0)
        {
            credentials.Delete(Service, account);
            return;
        }
        credentials.Set(Service, account, JsonSerializer.Serialize(map));
    }

    private static string NormalizeVaultKey(string vaultRoot)
    {
        try
        {
            return Path.GetFullPath(vaultRoot).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        }
        catch
        {
            return vaultRoot;
        }
    }
}
