using System.Text.Json.Serialization;

namespace Quillore.Windows.Core;

public sealed record AttachmentFileFailure(
    [property: JsonPropertyName("attachment_key")] string AttachmentKey,
    [property: JsonPropertyName("operation")] string Operation,
    [property: JsonPropertyName("message")] string Message);

public sealed class AttachmentFileSyncReport
{
    [JsonPropertyName("uploaded")]
    public int Uploaded { get; set; }

    [JsonPropertyName("downloaded")]
    public int Downloaded { get; set; }

    [JsonPropertyName("moved")]
    public int Moved { get; set; }

    [JsonPropertyName("evicted")]
    public int Evicted { get; set; }

    [JsonPropertyName("discovered")]
    public int Discovered { get; set; }

    [JsonPropertyName("deleted")]
    public int Deleted { get; set; }

    [JsonPropertyName("failed")]
    public List<AttachmentFileFailure> Failed { get; } = new();

    [JsonPropertyName("changed_attachment_keys")]
    public List<string> ChangedAttachmentKeys { get; set; } = new();

    [JsonIgnore]
    public bool DidMutate => Uploaded > 0 || Downloaded > 0 || Moved > 0 || Evicted > 0 || Discovered > 0 || Deleted > 0;
}

/// <summary>
/// Uploads, moves, discovers, downloads, evicts, and deletes attachment blobs for a vault,
/// mirroring macOS <c>AttachmentFileSync.swift</c> with bounded concurrency (max 4 transfers).
/// </summary>
public static class AttachmentFileSync
{
    public const int MaxConcurrentTransfers = 4;

    private static readonly HashSet<string> ReservedSidecarFileNames = new(StringComparer.OrdinalIgnoreCase)
    {
        "metadata.json",
        "item.json",
        "notes.md",
        ".ds_store",
    };

    public static async Task<AttachmentFileSyncReport> RunAsync(
        VaultDatabase db,
        IBlobStore blobStore,
        string cachePolicy = "on_demand",
        double maxCacheGb = 0,
        bool dryRun = false,
        CancellationToken ct = default)
    {
        var report = new AttachmentFileSyncReport();
        var changed = new HashSet<string>(StringComparer.Ordinal);
        var onDemand = string.Equals(cachePolicy, "on_demand", StringComparison.OrdinalIgnoreCase);
        var nowMs = VaultDatabase.NowMs();
        var nowSec = DateTimeOffset.UtcNow.ToUnixTimeSeconds();

        var rows = db.FetchAttachmentsForSync();

        // 1. Upload local dirty/unbacked attachments
        var uploadRows = rows
            .Where(r => IsSyncableFile(r) && IsLocallyPresentState(r.LocalState))
            .ToList();
        var uploadResults = await RunBoundedAsync(uploadRows, async (index, row) =>
        {
            try
            {
                return await UploadIfNeededAsync(row, index, db, blobStore, dryRun, nowMs, ct).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                return TransferItemResult.Failure(index, row.Key, "upload", PublicMessage(ex));
            }
        }, ct).ConfigureAwait(false);
        if (Merge(uploadResults, report, changed))
        {
            rows = db.FetchAttachmentsForSync();
        }

        // 2. Move remote blobs when remote_object_key != rel_path
        var moveRows = rows
            .Where(r => IsSyncableFile(r)
                && !Blank(r.RemoteObjectKey)
                && !string.Equals(r.RemoteObjectKey, r.RelPath, StringComparison.Ordinal)
                && (MatchesActiveBackend(r.RemoteBackend, blobStore.BackendKind)
                    || (!Blank(r.RemoteBackend) && !IsLocallyPresentState(r.LocalState))))
            .ToList();
        var moveResults = await RunBoundedAsync(moveRows, async (index, row) =>
        {
            try
            {
                return await MoveIfNeededAsync(row, index, db, blobStore, dryRun, nowMs, ct).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                return TransferItemResult.Failure(index, row.Key, "move", PublicMessage(ex));
            }
        }, ct).ConfigureAwait(false);
        if (Merge(moveResults, report, changed))
        {
            rows = db.FetchAttachmentsForSync();
        }

        // 3. Discover unlinked or other-backend remote blobs for missing local files
        var discoverRows = rows
            .Where(r => IsSyncableFile(r)
                && string.Equals(r.LocalState, "missing", StringComparison.Ordinal)
                && (!MatchesActiveBackend(r.RemoteBackend, blobStore.BackendKind) || Blank(r.RemoteObjectKey)))
            .ToList();
        var discoverResults = await RunBoundedAsync(discoverRows, async (index, row) =>
        {
            try
            {
                return await DiscoverIfNeededAsync(row, index, db, blobStore, dryRun, nowMs, ct).ConfigureAwait(false);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                return TransferItemResult.Failure(index, row.Key, "discover", PublicMessage(ex));
            }
        }, ct).ConfigureAwait(false);
        if (Merge(discoverResults, report, changed))
        {
            rows = db.FetchAttachmentsForSync();
        }

        // 4. Download missing remote blobs when cachePolicy != on_demand
        if (!onDemand)
        {
            var downloadRows = rows
                .Where(r => IsSyncableFile(r)
                    && string.Equals(r.LocalState, "missing", StringComparison.Ordinal)
                    && (!Blank(r.RemoteBackend) || !Blank(r.RemoteObjectKey)))
                .ToList();
            var downloadResults = await RunBoundedAsync(downloadRows, async (index, row) =>
            {
                try
                {
                    return await DownloadIfNeededAsync(row, index, db, blobStore, dryRun, nowSec, nowMs, ct).ConfigureAwait(false);
                }
                catch (Exception ex) when (ex is not OperationCanceledException)
                {
                    return TransferItemResult.Failure(index, row.Key, "download", PublicMessage(ex));
                }
            }, ct).ConfigureAwait(false);
            Merge(downloadResults, report, changed);
        }

        // 5. Evict clean cached files when on_demand and total exceeds maxCacheGb
        if (onDemand && maxCacheGb > 0)
        {
            try
            {
                EvictIfNeeded(db, blobStore.BackendKind, maxCacheGb, dryRun, nowMs, report);
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                report.Failed.Add(new AttachmentFileFailure("*", "evict", PublicMessage(ex)));
            }
        }

        // 6. Process pending remote blob deletions confirmed deleted locally
        await ProcessPendingDeletesAsync(db, blobStore, dryRun, report, ct).ConfigureAwait(false);

        report.ChangedAttachmentKeys = changed.OrderBy(k => k, StringComparer.Ordinal).ToList();
        return report;
    }

