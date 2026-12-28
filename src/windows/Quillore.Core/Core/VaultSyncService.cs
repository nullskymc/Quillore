using System.Globalization;
using System.Text.Json.Serialization;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core.Search;

namespace Quillore.Windows.Core;

public sealed record VaultSyncOptions(
    bool MetaOnly = false,
    bool FilesOnly = false,
    bool Reindex = false,
    bool DryRun = false,
    string? ExplicitEndpoint = null,
    bool RunIndexing = false,
    bool RunAutoExportBib = true);

public sealed record VaultSyncProgress(
    string Phase,
    int Completed,
    int Total,
    string Message);

public sealed class VaultSyncResult
{
    [JsonPropertyName("ok")]
    public bool Ok { get; init; } = true;

    [JsonPropertyName("dry_run")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool DryRun { get; init; }

    [JsonPropertyName("vault_root")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? VaultRoot { get; init; }

    [JsonPropertyName("endpoint")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Endpoint { get; init; }

    [JsonPropertyName("auth_mode")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? AuthMode { get; init; }

    [JsonPropertyName("blob_backend")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? BlobBackend { get; init; }

    [JsonPropertyName("pulled")]
    public int Pulled { get; init; }

    [JsonPropertyName("pushed")]
    public int Pushed { get; init; }

    [JsonPropertyName("seq")]
    public long Seq { get; init; }

    [JsonPropertyName("files")]
    public AttachmentFileSyncReport? Files { get; init; }

    [JsonPropertyName("index")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IndexSummary? Index { get; init; }
}

/// <summary>
/// Shared sync orchestration service used by both the desktop WinUI <see cref="RpcDispatcher"/>
/// and the Windows <c>quillore</c> CLI so both entrypoints run the exact same pipeline:
/// metadata pull -> attachment file sync -> metadata push -> optional BibTeX auto-export -> optional incremental indexing.
/// </summary>
public static class VaultSyncService
{
    public const string S3Service = "com.nullskymc.quillore.s3";

    public static IBlobStore? TryResolveBlobStore(
        VaultDatabase db,
        ICredentialStore credentials,
        GoogleDriveClient google,
        S3BlobClient blobs)
    {
        var backend = db.GetSyncState("blob_backend", google.HasRefreshToken ? "gdrive" : "").Trim();
        if (string.IsNullOrEmpty(backend) || string.Equals(backend, "none", StringComparison.OrdinalIgnoreCase))
            return null;

        if (string.Equals(backend, "gdrive", StringComparison.OrdinalIgnoreCase))
        {
            return google.HasRefreshToken ? new GoogleDriveBlobStoreAdapter(google) : null;
        }

        if (string.Equals(backend, "local", StringComparison.OrdinalIgnoreCase))
        {
            var localRoot = LocalBlobSettings.GetPath(credentials, db.VaultRoot);
            return string.IsNullOrWhiteSpace(localRoot) ? null : new LocalBlobStoreAdapter(blobs, localRoot);
        }

        if (string.Equals(backend, "s3", StringComparison.OrdinalIgnoreCase))
        {
            var endpoint = credentials.Get(S3Service, "endpoint");
            var bucket = credentials.Get(S3Service, "bucket");
            var accessKey = credentials.Get(S3Service, "accessKeyId");
            var secretKey = credentials.Get(S3Service, "secretAccessKey");
            if (string.IsNullOrWhiteSpace(endpoint)
                || string.IsNullOrWhiteSpace(bucket)
                || string.IsNullOrWhiteSpace(accessKey)
                || string.IsNullOrWhiteSpace(secretKey))
            {
                return null;
            }
            var region = credentials.Get(S3Service, "region") ?? "auto";
            var keyPrefix = credentials.Get(S3Service, "keyPrefix") ?? "";
            return new S3BlobStoreAdapter(blobs, endpoint, region, bucket, accessKey, secretKey, keyPrefix);
        }

        return null;
    }

    public static IBlobStore ResolveBlobStoreOrThrow(
        VaultDatabase db,
        ICredentialStore credentials,
        GoogleDriveClient google,
        S3BlobClient blobs)
    {
        var backend = db.GetSyncState("blob_backend", google.HasRefreshToken ? "gdrive" : "").Trim();
        if (string.Equals(backend, "gdrive", StringComparison.OrdinalIgnoreCase))
            return new GoogleDriveBlobStoreAdapter(google);

        if (string.Equals(backend, "local", StringComparison.OrdinalIgnoreCase))
        {
            var localRoot = LocalBlobSettings.GetPath(credentials, db.VaultRoot);
            if (string.IsNullOrWhiteSpace(localRoot))
                throw new RpcException("Local blob directory is not configured.", "vault");
            return new LocalBlobStoreAdapter(blobs, localRoot);
        }

        if (string.Equals(backend, "s3", StringComparison.OrdinalIgnoreCase))
        {
            var endpoint = credentials.Get(S3Service, "endpoint") ?? throw new RpcException("S3 endpoint missing", "vault");
            var region = credentials.Get(S3Service, "region") ?? "auto";
            var bucket = credentials.Get(S3Service, "bucket") ?? throw new RpcException("S3 bucket missing", "vault");
            var accessKey = credentials.Get(S3Service, "accessKeyId") ?? throw new RpcException("S3 access key missing", "vault");
            var secretKey = credentials.Get(S3Service, "secretAccessKey") ?? throw new RpcException("S3 secret key missing", "vault");
            var keyPrefix = credentials.Get(S3Service, "keyPrefix") ?? "";
            return new S3BlobStoreAdapter(blobs, endpoint, region, bucket, accessKey, secretKey, keyPrefix);
        }

        throw new RpcException("No cloud storage backend configured for attachment downloads.", "vault");
    }

    public static async Task TryDrainPendingBlobDeletesAsync(
        VaultDatabase db,
        ICredentialStore credentials,
        GoogleDriveClient google,
        S3BlobClient blobs,
        CancellationToken ct = default)
    {
        try
        {
            var blobStore = TryResolveBlobStore(db, credentials, google, blobs);
            if (blobStore is not null)
            {
                await AttachmentFileSync.ProcessPendingDeletesAsync(db, blobStore, dryRun: false, report: null, ct: ct).ConfigureAwait(false);
            }
        }
        catch
        {
            // Keep pending_blob_deletes queued for retry on the next sync run.
        }
    }

    public static (Func<bool, Task<string>> provider, string mode) ResolveSyncTokenProvider(
        ICredentialStore credentials,
        GoogleDriveClient google,
        string endpoint,
        string? manualOverride = null)
    {
        var normalized = GoogleDriveClient.ValidateSyncEndpoint(endpoint);
        if (!string.IsNullOrWhiteSpace(manualOverride))
            return (_ => Task.FromResult(manualOverride.Trim()), "token");
        if (google.HasRefreshToken)
            return (force => google.ExchangeForSyncJwtAsync(normalized, force), "google");
        var saved = PostgresSyncSettings.GetStaticToken(credentials, normalized);
        if (!string.IsNullOrWhiteSpace(saved))
            return (_ => Task.FromResult(saved.Trim()), "token");
        throw new RpcException("Please sign in with Google under Account & Sync first.", "vault");
    }

    public static string? ResolveEndpoint(
        ICredentialStore credentials,
        VaultDatabase db,
        string? explicitEndpoint)
    {
        if (!string.IsNullOrWhiteSpace(explicitEndpoint))
        {
            return GoogleDriveClient.ValidateSyncEndpoint(explicitEndpoint);
        }
        return PostgresSyncSettings.ResolveEndpoint(credentials, db);
    }

    public static void RunAutoExportBibSafe(
        VaultDatabase db,
        AutoExportBibStore? autoExportBibStore = null,
        CancellationToken ct = default)
    {
        if (ct.IsCancellationRequested) return;

        var store = autoExportBibStore ?? new AutoExportBibStore();
        List<AutoExportBibRule> rules;
        try
        {
            rules = store.GetRules(db.VaultRoot);
        }
        catch
        {
            return;
        }

        foreach (var rule in rules)
        {
            if (ct.IsCancellationRequested) return;
            if (!rule.enabled || string.IsNullOrWhiteSpace(rule.outputPath)) continue;
            TryExportAutoExportBibRule(db, rule);
        }
    }

    public static void TryExportAutoExportBibRule(VaultDatabase db, AutoExportBibRule rule)
    {
        if (!AutoExportBibStore.TryValidateOutputPath(rule.outputPath, out var destPath, out _))
        {
            return;
        }

        string? tempPath = null;
        try
        {
            var rawCollection = rule.collectionKey?.Trim();
            var normalizedCollection = string.IsNullOrEmpty(rawCollection)
                || string.Equals(rawCollection, "all", StringComparison.OrdinalIgnoreCase)
                ? null
                : rawCollection;
            var entries = LibraryCliService.ExportBibTeX(db, normalizedCollection, null);
            var body = string.Join("\n", entries.Select(e => e.Bibtex));

            var dir = Path.GetDirectoryName(destPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            // Re-validate immediately before moving in case a symlink/reparse point appeared.
            if (!AutoExportBibStore.TryValidateOutputPath(destPath, out _, out _))
            {
                return;
            }

            var tempDir = string.IsNullOrEmpty(dir) ? "." : dir;
            tempPath = Path.Combine(tempDir, $".{Path.GetFileName(destPath)}.{Guid.NewGuid():N}.tmp");
            File.WriteAllText(tempPath, body);
            File.Move(tempPath, destPath, overwrite: true);
            tempPath = null;
        }
        catch
        {
            if (tempPath is not null)
            {
                try { File.Delete(tempPath); } catch { }
            }
        }
    }

    public static async Task<VaultSyncResult> RunAsync(
        VaultDatabase db,
        PostgresSyncClient pg,
        ICredentialStore credentials,
        GoogleDriveClient google,
        S3BlobClient blobs,
        VaultSyncOptions? options = null,
        OnnxSearchService? searchService = null,
        IBlobStore? blobStoreOverride = null,
        Action<VaultSyncProgress>? onProgress = null,
        CancellationToken ct = default,
        AutoExportBibStore? autoExportBibStore = null)
    {
        var opts = options ?? new VaultSyncOptions();
        if (opts.MetaOnly && opts.FilesOnly)
        {
            throw new ArgumentException("Cannot combine --meta-only and --files.");
        }

        string? url = null;
        if (!opts.FilesOnly)
        {
            url = ResolveEndpoint(credentials, db, opts.ExplicitEndpoint);
            if (string.IsNullOrWhiteSpace(url))
            {
                var pendingLegacy = PostgresSyncSettings.GetPendingLegacyEndpoint(credentials, db);
                var hint = !string.IsNullOrEmpty(pendingLegacy)
                    ? $" Vault contains an untrusted legacy sync endpoint ({pendingLegacy}); pass --endpoint <url> or adopt it in Account & Sync settings."
                    : " Configure it in Account & Sync settings or pass --endpoint <url>.";
                throw new RpcException($"PostgreSQL sync endpoint is not configured.{hint}", "vault");
            }
        }

        var blobStore = opts.MetaOnly
            ? null
            : (blobStoreOverride ?? TryResolveBlobStore(db, credentials, google, blobs));

        if (opts.FilesOnly && blobStore is null)
        {
            throw new RpcException("No cloud storage backend configured for attachment sync.", "vault");
        }

        var cachePolicy = FirstNonEmpty(db.GetSyncState("cache_policy"), "on_demand");
        var maxCacheGb = InvariantNumberFormat.ReadMaxCacheGb(db, normalizeLegacy: !opts.DryRun) ?? 0.0;

        if (opts.DryRun)
        {
            var savedStaticJwt = url is not null ? PostgresSyncSettings.GetStaticToken(credentials, url) : null;
            var authMode = google.HasRefreshToken
                ? "google"
                : (!string.IsNullOrWhiteSpace(savedStaticJwt) ? "token" : "none");

            AttachmentFileSyncReport? dryFiles = null;
            if (!opts.MetaOnly && blobStore is not null)
            {
                onProgress?.Invoke(new VaultSyncProgress("files", 0, 1, "planning attachment sync (dry-run)"));
                dryFiles = await AttachmentFileSync.RunAsync(
                    db,
                    blobStore,
                    cachePolicy,
                    maxCacheGb,
                    dryRun: true,
                    ct: ct).ConfigureAwait(false);
            }

            return new VaultSyncResult
            {
                Ok = true,
                DryRun = true,
                VaultRoot = db.VaultRoot,
                Endpoint = url,
                AuthMode = authMode,
                BlobBackend = blobStore?.BackendKind ?? "none",
                Pulled = 0,
                Pushed = 0,
                Seq = pg.ReadLastSeq(),
                Files = dryFiles,
            };
        }

        int pulled = 0;
        long pulledSeq = pg.ReadLastSeq();
        int pushed = 0;
        Func<bool, Task<string>>? provider = null;
        string? authModeUsed = null;

        if (!opts.FilesOnly)
        {
            (provider, authModeUsed) = ResolveSyncTokenProvider(credentials, google, url!);
            onProgress?.Invoke(new VaultSyncProgress("pull", 0, 1, $"pulling metadata from {url}"));
            (pulled, pulledSeq) = await pg.PullAsync(url!, provider, authModeUsed == "google", ct).ConfigureAwait(false);
            onProgress?.Invoke(new VaultSyncProgress("pull", 1, 1, $"pulled {pulled} changes (seq={pulledSeq})"));
        }

        AttachmentFileSyncReport? filesReport = null;
        if (!opts.MetaOnly && blobStore is not null)
        {
            onProgress?.Invoke(new VaultSyncProgress("files", 0, 1, $"syncing attachments ({blobStore.BackendKind})"));
            filesReport = await AttachmentFileSync.RunAsync(
                db,
                blobStore,
                cachePolicy,
                maxCacheGb,
                dryRun: false,
                ct: ct).ConfigureAwait(false);
            onProgress?.Invoke(new VaultSyncProgress(
                "files",
                1,
                1,
                $"uploaded={filesReport.Uploaded} downloaded={filesReport.Downloaded} moved={filesReport.Moved} deleted={filesReport.Deleted} failed={filesReport.Failed.Count}"));
        }

        if (!opts.FilesOnly)
        {
            onProgress?.Invoke(new VaultSyncProgress("push", 0, 1, "pushing local metadata changes"));
            pushed = await pg.PushAsync(url!, provider!, authModeUsed == "google", ct).ConfigureAwait(false);
            onProgress?.Invoke(new VaultSyncProgress("push", 1, 1, $"pushed {pushed} mutations"));
        }

        if (opts.RunAutoExportBib && !opts.FilesOnly && (pulled > 0 || pushed > 0))
        {
            RunAutoExportBibSafe(db, autoExportBibStore, ct);
        }

        IndexSummary? indexSummary = null;
        bool shouldIndex = opts.RunIndexing
            && searchService is not null
            && (!opts.MetaOnly || opts.Reindex);
        if (shouldIndex)
        {
            if (opts.Reindex || searchService!.GetModelStatus().installed)
            {
                onProgress?.Invoke(new VaultSyncProgress("index", 0, 1, "running incremental search indexing"));
                indexSummary = await searchService!.IndexLibraryAsync(
                    db,
                    rebuild: false,
                    onProgress: p =>
                    {
                        if (p.state == "indexing")
                        {
                            var done = p.indexed + p.skipped + p.failed;
                            onProgress?.Invoke(new VaultSyncProgress("index", done, p.total, p.currentTitle ?? ""));
                        }
                    },
                    ct: ct).ConfigureAwait(false);
                onProgress?.Invoke(new VaultSyncProgress(
                    "index",
                    1,
                    1,
                    $"indexed={indexSummary.indexed} skipped={indexSummary.skipped} failed={indexSummary.failed}"));
            }
            else
            {
                onProgress?.Invoke(new VaultSyncProgress("index", 0, 0, "skipped incremental indexing (ONNX model not installed)"));
            }
        }

        return new VaultSyncResult
        {
            Ok = true,
            Pulled = pulled,
            Pushed = pushed,
            Seq = Math.Max(pulledSeq, pg.ReadLastSeq()),
            Files = filesReport,
            Index = indexSummary,
        };
    }

    private static string FirstNonEmpty(string? value, string fallback) =>
        string.IsNullOrWhiteSpace(value) ? fallback : value.Trim();
}
