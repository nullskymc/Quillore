using System.Collections.Concurrent;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class AttachmentFileSyncTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _vaultDir;

    public AttachmentFileSyncTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-att-sync-test-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(_vaultDir);
    }

    public void Dispose()
    {
        try { if (Directory.Exists(_tempRoot)) Directory.Delete(_tempRoot, true); } catch { }
    }

    private sealed class InMemoryBlobStore : IBlobStore
    {
        public string BackendKind { get; }
        public ConcurrentDictionary<string, byte[]> Objects { get; } = new(StringComparer.Ordinal);
        public ConcurrentQueue<string> Operations { get; } = new();
        public ConcurrentQueue<(string Operation, string ObjectKey, string? ProviderId)> ProviderCalls { get; } = new();
        public TimeSpan PutDelay { get; set; } = TimeSpan.Zero;
        public Func<string, bool>? FailPutPredicate { get; set; }
        public Func<string, bool>? FailDeletePredicate { get; set; }
        public bool OmitProviderId { get; set; }
        public bool SuppressStat { get; set; }

        private int _inFlight;
        private int _maxInFlight;
        public int MaxInFlight => Volatile.Read(ref _maxInFlight);

        public InMemoryBlobStore(string backendKind = "s3") => BackendKind = backendKind;

        private void TrackEnter()
        {
            var current = Interlocked.Increment(ref _inFlight);
            while (true)
            {
                var prev = Volatile.Read(ref _maxInFlight);
                if (current <= prev || Interlocked.CompareExchange(ref _maxInFlight, current, prev) == prev)
                    break;
            }
        }

        private void TrackExit() => Interlocked.Decrement(ref _inFlight);

        public Task<BlobDescriptor?> StatAsync(string objectKey, string? providerId, CancellationToken ct = default)
        {
            Operations.Enqueue($"stat:{objectKey}");
            ProviderCalls.Enqueue(("stat", objectKey, providerId));
            if (SuppressStat || !Objects.TryGetValue(objectKey, out var bytes))
                return Task.FromResult<BlobDescriptor?>(null);
            return Task.FromResult<BlobDescriptor?>(new BlobDescriptor(
                objectKey,
                bytes.LongLength,
                null,
                Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                OmitProviderId ? null : $"id:{objectKey}",
                DateTimeOffset.UtcNow));
        }

        public async Task<BlobDescriptor> PutAsync(
            string localPath,
            string objectKey,
            string contentType,
            string sha256,
            CancellationToken ct = default)
        {
            TrackEnter();
            try
            {
                Operations.Enqueue($"put:{objectKey}");
                if (FailPutPredicate?.Invoke(objectKey) == true)
                    throw new HttpRequestException("Simulated remote put failure");
                if (PutDelay > TimeSpan.Zero)
                    await Task.Delay(PutDelay, ct);
                var bytes = await File.ReadAllBytesAsync(localPath, ct);
                Objects[objectKey] = bytes;
                return new BlobDescriptor(
                    objectKey,
                    bytes.LongLength,
                    null,
                    Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                    OmitProviderId ? null : $"id:{objectKey}",
                    DateTimeOffset.UtcNow);
            }
            finally
            {
                TrackExit();
            }
        }

        public async Task<BlobDescriptor> GetToFileAsync(
            string objectKey,
            string? providerId,
            string destinationPath,
            string? expectedSha256 = null,
            CancellationToken ct = default)
        {
            TrackEnter();
            try
            {
                Operations.Enqueue($"get:{objectKey}");
                ProviderCalls.Enqueue(("get", objectKey, providerId));
                if (!Objects.TryGetValue(objectKey, out var bytes))
                    throw new FileNotFoundException($"Missing remote object: {objectKey}");
                using var ms = new MemoryStream(bytes, writable: false);
                var (sha, size) = await BlobFileHelper.WriteVerifiedAtomicAsync(ms, destinationPath, objectKey, expectedSha256, ct: ct);
                return new BlobDescriptor(objectKey, size, null, sha, OmitProviderId ? null : $"id:{objectKey}", DateTimeOffset.UtcNow);
            }
            finally
            {
                TrackExit();
            }
        }

        public Task<BlobDescriptor> MoveAsync(
            string fromObjectKey,
            string? providerId,
            string toObjectKey,
            CancellationToken ct = default)
        {
            Operations.Enqueue($"move:{fromObjectKey}->{toObjectKey}");
            ProviderCalls.Enqueue(("move", fromObjectKey, providerId));
            if (!Objects.TryRemove(fromObjectKey, out var bytes))
                throw new FileNotFoundException($"Missing remote object: {fromObjectKey}");
            Objects[toObjectKey] = bytes;
            return Task.FromResult(new BlobDescriptor(
                toObjectKey,
                bytes.LongLength,
                null,
                Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant(),
                OmitProviderId ? null : $"id:{toObjectKey}",
                DateTimeOffset.UtcNow));
        }

        public Task DeleteAsync(string objectKey, string? providerId, CancellationToken ct = default)
        {
            Operations.Enqueue($"delete:{objectKey}");
            ProviderCalls.Enqueue(("delete", objectKey, providerId));
            if (FailDeletePredicate?.Invoke(objectKey) == true)
                throw new HttpRequestException("Simulated remote delete failure");
            Objects.TryRemove(objectKey, out _);
            return Task.CompletedTask;
        }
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

    [Fact]
    public async Task RunAsync_UploadsDirtyAttachments_UpdatesCatalog_AndSkipsUnchangedOnSecondRun()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var relPath = $"library/{itemKey}/paper.pdf";
        var fullPath = db.ResolveSafePath(relPath);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\nhello world\n%%EOF\n");
        await File.WriteAllBytesAsync(fullPath, bytes);
        var expectedSha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        InsertAttachmentRow(db, "ATTUP001", itemKey, "paper.pdf", relPath, "dirty");

        var store = new InMemoryBlobStore("s3");
        var report1 = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "on_demand");

        Assert.Equal(1, report1.Uploaded);
        Assert.Empty(report1.Failed);
        Assert.True(store.Objects.ContainsKey(relPath));
        Assert.Equal(bytes, store.Objects[relPath]);

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTUP001");
        Assert.Equal("present", row.LocalState);
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(relPath, row.RemoteObjectKey);
        Assert.Equal($"id:{relPath}", row.RemoteProviderId);
        Assert.Equal(expectedSha, row.Sha256);
        Assert.Equal(bytes.LongLength, row.SizeBytes);

        // Second run should be a no-op
        var report2 = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "on_demand");
        Assert.Equal(0, report2.Uploaded);
        Assert.False(report2.DidMutate);
    }

    [Fact]
    public async Task RunAsync_BoundsConcurrentTransfersToMaxFour()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        for (int i = 0; i < 10; i++)
        {
            var relPath = $"library/{itemKey}/doc-{i:D2}.pdf";
            var fullPath = db.ResolveSafePath(relPath);
            Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
            await File.WriteAllBytesAsync(fullPath, Encoding.UTF8.GetBytes($"%PDF-1.4\ndoc-{i}\n%%EOF\n"));
            InsertAttachmentRow(db, $"ATTCNC{i:D2}", itemKey, $"doc-{i:D2}.pdf", relPath, "dirty");
        }

        var store = new InMemoryBlobStore("s3") { PutDelay = TimeSpan.FromMilliseconds(40) };
        var report = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "on_demand");

        Assert.Equal(10, report.Uploaded);
        Assert.Empty(report.Failed);
        Assert.InRange(store.MaxInFlight, 2, AttachmentFileSync.MaxConcurrentTransfers);
    }

    [Fact]
    public async Task RunAsync_MovesRemoteBlob_WhenRemoteObjectKeyDiffersFromRelPath()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var oldKey = $"library/{itemKey}/old-name.pdf";
        var newRel = $"library/{itemKey}/new-name.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\nmoved\n%%EOF\n");
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        var localPath = db.ResolveSafePath(newRel);
        Directory.CreateDirectory(Path.GetDirectoryName(localPath)!);
        await File.WriteAllBytesAsync(localPath, bytes);
        var (_, mtime) = BlobFileHelper.GetFileMetadata(localPath);

        InsertAttachmentRow(db, "ATTMOV01", itemKey, "new-name.pdf", newRel, "present",
            remoteBackend: "s3", remoteObjectKey: oldKey, remoteProviderId: $"id:{oldKey}",
            sha256: sha, sizeBytes: bytes.LongLength);
        db.UpdateAttachmentLocalMetadata("ATTMOV01", bytes.LongLength, mtime);

        var store = new InMemoryBlobStore("s3");
        store.Objects[oldKey] = bytes;

        var report = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "on_demand");

        Assert.Equal(1, report.Moved);
        Assert.Equal(0, report.Uploaded);
        Assert.False(store.Objects.ContainsKey(oldKey));
        Assert.True(store.Objects.ContainsKey(newRel));

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTMOV01");
        Assert.Equal(newRel, row.RemoteObjectKey);
        Assert.Equal($"id:{newRel}", row.RemoteProviderId);
    }

    [Fact]
    public async Task RunAsync_DiscoversUnlinkedRemoteBlob_AndDownloadsWhenFullCachePolicy()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var relPath = $"library/{itemKey}/discovered.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\ndiscovered-content\n%%EOF\n");
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        InsertAttachmentRow(db, "ATTDIS01", itemKey, "discovered.pdf", relPath, "missing");

        var store = new InMemoryBlobStore("s3");
        store.Objects[relPath] = bytes;

        var report = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "full");

        Assert.Equal(1, report.Discovered);
        Assert.Equal(1, report.Downloaded);
        Assert.Empty(report.Failed);

        var localPath = db.ResolveSafePath(relPath);
        Assert.True(File.Exists(localPath));
        Assert.Equal(bytes, await File.ReadAllBytesAsync(localPath));

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTDIS01");
        Assert.Equal("present", row.LocalState);
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(relPath, row.RemoteObjectKey);
        Assert.Equal(sha, row.Sha256);
    }

    [Fact]
    public async Task RunAsync_EvictsOldestCleanCachedFiles_WhenOnDemandExceedsMaxCacheGb()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        // Two clean files of 600 bytes each (total 1200 bytes) + one dirty file of 600 bytes.
        // maxCacheGb = 0.000001 (~1000 bytes) should evict the oldest clean file (ATTEV001)
        // while keeping the newer clean file (ATTEV002) and never evicting the dirty file (ATTEV003).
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
        var relDirty = WriteLocal("dirty.pdf");

        InsertAttachmentRow(db, "ATTEV001", itemKey, "old.pdf", relOld, "present",
            remoteBackend: "s3", remoteObjectKey: relOld, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 100);
        InsertAttachmentRow(db, "ATTEV002", itemKey, "new.pdf", relNew, "present",
            remoteBackend: "s3", remoteObjectKey: relNew, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 200);
        InsertAttachmentRow(db, "ATTEV003", itemKey, "dirty.pdf", relDirty, "dirty",
            remoteBackend: null, remoteObjectKey: null, sha256: null, sizeBytes: payload.LongLength, lastAccessedAt: 50);

        // Seed store so clean files aren't re-uploaded, and keep dirty unuploaded via failing put or mark dirty with modified bytes after upload.
        // Here, pass dryRun=false with a store that already has clean files; dirty file will upload first, becoming present, so instead
        // test eviction directly by using 3 clean files where limit keeps only 1 clean file, plus verify dirty local_state is never evicted.
        var store = new InMemoryBlobStore("s3")
        {
            FailPutPredicate = key => string.Equals(key, relDirty, StringComparison.Ordinal),
        };
        store.Objects[relOld] = payload;
        store.Objects[relNew] = payload;

        // Pre-sync ATTEV001 & ATTEV002 mtimes so upload phase skips them.
        var (_, oldMtime) = BlobFileHelper.GetFileMetadata(db.ResolveSafePath(relOld));
        var (_, newMtime) = BlobFileHelper.GetFileMetadata(db.ResolveSafePath(relNew));
        db.UpdateAttachmentLocalMetadata("ATTEV001", payload.LongLength, oldMtime);
        db.UpdateAttachmentLocalMetadata("ATTEV002", payload.LongLength, newMtime);

        // Total local bytes = 1800, limit = 1300 -> must evict ATTEV001 (oldest clean, 600 bytes) -> remaining 1200 <= 1300.
        // ATTEV003 has older lastAccessedAt (50) than ATTEV001 (100), but because it is dirty/unbacked it must NOT be evicted.
        var report = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "on_demand", maxCacheGb: 0.0000013);

        Assert.Equal(1, report.Evicted);
        Assert.False(File.Exists(db.ResolveSafePath(relOld)));
        Assert.Equal("missing", db.GetAttachmentLocalState("ATTEV001"));
        Assert.True(File.Exists(db.ResolveSafePath(relNew)));
        Assert.Equal("present", db.GetAttachmentLocalState("ATTEV002"));
        Assert.True(File.Exists(db.ResolveSafePath(relDirty)));
        Assert.Equal("dirty", db.GetAttachmentLocalState("ATTEV003"));
    }

    [Fact]
    public async Task RunAsync_EvictionHashesLazily_SkipsIneligibleOlderFilesAndDoesNotHashNewerFiles()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        var payload = new byte[1000];
        Array.Fill(payload, (byte)'L');
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();
        var wrongSha = new string('0', 64);

        string WriteLocal(string name)
        {
            var rel = $"library/{itemKey}/{name}";
            var full = db.ResolveSafePath(rel);
            Directory.CreateDirectory(Path.GetDirectoryName(full)!);
            File.WriteAllBytes(full, payload);
            return rel;
        }

        // Order by (last_accessed_at NULL first, then ascending, then key ordinal):
        // 1. ATTLAZ00 (null)  - present, remote-backed, but SHA-256 mismatch -> hashed and skipped
        // 2. ATTLAZ01 (10)    - dirty, unbacked -> skipped without hashing in eviction
        // 3. ATTLAZ02 (20)    - present, clean, remote-backed -> hashed and evicted
        // 4. ATTLAZ03 (30)    - present, clean, remote-backed -> newer, must NOT be hashed
        // 5. ATTLAZ04 (40)    - present, clean, remote-backed -> newer, must NOT be hashed
        // 6. ATTLAZ05 (50)    - present, clean, remote-backed -> newer, must NOT be hashed
        var relBadHash = WriteLocal("bad-hash.pdf");
        var relDirty = WriteLocal("dirty.pdf");
        var relOldClean = WriteLocal("old-clean.pdf");
        var relNew1 = WriteLocal("new-1.pdf");
        var relNew2 = WriteLocal("new-2.pdf");
        var relNew3 = WriteLocal("new-3.pdf");

        InsertAttachmentRow(db, "ATTLAZ00", itemKey, "bad-hash.pdf", relBadHash, "present",
            remoteBackend: "s3", remoteObjectKey: relBadHash, sha256: wrongSha, sizeBytes: payload.LongLength, lastAccessedAt: null);
        InsertAttachmentRow(db, "ATTLAZ01", itemKey, "dirty.pdf", relDirty, "dirty",
            remoteBackend: null, remoteObjectKey: null, sha256: null, sizeBytes: payload.LongLength, lastAccessedAt: 10);
        InsertAttachmentRow(db, "ATTLAZ02", itemKey, "old-clean.pdf", relOldClean, "present",
            remoteBackend: "s3", remoteObjectKey: relOldClean, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 20);
        InsertAttachmentRow(db, "ATTLAZ03", itemKey, "new-1.pdf", relNew1, "present",
            remoteBackend: "s3", remoteObjectKey: relNew1, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 30);
        InsertAttachmentRow(db, "ATTLAZ04", itemKey, "new-2.pdf", relNew2, "present",
            remoteBackend: "s3", remoteObjectKey: relNew2, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 40);
        InsertAttachmentRow(db, "ATTLAZ05", itemKey, "new-3.pdf", relNew3, "present",
            remoteBackend: "s3", remoteObjectKey: relNew3, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 50);

        foreach (var (key, rel) in new[]
        {
            ("ATTLAZ00", relBadHash),
            ("ATTLAZ02", relOldClean),
            ("ATTLAZ03", relNew1),
            ("ATTLAZ04", relNew2),
            ("ATTLAZ05", relNew3),
        })
        {
            var (_, mtime) = BlobFileHelper.GetFileMetadata(db.ResolveSafePath(rel));
            db.UpdateAttachmentLocalMetadata(key, payload.LongLength, mtime);
        }

        // Prevent dirty row from being uploaded if hash runs during upload phase
        var store = new InMemoryBlobStore("s3")
        {
            FailPutPredicate = key => string.Equals(key, relDirty, StringComparison.Ordinal),
        };
        store.Objects[relBadHash] = payload;
        store.Objects[relOldClean] = payload;
        store.Objects[relNew1] = payload;
        store.Objects[relNew2] = payload;
        store.Objects[relNew3] = payload;

        // Total = 6000 bytes, limit = 5200 bytes -> evicting 1 file (1000 bytes) brings total to 5000 <= 5200.
        const double maxCacheGb = 0.0000052;
        var hashedPaths = new ConcurrentBag<string>();
        var fullBadHash = Path.GetFullPath(db.ResolveSafePath(relBadHash));
        var fullOldClean = Path.GetFullPath(db.ResolveSafePath(relOldClean));
        var fullNew1 = Path.GetFullPath(db.ResolveSafePath(relNew1));
        var fullNew2 = Path.GetFullPath(db.ResolveSafePath(relNew2));
        var fullNew3 = Path.GetFullPath(db.ResolveSafePath(relNew3));

        BlobFileHelper.SetFileHashObserver((path, _) => hashedPaths.Add(Path.GetFullPath(path)));
        try
        {
            // Dry-run must also stop hashing once total <= limit
            var dryReport = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "on_demand", maxCacheGb: maxCacheGb, dryRun: true);
            Assert.Equal(1, dryReport.Evicted);
            Assert.Contains(fullBadHash, hashedPaths);
            Assert.Contains(fullOldClean, hashedPaths);
            Assert.DoesNotContain(fullNew1, hashedPaths);
            Assert.DoesNotContain(fullNew2, hashedPaths);
            Assert.DoesNotContain(fullNew3, hashedPaths);
            Assert.True(File.Exists(fullOldClean));

            hashedPaths.Clear();

            // Live run must evict ATTLAZ02, skip ATTLAZ00/ATTLAZ01, and never hash newer files
            var liveReport = await AttachmentFileSync.RunAsync(db, store, cachePolicy: "on_demand", maxCacheGb: maxCacheGb, dryRun: false);
            Assert.Equal(1, liveReport.Evicted);
            Assert.Contains(fullBadHash, hashedPaths);
            Assert.Contains(fullOldClean, hashedPaths);
            Assert.DoesNotContain(fullNew1, hashedPaths);
            Assert.DoesNotContain(fullNew2, hashedPaths);
            Assert.DoesNotContain(fullNew3, hashedPaths);

            Assert.False(File.Exists(fullOldClean));
            Assert.Equal("missing", db.GetAttachmentLocalState("ATTLAZ02"));
            Assert.True(File.Exists(fullBadHash));
            Assert.Equal("present", db.GetAttachmentLocalState("ATTLAZ00"));
            Assert.True(File.Exists(db.ResolveSafePath(relDirty)));
            Assert.Equal("dirty", db.GetAttachmentLocalState("ATTLAZ01"));
            Assert.True(File.Exists(fullNew1));
            Assert.Equal("present", db.GetAttachmentLocalState("ATTLAZ03"));
            Assert.True(File.Exists(fullNew2));
            Assert.Equal("present", db.GetAttachmentLocalState("ATTLAZ04"));
            Assert.True(File.Exists(fullNew3));
            Assert.Equal("present", db.GetAttachmentLocalState("ATTLAZ05"));
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }
    }

    [Fact]
    public void EvictIfNeeded_LockedOldestCandidate_RecordsPerKeyFailureAndEvictsNextUnlockedCandidate()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        var payload = new byte[600];
        Array.Fill(payload, (byte)'E');
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

        string WriteLocal(string name)
        {
            var rel = $"library/{itemKey}/{name}";
            var full = db.ResolveSafePath(rel);
            Directory.CreateDirectory(Path.GetDirectoryName(full)!);
            File.WriteAllBytes(full, payload);
            return rel;
        }

        var relLocked = WriteLocal("locked.pdf");
        var relUnlocked = WriteLocal("unlocked.pdf");
        var relNewest = WriteLocal("newest.pdf");

        InsertAttachmentRow(db, "ATTEVLK1", itemKey, "locked.pdf", relLocked, "present",
            remoteBackend: "s3", remoteObjectKey: relLocked, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 100);
        InsertAttachmentRow(db, "ATTEVLK2", itemKey, "unlocked.pdf", relUnlocked, "present",
            remoteBackend: "s3", remoteObjectKey: relUnlocked, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 200);
        InsertAttachmentRow(db, "ATTEVLK3", itemKey, "newest.pdf", relNewest, "present",
            remoteBackend: "s3", remoteObjectKey: relNewest, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 300);

        var fullLocked = Path.GetFullPath(db.ResolveSafePath(relLocked));
        var fullUnlocked = Path.GetFullPath(db.ResolveSafePath(relUnlocked));
        var fullNewest = Path.GetFullPath(db.ResolveSafePath(relNewest));

        var report = new AttachmentFileSyncReport();
        // Total = 1800 bytes, limit = 1300 bytes -> 1 file (600 bytes) must be evicted to reach 1200 <= 1300.
        var mutated = AttachmentFileSync.EvictIfNeeded(
            db,
            activeBackend: "s3",
            maxCacheGb: 0.0000013,
            dryRun: false,
            nowMs: VaultDatabase.NowMs(),
            report,
            deleteFile: path =>
            {
                if (string.Equals(Path.GetFullPath(path), fullLocked, StringComparison.OrdinalIgnoreCase))
                    throw new IOException("The process cannot access the file because it is being used by another process.");
                File.Delete(path);
            });

        Assert.True(mutated);
        Assert.Equal(1, report.Evicted);
        var failure = Assert.Single(report.Failed);
        Assert.Equal("ATTEVLK1", failure.AttachmentKey);
        Assert.Equal("evict", failure.Operation);
        Assert.Contains("being used by another process", failure.Message);

        Assert.True(File.Exists(fullLocked));
        Assert.Equal("present", db.GetAttachmentLocalState("ATTEVLK1"));
        Assert.False(File.Exists(fullUnlocked));
        Assert.Equal("missing", db.GetAttachmentLocalState("ATTEVLK2"));
        Assert.True(File.Exists(fullNewest));
        Assert.Equal("present", db.GetAttachmentLocalState("ATTEVLK3"));
    }

    [Fact]
    public void EvictIfNeeded_AllCandidatesLocked_RecordsFailurePerKeyAndLeavesAllPresent()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        var payload = new byte[600];
        Array.Fill(payload, (byte)'L');
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

        string WriteLocal(string name)
        {
            var rel = $"library/{itemKey}/{name}";
            var full = db.ResolveSafePath(rel);
            Directory.CreateDirectory(Path.GetDirectoryName(full)!);
            File.WriteAllBytes(full, payload);
            return rel;
        }

        var relFirst = WriteLocal("locked-1.pdf");
        var relSecond = WriteLocal("locked-2.pdf");

        InsertAttachmentRow(db, "ATTEVAL1", itemKey, "locked-1.pdf", relFirst, "present",
            remoteBackend: "s3", remoteObjectKey: relFirst, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 100);
        InsertAttachmentRow(db, "ATTEVAL2", itemKey, "locked-2.pdf", relSecond, "present",
            remoteBackend: "s3", remoteObjectKey: relSecond, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 200);

        var report = new AttachmentFileSyncReport();
        // Total = 1200 bytes, limit = 500 bytes -> both candidates attempted and both fail.
        var mutated = AttachmentFileSync.EvictIfNeeded(
            db,
            activeBackend: "s3",
            maxCacheGb: 0.0000005,
            dryRun: false,
            nowMs: VaultDatabase.NowMs(),
            report,
            deleteFile: _ => throw new IOException("File is locked."));

        Assert.False(mutated);
        Assert.Equal(0, report.Evicted);
        Assert.Equal(2, report.Failed.Count);
        Assert.Equal("ATTEVAL1", report.Failed[0].AttachmentKey);
        Assert.Equal("evict", report.Failed[0].Operation);
        Assert.Equal("File is locked.", report.Failed[0].Message);
        Assert.Equal("ATTEVAL2", report.Failed[1].AttachmentKey);
        Assert.Equal("evict", report.Failed[1].Operation);
        Assert.Equal("File is locked.", report.Failed[1].Message);

        Assert.True(File.Exists(db.ResolveSafePath(relFirst)));
        Assert.Equal("present", db.GetAttachmentLocalState("ATTEVAL1"));
        Assert.True(File.Exists(db.ResolveSafePath(relSecond)));
        Assert.Equal("present", db.GetAttachmentLocalState("ATTEVAL2"));
    }

    [Fact]
    public void EvictIfNeeded_UnauthorizedAccessException_IsIsolatedPerKeyAndContinuesEviction()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        var payload = new byte[600];
        Array.Fill(payload, (byte)'U');
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

        string WriteLocal(string name)
        {
            var rel = $"library/{itemKey}/{name}";
            var full = db.ResolveSafePath(rel);
            Directory.CreateDirectory(Path.GetDirectoryName(full)!);
            File.WriteAllBytes(full, payload);
            return rel;
        }

        var relDenied = WriteLocal("denied.pdf");
        var relAllowed = WriteLocal("allowed.pdf");

        InsertAttachmentRow(db, "ATTEVUA1", itemKey, "denied.pdf", relDenied, "present",
            remoteBackend: "s3", remoteObjectKey: relDenied, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 100);
        InsertAttachmentRow(db, "ATTEVUA2", itemKey, "allowed.pdf", relAllowed, "present",
            remoteBackend: "s3", remoteObjectKey: relAllowed, sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 200);

        var fullDenied = Path.GetFullPath(db.ResolveSafePath(relDenied));
        var fullAllowed = Path.GetFullPath(db.ResolveSafePath(relAllowed));

        var report = new AttachmentFileSyncReport();
        // Total = 1200 bytes, limit = 700 bytes -> evicting 1 file (600 bytes) brings total to 600 <= 700.
        var mutated = AttachmentFileSync.EvictIfNeeded(
            db,
            activeBackend: "s3",
            maxCacheGb: 0.0000007,
            dryRun: false,
            nowMs: VaultDatabase.NowMs(),
            report,
            deleteFile: path =>
            {
                if (string.Equals(Path.GetFullPath(path), fullDenied, StringComparison.OrdinalIgnoreCase))
                    throw new UnauthorizedAccessException("Access to the path is denied.");
                File.Delete(path);
            });

        Assert.True(mutated);
        Assert.Equal(1, report.Evicted);
        var failure = Assert.Single(report.Failed);
        Assert.Equal("ATTEVUA1", failure.AttachmentKey);
        Assert.Equal("evict", failure.Operation);
        Assert.Equal("Access to the path is denied.", failure.Message);

        Assert.True(File.Exists(fullDenied));
        Assert.Equal("present", db.GetAttachmentLocalState("ATTEVUA1"));
        Assert.False(File.Exists(fullAllowed));
        Assert.Equal("missing", db.GetAttachmentLocalState("ATTEVUA2"));
    }

    [Fact]
    public async Task ProcessPendingDeletesAsync_DeletesOrphanedRemoteBlob_AndSkipsReferencedKey()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        var orphanKey = $"library/{itemKey}/deleted.pdf";
        var liveKey = $"library/{itemKey}/still-live.pdf";

        // Attachment 1: deleted locally -> enqueues pending_blob_deletes
        InsertAttachmentRow(db, "ATTDEL01", itemKey, "deleted.pdf", orphanKey, "present",
            remoteBackend: "s3", remoteObjectKey: orphanKey, remoteProviderId: "prov-1");
        db.DeleteAttachment("ATTDEL01");

        // Attachment 2: two rows referencing liveKey; delete one, keep the other live
        InsertAttachmentRow(db, "ATTLIV01", itemKey, "still-live.pdf", liveKey, "present",
            remoteBackend: "s3", remoteObjectKey: liveKey, remoteProviderId: "prov-2");
        InsertAttachmentRow(db, "ATTLIV02", itemKey, "still-live-copy.pdf", $"library/{itemKey}/copy.pdf", "present",
            remoteBackend: "s3", remoteObjectKey: liveKey, remoteProviderId: "prov-2");
        db.DeleteAttachment("ATTLIV02");

        var store = new InMemoryBlobStore("s3");
        store.Objects[orphanKey] = Encoding.UTF8.GetBytes("orphan");
        store.Objects[liveKey] = Encoding.UTF8.GetBytes("live");

        var deletedCount = await AttachmentFileSync.ProcessPendingDeletesAsync(db, store);

        Assert.Equal(1, deletedCount);
        Assert.False(store.Objects.ContainsKey(orphanKey));
        Assert.True(store.Objects.ContainsKey(liveKey));
        Assert.Empty(db.ListPendingBlobDeletes());
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_UploadsExistingLocalFilesEvenWhenHashMatches_AndRespectsDryRun()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var relPath = $"library/{itemKey}/switched.pdf";
        var fullPath = db.ResolveSafePath(relPath);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\nswitched-backend\n%%EOF\n");
        await File.WriteAllBytesAsync(fullPath, bytes);
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
        var (_, mtime) = BlobFileHelper.GetFileMetadata(fullPath);

        InsertAttachmentRow(db, "ATTSW001", itemKey, "switched.pdf", relPath, "present",
            remoteBackend: "gdrive", remoteObjectKey: relPath, remoteProviderId: "gdrive-file-123",
            sha256: sha, sizeBytes: bytes.LongLength);
        db.UpdateAttachmentLocalMetadata("ATTSW001", bytes.LongLength, mtime);

        var s3Store = new InMemoryBlobStore("s3");

        // Dry run should accurately report 1 upload without mutating store or SQLite
        var dryReport = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand", dryRun: true);
        Assert.Equal(1, dryReport.Uploaded);
        Assert.Equal(0, dryReport.Moved);
        Assert.Empty(s3Store.Objects);
        Assert.Equal("gdrive", db.FetchAttachmentsForSync().Single(r => r.Key == "ATTSW001").RemoteBackend);

        // Real run uploads to S3 even though SHA-256, size, and mtime are unchanged
        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand");
        Assert.Equal(1, report.Uploaded);
        Assert.Empty(report.Failed);
        Assert.True(s3Store.Objects.ContainsKey(relPath));
        Assert.Equal(bytes, s3Store.Objects[relPath]);

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTSW001");
        Assert.Equal("present", row.LocalState);
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(relPath, row.RemoteObjectKey);
        Assert.Equal($"id:{relPath}", row.RemoteProviderId);

        // Subsequent run on the same backend is a no-op
        var secondRun = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand");
        Assert.Equal(0, secondRun.Uploaded);
        Assert.False(secondRun.DidMutate);
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_CaseInsensitiveBackendMatch_SkipsRedundantUpload()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var relPath = $"library/{itemKey}/case-match.pdf";
        var fullPath = db.ResolveSafePath(relPath);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\ncase-match\n%%EOF\n");
        await File.WriteAllBytesAsync(fullPath, bytes);
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
        var (_, mtime) = BlobFileHelper.GetFileMetadata(fullPath);

        InsertAttachmentRow(db, "ATTCS001", itemKey, "case-match.pdf", relPath, "present",
            remoteBackend: "S3", remoteObjectKey: relPath, remoteProviderId: "id-s3",
            sha256: sha, sizeBytes: bytes.LongLength);
        db.UpdateAttachmentLocalMetadata("ATTCS001", bytes.LongLength, mtime);

        var s3Store = new InMemoryBlobStore("s3");
        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand");

        Assert.Equal(0, report.Uploaded);
        Assert.False(report.DidMutate);
        Assert.Empty(s3Store.Operations);
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_SkipsPreviousKeyCleanupOnNewBackend_ButCleansUpOnSameBackend()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        // Attachment 1: switched from gdrive -> s3 with a different previous remote_object_key
        var oldForeignKey = $"library/{itemKey}/foreign-old.pdf";
        var newForeignRel = $"library/{itemKey}/foreign-new.pdf";
        var foreignBytes = Encoding.UTF8.GetBytes("%PDF-1.4\nforeign-content\n%%EOF\n");
        var foreignPath = db.ResolveSafePath(newForeignRel);
        Directory.CreateDirectory(Path.GetDirectoryName(foreignPath)!);
        await File.WriteAllBytesAsync(foreignPath, foreignBytes);

        InsertAttachmentRow(db, "ATTCLN01", itemKey, "foreign-new.pdf", newForeignRel, "present",
            remoteBackend: "gdrive", remoteObjectKey: oldForeignKey, remoteProviderId: "gdrive-old-id",
            sha256: Convert.ToHexString(SHA256.HashData(foreignBytes)).ToLowerInvariant(),
            sizeBytes: foreignBytes.LongLength);

        // Attachment 2: already on s3, local content changed and rel_path differs from previous remote_object_key
        var oldSameKey = $"library/{itemKey}/same-old.pdf";
        var newSameRel = $"library/{itemKey}/same-new.pdf";
        var sameBytes = Encoding.UTF8.GetBytes("%PDF-1.4\nsame-backend-updated\n%%EOF\n");
        var samePath = db.ResolveSafePath(newSameRel);
        await File.WriteAllBytesAsync(samePath, sameBytes);

        InsertAttachmentRow(db, "ATTCLN02", itemKey, "same-new.pdf", newSameRel, "dirty",
            remoteBackend: "s3", remoteObjectKey: oldSameKey, remoteProviderId: "s3-old-id",
            sha256: "0000000000000000000000000000000000000000000000000000000000000000",
            sizeBytes: 10);

        var s3Store = new InMemoryBlobStore("s3");
        s3Store.Objects[oldForeignKey] = Encoding.UTF8.GetBytes("unrelated-object-at-foreign-key");
        s3Store.Objects[oldSameKey] = Encoding.UTF8.GetBytes("stale-s3-object");

        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand");

        Assert.Equal(2, report.Uploaded);
        Assert.Empty(report.Failed);

        // Foreign previous key must NOT be statted or deleted on the new backend
        Assert.True(s3Store.Objects.ContainsKey(oldForeignKey));
        Assert.DoesNotContain(s3Store.ProviderCalls, c => c.ObjectKey == oldForeignKey);
        Assert.DoesNotContain(s3Store.ProviderCalls, c => c.ProviderId == "gdrive-old-id");

        // Same-backend previous key MUST be statted and deleted using its s3 provider ID
        Assert.False(s3Store.Objects.ContainsKey(oldSameKey));
        Assert.Contains(s3Store.ProviderCalls, c => c.Operation == "stat" && c.ObjectKey == oldSameKey && c.ProviderId == "s3-old-id");
        Assert.Contains(s3Store.ProviderCalls, c => c.Operation == "delete" && c.ObjectKey == oldSameKey && c.ProviderId == "s3-old-id");
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_MoveNeverPassesForeignProviderId_AndUpdatesSqliteBackend()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var oldKey = $"library/{itemKey}/old-missing.pdf";
        var newRel = $"library/{itemKey}/renamed-missing.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\nremote-moved\n%%EOF\n");
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        InsertAttachmentRow(db, "ATTMVS01", itemKey, "renamed-missing.pdf", newRel, "missing",
            remoteBackend: "gdrive", remoteObjectKey: oldKey, remoteProviderId: "gdrive-prov-999",
            sha256: sha, sizeBytes: bytes.LongLength);

        var s3Store = new InMemoryBlobStore("s3") { OmitProviderId = true };
        s3Store.Objects[oldKey] = bytes;

        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand");

        Assert.Equal(1, report.Moved);
        Assert.Equal(0, report.Uploaded);
        Assert.Empty(report.Failed);
        Assert.False(s3Store.Objects.ContainsKey(oldKey));
        Assert.True(s3Store.Objects.ContainsKey(newRel));

        // Neither StatAsync nor MoveAsync may receive the foreign gdrive provider ID
        Assert.Contains(s3Store.ProviderCalls, c => c.Operation == "stat" && c.ObjectKey == oldKey && c.ProviderId is null);
        Assert.Contains(s3Store.ProviderCalls, c => c.Operation == "move" && c.ObjectKey == oldKey && c.ProviderId is null);
        Assert.DoesNotContain(s3Store.ProviderCalls, c => c.ProviderId == "gdrive-prov-999");

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTMVS01");
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(newRel, row.RemoteObjectKey);
        Assert.Null(row.RemoteProviderId);
    }

    [Fact]
    public async Task RunAsync_MoveFallback_UploadsLocalFileWhenRemoteObjectAbsentOnActiveBackend()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var oldKey = $"library/{itemKey}/missing-remote-old.pdf";
        var newRel = $"library/{itemKey}/missing-remote-new.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\nfallback-upload\n%%EOF\n");
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        var localPath = db.ResolveSafePath(newRel);
        Directory.CreateDirectory(Path.GetDirectoryName(localPath)!);
        await File.WriteAllBytesAsync(localPath, bytes);
        var (_, mtime) = BlobFileHelper.GetFileMetadata(localPath);

        InsertAttachmentRow(db, "ATTMVF01", itemKey, "missing-remote-new.pdf", newRel, "present",
            remoteBackend: "s3", remoteObjectKey: oldKey, remoteProviderId: "s3-old-prov",
            sha256: sha, sizeBytes: bytes.LongLength);
        db.UpdateAttachmentLocalMetadata("ATTMVF01", bytes.LongLength, mtime);

        var s3Store = new InMemoryBlobStore("s3"); // oldKey is absent on S3

        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand");

        Assert.Equal(0, report.Moved);
        Assert.Equal(1, report.Uploaded);
        Assert.Empty(report.Failed);
        Assert.True(s3Store.Objects.ContainsKey(newRel));
        Assert.Contains(s3Store.ProviderCalls, c => c.Operation == "stat" && c.ObjectKey == oldKey && c.ProviderId == "s3-old-prov");

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTMVF01");
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(newRel, row.RemoteObjectKey);
        Assert.Equal($"id:{newRel}", row.RemoteProviderId);
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_DryRunDoesNotDoubleCountPresentRenamedFile()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var oldKey = $"library/{itemKey}/old-dry.pdf";
        var newRel = $"library/{itemKey}/new-dry.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\ndry-run-rename\n%%EOF\n");
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        var localPath = db.ResolveSafePath(newRel);
        Directory.CreateDirectory(Path.GetDirectoryName(localPath)!);
        await File.WriteAllBytesAsync(localPath, bytes);
        var (_, mtime) = BlobFileHelper.GetFileMetadata(localPath);

        InsertAttachmentRow(db, "ATTDRY01", itemKey, "new-dry.pdf", newRel, "present",
            remoteBackend: "gdrive", remoteObjectKey: oldKey, remoteProviderId: "gdrive-dry-id",
            sha256: sha, sizeBytes: bytes.LongLength);
        db.UpdateAttachmentLocalMetadata("ATTDRY01", bytes.LongLength, mtime);

        var s3Store = new InMemoryBlobStore("s3");
        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand", dryRun: true);

        Assert.Equal(1, report.Uploaded);
        Assert.Equal(0, report.Moved);
        Assert.DoesNotContain(s3Store.ProviderCalls, c => c.ProviderId == "gdrive-dry-id");
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_DiscoversMissingFileWithoutForeignProviderId()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var relPath = $"library/{itemKey}/discover-switch.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\ndiscovered-on-s3\n%%EOF\n");

        InsertAttachmentRow(db, "ATTDSS01", itemKey, "discover-switch.pdf", relPath, "missing",
            remoteBackend: "gdrive", remoteObjectKey: relPath, remoteProviderId: "gdrive-old-discover-id");

        var s3Store = new InMemoryBlobStore("s3");
        s3Store.Objects[relPath] = bytes;

        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand");

        Assert.Equal(1, report.Discovered);
        Assert.Equal(0, report.Downloaded);
        Assert.Empty(report.Failed);
        Assert.Contains(s3Store.ProviderCalls, c => c.Operation == "stat" && c.ObjectKey == relPath && c.ProviderId is null);
        Assert.DoesNotContain(s3Store.ProviderCalls, c => c.ProviderId == "gdrive-old-discover-id");

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTDSS01");
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(relPath, row.RemoteObjectKey);
        Assert.Equal($"id:{relPath}", row.RemoteProviderId);
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_DownloadsMissingFileWithoutForeignProviderId_AndOverwritesSqliteMetadata()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var relPath = $"library/{itemKey}/download-switch.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\ndownloaded-from-s3\n%%EOF\n");
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        InsertAttachmentRow(db, "ATTDLS01", itemKey, "download-switch.pdf", relPath, "missing",
            remoteBackend: "gdrive", remoteObjectKey: relPath, remoteProviderId: "gdrive-stale-id",
            sha256: sha, sizeBytes: bytes.LongLength);

        var s3Store = new InMemoryBlobStore("s3");
        s3Store.Objects[relPath] = bytes;

        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "full");

        Assert.Equal(1, report.Discovered);
        Assert.Equal(1, report.Downloaded);
        Assert.Empty(report.Failed);
        Assert.DoesNotContain(s3Store.ProviderCalls, c => c.ProviderId == "gdrive-stale-id");

        var localPath = db.ResolveSafePath(relPath);
        Assert.True(File.Exists(localPath));
        Assert.Equal(bytes, await File.ReadAllBytesAsync(localPath));

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTDLS01");
        Assert.Equal("present", row.LocalState);
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(relPath, row.RemoteObjectKey);
        Assert.Equal($"id:{relPath}", row.RemoteProviderId);
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_DownloadStageDirectlyNeverPassesForeignProviderId_AndOverwritesSqliteMetadata()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var relPath = $"library/{itemKey}/direct-download-switch.pdf";
        var bytes = Encoding.UTF8.GetBytes("%PDF-1.4\ndirect-download-from-s3\n%%EOF\n");
        var sha = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();

        InsertAttachmentRow(db, "ATTDLS02", itemKey, "direct-download-switch.pdf", relPath, "missing",
            remoteBackend: "gdrive", remoteObjectKey: relPath, remoteProviderId: "gdrive-direct-stale-id",
            sha256: sha, sizeBytes: bytes.LongLength);

        // Suppress StatAsync so DiscoverIfNeededAsync does not pre-update remote_backend before DownloadIfNeededAsync runs
        var s3Store = new InMemoryBlobStore("s3") { SuppressStat = true, OmitProviderId = true };
        s3Store.Objects[relPath] = bytes;

        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "full");

        Assert.Equal(0, report.Discovered);
        Assert.Equal(1, report.Downloaded);
        Assert.Empty(report.Failed);
        Assert.Contains(s3Store.ProviderCalls, c => c.Operation == "get" && c.ObjectKey == relPath && c.ProviderId is null);
        Assert.DoesNotContain(s3Store.ProviderCalls, c => c.ProviderId == "gdrive-direct-stale-id");

        var localPath = db.ResolveSafePath(relPath);
        Assert.True(File.Exists(localPath));
        Assert.Equal(bytes, await File.ReadAllBytesAsync(localPath));

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTDLS02");
        Assert.Equal("present", row.LocalState);
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(relPath, row.RemoteObjectKey);
        Assert.Null(row.RemoteProviderId);
    }

    [Fact]
    public void MarkAttachmentDownloaded_OverwritesStaleRemoteMetadata_IncludingClearingForeignProviderId()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);
        var oldKey = $"library/{itemKey}/old.pdf";
        var newKey = $"library/{itemKey}/new.pdf";
        var sha = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes("pdf"))).ToLowerInvariant();

        InsertAttachmentRow(db, "ATTMKD01", itemKey, "new.pdf", newKey, "missing",
            remoteBackend: "gdrive", remoteObjectKey: oldKey, remoteProviderId: "gdrive-foreign-provider",
            sha256: sha, sizeBytes: 3);

        var descriptor = new BlobDescriptor(newKey, 3, "etag-s3", sha, null, DateTimeOffset.UtcNow);
        db.MarkAttachmentDownloaded("ATTMKD01", "s3", descriptor, sha, 3, 12345, 1000, 1000000);

        var row = db.FetchAttachmentsForSync().Single(r => r.Key == "ATTMKD01");
        Assert.Equal("present", row.LocalState);
        Assert.Equal("s3", row.RemoteBackend);
        Assert.Equal(newKey, row.RemoteObjectKey);
        Assert.Null(row.RemoteProviderId);
        Assert.Equal("etag-s3", row.RemoteEtag);
    }

    [Fact]
    public async Task RunAsync_BackendSwitch_EvictionSkipsFilesBackedOnlyOnPreviousBackend()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        var payload = new byte[600];
        Array.Fill(payload, (byte)'B');
        var sha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();

        string WriteLocal(string name)
        {
            var rel = $"library/{itemKey}/{name}";
            var full = db.ResolveSafePath(rel);
            Directory.CreateDirectory(Path.GetDirectoryName(full)!);
            File.WriteAllBytes(full, payload);
            return rel;
        }

        var relOldGdrive = WriteLocal("gdrive-only.pdf");
        var relNewS3 = WriteLocal("s3-backed.pdf");

        // gdrive-only.pdf is older (lastAccessedAt: 10), but NOT backed up on active backend (s3)
        InsertAttachmentRow(db, "ATTEVS01", itemKey, "gdrive-only.pdf", relOldGdrive, "present",
            remoteBackend: "gdrive", remoteObjectKey: relOldGdrive, remoteProviderId: "gdrive-1",
            sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 10);
        // s3-backed.pdf is newer (lastAccessedAt: 200), backed up on active backend (s3)
        InsertAttachmentRow(db, "ATTEVS02", itemKey, "s3-backed.pdf", relNewS3, "present",
            remoteBackend: "s3", remoteObjectKey: relNewS3, remoteProviderId: $"id:{relNewS3}",
            sha256: sha, sizeBytes: payload.LongLength, lastAccessedAt: 200);

        var (_, gdriveMtime) = BlobFileHelper.GetFileMetadata(db.ResolveSafePath(relOldGdrive));
        var (_, s3Mtime) = BlobFileHelper.GetFileMetadata(db.ResolveSafePath(relNewS3));
        db.UpdateAttachmentLocalMetadata("ATTEVS01", payload.LongLength, gdriveMtime);
        db.UpdateAttachmentLocalMetadata("ATTEVS02", payload.LongLength, s3Mtime);

        // Simulate upload failure for gdrive-only.pdf so it remains unbacked on s3 when eviction runs
        var s3Store = new InMemoryBlobStore("s3")
        {
            FailPutPredicate = key => string.Equals(key, relOldGdrive, StringComparison.Ordinal),
        };
        s3Store.Objects[relNewS3] = payload;

        // Total local bytes = 1200, limit = 700 -> must NOT evict ATTEVS01 (gdrive only), MUST evict ATTEVS02 (s3)
        var report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "on_demand", maxCacheGb: 0.0000007);

        Assert.Equal(1, report.Evicted);
        Assert.True(File.Exists(db.ResolveSafePath(relOldGdrive)));
        Assert.Equal("present", db.GetAttachmentLocalState("ATTEVS01"));
        Assert.False(File.Exists(db.ResolveSafePath(relNewS3)));
        Assert.Equal("missing", db.GetAttachmentLocalState("ATTEVS02"));
    }

    [Fact]
    public async Task ProcessPendingDeletesAsync_PreservesInactiveBackendDeletesWhileDrainingActiveBackend()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey = CreateItem(db);

        var s3Key = $"library/{itemKey}/del-s3.pdf";
        var gdriveKey = $"library/{itemKey}/del-gdrive.pdf";

        InsertAttachmentRow(db, "ATTPD001", itemKey, "del-s3.pdf", s3Key, "present",
            remoteBackend: "s3", remoteObjectKey: s3Key, remoteProviderId: "s3-prov");
        db.DeleteAttachment("ATTPD001");

        InsertAttachmentRow(db, "ATTPD002", itemKey, "del-gdrive.pdf", gdriveKey, "present",
            remoteBackend: "gdrive", remoteObjectKey: gdriveKey, remoteProviderId: "gdrive-prov");
        db.DeleteAttachment("ATTPD002");

        var s3Store = new InMemoryBlobStore("s3");
        s3Store.Objects[s3Key] = Encoding.UTF8.GetBytes("s3-data");
        s3Store.Objects[gdriveKey] = Encoding.UTF8.GetBytes("unrelated-s3-data");

        var deleted = await AttachmentFileSync.ProcessPendingDeletesAsync(db, s3Store);

        Assert.Equal(1, deleted);
        Assert.False(s3Store.Objects.ContainsKey(s3Key));
        Assert.True(s3Store.Objects.ContainsKey(gdriveKey));

        var remaining = db.ListPendingBlobDeletes();
        var pendingGdrive = Assert.Single(remaining);
        Assert.Equal("gdrive", pendingGdrive.RemoteBackend);
        Assert.Equal(gdriveKey, pendingGdrive.RemoteObjectKey);
    }

    [Fact]
    public async Task RpcDispatcher_SyncRunNow_RunsPullThenAttachmentFileSyncThenPush_WithRemoteKeysInPushPayload()
    {
        var credentials = new InMemoryCredentialStore();
        var blobRoot = Path.Combine(_tempRoot, "local-blobs");
        Directory.CreateDirectory(blobRoot);

        var sequence = new List<string>();
        string? capturedPushBody = null;

        var handler = new DelegateHttpMessageHandler(async (req, ct) =>
        {
            var url = req.RequestUri!.ToString();
            if (url.EndsWith("/rpc/sync_pull", StringComparison.Ordinal))
            {
                sequence.Add("pull");
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"schemaVersion":2,"sinceSeq":0,"nextSeq":0,"hasMore":false,"changes":{"collections":[],"items":[],"attachments":[],"notes":[],"annotations":[]}}""", Encoding.UTF8, "application/json"),
                };
            }
            if (url.EndsWith("/rpc/sync_push", StringComparison.Ordinal))
            {
                sequence.Add("push");
                capturedPushBody = await req.Content!.ReadAsStringAsync(ct);
                // At push time, the attachment must already have been uploaded to local blobRoot!
                var uploadedFiles = Directory.GetFiles(blobRoot, "*.pdf", SearchOption.AllDirectories);
                if (uploadedFiles.Length > 0)
                    sequence.Add("blob_present_before_push");
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"nextSeq":1,"applied":[],"conflicts":[],"results":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        using var vault = new VaultSessionCoordinator(_vaultDir, http);
        var blobs = new S3BlobClient(http);
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        // Configure local blob backend + Postgres sync
        await CallRpcOkAsync(rpc, "settings.saveBlobConfig", new
        {
            activeBlobBackend = "local",
            localBlobPath = blobRoot,
            postgresSyncURL = "https://sync.example.test",
            postgresSyncToken = "secret-key",
        });

        // Create an item and attach a local PDF
        var itemRes = await CallRpcOkAsync(rpc, "items.create", new { title = "Synced Paper" });
        var itemKey = itemRes.GetProperty("itemKey").GetString()!;

        var sourcePdf = Path.Combine(_tempRoot, "source.pdf");
        var pdfBytes = Encoding.UTF8.GetBytes("%PDF-1.4\nsynced-pdf-payload\n%%EOF\n");
        await File.WriteAllBytesAsync(sourcePdf, pdfBytes);

        host.NextPdfPath = sourcePdf;
        var attachRes = await CallRpcOkAsync(rpc, "attachments.attachPDF", new { itemKey });
        var attKey = attachRes.GetProperty("attachmentKey").GetString()!;

        // Execute sync.runNow
        var syncRes = await CallRpcOkAsync(rpc, "sync.runNow");

        Assert.Equal(new[] { "pull", "push", "blob_present_before_push" }, sequence);
        Assert.Equal(1, syncRes.GetProperty("files").GetProperty("uploaded").GetInt32());
        Assert.NotNull(capturedPushBody);
        Assert.Contains("\"remote_backend\":\"local\"", capturedPushBody);
        Assert.Contains("\"remote_object_key\":", capturedPushBody);
        Assert.Contains(attKey, capturedPushBody);
    }

    [Fact]
    public async Task RpcDispatcher_Materialize_RejectsCorruptedBytesAndLeavesNoPartialOrTargetFile()
    {
        using var vault = new VaultSessionCoordinator(_vaultDir);
        var credentials = new InMemoryCredentialStore();
        var blobRoot = Path.Combine(_tempRoot, "local-blobs-corrupt");
        Directory.CreateDirectory(blobRoot);

        using var http = new HttpClient(new DelegateHttpMessageHandler((_, _) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound))));
        var blobs = new S3BlobClient(http);
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        await CallRpcOkAsync(rpc, "settings.saveBlobConfig", new
        {
            activeBlobBackend = "local",
            localBlobPath = blobRoot,
        });

        var itemRes = await CallRpcOkAsync(rpc, "items.create", new { title = "Corrupt Check" });
        var itemKey = itemRes.GetProperty("itemKey").GetString()!;

        var goodBytes = Encoding.UTF8.GetBytes("%PDF-1.4\ngood-bytes\n%%EOF\n");
        var expectedSha = Convert.ToHexString(SHA256.HashData(goodBytes)).ToLowerInvariant();
        var corruptedBytes = Encoding.UTF8.GetBytes("%PDF-1.4\ncorrupted-bytes\n%%EOF\n");

        var remoteKey = $"library/{itemKey}/paper.pdf";
        var remoteDiskPath = Path.Combine(blobRoot, remoteKey.Replace('/', Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(remoteDiskPath)!);
        await File.WriteAllBytesAsync(remoteDiskPath, corruptedBytes);

        using (var lease = vault.AcquireLease())
        {
            InsertAttachmentRow(lease.Db, "ATTCOR01", itemKey, "paper.pdf", remoteKey, "missing",
                remoteBackend: "local", remoteObjectKey: remoteKey, sha256: expectedSha);
        }

        // Materialize must fail with integrity error
        var envelope = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
        {
            id = "mat-corrupt",
            method = "attachments.materialize",
            @params = new { attachmentKey = "ATTCOR01" },
        }));
        Assert.False(envelope.response.ok);
        Assert.Equal("integrity", envelope.response.error?.category);

        // Neither the target file nor any .partial file may remain on disk
        using (var lease = vault.AcquireLease())
        {
            var localPath = lease.Db.ResolveSafePath(remoteKey);
            Assert.False(File.Exists(localPath));
            var dir = Path.GetDirectoryName(localPath)!;
            if (Directory.Exists(dir))
            {
                Assert.Empty(Directory.GetFiles(dir, "*.partial"));
            }
        }

        // Now fix remote bytes and verify materialize succeeds atomically
        await File.WriteAllBytesAsync(remoteDiskPath, goodBytes);
        var okRes = await CallRpcOkAsync(rpc, "attachments.materialize", new { attachmentKey = "ATTCOR01" });
        Assert.Equal("present", okRes.GetProperty("localState").GetString());
        using (var lease = vault.AcquireLease())
        {
            var localPath = lease.Db.ResolveSafePath(remoteKey);
            Assert.True(File.Exists(localPath));
            Assert.Equal(goodBytes, await File.ReadAllBytesAsync(localPath));
            var dir = Path.GetDirectoryName(localPath)!;
            Assert.Empty(Directory.GetFiles(dir, "*.partial"));
        }
    }

    [Fact]
    public async Task RpcDispatcher_DeleteAttachment_DeletesRemoteBlobImmediately_AndRetriesPendingWhenOffline()
    {
        var credentials = new InMemoryCredentialStore();

        bool s3Online = false;
        var deletedS3Paths = new List<string>();
        var handler = new DelegateHttpMessageHandler((req, _) =>
        {
            var url = req.RequestUri!.ToString();
            if (req.Method == HttpMethod.Delete && url.Contains("s3.example.test", StringComparison.Ordinal))
            {
                if (!s3Online)
                    return Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable));
                deletedS3Paths.Add(req.RequestUri.AbsolutePath);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
            }
            if (url.EndsWith("/rpc/sync_pull", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"schemaVersion":2,"sinceSeq":0,"nextSeq":0,"hasMore":false,"changes":{"collections":[],"items":[],"attachments":[],"notes":[],"annotations":[]}}""", Encoding.UTF8, "application/json"),
                });
            }
            if (url.EndsWith("/rpc/sync_push", StringComparison.Ordinal))
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"nextSeq":1,"applied":[],"conflicts":[],"results":[]}""", Encoding.UTF8, "application/json"),
                });
            }
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
        });

        using var http = new HttpClient(handler);
        using var vault = new VaultSessionCoordinator(_vaultDir, http);
        var blobs = new S3BlobClient(http);
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        credentials.Set(RpcDispatcher.S3Service, "endpoint", "https://s3.example.test");
        credentials.Set(RpcDispatcher.S3Service, "bucket", "quillore-bucket");
        credentials.Set(RpcDispatcher.S3Service, "region", "us-east-1");
        credentials.Set(RpcDispatcher.S3Service, "keyPrefix", "vault-a");
        credentials.Set(RpcDispatcher.S3Service, "accessKeyId", "AKIA123456");
        credentials.Set(RpcDispatcher.S3Service, "secretAccessKey", "secret-key-xyz");

        await CallRpcOkAsync(rpc, "settings.saveBlobConfig", new
        {
            activeBlobBackend = "s3",
            postgresSyncURL = "https://sync.example.test",
            postgresSyncToken = "pg-key",
        });

        var itemRes = await CallRpcOkAsync(rpc, "items.create", new { title = "Delete Retry" });
        var itemKey = itemRes.GetProperty("itemKey").GetString()!;
        var relPath = $"library/{itemKey}/to-delete.pdf";

        using (var lease = vault.AcquireLease())
        {
            InsertAttachmentRow(lease.Db, "ATTDEL99", itemKey, "to-delete.pdf", relPath, "present",
                remoteBackend: "s3", remoteObjectKey: relPath);
        }

        // Delete while S3 is offline: should succeed locally and keep pending_blob_deletes entry
        await CallRpcOkAsync(rpc, "attachments.delete", new { attachmentKey = "ATTDEL99" });
        Assert.Empty(deletedS3Paths);
        using (var lease = vault.AcquireLease())
        {
            Assert.Single(lease.Db.ListPendingBlobDeletes());
        }

        // Bring S3 online and run sync.runNow: pending delete should drain with keyPrefix applied
        s3Online = true;
        var syncRes = await CallRpcOkAsync(rpc, "sync.runNow");
        Assert.Equal(1, syncRes.GetProperty("files").GetProperty("deleted").GetInt32());
        Assert.Single(deletedS3Paths);
        Assert.Contains($"/quillore-bucket/vault-a/{relPath}", deletedS3Paths[0]);
        using (var lease = vault.AcquireLease())
        {
            Assert.Empty(lease.Db.ListPendingBlobDeletes());
        }
    }

    [Fact]
    public async Task RpcDispatcher_UntrustedVaultLocalBlobPath_BlocksReadWriteAndDeleteWithoutUserApproval()
    {
        var outsideDir = Path.Combine(_tempRoot, "outside-untrusted-target");
        Directory.CreateDirectory(outsideDir);
        var readCanaryPath = Path.Combine(outsideDir, "read_canary.txt");
        var deleteCanaryPath = Path.Combine(outsideDir, "delete_canary.txt");
        var readCanaryBytes = Encoding.UTF8.GetBytes("TOP_SECRET_READ_CANARY");
        var readCanarySha = Convert.ToHexString(SHA256.HashData(readCanaryBytes)).ToLowerInvariant();
        await File.WriteAllBytesAsync(readCanaryPath, readCanaryBytes);
        await File.WriteAllTextAsync(deleteCanaryPath, "DO_NOT_DELETE_CANARY");

        using var vault = new VaultSessionCoordinator(_vaultDir);
        var credentials = new InMemoryCredentialStore();
        using var http = new HttpClient(new DelegateHttpMessageHandler((_, _) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound))));
        var blobs = new S3BlobClient(http);
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        // Simulate an untrusted vault with pre-populated sync_state['blob_backend'] and sync_state['local_blob_path']
        using (var lease = vault.AcquireLease())
        {
            lease.Db.SetSyncState("blob_backend", "local");
            lease.Db.SetSyncState("local_blob_path", outsideDir);

            var now = VaultDatabase.NowMs();
            lock (lease.Db.SyncRoot)
            {
                using var cmd = lease.Db.Connection.CreateCommand();
                cmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, folder_rel_path, sync_state, created_at, updated_at)
VALUES ('ITEM0001', 'journalArticle', 'Untrusted Read', 'library/ITEM0001', 'synced', $t, $t),
       ('ITEM0002', 'journalArticle', 'Untrusted Purge', 'library/ITEM0002', 'synced', $t, $t);
INSERT INTO pending_blob_deletes (attachment_key, remote_backend, remote_object_key, created_at)
VALUES ('ATTDEL01', 'local', 'delete_canary.txt', $t);";
                cmd.Parameters.AddWithValue("$t", now);
                cmd.ExecuteNonQuery();
            }

            InsertAttachmentRow(lease.Db, "ATTREAD1", "ITEM0001", "read_canary.txt", "library/ITEM0001/read_canary.txt", "missing",
                remoteBackend: "local", remoteObjectKey: "read_canary.txt", sha256: readCanarySha);
        }

        // 1. attachments.materialize must NOT read from untrusted outsideDir
        var matReply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
        {
            id = "req-materialize",
            method = "attachments.materialize",
            @params = new { attachmentKey = "ATTREAD1" },
        }));
        Assert.False(matReply.response.ok);
        Assert.Equal("vault", matReply.response.error?.category);
        using (var lease = vault.AcquireLease())
        {
            var vaultCopy = lease.Db.ResolveSafePath("library/ITEM0001/read_canary.txt");
            Assert.False(File.Exists(vaultCopy));
        }

        // 2. items.purge must NOT drain pending_blob_deletes against untrusted outsideDir
        var purgeReply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
        {
            id = "req-purge",
            method = "items.purge",
            @params = new { itemKeys = new[] { "ITEM0002" } },
        }));
        Assert.True(purgeReply.response.ok);
        Assert.True(File.Exists(deleteCanaryPath));

        // 3. settings.blobConfig must NOT auto-adopt localBlobPath, and should surface pendingLegacyLocalBlobPath
        var cfg1 = await CallRpcOkAsync(rpc, "settings.blobConfig");
        Assert.Equal(JsonValueKind.Null, cfg1.GetProperty("localBlobPath").ValueKind);
        Assert.Equal(outsideDir, cfg1.GetProperty("pendingLegacyLocalBlobPath").GetString());
        Assert.Null(LocalBlobSettings.GetPath(credentials, _vaultDir));

        // 4. Dismiss hides the legacy prompt without adopting
        var dismissed = await CallRpcOkAsync(rpc, "settings.saveBlobConfig", new { dismissLegacyLocalBlobPath = true });
        Assert.Equal(JsonValueKind.Null, dismissed.GetProperty("localBlobPath").ValueKind);
        Assert.Equal(JsonValueKind.Null, dismissed.GetProperty("pendingLegacyLocalBlobPath").ValueKind);
        Assert.Null(LocalBlobSettings.GetPath(credentials, _vaultDir));

        // 5. Explicit user approval saves to user-local ICredentialStore (never overwriting vault sync_state)
        var approvedDir = Path.Combine(_tempRoot, "user-approved-blobs");
        Directory.CreateDirectory(approvedDir);
        var saved = await CallRpcOkAsync(rpc, "settings.saveBlobConfig", new
        {
            activeBlobBackend = "local",
            localBlobPath = approvedDir,
        });
        Assert.Equal(Path.GetFullPath(approvedDir), saved.GetProperty("localBlobPath").GetString());
        Assert.Equal(JsonValueKind.Null, saved.GetProperty("pendingLegacyLocalBlobPath").ValueKind);
        Assert.Equal(Path.GetFullPath(approvedDir), LocalBlobSettings.GetPath(credentials, _vaultDir));
        using (var lease = vault.AcquireLease())
        {
            // Vault DB still has untouched legacy value; authoritative config lives in ICredentialStore
            Assert.Equal(outsideDir, lease.Db.GetSyncState("local_blob_path"));
        }
    }

    [Fact]
    public async Task S3BlobClient_ValidateLocalRoot_RejectsUncDeviceRelativeTraversalAndSymlinks()
    {
        var unsafePaths = new[]
        {
            "",
            "   ",
            @"\\attacker.example\share",
            "//attacker.example/share",
            @"\\?\C:\Windows\System32",
            @"\\.\pipe\quillore",
            "relative/path",
            "../outside",
        };

        using var http = new HttpClient(new DelegateHttpMessageHandler((_, _) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound))));
        var blobs = new S3BlobClient(http);

        foreach (var bad in unsafePaths)
        {
            Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(bad));
            Assert.Throws<ArgumentException>(() => new LocalBlobStoreAdapter(blobs, bad));
            await Assert.ThrowsAsync<ArgumentException>(() => blobs.StatLocalAsync(bad, "a/b.pdf"));
        }

        // Regular file is rejected
        var regularFile = Path.Combine(_tempRoot, "not-a-dir.txt");
        await File.WriteAllTextAsync(regularFile, "hello");
        Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(regularFile));

        // Symlink target and symlink ancestor are rejected
        var realTarget = Path.Combine(_tempRoot, "real-target");
        Directory.CreateDirectory(realTarget);
        var symlinkDir = Path.Combine(_tempRoot, "symlink-blobs");
        Directory.CreateSymbolicLink(symlinkDir, realTarget);
        Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(symlinkDir));
        Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(Path.Combine(symlinkDir, "nested")));

        // RpcDispatcher settings.saveBlobConfig rejects unsafe paths with invalidFormat
        using var vault = new VaultSessionCoordinator(_vaultDir);
        var credentials = new InMemoryCredentialStore();
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        var uncReply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
        {
            id = "bad-unc",
            method = "settings.saveBlobConfig",
            @params = new { activeBlobBackend = "local", localBlobPath = @"\\attacker\share" },
        }));
        Assert.False(uncReply.response.ok);
        Assert.Equal("invalidFormat", uncReply.response.error?.category);

        var symlinkReply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
        {
            id = "bad-sym",
            method = "settings.saveBlobConfig",
            @params = new { activeBlobBackend = "local", localBlobPath = symlinkDir },
        }));
        Assert.False(symlinkReply.response.ok);
        Assert.Equal("invalidFormat", symlinkReply.response.error?.category);
    }

    private static async Task<JsonElement> CallRpcOkAsync(RpcDispatcher rpc, string method, object? @params = null)
    {
        var reqJson = JsonSerializer.Serialize(new
        {
            id = Guid.NewGuid().ToString("N"),
            method,
            @params = @params ?? new { },
        });
        var envelope = await rpc.HandleMessageAsync(reqJson);
        Assert.True(envelope.response.ok, $"RPC '{method}' failed: {envelope.response.error?.message} ({envelope.response.error?.category})");
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(envelope.response.result));
        return doc.RootElement.Clone();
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
        public string? NextPdfPath { get; set; }
        public FakeRpcHostAdapter(string defaultVaultDir) => _defaultVaultDir = defaultVaultDir;
        public Task<string?> PickFolderAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => Task.FromResult(NextPdfPath);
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

    [Fact]
    public async Task RunAsync_WithS3AndGoogleDriveAdapters_HashesEachUploadedAttachmentExactlyOnce()
    {
        using var db = new VaultDatabase(_vaultDir);
        var itemKey1 = CreateItem(db, "S3 Paper");
        var relPath1 = $"library/{itemKey1}/paper.pdf";
        var fullPath1 = db.ResolveSafePath(relPath1);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath1)!);
        var bytes1 = Encoding.UTF8.GetBytes("%PDF-1.7\ns3 single hash\n%%EOF");
        await File.WriteAllBytesAsync(fullPath1, bytes1);
        var sha1 = BlobFileHelper.ComputeBytesSha256Hex(bytes1);
        InsertAttachmentRow(db, "ATTS3001", itemKey1, "paper.pdf", relPath1, "dirty");

        using var s3Http = new HttpClient(new DelegateHttpMessageHandler(async (req, ct) =>
        {
            Assert.IsType<StreamContent>(req.Content);
            await req.Content!.CopyToAsync(Stream.Null, ct);
            var resp = new HttpResponseMessage(HttpStatusCode.OK);
            resp.Headers.TryAddWithoutValidation("ETag", "\"s3-etag\"");
            return resp;
        }));
        var s3Store = new S3BlobStoreAdapter(new S3BlobClient(s3Http), "https://s3.example.com", "auto", "bucket", "ak", "sk");

        var s3Hashes = new ConcurrentBag<string>();
        BlobFileHelper.SetFileHashObserver((path, _) => s3Hashes.Add(Path.GetFullPath(path)));
        try
        {
            var s3Report = await AttachmentFileSync.RunAsync(db, s3Store, cachePolicy: "full");
            Assert.Equal(1, s3Report.Uploaded);
            Assert.Empty(s3Report.Failed);
            Assert.Equal(1, s3Hashes.Count(p => string.Equals(p, Path.GetFullPath(fullPath1), StringComparison.OrdinalIgnoreCase)));
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }

        // Now verify Google Drive adapter hashes a dirty attachment exactly once as well.
        var itemKey2 = CreateItem(db, "Drive Paper");
        var relPath2 = $"library/{itemKey2}/drive.pdf";
        var fullPath2 = db.ResolveSafePath(relPath2);
        Directory.CreateDirectory(Path.GetDirectoryName(fullPath2)!);
        var bytes2 = Encoding.UTF8.GetBytes("%PDF-1.7\ndrive single hash\n%%EOF");
        await File.WriteAllBytesAsync(fullPath2, bytes2);
        var sha2 = BlobFileHelper.ComputeBytesSha256Hex(bytes2);
        InsertAttachmentRow(db, "ATTGD001", itemKey2, "drive.pdf", relPath2, "dirty");

        var creds = new InMemoryCredentialStore();
        creds.Set(GoogleDriveClient.Service, "accessToken", "ya29.test-token");
        creds.Set(GoogleDriveClient.Service, "accessTokenExpiresAt", DateTimeOffset.UtcNow.AddHours(1).ToUnixTimeSeconds().ToString());
        creds.Set(GoogleDriveClient.Service, "rootFolderId", "root-folder");

        using var gdHttp = new HttpClient(new DelegateHttpMessageHandler(async (req, ct) =>
        {
            if (req.Method == HttpMethod.Get && req.RequestUri!.AbsolutePath == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"files":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && req.RequestUri!.AbsolutePath == "/drive/v3/files")
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"id":"folder-id","name":"folder"}""", Encoding.UTF8, "application/json"),
                };
            }
            if (req.Method == HttpMethod.Post && req.RequestUri!.AbsolutePath == "/upload/drive/v3/files")
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK);
                resp.Headers.Location = new Uri("https://www.googleapis.com/upload/drive/v3/files?upload_id=sync-1");
                return resp;
            }
            if (req.Method == HttpMethod.Put)
            {
                if (req.Content is not null)
                    await req.Content.CopyToAsync(Stream.Null, ct);
                var json = JsonSerializer.Serialize(new
                {
                    id = "gd-1",
                    name = "drive.pdf",
                    size = bytes2.Length.ToString(),
                    appProperties = new Dictionary<string, string> { ["quillore_sha256"] = sha2 },
                });
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(json, Encoding.UTF8, "application/json"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));
        var gdStore = new GoogleDriveBlobStoreAdapter(new GoogleDriveClient(creds, gdHttp));

        // Mark ATTS3001 as already synced to gdrive so only ATTGD001 uploads.
        var gdHashes = new ConcurrentBag<string>();
        BlobFileHelper.SetFileHashObserver((path, _) => gdHashes.Add(Path.GetFullPath(path)));
        try
        {
            var gdReport = await AttachmentFileSync.RunAsync(db, gdStore, cachePolicy: "full");
            Assert.Empty(gdReport.Failed);
            Assert.Equal(1, gdHashes.Count(p => string.Equals(p, Path.GetFullPath(fullPath2), StringComparison.OrdinalIgnoreCase)));
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }
    }

    [Fact]
    public async Task LocalBlobSettings_AndRpcDispatcher_RejectMixedSlashUncAndUnreadableAncestor()
    {
        using var vault = new VaultSessionCoordinator(_vaultDir);
        var credentials = new InMemoryCredentialStore();
        using var http = new HttpClient(new DelegateHttpMessageHandler((_, _) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound))));
        var blobs = new S3BlobClient(http);
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        foreach (var mixedUnc in new[] { @"\/attacker.example/share", @"/\attacker.example\share", @"\/?\C:\Windows\System32", @"/\.\pipe\quillore" })
        {
            Assert.Throws<ArgumentException>(() => LocalBlobSettings.SetPath(credentials, _vaultDir, mixedUnc));

            var reply = await rpc.HandleMessageAsync(JsonSerializer.Serialize(new
            {
                id = "mixed-unc",
                method = "settings.saveBlobConfig",
                @params = new { activeBlobBackend = "local", localBlobPath = mixedUnc },
            }));
            Assert.False(reply.response.ok);
            Assert.Equal("invalidFormat", reply.response.error?.category);
        }

        // Save a valid local blob root, then simulate UnauthorizedAccessException on an ancestor directory.
        // LocalBlobSettings.GetPath must fail closed by returning null.
        var parentDir = Path.Combine(_tempRoot, "locked-ancestor");
        var blobRoot = Path.Combine(parentDir, "blobs");
        Directory.CreateDirectory(blobRoot);

        var saved = LocalBlobSettings.SetPath(credentials, _vaultDir, blobRoot);
        Assert.Equal(Path.GetFullPath(blobRoot), saved);
        Assert.Equal(Path.GetFullPath(blobRoot), LocalBlobSettings.GetPath(credentials, _vaultDir));

        var normalizedParent = Path.GetFullPath(parentDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        using (FileSystemSafety.UseTestProbe(
            getAttributes: p => string.Equals(
                Path.GetFullPath(p).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
                normalizedParent,
                comparison)
                ? throw new UnauthorizedAccessException("Simulated ancestor access denied")
                : null))
        {
            Assert.Null(LocalBlobSettings.GetPath(credentials, _vaultDir));
            Assert.Throws<ArgumentException>(() => LocalBlobSettings.SetPath(credentials, _vaultDir, blobRoot));
        }
    }

    [Fact]
    public async Task LocalBlobStoreAdapter_RejectsInteriorSymlinkAndSimulatedJunction()
    {
        var blobRoot = Path.Combine(_tempRoot, "adapter-blobs");
        var libraryDir = Path.Combine(blobRoot, "library");
        var junctionDir = Path.Combine(libraryDir, "JUNCTION");
        var itemDir = Path.Combine(libraryDir, "ITEM1");
        Directory.CreateDirectory(junctionDir);
        Directory.CreateDirectory(itemDir);

        var outsideDir = Path.Combine(_tempRoot, "adapter-outside");
        Directory.CreateDirectory(outsideDir);
        var outsideFile = Path.Combine(outsideDir, "canary.pdf");
        await File.WriteAllTextAsync(outsideFile, "DO_NOT_TOUCH");

        var symlinkDir = Path.Combine(libraryDir, "LINKDIR");
        Directory.CreateSymbolicLink(symlinkDir, outsideDir);

        var symlinkLeaf = Path.Combine(itemDir, "leaf-link.pdf");
        File.CreateSymbolicLink(symlinkLeaf, outsideFile);

        var junctionFile = Path.Combine(junctionDir, "paper.pdf");
        await File.WriteAllTextAsync(junctionFile, "junction-file");

        var srcFile = Path.Combine(_tempRoot, "adapter-src.pdf");
        var payload = Encoding.UTF8.GetBytes("adapter-payload");
        await File.WriteAllBytesAsync(srcFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);
        var downloadDest = Path.Combine(_tempRoot, "adapter-dl.pdf");

        using var http = new HttpClient(new DelegateHttpMessageHandler((_, _) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound))));
        var adapter = new LocalBlobStoreAdapter(new S3BlobClient(http), blobRoot);

        // Interior symlink directory
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.StatAsync("library/LINKDIR/canary.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.GetToFileAsync("library/LINKDIR/canary.pdf", null, downloadDest));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.PutAsync(srcFile, "library/LINKDIR/new.pdf", "application/pdf", sha));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.DeleteAsync("library/LINKDIR/canary.pdf"));

        // Symlink leaf file
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.StatAsync("library/ITEM1/leaf-link.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.GetToFileAsync("library/ITEM1/leaf-link.pdf", null, downloadDest));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.PutAsync(srcFile, "library/ITEM1/leaf-link.pdf", "application/pdf", sha));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.DeleteAsync("library/ITEM1/leaf-link.pdf"));

        // Simulated NTFS mount point / junction
        var normalizedJunction = Path.GetFullPath(junctionDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
        var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        using (FileSystemSafety.UseTestProbe(
            getAttributes: p => string.Equals(
                Path.GetFullPath(p).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
                normalizedJunction,
                comparison)
                ? FileAttributes.Directory | FileAttributes.ReparsePoint
                : null,
            readReparseTag: p => string.Equals(
                Path.GetFullPath(p).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
                normalizedJunction,
                comparison)
                ? FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagMountPoint)
                : null))
        {
            await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.StatAsync("library/JUNCTION/paper.pdf"));
            await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.GetToFileAsync("library/JUNCTION/paper.pdf", null, downloadDest));
            await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.PutAsync(srcFile, "library/JUNCTION/new.pdf", "application/pdf", sha));
            await Assert.ThrowsAsync<UnauthorizedAccessException>(() => adapter.DeleteAsync("library/JUNCTION/paper.pdf"));
        }

        Assert.Equal("DO_NOT_TOUCH", await File.ReadAllTextAsync(outsideFile));
        Assert.False(File.Exists(downloadDest));
    }

    [Fact]
    public async Task RpcDispatcher_SyncRunNow_RemoteSha256UpdateDownloadsNewBlobInsteadOfUploadingStaleLocalFile()
    {
        var credentials = new InMemoryCredentialStore();
        var blobRoot = Path.Combine(_tempRoot, "local-blobs-stale-pull");
        Directory.CreateDirectory(blobRoot);

        var oldBytes = Encoding.UTF8.GetBytes("%PDF-1.4\nstale-local-v1\n%%EOF\n");
        var newBytes = Encoding.UTF8.GetBytes("%PDF-1.4\nnewer-remote-v2-content\n%%EOF\n");
        var oldSha = BlobFileHelper.ComputeBytesSha256Hex(oldBytes);
        var newSha = BlobFileHelper.ComputeBytesSha256Hex(newBytes);

        string itemKey = "";
        string attKey = "ATTSTALE1";
        string relPath = "";
        string? capturedPushBody = null;

        var handler = new DelegateHttpMessageHandler(async (req, ct) =>
        {
            var url = req.RequestUri!.ToString();
            if (url.EndsWith("/rpc/sync_pull", StringComparison.Ordinal))
            {
                var pullPayload = JsonSerializer.Serialize(new
                {
                    schemaVersion = 2,
                    sinceSeq = 0L,
                    nextSeq = 10L,
                    hasMore = false,
                    changes = new
                    {
                        collections = Array.Empty<object>(),
                        items = Array.Empty<object>(),
                        attachments = new[]
                        {
                            new
                            {
                                zotero_key = attKey,
                                parent_item_key = itemKey,
                                filename = "paper.pdf",
                                content_type = "application/pdf",
                                rel_path = relPath,
                                sha256 = newSha,
                                size_bytes = newBytes.LongLength,
                                remote_backend = "local",
                                remote_object_key = relPath,
                                zotero_link_mode = "imported_file",
                                updated_at = 9000L,
                                deleted_at = (long?)null,
                                seq = 10L,
                            },
                        },
                        notes = Array.Empty<object>(),
                        annotations = Array.Empty<object>(),
                    },
                });
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(pullPayload, Encoding.UTF8, "application/json"),
                };
            }
            if (url.EndsWith("/rpc/sync_push", StringComparison.Ordinal))
            {
                capturedPushBody = await req.Content!.ReadAsStringAsync(ct);
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("""{"schemaVersion":2,"serverSeq":10,"applied":[],"conflicts":[]}""", Encoding.UTF8, "application/json"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        using var vault = new VaultSessionCoordinator(_vaultDir, http);
        var blobs = new S3BlobClient(http);
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        await CallRpcOkAsync(rpc, "settings.saveBlobConfig", new
        {
            activeBlobBackend = "local",
            cachePolicy = "full",
            localBlobPath = blobRoot,
            postgresSyncURL = "https://sync.example.test",
            postgresSyncToken = "secret-key",
        });

        var itemRes = await CallRpcOkAsync(rpc, "items.create", new { title = "Stale Pull Paper" });
        itemKey = itemRes.GetProperty("itemKey").GetString()!;
        relPath = $"library/{itemKey}/paper.pdf";

        // Seed stale local file on disk and synced local attachment row with oldSha
        string localPath;
        using (var lease = vault.AcquireLease())
        {
            localPath = lease.Db.ResolveSafePath(relPath);
            Directory.CreateDirectory(Path.GetDirectoryName(localPath)!);
            await File.WriteAllBytesAsync(localPath, oldBytes);
            var (_, oldMtime) = BlobFileHelper.GetFileMetadata(localPath);

            InsertAttachmentRow(lease.Db, attKey, itemKey, "paper.pdf", relPath, "present",
                remoteBackend: "local", remoteObjectKey: relPath, sha256: oldSha, sizeBytes: oldBytes.LongLength, syncState: "synced");
            lease.Db.UpdateAttachmentLocalMetadata(attKey, oldBytes.LongLength, oldMtime);
        }

        // Seed newer remote blob in local blob store
        var remoteBlobPath = Path.Combine(blobRoot, relPath.Replace('/', Path.DirectorySeparatorChar));
        Directory.CreateDirectory(Path.GetDirectoryName(remoteBlobPath)!);
        await File.WriteAllBytesAsync(remoteBlobPath, newBytes);

        // Run full sync cycle: pull -> AttachmentFileSync -> push
        var syncRes = await CallRpcOkAsync(rpc, "sync.runNow");

        Assert.Equal(0, syncRes.GetProperty("files").GetProperty("uploaded").GetInt32());
        Assert.Equal(1, syncRes.GetProperty("files").GetProperty("downloaded").GetInt32());

        // Remote blob must NOT have been overwritten by stale local bytes
        Assert.Equal(newBytes, await File.ReadAllBytesAsync(remoteBlobPath));
        // Local file must now have the newer remote bytes
        Assert.Equal(newBytes, await File.ReadAllBytesAsync(localPath));

        // Attachment must not have been pushed back as dirty
        if (capturedPushBody is not null)
        {
            Assert.DoesNotContain(attKey, capturedPushBody);
        }

        using (var lease = vault.AcquireLease())
        {
            var row = lease.Db.FetchAttachmentsForSync().Single(r => r.Key == attKey);
            Assert.Equal("present", row.LocalState);
            Assert.Equal(newSha, row.Sha256);
        }
    }

    [Fact]
    public async Task RpcDispatcher_OnDemandMaterializeAndOpen_ReplacesStaleLocalFileAndAcceptsMatchingFile()
    {
        using var vault = new VaultSessionCoordinator(_vaultDir);
        var credentials = new InMemoryCredentialStore();
        var blobRoot = Path.Combine(_tempRoot, "local-blobs-ondemand-stale");
        Directory.CreateDirectory(blobRoot);

        using var http = new HttpClient(new DelegateHttpMessageHandler((_, _) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound))));
        var blobs = new S3BlobClient(http);
        var search = new OnnxSearchService();
        var google = new GoogleDriveClient(credentials, http);
        var host = new FakeRpcHostAdapter(Path.Combine(_tempRoot, "default-vault"));
        var rpc = new RpcDispatcher(vault, credentials, blobs, search, google, host, http);

        await CallRpcOkAsync(rpc, "settings.saveBlobConfig", new
        {
            activeBlobBackend = "local",
            cachePolicy = "on_demand",
            localBlobPath = blobRoot,
        });

        var itemRes = await CallRpcOkAsync(rpc, "items.create", new { title = "On-Demand Stale Guard" });
        var itemKey = itemRes.GetProperty("itemKey").GetString()!;

        var staleBytes = Encoding.UTF8.GetBytes("%PDF-1.4\nstale-on-demand\n%%EOF\n");
        var freshBytes = Encoding.UTF8.GetBytes("%PDF-1.4\nfresh-remote-content\n%%EOF\n");
        var freshSha = BlobFileHelper.ComputeBytesSha256Hex(freshBytes);

        var relMaterialize = $"library/{itemKey}/stale-materialize.pdf";
        var relOpen = $"library/{itemKey}/stale-open.pdf";
        var relMatching = $"library/{itemKey}/matching-missing.pdf";

        string localMaterialize, localOpen, localMatching;
        using (var lease = vault.AcquireLease())
        {
            localMaterialize = lease.Db.ResolveSafePath(relMaterialize);
            localOpen = lease.Db.ResolveSafePath(relOpen);
            localMatching = lease.Db.ResolveSafePath(relMatching);
            Directory.CreateDirectory(Path.GetDirectoryName(localMaterialize)!);

            await File.WriteAllBytesAsync(localMaterialize, staleBytes);
            await File.WriteAllBytesAsync(localOpen, staleBytes);
            await File.WriteAllBytesAsync(localMatching, freshBytes);

            InsertAttachmentRow(lease.Db, "ATTOND01", itemKey, "stale-materialize.pdf", relMaterialize, "missing",
                remoteBackend: "local", remoteObjectKey: relMaterialize, sha256: freshSha, sizeBytes: freshBytes.LongLength);
            InsertAttachmentRow(lease.Db, "ATTOND02", itemKey, "stale-open.pdf", relOpen, "missing",
                remoteBackend: "local", remoteObjectKey: relOpen, sha256: freshSha, sizeBytes: freshBytes.LongLength);
            InsertAttachmentRow(lease.Db, "ATTOND03", itemKey, "matching-missing.pdf", relMatching, "missing",
                remoteBackend: "local", remoteObjectKey: relMatching, sha256: freshSha, sizeBytes: freshBytes.LongLength);
        }

        // Seed fresh remote blobs for ATTOND01 and ATTOND02; intentionally omit ATTOND03 from remote store
        // to prove matching SHA-256 on disk is accepted without downloading.
        foreach (var rel in new[] { relMaterialize, relOpen })
        {
            var remotePath = Path.Combine(blobRoot, rel.Replace('/', Path.DirectorySeparatorChar));
            Directory.CreateDirectory(Path.GetDirectoryName(remotePath)!);
            await File.WriteAllBytesAsync(remotePath, freshBytes);
        }

        // 1. attachments.materialize must detect stale local file and replace it atomically with fresh remote bytes
        var matRes = await CallRpcOkAsync(rpc, "attachments.materialize", new { attachmentKey = "ATTOND01" });
        Assert.Equal("present", matRes.GetProperty("localState").GetString());
        Assert.Equal(freshBytes, await File.ReadAllBytesAsync(localMaterialize));

        // 2. attachments.open must also detect local_state='missing' with stale file on disk and download fresh bytes before opening
        var openRes = await CallRpcOkAsync(rpc, "attachments.open", new { attachmentKey = "ATTOND02" });
        Assert.True(openRes.GetProperty("opened").GetBoolean());
        Assert.Equal(freshBytes, await File.ReadAllBytesAsync(localOpen));

        // 3. attachments.materialize accepts an already-matching file on disk without requiring a remote download
        var matchRes = await CallRpcOkAsync(rpc, "attachments.materialize", new { attachmentKey = "ATTOND03" });
        Assert.Equal("present", matchRes.GetProperty("localState").GetString());
        Assert.Equal(freshBytes, await File.ReadAllBytesAsync(localMatching));

        using (var lease = vault.AcquireLease())
        {
            Assert.Equal("present", lease.Db.GetAttachmentLocalState("ATTOND01"));
            Assert.Equal("present", lease.Db.GetAttachmentLocalState("ATTOND02"));
            Assert.Equal("present", lease.Db.GetAttachmentLocalState("ATTOND03"));
        }
    }

}