    /// <summary>
    /// Drains queued remote blob deletions for the active backend after verifying no live attachment references the key.
    /// </summary>
    public static async Task<int> ProcessPendingDeletesAsync(
        VaultDatabase db,
        IBlobStore blobStore,
        bool dryRun = false,
        AttachmentFileSyncReport? report = null,
        CancellationToken ct = default)
    {
        var pending = db.ListPendingBlobDeletes()
            .Where(p => string.IsNullOrEmpty(p.RemoteBackend)
                || MatchesActiveBackend(p.RemoteBackend, blobStore.BackendKind))
            .ToList();
        if (pending.Count == 0)
            return 0;

        var results = await RunBoundedAsync(pending, async (index, item) =>
        {
            try
            {
                // Guardrail: never delete a remote blob if any live attachment row still references it.
                if (db.HasAttachmentReferencingRemoteKey(item.RemoteObjectKey))
                {
                    if (!dryRun)
                        db.RemovePendingBlobDelete(item.Id);
                    return new TransferItemResult(index);
                }

                if (dryRun)
                    return new TransferItemResult(index) { Deleted = 1 };

                await blobStore.DeleteAsync(item.RemoteObjectKey, item.RemoteProviderId, ct).ConfigureAwait(false);
                db.RemovePendingBlobDelete(item.Id);
                return new TransferItemResult(index) { Deleted = 1, Mutated = true };
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                return TransferItemResult.Failure(index, item.AttachmentKey, "delete", PublicMessage(ex));
            }
        }, ct).ConfigureAwait(false);

        int deleted = 0;
        foreach (var r in results)
        {
            deleted += r.Deleted;
            if (report is not null)
            {
                report.Deleted += r.Deleted;
                report.Failed.AddRange(r.Failures);
            }
        }
        return deleted;
    }

