using System.Text.Json;
using Quillore.Windows.Bridge;

namespace Quillore.Windows.Core;

/// <summary>
/// Manages user-level PostgreSQL sync endpoint configuration, origin-keyed static JWT storage,
/// and one-time migration from legacy vault <c>sync_state['pg_sync_url']</c>.
///
/// Authoritative sync endpoint configuration is stored exclusively in the user-local
/// <see cref="ICredentialStore"/> (DPAPI on Windows) rather than inside vault files,
/// preventing untrusted vaults from redirecting credentialed sync traffic.
/// </summary>
public static class PostgresSyncSettings
{
    public const string Service = "com.nullskymc.quillore.postgres-sync";
    public const string DefaultEndpoint = ServiceDefaults.PostgresSyncDefaultEndpoint;

    private const string AccountEndpoint = "endpoint";
    private const string AccountLegacyJwt = "jwt";
    private const string AccountDismissedLegacyMap = "dismissed_legacy_endpoints";

    public static string DefaultOrigin => NormalizeOrigin(DefaultEndpoint);

    /// <summary>
    /// Validates <paramref name="endpoint"/> and returns its normalized origin
    /// (<c>scheme://host</c> or <c>scheme://host:port</c> for non-default ports).
    /// </summary>
    public static string NormalizeOrigin(string endpoint)
    {
        var normalized = GoogleDriveClient.ValidateSyncEndpoint(endpoint);
        var uri = new Uri(normalized);
        var scheme = uri.Scheme.ToLowerInvariant();
        var host = uri.Host.ToLowerInvariant();
        var isDefaultPort = (scheme == "https" && uri.Port == 443)
            || (scheme == "http" && uri.Port == 80);
        return isDefaultPort ? $"{scheme}://{host}" : $"{scheme}://{host}:{uri.Port}";
    }

    public static bool IsDefaultEndpoint(string? endpoint)
    {
        if (string.IsNullOrWhiteSpace(endpoint))
            return false;
        try
        {
            var normalized = GoogleDriveClient.ValidateSyncEndpoint(endpoint);
            return string.Equals(normalized, DefaultEndpoint, StringComparison.OrdinalIgnoreCase);
        }
        catch (ArgumentException)
        {
            return false;
        }
    }

    /// <summary>
    /// Reads the saved user-level sync endpoint without touching vault storage.
    /// </summary>
    public static string? GetEndpoint(ICredentialStore credentials)
    {
        var raw = credentials.Get(Service, AccountEndpoint)?.Trim();
        if (string.IsNullOrEmpty(raw))
            return null;
        try
        {
            return GoogleDriveClient.ValidateSyncEndpoint(raw);
        }
        catch (ArgumentException)
        {
            return null;
        }
    }

