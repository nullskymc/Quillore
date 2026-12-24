using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Windows DPAPI-backed credential store for S3 / Google Drive / remote search tokens.
/// </summary>
public sealed class DpapiCredentialStore : ICredentialStore
{
    private static readonly byte[] ApplicationEntropy =
        Encoding.UTF8.GetBytes("Quillore.Windows.DpapiCredentialStore.v1");

    private static readonly JsonSerializerOptions SerializerOptions = new() { WriteIndented = true };
    private static readonly TimeSpan MutexTimeout = TimeSpan.FromSeconds(30);

    private readonly string _storePath;
    private readonly string _mutexName;
    private readonly Func<byte[], byte[]?, byte[]> _protect;
    private readonly Func<byte[], byte[]?, byte[]> _unprotect;

    public DpapiCredentialStore(string? storePath = null)
        : this(
            storePath,
            static (plain, entropy) => ProtectedData.Protect(plain, entropy, DataProtectionScope.CurrentUser),
            static (cipher, entropy) => ProtectedData.Unprotect(cipher, entropy, DataProtectionScope.CurrentUser))
    {
    }

    internal DpapiCredentialStore(
        string? storePath,
        Func<byte[], byte[]?, byte[]> protect,
        Func<byte[], byte[]?, byte[]> unprotect)
    {
        _storePath = Path.GetFullPath(storePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Quillore",
            "credentials.dpapi.json"));
        _mutexName = BuildMutexName(_storePath);
        _protect = protect ?? throw new ArgumentNullException(nameof(protect));
        _unprotect = unprotect ?? throw new ArgumentNullException(nameof(unprotect));
    }

    internal static ReadOnlySpan<byte> Entropy => ApplicationEntropy;

    internal string MutexName => _mutexName;

    public void Set(string service, string account, string secret)
    {
        WithLock(() =>
        {
            var map = Load();
            if (!map.TryGetValue(service, out var accounts))
            {
                accounts = new Dictionary<string, string>();
                map[service] = accounts;
            }

            byte[]? plain = null;
            try
            {
                plain = Encoding.UTF8.GetBytes(secret);
                var cipher = _protect(plain, ApplicationEntropy);
                accounts[account] = Convert.ToBase64String(cipher);
                Save(map);
            }
            finally
            {
                if (plain is not null)
                {
                    CryptographicOperations.ZeroMemory(plain);
                }
            }
        });
    }

    public string? Get(string service, string account)
    {
        return WithLock(() =>
        {
            var map = Load();
            if (!map.TryGetValue(service, out var accounts) || accounts is null || !accounts.TryGetValue(account, out var b64))
            {
                return null;
            }

            byte[] cipher;
            try
            {
                if (string.IsNullOrEmpty(b64))
                {
                    throw new FormatException("Empty base64 credential entry.");
                }
                cipher = Convert.FromBase64String(b64);
            }
            catch (FormatException ex)
            {
                RemoveUnreadableEntry(map, accounts, service, account, ex);
                return null;
            }

            byte[]? plain = null;
            var migratedLegacy = false;
            try
            {
                try
                {
                    plain = _unprotect(cipher, ApplicationEntropy);
                }
                catch (CryptographicException)
                {
                    // Seamless fallback for legacy null-entropy entries; re-encrypt on read migration.
                    plain = _unprotect(cipher, null);
                    migratedLegacy = true;
                }

                if (migratedLegacy)
                {
                    var reencrypted = _protect(plain, ApplicationEntropy);
                    accounts[account] = Convert.ToBase64String(reencrypted);
                    Save(map);
                }

                return Encoding.UTF8.GetString(plain);
            }
            catch (CryptographicException ex)
            {
                RemoveUnreadableEntry(map, accounts, service, account, ex);
                return null;
            }
            finally
            {
                if (plain is not null)
                {
                    CryptographicOperations.ZeroMemory(plain);
                }
            }
        });
    }

    public void Delete(string service, string account)
    {
        WithLock(() =>
        {
            var map = Load();
            if (map.TryGetValue(service, out var accounts) && accounts.Remove(account))
            {
                Save(map);
            }
        });
    }

    private void WithLock(Action action)
    {
        WithLock(() =>
        {
            action();
            return 0;
        });
    }

    private T WithLock<T>(Func<T> action)
    {
        using var mutex = new Mutex(initiallyOwned: false, name: _mutexName);
        var acquired = false;
        try
        {
            try
            {
                acquired = mutex.WaitOne(MutexTimeout);
            }
            catch (AbandonedMutexException)
            {
                // Previous process terminated while holding the mutex; we now own it.
                acquired = true;
            }

            if (!acquired)
            {
                throw new TimeoutException("Timed out waiting for credential store lock.");
            }

            return action();
        }
        finally
        {
            if (acquired)
            {
                try { mutex.ReleaseMutex(); } catch (ApplicationException) { }
            }
        }
    }

    private Dictionary<string, Dictionary<string, string>> Load()
    {
        if (!File.Exists(_storePath)) return new();
        try
        {
            return JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(_storePath)) ?? new();
        }
        catch (JsonException ex)
        {
            BackupCorruptStore(ex);
            return new();
        }
    }

    private void BackupCorruptStore(JsonException ex)
    {
        var timestamp = DateTimeOffset.UtcNow.ToString("yyyyMMddHHmmssfff");
        var backupPath = $"{_storePath}.corrupt-{timestamp}.bak";
        if (File.Exists(backupPath))
        {
            backupPath = $"{_storePath}.corrupt-{timestamp}-{Guid.NewGuid():N}.bak";
        }

        try
        {
            if (File.Exists(_storePath))
            {
                File.Move(_storePath, backupPath);
            }
            Trace.TraceWarning(
                "DpapiCredentialStore: corrupt credential store JSON ({0} at line {1}, byte {2}); moved backup to '{3}' and reset store.",
                ex.GetType().Name,
                ex.LineNumber,
                ex.BytePositionInLine,
                backupPath);
        }
        catch (Exception ioEx) when (ioEx is IOException or UnauthorizedAccessException)
        {
            Trace.TraceWarning(
                "DpapiCredentialStore: corrupt credential store JSON ({0}) and failed to move backup ({1}); returning empty store.",
                ex.GetType().Name,
                ioEx.GetType().Name);
        }
    }

    private void RemoveUnreadableEntry(
        Dictionary<string, Dictionary<string, string>> map,
        Dictionary<string, string> accounts,
        string service,
        string account,
        Exception ex)
    {
        if (accounts.Remove(account))
        {
            Save(map);
        }
        Trace.TraceWarning(
            "DpapiCredentialStore: unreadable credential entry for service '{0}', account '{1}' ({2}); removed entry.",
            service,
            account,
            ex.GetType().Name);
    }

    private void Save(Dictionary<string, Dictionary<string, string>> map)
    {
        var dir = Path.GetDirectoryName(_storePath);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }

        var tempPath = Path.Combine(
            string.IsNullOrEmpty(dir) ? "." : dir,
            $"{Path.GetFileName(_storePath)}.{Environment.ProcessId}.{Guid.NewGuid():N}.tmp");
        var json = JsonSerializer.Serialize(map, SerializerOptions);
        try
        {
            File.WriteAllText(tempPath, json, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
            File.Move(tempPath, _storePath, overwrite: true);
        }
        catch
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
            throw;
        }
    }

    private static string BuildMutexName(string normalizedStorePath)
    {
        var canonical = OperatingSystem.IsWindows()
            ? normalizedStorePath.ToUpperInvariant()
            : normalizedStorePath;
        var hash = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(canonical)));
        return OperatingSystem.IsWindows()
            ? $"Local\\Quillore.DpapiCredentialStore.{hash}"
            : $"Quillore.DpapiCredentialStore.{hash}";
    }
}