    private static async Task<TransferItemResult> UploadIfNeededAsync(
        VaultDatabase.AttachmentSyncRecord row,
        int order,
        VaultDatabase db,
        IBlobStore blobStore,
        bool dryRun,
        long nowMs,
        CancellationToken ct)
    {
        if (!IsSyncableFile(row) || !IsLocallyPresentState(row.LocalState))
            return new TransferItemResult(order);

        BlobObjectKey.Validate(row.RelPath);
        var localPath = db.ResolveSafePath(row.RelPath);
        if (!File.Exists(localPath))
            return new TransferItemResult(order);

        var (sizeBytes, mtimeMs) = BlobFileHelper.GetFileMetadata(localPath);
        var backendMatches = MatchesActiveBackend(row.RemoteBackend, blobStore.BackendKind);
        var backendMissing = !backendMatches;
        var isDirtyState = string.Equals(row.LocalState, "dirty", StringComparison.Ordinal);

        if (!isDirtyState
            && !backendMissing
            && !Blank(row.Sha256)
            && row.SizeBytes == sizeBytes
            && row.LocalMtime == mtimeMs)
        {
            return new TransferItemResult(order);
        }

        var (digest, actualSize, actualMtime) = BlobFileHelper.ComputeFileDigestAndMetadata(localPath);
        var shaDiffers = !SameHash(row.Sha256, digest);
        if (!backendMissing && !shaDiffers)
        {
            if (!dryRun && (row.LocalMtime != actualMtime || row.SizeBytes != actualSize || isDirtyState))
            {
                db.UpdateAttachmentLocalMetadata(row.Key, actualSize, actualMtime);
            }
            return new TransferItemResult(order);
        }

        if (dryRun)
            return new TransferItemResult(order) { Uploaded = 1 };

        var descriptor = await blobStore.PutAsync(
            localPath,
            row.RelPath,
            DefaultContentType(row),
            digest,
            actualSize,
            ct).ConfigureAwait(false);

        var previousKey = row.RemoteObjectKey;
        var previousProviderId = row.RemoteProviderId;
        var persistedSize = descriptor.SizeBytes > 0 ? descriptor.SizeBytes : actualSize;
        db.MarkAttachmentUploaded(row.Key, blobStore.BackendKind, descriptor, digest, persistedSize, actualMtime, nowMs);

        var failures = new List<AttachmentFileFailure>();
        if (backendMatches
            && !Blank(previousKey)
            && !string.Equals(previousKey, row.RelPath, StringComparison.Ordinal)
            && !db.HasAttachmentReferencingRemoteKey(previousKey!))
        {
            try
            {
                if (await blobStore.StatAsync(previousKey!, previousProviderId, ct).ConfigureAwait(false) is not null)
                {
                    await blobStore.DeleteAsync(previousKey!, previousProviderId, ct).ConfigureAwait(false);
                }
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                failures.Add(new AttachmentFileFailure(row.Key, "upload", PublicMessage(ex)));
            }
        }

        return new TransferItemResult(order)
        {
            Uploaded = 1,
            Mutated = true,
            ChangedKey = shaDiffers ? row.Key : null,
            Failures = failures,
        };
    }

    private static async Task<TransferItemResult> MoveIfNeededAsync(
        VaultDatabase.AttachmentSyncRecord row,
        int order,
        VaultDatabase db,
        IBlobStore blobStore,
        bool dryRun,
        long nowMs,
        CancellationToken ct)
    {
        if (!IsSyncableFile(row)
            || Blank(row.RemoteObjectKey)
            || string.Equals(row.RemoteObjectKey, row.RelPath, StringComparison.Ordinal)
            || Blank(row.RemoteBackend))
        {
            return new TransferItemResult(order);
        }

        var remoteKey = row.RemoteObjectKey!;
        BlobObjectKey.Validate(remoteKey);
        BlobObjectKey.Validate(row.RelPath);

        var backendMatches = MatchesActiveBackend(row.RemoteBackend, blobStore.BackendKind);
        var providerId = backendMatches ? row.RemoteProviderId : null;

        var existing = await blobStore.StatAsync(remoteKey, providerId, ct).ConfigureAwait(false);
        if (existing is not null)
        {
            if (dryRun)
                return new TransferItemResult(order) { Moved = 1 };

            var descriptor = await blobStore.MoveAsync(remoteKey, providerId, row.RelPath, ct).ConfigureAwait(false);
            db.MarkAttachmentMoved(row.Key, blobStore.BackendKind, descriptor, nowMs);
            return new TransferItemResult(order) { Moved = 1, Mutated = true };
        }

        var localPath = db.ResolveSafePath(row.RelPath);
        if (!File.Exists(localPath))
            return new TransferItemResult(order);

        if (dryRun)
            return new TransferItemResult(order) { Uploaded = 1 };

        var (digest, actualSize, actualMtime) = BlobFileHelper.ComputeFileDigestAndMetadata(localPath);
        var uploaded = await blobStore.PutAsync(localPath, row.RelPath, DefaultContentType(row), digest, actualSize, ct).ConfigureAwait(false);
        var persistedSize = uploaded.SizeBytes > 0 ? uploaded.SizeBytes : actualSize;
        db.MarkAttachmentUploaded(row.Key, blobStore.BackendKind, uploaded, digest, persistedSize, actualMtime, nowMs);
        return new TransferItemResult(order)
        {
            Uploaded = 1,
            Mutated = true,
            ChangedKey = !SameHash(row.Sha256, digest) ? row.Key : null,
        };
    }

