using System.Diagnostics;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class DpapiCredentialStoreTests : IDisposable
{
    private const string WorkerStoreEnv = "QUILLORE_DPAPI_WORKER_STORE";
    private const string WorkerIdEnv = "QUILLORE_DPAPI_WORKER_ID";
    private const string WorkerCountEnv = "QUILLORE_DPAPI_WORKER_COUNT";

    private readonly string _tempDir;

    public DpapiCredentialStoreTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "quillore-dpapi-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    /// <summary>
    /// Deterministic cross-platform protector that tags ciphertext with SHA-256(entropy ?? empty)
    /// and throws CryptographicException on entropy mismatch, mirroring DPAPI semantics.
    /// </summary>
    private static (Func<byte[], byte[]?, byte[]> protect, Func<byte[], byte[]?, byte[]> unprotect) CreateTestProtector(
        Action<byte[], byte[]?>? onProtect = null,
        Action<byte[], byte[]?>? onUnprotectResult = null)
    {
        byte[] Protect(byte[] plain, byte[]? entropy)
        {
            onProtect?.Invoke(plain, entropy);
            var tag = SHA256.HashData(entropy ?? Array.Empty<byte>());
            var output = new byte[tag.Length + plain.Length];
            Buffer.BlockCopy(tag, 0, output, 0, tag.Length);
            for (var i = 0; i < plain.Length; i++)
            {
                output[tag.Length + i] = (byte)(plain[i] ^ tag[i % tag.Length]);
            }
            return output;
        }

        byte[] Unprotect(byte[] cipher, byte[]? entropy)
        {
            var expectedTag = SHA256.HashData(entropy ?? Array.Empty<byte>());
            if (cipher.Length < expectedTag.Length)
                throw new CryptographicException("Invalid ciphertext.");

            var actualTag = cipher.AsSpan(0, expectedTag.Length);
            if (!CryptographicOperations.FixedTimeEquals(actualTag, expectedTag))
                throw new CryptographicException("Entropy mismatch.");

            var plain = new byte[cipher.Length - expectedTag.Length];
            for (var i = 0; i < plain.Length; i++)
            {
                plain[i] = (byte)(cipher[expectedTag.Length + i] ^ expectedTag[i % expectedTag.Length]);
            }
            onUnprotectResult?.Invoke(plain, entropy);
            return plain;
        }

        return (Protect, Unprotect);
    }

    [Fact]
    public void Set_WritesWithApplicationEntropy_AndZeroesPlaintextBuffer()
    {
        var storePath = Path.Combine(_tempDir, "credentials.dpapi.json");
        byte[]? capturedPlain = null;
        byte[]? capturedEntropy = null;

        var (protect, unprotect) = CreateTestProtector(
            onProtect: (plain, entropy) =>
            {
                capturedPlain = plain;
                capturedEntropy = entropy;
            });

        var store = new DpapiCredentialStore(storePath, protect, unprotect);
        store.Set("svc", "refreshToken", "super-secret-refresh-token");

        Assert.NotNull(capturedEntropy);
        Assert.Equal(DpapiCredentialStore.Entropy.ToArray(), capturedEntropy);
        Assert.NotNull(capturedPlain);
        Assert.All(capturedPlain!, b => Assert.Equal(0, b));

        // Verify stored ciphertext cannot be decrypted with null entropy.
        var raw = JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(storePath))!;
        var cipher = Convert.FromBase64String(raw["svc"]["refreshToken"]);
        Assert.Throws<CryptographicException>(() => unprotect(cipher, null));
    }

    [Fact]
    public void Get_DecryptsLegacyNullEntropyEntry_MigratesToApplicationEntropy_AndZeroesPlaintext()
    {
        var storePath = Path.Combine(_tempDir, "credentials.dpapi.json");
        var unprotectBuffers = new List<byte[]>();
        var (protect, unprotect) = CreateTestProtector(
            onUnprotectResult: (plain, _) => unprotectBuffers.Add(plain));

        // Seed a legacy null-entropy entry on disk.
        var legacyPlain = Encoding.UTF8.GetBytes("legacy-access-token");
        var legacyCipher = protect(legacyPlain, null);
        var legacyMap = new Dictionary<string, Dictionary<string, string>>
        {
            ["com.nullskymc.quillore.gdrive"] = new()
            {
                ["accessToken"] = Convert.ToBase64String(legacyCipher),
            },
        };
        File.WriteAllText(storePath, JsonSerializer.Serialize(legacyMap));

        var store = new DpapiCredentialStore(storePath, protect, unprotect);
        var secret = store.Get("com.nullskymc.quillore.gdrive", "accessToken");

        Assert.Equal("legacy-access-token", secret);
        Assert.Single(unprotectBuffers);
        Assert.All(unprotectBuffers[0], b => Assert.Equal(0, b));

        // File on disk must now be re-encrypted with ApplicationEntropy (not null entropy).
        var migratedMap = JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(storePath))!;
        var migratedCipher = Convert.FromBase64String(migratedMap["com.nullskymc.quillore.gdrive"]["accessToken"]);
        Assert.Throws<CryptographicException>(() => unprotect(migratedCipher, null));
        Assert.Equal("legacy-access-token", Encoding.UTF8.GetString(unprotect(migratedCipher, DpapiCredentialStore.Entropy.ToArray())));
    }

    [Fact]
    public void Set_ZeroesPlaintextBuffer_EvenWhenProtectThrows()
    {
        var storePath = Path.Combine(_tempDir, "credentials.dpapi.json");
        byte[]? capturedPlain = null;

        var store = new DpapiCredentialStore(
            storePath,
            protect: (plain, _) =>
            {
                capturedPlain = plain;
                throw new CryptographicException("Simulated DPAPI failure");
            },
            unprotect: (_, _) => throw new NotSupportedException());

        Assert.Throws<CryptographicException>(() => store.Set("svc", "acct", "sensitive-secret"));
        Assert.NotNull(capturedPlain);
        Assert.All(capturedPlain!, b => Assert.Equal(0, b));
    }

    [Fact]
    public void WithLock_RecoversFromAbandonedMutexWithoutDeadlock()
    {
        var storePath = Path.Combine(_tempDir, "abandoned.dpapi.json");
        var (protect, unprotect) = CreateTestProtector();
        var store = new DpapiCredentialStore(storePath, protect, unprotect);

        // Acquire the named mutex on a background thread and exit without releasing it.
        var acquiredSignal = new ManualResetEventSlim(false);
        var abandonThread = new Thread(() =>
        {
            var m = new Mutex(false, store.MutexName);
            m.WaitOne();
            acquiredSignal.Set();
            // Intentionally do not release or dispose to trigger AbandonedMutexException.
        })
        {
            IsBackground = true,
        };
        abandonThread.Start();
        Assert.True(acquiredSignal.Wait(TimeSpan.FromSeconds(5)));
        Assert.True(abandonThread.Join(TimeSpan.FromSeconds(5)));

        // Store operations must recover cleanly from AbandonedMutexException.
        store.Set("svc", "acct", "recovered-secret");
        Assert.Equal("recovered-secret", store.Get("svc", "acct"));
        store.Delete("svc", "acct");
        Assert.Null(store.Get("svc", "acct"));
    }

    [Fact]
    public void ParallelMultiProcessWrites_DoNotCorruptStoreOrLoseUpdates()
    {
        var storePath = Path.Combine(_tempDir, "multiprocess.dpapi.json");
        const int processCount = 4;
        const int keysPerProcess = 15;

        var testAssembly = typeof(DpapiCredentialStoreTests).Assembly.Location;
        var processes = new List<Process>();

        for (var workerId = 0; workerId < processCount; workerId++)
        {
            var psi = new ProcessStartInfo("dotnet")
            {
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
            };
            psi.ArgumentList.Add("vstest");
            psi.ArgumentList.Add(testAssembly);
            psi.ArgumentList.Add("--TestCaseFilter:FullyQualifiedName~DpapiMultiProcessWorker");
            psi.Environment[WorkerStoreEnv] = storePath;
            psi.Environment[WorkerIdEnv] = workerId.ToString();
            psi.Environment[WorkerCountEnv] = keysPerProcess.ToString();

            var proc = Process.Start(psi) ?? throw new InvalidOperationException("Failed to start worker process.");
            processes.Add(proc);
        }

        foreach (var proc in processes)
        {
            var stdout = proc.StandardOutput.ReadToEnd();
            var stderr = proc.StandardError.ReadToEnd();
            Assert.True(proc.WaitForExit(30_000), "Worker process timed out.");
            Assert.True(proc.ExitCode == 0, $"Worker exited with {proc.ExitCode}.\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}");
            proc.Dispose();
        }

        // Verify the resulting JSON is valid and contains every single written key with zero lost updates.
        var (protect, unprotect) = CreateTestProtector();
        var store = new DpapiCredentialStore(storePath, protect, unprotect);
        var rawJson = File.ReadAllText(storePath);
        var parsed = JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(rawJson);
        Assert.NotNull(parsed);
        Assert.True(parsed!.TryGetValue("mp-service", out var accounts));
        Assert.Equal(processCount * keysPerProcess, accounts!.Count);

        for (var w = 0; w < processCount; w++)
        {
            for (var k = 0; k < keysPerProcess; k++)
            {
                var account = $"worker-{w}-key-{k}";
                Assert.Equal($"secret-{w}-{k}", store.Get("mp-service", account));
            }
        }

        // No stray temp files should remain in the directory.
        var leftoverTemps = Directory.GetFiles(_tempDir, "*.tmp");
        Assert.Empty(leftoverTemps);
    }

    [Fact]
    public void DpapiMultiProcessWorker()
    {
        var storePath = Environment.GetEnvironmentVariable(WorkerStoreEnv);
        if (string.IsNullOrEmpty(storePath))
        {
            // No-op during normal test runs; invoked by ParallelMultiProcessWrites_DoNotCorruptStoreOrLoseUpdates.
            return;
        }

        var workerId = int.Parse(Environment.GetEnvironmentVariable(WorkerIdEnv)!);
        var count = int.Parse(Environment.GetEnvironmentVariable(WorkerCountEnv)!);
        var (protect, unprotect) = CreateTestProtector();
        var store = new DpapiCredentialStore(storePath, protect, unprotect);

        for (var i = 0; i < count; i++)
        {
            var account = $"worker-{workerId}-key-{i}";
            var value = $"secret-{workerId}-{i}";
            store.Set("mp-service", account, value);
            Assert.Equal(value, store.Get("mp-service", account));
        }
    }

    [Fact]
    public void Load_CorruptJson_BacksUpFileAndReturnsEmptyStore()
    {
        var storePath = Path.Combine(_tempDir, "corrupt.dpapi.json");
        const string corruptPayload = "{ \"svc\": { \"acct\": \"not-closed-json";
        File.WriteAllText(storePath, corruptPayload);

        var (protect, unprotect) = CreateTestProtector();
        var store = new DpapiCredentialStore(storePath, protect, unprotect);

        // Must not throw; returns null and backs up the corrupt file.
        Assert.Null(store.Get("svc", "acct"));

        var backups = Directory.GetFiles(_tempDir, "corrupt.dpapi.json.corrupt-*.bak");
        Assert.Single(backups);
        Assert.Equal(corruptPayload, File.ReadAllText(backups[0]));

        // Store must now be usable for new writes and reads.
        store.Set("svc", "acct", "fresh-secret");
        Assert.Equal("fresh-secret", store.Get("svc", "acct"));
    }

    [Fact]
    public void Get_InvalidBase64_RemovesUnreadableEntryAndReturnsNull()
    {
        var storePath = Path.Combine(_tempDir, "bad-base64.dpapi.json");
        var (protect, unprotect) = CreateTestProtector();
        var store = new DpapiCredentialStore(storePath, protect, unprotect);

        store.Set("svc", "good", "valid-secret");

        // Inject an invalid base64 entry alongside the valid entry.
        var map = JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(storePath))!;
        map["svc"]["broken"] = "%%%not-valid-base64%%%";
        File.WriteAllText(storePath, JsonSerializer.Serialize(map));

        Assert.Null(store.Get("svc", "broken"));

        // Broken entry should be removed on disk while the valid entry remains intact.
        var after = JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(storePath))!;
        Assert.False(after["svc"].ContainsKey("broken"));
        Assert.Equal("valid-secret", store.Get("svc", "good"));
    }

    [Fact]
    public void Get_CryptographicExceptionOnUnprotect_RemovesUnreadableEntryAndReturnsNull()
    {
        var storePath = Path.Combine(_tempDir, "crypto-fail.dpapi.json");
        var (protect, unprotect) = CreateTestProtector();
        var store = new DpapiCredentialStore(storePath, protect, unprotect);

        store.Set("svc", "valid", "still-readable");

        // Write ciphertext encrypted with an unknown key/entropy so both ApplicationEntropy and null-entropy unprotect fail.
        var foreignCipher = protect(Encoding.UTF8.GetBytes("old-profile-secret"), Encoding.UTF8.GetBytes("different-windows-profile-key"));
        var map = JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(storePath))!;
        map["svc"]["stale"] = Convert.ToBase64String(foreignCipher);
        File.WriteAllText(storePath, JsonSerializer.Serialize(map));

        Assert.Null(store.Get("svc", "stale"));

        // Unreadable entry should be removed on disk while other entries remain intact.
        var after = JsonSerializer.Deserialize<Dictionary<string, Dictionary<string, string>>>(File.ReadAllText(storePath))!;
        Assert.False(after["svc"].ContainsKey("stale"));
        Assert.Equal("still-readable", store.Get("svc", "valid"));
    }
}
