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
        public TimeSpan PutDelay { get; set; } = TimeSpan.Zero;
        public Func<string, bool>? FailPutPredicate { get; set; }
        public Func<string, bool>? FailDeletePredicate { get; set; }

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
                    $"id:{objectKey}",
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
                if (!Objects.TryGetValue(objectKey, out var bytes))
                    throw new FileNotFoundException($"Missing remote object: {objectKey}");
                using var ms = new MemoryStream(bytes, writable: false);
                var (sha, size) = await BlobFileHelper.WriteVerifiedAtomicAsync(ms, destinationPath, objectKey, expectedSha256, ct: ct);
                return new BlobDescriptor(objectKey, size, null, sha, $"id:{objectKey}", DateTimeOffset.UtcNow);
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
            Operations.Enqueue($"delete:{objectKey}");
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
}