    internal static async Task<BlobDescriptor?> DiscoverRemoteDescriptorAsync(
        VaultDatabase.AttachmentSyncRecord row,
        IBlobStore blobStore,
        CancellationToken ct)
    {
        var candidates = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        void AppendCandidate(string candidate)
        {
            if (!string.IsNullOrWhiteSpace(candidate) && seen.Add(candidate))
                candidates.Add(candidate);
        }

        AppendCandidate(row.RelPath);

        var lastSlash = row.RelPath.LastIndexOf('/');
        var folder = lastSlash > 0 ? row.RelPath[..lastSlash] : "";
        var rawTitle = row.Title?.Trim();
        if (!string.IsNullOrEmpty(folder) && !string.IsNullOrEmpty(rawTitle))
        {
            var sanitized = SanitizeFileName(rawTitle);
            if (!string.IsNullOrEmpty(sanitized) && !ReservedSidecarFileNames.Contains(sanitized))
            {
                AppendCandidate($"{folder}/{sanitized}");
                if (IsPdf(row.ContentType, row.Filename) && !sanitized.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
                {
                    AppendCandidate($"{folder}/{sanitized}.pdf");
                }
            }
        }

        foreach (var candidate in candidates)
        {
            BlobObjectKey.Validate(candidate);
            var descriptor = await blobStore.StatAsync(candidate, null, ct).ConfigureAwait(false);
            if (descriptor is not null)
                return descriptor;
        }
        return null;
    }

    private static async Task<TransferItemResult> DiscoverIfNeededAsync(
        VaultDatabase.AttachmentSyncRecord row,
        int order,
        VaultDatabase db,
        IBlobStore blobStore,
        bool dryRun,
        long nowMs,
        CancellationToken ct)
    {
        if (!IsSyncableFile(row)
            || !string.Equals(row.LocalState, "missing", StringComparison.Ordinal)
            || (MatchesActiveBackend(row.RemoteBackend, blobStore.BackendKind) && !Blank(row.RemoteObjectKey)))
        {
            return new TransferItemResult(order);
        }

        var descriptor = await DiscoverRemoteDescriptorAsync(row, blobStore, ct).ConfigureAwait(false);
        if (descriptor is null)
            return new TransferItemResult(order);

        if (dryRun)
            return new TransferItemResult(order) { Discovered = 1 };

        db.MarkAttachmentDiscovered(row.Key, blobStore.BackendKind, descriptor, nowMs);
        return new TransferItemResult(order) { Discovered = 1, Mutated = true };
    }

    private static async Task<TransferItemResult> DownloadIfNeededAsync(
        VaultDatabase.AttachmentSyncRecord row,
        int order,
        VaultDatabase db,
        IBlobStore blobStore,
        bool dryRun,
        long nowSec,
        long nowMs,
        CancellationToken ct)
    {
        if (!IsSyncableFile(row)
            || !string.Equals(row.LocalState, "missing", StringComparison.Ordinal)
            || (Blank(row.RemoteBackend) && Blank(row.RemoteObjectKey)))
        {
            return new TransferItemResult(order);
        }

        var objectKey = Blank(row.RemoteObjectKey) ? row.RelPath : row.RemoteObjectKey!;
        BlobObjectKey.Validate(objectKey);

        if (dryRun)
            return new TransferItemResult(order) { Downloaded = 1 };

        var localPath = db.ResolveSafePath(row.RelPath);
        var providerId = MatchesActiveBackend(row.RemoteBackend, blobStore.BackendKind)
            ? row.RemoteProviderId
            : null;
        var descriptor = await blobStore.GetToFileAsync(
            objectKey,
            providerId,
            localPath,
            expectedSha256: row.Sha256,
            ct: ct).ConfigureAwait(false);

        var (sizeBytes, mtimeMs) = BlobFileHelper.GetFileMetadata(localPath);
        var sha = !Blank(descriptor.Sha256)
            ? descriptor.Sha256!
            : BlobFileHelper.ComputeFileDigestAndMetadata(localPath).Sha256;

        db.MarkAttachmentDownloaded(row.Key, blobStore.BackendKind, descriptor, sha, sizeBytes, mtimeMs, nowSec, nowMs);
        return new TransferItemResult(order)
        {
            Downloaded = 1,
            Mutated = true,
            ChangedKey = row.Key,
        };
    }

    internal static bool EvictIfNeeded(
        VaultDatabase db,
        string activeBackend,
        double maxCacheGb,
        bool dryRun,
        long nowMs,
        AttachmentFileSyncReport report,
        Action<string>? deleteFile = null)
    {
        var limit = Math.Max(0L, (long)Math.Round(maxCacheGb * 1_000_000_000.0));
        var rows = db.FetchAttachmentsForSync();
        long total = ComputeLocalBytes(rows, db);
        if (total <= limit)
            return false;

        var delete = deleteFile ?? File.Delete;
        var ordered = rows
            .OrderBy(r => r.LastAccessedAt.HasValue ? 1 : 0)
            .ThenBy(r => r.LastAccessedAt ?? long.MinValue)
            .ThenBy(r => r.Key, StringComparer.Ordinal);

        bool mutated = false;
        foreach (var victim in ordered)
        {
            if (total <= limit)
                break;
            if (!IsEvictionCandidate(victim, db, activeBackend))
                continue;

            try
            {
                var localPath = db.ResolveSafePath(victim.RelPath);
                long size = File.Exists(localPath)
                    ? new FileInfo(localPath).Length
                    : (victim.SizeBytes ?? 0);

                if (dryRun)
                {
                    report.Evicted++;
                    total -= size;
                    continue;
                }

                if (File.Exists(localPath))
                    delete(localPath);
                db.MarkAttachmentMissing(victim.Key, nowMs);
                report.Evicted++;
                total -= size;
                mutated = true;
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                report.Failed.Add(new AttachmentFileFailure(victim.Key, "evict", PublicMessage(ex)));
            }
        }
        return mutated;
    }

    private static long ComputeLocalBytes(List<VaultDatabase.AttachmentSyncRecord> rows, VaultDatabase db)
    {
        long total = 0;
        foreach (var row in rows)
        {
            if (!IsSyncableFile(row) || !IsLocallyPresentState(row.LocalState))
                continue;
            try
            {
                var path = db.ResolveSafePath(row.RelPath);
                if (File.Exists(path))
                    total += new FileInfo(path).Length;
            }
            catch { }
        }
        return total;
    }

    private static bool IsEvictionCandidate(
        VaultDatabase.AttachmentSyncRecord row,
        VaultDatabase db,
        string activeBackend)
    {
        if (!IsSyncableFile(row)) return false;
        if (!string.Equals(row.LocalState, "present", StringComparison.Ordinal)) return false;
        if (!MatchesActiveBackend(row.RemoteBackend, activeBackend) || Blank(row.RemoteObjectKey)) return false;
        if (Blank(row.Sha256)) return false;
        try
        {
            var path = db.ResolveSafePath(row.RelPath);
            if (!File.Exists(path)) return false;
            var (digest, _, _) = BlobFileHelper.ComputeFileDigestAndMetadata(path);
            return SameHash(row.Sha256, digest);
        }
        catch
        {
            return false;
        }
    }

    private sealed class TransferItemResult
    {
        public int Order { get; }
        public int Uploaded { get; set; }
        public int Downloaded { get; set; }
        public int Moved { get; set; }
        public int Discovered { get; set; }
        public int Deleted { get; set; }
        public bool Mutated { get; set; }
        public string? ChangedKey { get; set; }
        public List<AttachmentFileFailure> Failures { get; set; } = new();

        public TransferItemResult(int order) => Order = order;

        public static TransferItemResult Failure(int order, string key, string operation, string message) =>
            new(order) { Failures = new List<AttachmentFileFailure> { new(key, operation, message) } };
    }

    private static async Task<List<TransferItemResult>> RunBoundedAsync<T>(
        IReadOnlyList<T> items,
        Func<int, T, Task<TransferItemResult>> operation,
        CancellationToken ct)
    {
        if (items.Count == 0)
            return new List<TransferItemResult>();

        var limit = Math.Max(1, Math.Min(MaxConcurrentTransfers, items.Count));
        using var sem = new SemaphoreSlim(limit, limit);
        var tasks = new Task<TransferItemResult>[items.Count];

        for (int i = 0; i < items.Count; i++)
        {
            var index = i;
            var item = items[index];
            tasks[index] = Task.Run(async () =>
            {
                await sem.WaitAsync(ct).ConfigureAwait(false);
                try
                {
                    return await operation(index, item).ConfigureAwait(false);
                }
                finally
                {
                    sem.Release();
                }
            }, ct);
        }

        var results = await Task.WhenAll(tasks).ConfigureAwait(false);
        return results.OrderBy(r => r.Order).ToList();
    }

    private static bool Merge(List<TransferItemResult> results, AttachmentFileSyncReport report, HashSet<string> changed)
    {
        bool mutated = false;
        foreach (var r in results)
        {
            report.Uploaded += r.Uploaded;
            report.Downloaded += r.Downloaded;
            report.Moved += r.Moved;
            report.Discovered += r.Discovered;
            report.Deleted += r.Deleted;
            if (r.Mutated) mutated = true;
            if (!string.IsNullOrEmpty(r.ChangedKey)) changed.Add(r.ChangedKey);
            report.Failed.AddRange(r.Failures);
        }
        return mutated;
    }

    internal static bool IsSyncableFile(VaultDatabase.AttachmentSyncRecord row) =>
        !string.IsNullOrWhiteSpace(row.RelPath);

    private static bool IsLocallyPresentState(string? localState) =>
        localState is "present" or "dirty" or "local";

    private static bool Blank(string? value) => string.IsNullOrWhiteSpace(value);

    internal static bool MatchesActiveBackend(string? remoteBackend, string activeBackend) =>
        !Blank(remoteBackend)
        && !Blank(activeBackend)
        && string.Equals(remoteBackend!.Trim(), activeBackend.Trim(), StringComparison.OrdinalIgnoreCase);

    private static bool SameHash(string? lhs, string? rhs) =>
        !Blank(lhs) && !Blank(rhs) && string.Equals(lhs!.Trim(), rhs!.Trim(), StringComparison.OrdinalIgnoreCase);

    private static bool IsPdf(string contentType, string filename) =>
        string.Equals(contentType, "application/pdf", StringComparison.OrdinalIgnoreCase)
        || filename.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase);

    private static string DefaultContentType(VaultDatabase.AttachmentSyncRecord row)
    {
        if (!string.IsNullOrWhiteSpace(row.ContentType)) return row.ContentType;
        return IsPdf("", row.Filename) ? "application/pdf" : "application/octet-stream";
    }

    private static string SanitizeFileName(string name)
    {
        var invalid = Path.GetInvalidFileNameChars();
        var sb = new System.Text.StringBuilder(name.Length);
        foreach (var ch in name)
        {
            if (ch == '/' || ch == '\\' || ch == '\0' || Array.IndexOf(invalid, ch) >= 0)
                sb.Append('_');
            else
                sb.Append(ch);
        }
        return sb.ToString().Trim().Trim('.');
    }

    private static string PublicMessage(Exception ex)
    {
        var text = ex.Message;
        if (text.Contains("api-key", StringComparison.OrdinalIgnoreCase)
            || text.Contains("refresh_token", StringComparison.OrdinalIgnoreCase)
            || text.Contains("secretAccessKey", StringComparison.OrdinalIgnoreCase))
        {
            return "Attachment sync failed";
        }
        return text;
    }
}
