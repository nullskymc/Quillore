using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Quillore.Windows.Bridge;

public interface ICredentialStore
{
    void Set(string service, string account, string secret);
    string? Get(string service, string account);
    void Delete(string service, string account);
}

/// <summary>
/// Windows DPAPI-backed credential store for S3 / Google Drive / remote search tokens.
/// </summary>
public sealed class DpapiCredentialStore : ICredentialStore
{
    private readonly string _storePath;

    public DpapiCredentialStore(string? storePath = null)
    {
        _storePath = storePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Quillore",
            "credentials.dpapi.json");
    }

    public void Set(string service, string account, string secret)
    {
        var map = Load();
        if (!map.TryGetValue(service, out var accounts))
        {
            accounts = new Dictionary<string, string>();
            map[service] = accounts;
        }
        var plain = Encoding.UTF8.GetBytes(secret);
        var cipher = ProtectedData.Protect(plain, null, DataProtectionScope.CurrentUser);
        accounts[account] = Convert.ToBase64String(cipher);
        Save(map);
    }

    public string? Get(string service, string account)
    {
        var map = Load();
        if (!map.TryGetValue(service, out var accounts) || !accounts.TryGetValue(account, out var b64))
        {
            return null;
        }
        var cipher = Convert.FromBase64String(b64);
        var plain = ProtectedData.Unprotect(cipher, null, DataProtectionScope.CurrentUser);
        return Encoding.UTF8.GetString(plain);
    }

    public void Delete(string service, string account)
    {
        var map = Load();
        if (map.TryGetValue(service, out var accounts))
        {
            accounts.Remove(account);
            Save(map);
        }
    }

    private Dictionary<string, Dictionary<string, string>> Load()
    {
        if (!File.Exists(_storePath)) return new();
        return JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(_storePath)) ?? new();
    }

    private void Save(Dictionary<string, Dictionary<string, string>> map)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(_storePath)!);
        File.WriteAllText(_storePath, JsonSerializer.Serialize(map, new JsonSerializerOptions { WriteIndented = true }));
    }
}
