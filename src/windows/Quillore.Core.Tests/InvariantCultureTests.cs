using System.Collections.Concurrent;
using System.Globalization;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class InvariantCultureTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _vaultDir;

    public InvariantCultureTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-culture-test-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(_vaultDir);
    }

    public void Dispose()
    {
        try { if (Directory.Exists(_tempRoot)) Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private static void RunWithCulture(string cultureName, Action action)
    {
        var originalCulture = CultureInfo.CurrentCulture;
        var originalUiCulture = CultureInfo.CurrentUICulture;
        try
        {
            var culture = CultureInfo.GetCultureInfo(cultureName);
            CultureInfo.CurrentCulture = culture;
            CultureInfo.CurrentUICulture = culture;
            action();
        }
        finally
        {
            CultureInfo.CurrentCulture = originalCulture;
            CultureInfo.CurrentUICulture = originalUiCulture;
        }
    }

    private static async Task RunWithCultureAsync(string cultureName, Func<Task> action)
    {
        var originalCulture = CultureInfo.CurrentCulture;
        var originalUiCulture = CultureInfo.CurrentUICulture;
        try
        {
            var culture = CultureInfo.GetCultureInfo(cultureName);
            CultureInfo.CurrentCulture = culture;
            CultureInfo.CurrentUICulture = culture;
            await action();
        }
        finally
        {
            CultureInfo.CurrentCulture = originalCulture;
            CultureInfo.CurrentUICulture = originalUiCulture;
        }
    }

    private (RpcDispatcher Rpc, VaultSessionCoordinator Vault, OnnxSearchService Search, HttpClient Http) CreateDispatcher()
    {
        var vault = new VaultSessionCoordinator(_vaultDir);
        var credentials = new InMemoryCredentialStore();
        var blobs = new S3BlobClient();
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var http = new HttpClient(new DelegateHttpMessageHandler((_, _) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK))));
        var rpc = new RpcDispatcher(
            vault,
            credentials,
            blobs,
            search,
            google,
            host,
            http,
            userConfigPath: Path.Combine(_tempRoot, "user-config", "config.json"));
        return (rpc, vault, search, http);
    }

    private static async Task<JsonElement> CallOkAsync(RpcDispatcher rpc, string method, object? parameters = null)
    {
        var req = parameters is null
            ? JsonSerializer.Serialize(new { id = "req-1", method })
            : JsonSerializer.Serialize(new { id = "req-1", method, @params = parameters });
        var envelope = await rpc.HandleMessageAsync(req);
        Assert.True(envelope.response.ok, $"RPC '{method}' failed: {envelope.response.error?.message} ({envelope.response.error?.category})");
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(envelope.response.result));
        return doc.RootElement.Clone();
    }

    [Theory]
    [InlineData("en-US")]
    [InlineData("de-DE")]
    [InlineData("fr-FR")]
    public async Task SaveAndLoadBlobConfig_UsesInvariantDotDecimal_AcrossLocales(string cultureName)
    {
        await RunWithCultureAsync(cultureName, async () =>
        {
            var (rpc, vault, search, http) = CreateDispatcher();
            using var _v = vault;
            using var _s = search;
            using var _h = http;

            var saveReply = await CallOkAsync(rpc, "settings.saveBlobConfig", new { maxCacheGB = 2.5 });
            Assert.Equal(2.5, saveReply.GetProperty("maxCacheGB").GetDouble(), precision: 6);

            using (var lease = vault.AcquireLease())
            {
                Assert.Equal("2.5", lease.Db.GetSyncState("max_cache_gb"));
            }

            var loadReply = await CallOkAsync(rpc, "settings.blobConfig");
            Assert.Equal(2.5, loadReply.GetProperty("maxCacheGB").GetDouble(), precision: 6);
        });
    }

    [Theory]
    [InlineData("de-DE")]
    [InlineData("fr-FR")]
    public async Task LoadBlobConfig_ReadsInvariantDotDecimal_Without10xInflation(string cultureName)
    {
        await RunWithCultureAsync(cultureName, async () =>
        {
            var (rpc, vault, search, http) = CreateDispatcher();
            using var _v = vault;
            using var _s = search;
            using var _h = http;

            using (var lease = vault.AcquireLease())
            {
                lease.Db.SetSyncState("max_cache_gb", "2.5");
            }

            var loadReply = await CallOkAsync(rpc, "settings.blobConfig");
            Assert.Equal(2.5, loadReply.GetProperty("maxCacheGB").GetDouble(), precision: 6);

            using (var lease = vault.AcquireLease())
            {
                Assert.Equal("2.5", lease.Db.GetSyncState("max_cache_gb"));
            }
        });
    }

    [Theory]
    [InlineData("en-US")]
    [InlineData("de-DE")]
    [InlineData("fr-FR")]
    public async Task LoadBlobConfig_RecoversLegacyCommaDecimal_AndNormalizesSyncState(string cultureName)
    {
        await RunWithCultureAsync(cultureName, async () =>
        {
            var (rpc, vault, search, http) = CreateDispatcher();
            using var _v = vault;
            using var _s = search;
            using var _h = http;

            using (var lease = vault.AcquireLease())
            {
                lease.Db.SetSyncState("max_cache_gb", "2,5");
            }

            var loadReply = await CallOkAsync(rpc, "settings.blobConfig");
            Assert.Equal(2.5, loadReply.GetProperty("maxCacheGB").GetDouble(), precision: 6);

            using (var lease = vault.AcquireLease())
            {
                Assert.Equal("2.5", lease.Db.GetSyncState("max_cache_gb"));
            }
        });
    }

    [Theory]
    [InlineData("de-DE")]
    [InlineData("fr-FR")]
    public async Task VaultSyncService_RecoversLegacyCommaDecimal_EnablesEviction_AndNormalizes(string cultureName)
    {
        await RunWithCultureAsync(cultureName, async () =>
        {
            using var db = new VaultDatabase(_vaultDir);
            db.SetSyncState("cache_policy", "on_demand");
            // Legacy comma-decimal equivalent of 0.000001 GB (~1000 bytes).
            db.SetSyncState("max_cache_gb", "0,000001");

            var itemKey = CreateItem(db);
            var payload = new byte[600];
            Array.Fill(payload, (byte)'A');
            var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

            string WriteLocal(string name)
            {
                var rel = $"library/{itemKey}/{name}";
                var full = db.ResolveSafePath(rel);
                Directory.CreateDirectory(Path.GetDirectoryName(full)!);
                File.WriteAllBytes(full, payload);
                return rel;
            }

            var relOld = WriteLocal("old.pdf");
            var relNew = WriteLocal("new.pdf");

            InsertAttachmentRow(db, "ATTCL001", itemKey, "old.pdf", relOld, "present",
                remoteBackend: "s3", remoteObjectKey: relOld, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 100);
            InsertAttachmentRow(db, "ATTCL002", itemKey, "new.pdf", relNew, "present",
                remoteBackend: "s3", remoteObjectKey: relNew, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 200);

            var (_, oldMtime) = BlobFileHelper.GetFileMetadata(db.ResolveSafePath(relOld));
            var (_, newMtime) = BlobFileHelper.GetFileMetadata(db.ResolveSafePath(relNew));
            db.UpdateAttachmentLocalMetadata("ATTCL001", payload.LongLength, oldMtime);
            db.UpdateAttachmentLocalMetadata("ATTCL002", payload.LongLength, newMtime);

            var store = new InMemoryBlobStore("s3");
            store.Objects[relOld] = payload;
            store.Objects[relNew] = payload;

            var credentials = new InMemoryCredentialStore();
            using var pg = new PostgresSyncClient(db);
            using var blobs = new S3BlobClient();
            var google = new GoogleDriveClient(credentials);

            // First check dry-run plans eviction without mutating sync_state.
            var dryResult = await VaultSyncService.RunAsync(
                db,
                pg,
                credentials,
                google,
                blobs,
                new VaultSyncOptions(FilesOnly: true, DryRun: true),
                blobStoreOverride: store);

            Assert.NotNull(dryResult.Files);
            Assert.Equal(1, dryResult.Files!.Evicted);
            Assert.Equal("0,000001", db.GetSyncState("max_cache_gb"));

            // Real sync executes eviction and normalizes legacy comma value to canonical invariant format.
            var result = await VaultSyncService.RunAsync(
                db,
                pg,
                credentials,
                google,
                blobs,
                new VaultSyncOptions(FilesOnly: true),
                blobStoreOverride: store);

            Assert.NotNull(result.Files);
            Assert.Equal(1, result.Files!.Evicted);
            Assert.False(File.Exists(db.ResolveSafePath(relOld)));
            Assert.Equal("missing", db.GetAttachmentLocalState("ATTCL001"));
            Assert.True(File.Exists(db.ResolveSafePath(relNew)));
            Assert.Equal("present", db.GetAttachmentLocalState("ATTCL002"));

            var stored = db.GetSyncState("max_cache_gb");
            Assert.DoesNotContain(',', stored);
            Assert.Equal(InvariantNumberFormat.FormatDouble(0.000001), stored);
        });
    }

    [Theory]
    [InlineData("2.5", 2.5, false)]
    [InlineData("2,5", 2.5, true)]
    [InlineData(" 0,75 ", 0.75, true)]
    [InlineData("10", 10.0, false)]
    [InlineData("0", 0.0, false)]
    public void TryParseDoubleWithLegacyComma_ParsesValidInputs(string raw, double expected, bool expectedLegacy)
    {
        RunWithCulture("de-DE", () =>
        {
            Assert.True(InvariantNumberFormat.TryParseDoubleWithLegacyComma(raw, out var value, out var wasLegacy));
            Assert.Equal(expected, value, precision: 6);
            Assert.Equal(expectedLegacy, wasLegacy);
        });
    }

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("abc")]
    [InlineData(",")]
    [InlineData("1.234,5")]
    [InlineData("1,234,5")]
    [InlineData("1,234.5")]
    [InlineData("NaN")]
    [InlineData("Infinity")]
    [InlineData("-Infinity")]
    public void TryParseDoubleWithLegacyComma_RejectsMalformedOrAmbiguousInputs(string? raw)
    {
        RunWithCulture("de-DE", () =>
        {
            Assert.False(InvariantNumberFormat.TryParseDoubleWithLegacyComma(raw, out _, out _));
        });
    }

    [Theory]
    [InlineData("de-DE")]
    [InlineData("fr-FR")]
    public void ReadOptionalDoubleAndInt_UseInvariantCulture_UnderCommaDecimalLocales(string cultureName)
    {
        RunWithCulture(cultureName, () =>
        {
            using var doc = JsonDocument.Parse("""
                {
                  "dotDouble": "2.5",
                  "smallDouble": "0.125",
                  "negDouble": "-3.75",
                  "commaDouble": "2,5",
                  "groupedDouble": "1,000.5",
                  "nanDouble": "NaN",
                  "numDouble": 4.25,
                  "validInt": "42",
                  "negInt": "-7",
                  "groupedDotInt": "1.000",
                  "groupedCommaInt": "1,000",
                  "numInt": 19
                }
                """);
            var root = doc.RootElement;

            Assert.Equal(2.5, RpcDispatcher.ReadOptionalDouble(root, "dotDouble"));
            Assert.Equal(0.125, RpcDispatcher.ReadOptionalDouble(root, "smallDouble"));
            Assert.Equal(-3.75, RpcDispatcher.ReadOptionalDouble(root, "negDouble"));
            Assert.Null(RpcDispatcher.ReadOptionalDouble(root, "commaDouble"));
            Assert.Null(RpcDispatcher.ReadOptionalDouble(root, "groupedDouble"));
            Assert.Null(RpcDispatcher.ReadOptionalDouble(root, "nanDouble"));
            Assert.Equal(4.25, RpcDispatcher.ReadOptionalDouble(root, "numDouble"));

            Assert.Equal(42, RpcDispatcher.ReadOptionalInt(root, "validInt"));
            Assert.Equal(-7, RpcDispatcher.ReadOptionalInt(root, "negInt"));
            Assert.Null(RpcDispatcher.ReadOptionalInt(root, "groupedDotInt"));
            Assert.Null(RpcDispatcher.ReadOptionalInt(root, "groupedCommaInt"));
            Assert.Equal(19, RpcDispatcher.ReadOptionalInt(root, "numInt"));
        });
    }

    [Theory]
    [InlineData("th-TH")]
    [InlineData("ar-SA")]
    public async Task S3BlobClient_EmitsGregorianSigV4Timestamps_UnderNonGregorianCalendars(string cultureName)
    {
        await RunWithCultureAsync(cultureName, async () =>
        {
            string? capturedAmzDate = null;
            string? capturedAuth = null;

            using var http = new HttpClient(new DelegateHttpMessageHandler((req, _) =>
            {
                capturedAmzDate = req.Headers.TryGetValues("x-amz-date", out var dates) ? dates.FirstOrDefault() : null;
                capturedAuth = req.Headers.TryGetValues("Authorization", out var auths) ? auths.FirstOrDefault() : null;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Encoding.UTF8.GetBytes("ok")),
                });
            }));

            var expectedDatePrefix = DateTime.UtcNow.ToString("yyyyMMdd", CultureInfo.InvariantCulture);
            var client = new S3BlobClient(http);
            await client.GetObjectAsync(
                "https://s3.example.com",
                "us-east-1",
                "my-bucket",
                "blobs/paper.pdf",
                "AKIAEXAMPLE",
                "secret-key");

            Assert.NotNull(capturedAmzDate);
            Assert.Matches(new Regex(@"^\d{8}T\d{6}Z$"), capturedAmzDate!);
            var amzYear = int.Parse(capturedAmzDate!.Substring(0, 4), NumberStyles.Integer, CultureInfo.InvariantCulture);
            var expectedGregorianYear = DateTime.UtcNow.Year;
            // Guard against UTC midnight rollover across year boundary by allowing +/- 1 year,
            // while still catching Thai Buddhist (+543) or Hijri (~-579) calendars.
            Assert.InRange(amzYear, expectedGregorianYear - 1, expectedGregorianYear + 1);
            Assert.StartsWith(expectedDatePrefix[..6], capturedAmzDate, StringComparison.Ordinal);

            var amzDateStamp = capturedAmzDate.Substring(0, 8);
            Assert.NotNull(capturedAuth);
            Assert.Contains($"Credential=AKIAEXAMPLE/{amzDateStamp}/us-east-1/s3/aws4_request", capturedAuth!, StringComparison.Ordinal);
        });
    }

    private static string CreateItem(VaultDatabase db, string title = "Paper")
    {
        var result = db.CreateItem(JsonDocument.Parse(JsonSerializer.Serialize(new { title })).RootElement);
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(result));
        return doc.RootElement.GetProperty("itemKey").GetString()!;
    }

    private static void InsertAttachmentRow(
        VaultDatabase db,
        string key,
        string parentItemKey,
        string filename,
        string relPath,
        string localState,
        string? remoteBackend = null,
        string? remoteObjectKey = null,
        string? remoteProviderId = null,
        string? sha256 = null,
        long? sizeBytes = null,
        long? lastAccessedAt = null,
        string syncState = "synced")
    {
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO attachments (
    zotero_key, parent_item_key, filename, content_type, rel_path,
    local_state, remote_backend, remote_object_key, remote_provider_id,
    sha256, size_bytes, last_accessed_at, zotero_link_mode, version, sync_state, updated_at
) VALUES (
    $k, $pk, $fn, 'application/pdf', $rp,
    $ls, $rb, $rok, $rpid,
    $sha, $sz, $la, 'imported_file', 0, $ss, $t
)";
            cmd.Parameters.AddWithValue("$k", key);
            cmd.Parameters.AddWithValue("$pk", parentItemKey);
            cmd.Parameters.AddWithValue("$fn", filename);
            cmd.Parameters.AddWithValue("$rp", relPath);
            cmd.Parameters.AddWithValue("$ls", localState);
            cmd.Parameters.AddWithValue("$rb", (object?)remoteBackend ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$rok", (object?)remoteObjectKey ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$rpid", (object?)remoteProviderId ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$sha", (object?)sha256 ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$sz", (object?)sizeBytes ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$la", (object?)lastAccessedAt ?? DBNull.Value);
            cmd.Parameters.AddWithValue("$ss", syncState);
            cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
            cmd.ExecuteNonQuery();
        }
    }

    private sealed class InMemoryBlobStore : IBlobStore
    {
        public string BackendKind { get; }
        public ConcurrentDictionary<string, byte[]> Objects { get; } = new(StringComparer.Ordinal);
        public InMemoryBlobStore(string backendKind = "s3") => BackendKind = backendKind;

        public Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId, CancellationToken ct = default)
        {
            if (!Objects.TryGetValue(objectKey, out var bytes))
                return Task.FromResult<BlobDescriptor?>(null);
            return Task.FromResult<BlobDescriptor?>(new BlobDescriptor(
                objectKey,
                bytes.LongLength,
                null,
                Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                $"id:{objectKey}",
                DateTimeOffset.UtcNow));
        }

        public async Task<BlobDescriptor> PutAsync(
            string localPath,
            string objectKey,
            string contentType,
            string sha256,
            CancellationToken ct = default)
        {
            var bytes = await File.ReadAllBytesAsync(localPath, ct);
            Objects[objectKey] = bytes;
            return new BlobDescriptor(
                objectKey,
                bytes.LongLength,
                null,
                Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                $"id:{objectKey}",
                DateTimeOffset.UtcNow);
        }

        public async Task<BlobDescriptor> GetToFileAsync(
            string objectKey,
            string? providerId,
            string destinationPath,
            string? expectedSha256 = null,
            CancellationToken ct = default)
        {
            if (!Objects.TryGetValue(objectKey, out var bytes))
                throw new FileNotFoundException($"Missing remote object: {objectKey}");
            Directory.CreateDirectory(Path.GetDirectoryName(destinationPath)!);
            await File.WriteAllBytesAsync(destinationPath, bytes, ct);
            return new BlobDescriptor(
                objectKey,
                bytes.LongLength,
                null,
                Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                $"id:{objectKey}",
                DateTimeOffset.UtcNow);
        }

        public Task<BlobDescriptor> MoveAsync(
            string fromObjectKey,
            string? fromProviderId,
            string toObjectKey,
            CancellationToken ct = default)
        {
            if (!Objects.TryRemove(fromObjectKey, out var bytes))
                throw new FileNotFoundException($"Missing remote object: {fromObjectKey}");
            Objects[toObjectKey] = bytes;
            return Task.FromResult(new BlobDescriptor(
                toObjectKey,
                bytes.LongLength,
                null,
                Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                $"id:{toObjectKey}",
                DateTimeOffset.UtcNow));
        }

        public Task DeleteAsync(string objectKey, string? providerId, CancellationToken ct = default)
        {
            Objects.TryRemove(objectKey, out _);
            return Task.CompletedTask;
        }
    }

    private sealed class InMemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string Service, string Account), string> _store = new();
        public void Set(string service, string account, string secret) => _store[(service, account)] = secret;
        public string? Get(string service, string account) => _store.TryGetValue((service, account), out var v) ? v : null;
        public void Delete(string service, string account) => _store.Remove((service, account));
    }

    private sealed class FakeRpcHostAdapter : IRpcHostAdapter
    {
        private readonly string _defaultVaultDir;
        public FakeRpcHostAdapter(string defaultVaultDir) => _defaultVaultDir = defaultVaultDir;
        public Task<string?> PickFolderAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default) => Task.FromResult<IReadOnlyList<string>>(Array.Empty<string>());
        public Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public bool OpenExternalUri(Uri uri) => true;
        public bool OpenLocalFile(string fullPath) => true;
        public bool RevealInFileManager(string fullPath) => true;
        public void OpenReaderWindow(string vaultRoot, string query) { }
        public void SetWindowTitle(string title) { }
        public void CloseWindow() { }
        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect) { }
        public void EmitEvent(string eventName, object? payload) { }
        public void SaveVaultRootConfig(string vaultDir) { }
        public string GetDefaultVaultDir() => _defaultVaultDir;
    }

    private sealed class DelegateHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _handler;
        public DelegateHttpMessageHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) =>
            _handler = handler;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            _handler(request, cancellationToken);
    }
}
