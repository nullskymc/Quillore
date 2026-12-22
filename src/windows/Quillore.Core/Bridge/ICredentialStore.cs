namespace Quillore.Windows.Bridge;

/// <summary>
/// Abstraction over secret storage (DPAPI on Windows, in-memory in unit tests).
/// </summary>
public interface ICredentialStore
{
    void Set(string service, string account, string secret);
    string? Get(string service, string account);
    void Delete(string service, string account);
}