    /// <summary>
    /// Validates and saves (or clears) the user-level sync endpoint.
    /// </summary>
    public static string? SetEndpoint(ICredentialStore credentials, string? endpoint)
    {
        var trimmed = endpoint?.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            credentials.Delete(Service, AccountEndpoint);
            return null;
        }
        var normalized = GoogleDriveClient.ValidateSyncEndpoint(trimmed);
        credentials.Set(Service, AccountEndpoint, normalized);
        return normalized;
    }

    /// <summary>
    /// Resolves the authoritative user-level sync endpoint.
    /// If no user-level endpoint is saved yet and the vault contains the legacy built-in
    /// default endpoint (<see cref="DefaultEndpoint"/>), silently migrates it into
    /// user-level storage. Non-default legacy vault URLs are never auto-adopted.
    /// </summary>
    public static string? ResolveEndpoint(ICredentialStore credentials, VaultDatabase? db)
    {
        var saved = GetEndpoint(credentials);
        if (!string.IsNullOrEmpty(saved))
            return saved;

        if (db is not null)
        {
            var legacy = db.GetSyncState("pg_sync_url")?.Trim();
            if (IsDefaultEndpoint(legacy))
            {
                return SetEndpoint(credentials, DefaultEndpoint);
            }
        }

        return null;
    }

    /// <summary>
    /// Returns a non-default legacy vault <c>pg_sync_url</c> that has not been adopted
    /// or dismissed yet, so the UI can prompt the user before trusting it.
    /// </summary>
    public static string? GetPendingLegacyEndpoint(ICredentialStore credentials, VaultDatabase db)
    {
        if (!string.IsNullOrEmpty(GetEndpoint(credentials)))
            return null;

        var legacy = db.GetSyncState("pg_sync_url")?.Trim();
        if (string.IsNullOrEmpty(legacy) || IsDefaultEndpoint(legacy))
            return null;

        var dismissed = LoadDismissedLegacyMap(credentials);
        var vaultKey = NormalizeVaultKey(db.VaultRoot);
        if (dismissed.TryGetValue(vaultKey, out var dismissedUrl)
            && string.Equals(dismissedUrl, legacy, StringComparison.Ordinal))
        {
            return null;
        }

        return legacy;
    }

    public static void DismissLegacyEndpoint(ICredentialStore credentials, VaultDatabase db)
    {
        var legacy = db.GetSyncState("pg_sync_url")?.Trim();
        if (string.IsNullOrEmpty(legacy))
            return;

        var dismissed = LoadDismissedLegacyMap(credentials);
        dismissed[NormalizeVaultKey(db.VaultRoot)] = legacy;
        credentials.Set(Service, AccountDismissedLegacyMap, JsonSerializer.Serialize(dismissed));
    }

    public static string StaticTokenAccount(string endpoint) => $"jwt:{NormalizeOrigin(endpoint)}";

    /// <summary>
    /// Reads the static sync JWT scoped to <paramref name="endpoint"/>'s normalized origin.
    /// Legacy unscoped <c>jwt</c> entries are only read for <see cref="DefaultEndpoint"/>
    /// so switching endpoints never reuses a JWT across origins.
    /// </summary>
    public static string? GetStaticToken(ICredentialStore credentials, string? endpoint)
    {
        if (string.IsNullOrWhiteSpace(endpoint))
            return null;

        string origin;
        try
        {
            origin = NormalizeOrigin(endpoint);
        }
        catch (ArgumentException)
        {
            return null;
        }

        var scoped = credentials.Get(Service, $"jwt:{origin}")?.Trim();
        if (!string.IsNullOrEmpty(scoped))
            return scoped;

        if (string.Equals(origin, DefaultOrigin, StringComparison.Ordinal))
        {
            var legacy = credentials.Get(Service, AccountLegacyJwt)?.Trim();
            if (!string.IsNullOrEmpty(legacy))
                return legacy;
        }

        return null;
    }

    public static void SetStaticToken(ICredentialStore credentials, string endpoint, string token)
    {
        var trimmed = token.Trim();
        if (string.IsNullOrEmpty(trimmed))
            throw new ArgumentException("Static sync JWT token cannot be empty.", nameof(token));

        var account = StaticTokenAccount(endpoint);
        credentials.Set(Service, account, trimmed);
    }

    public static void DeleteStaticToken(ICredentialStore credentials, string? endpoint)
    {
        if (!string.IsNullOrWhiteSpace(endpoint))
        {
            try
            {
                var origin = NormalizeOrigin(endpoint);
                credentials.Delete(Service, $"jwt:{origin}");
                if (string.Equals(origin, DefaultOrigin, StringComparison.Ordinal))
                {
                    credentials.Delete(Service, AccountLegacyJwt);
                }
                return;
            }
            catch (ArgumentException)
            {
                // Fall through to clearing legacy key only.
            }
        }

        credentials.Delete(Service, AccountLegacyJwt);
    }

    private static Dictionary<string, string> LoadDismissedLegacyMap(ICredentialStore credentials)
    {
        var raw = credentials.Get(Service, AccountDismissedLegacyMap);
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
