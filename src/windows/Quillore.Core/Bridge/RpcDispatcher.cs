using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;

namespace Quillore.Windows.Bridge;

public sealed record RpcErrorPayload(string message, string category);

public sealed record RpcResponsePayload(string id, bool ok, object? result, RpcErrorPayload? error);

public sealed record RpcReplyEnvelope(string kind, RpcResponsePayload response);

/// <summary>
/// Typed JSON-RPC dispatcher for the Windows WebView2 host, extracted into
/// <c>Quillore.Core</c> so all cross-platform RPC contracts can be verified by
/// automated tests without WinUI dependencies.
/// </summary>
public sealed class RpcDispatcher : IDisposable
{
    public const string DefaultPgSyncUrl = "https://quillore-sync.nullskymc.site";
    public const string PgService = "com.nullskymc.quillore.postgres-sync";
    public const string S3Service = "com.nullskymc.quillore.s3";

    private static readonly JsonElement EmptyObject = CreateEmptyObject();

    private readonly VaultSessionCoordinator _vault;
    private readonly ICredentialStore _credentials;
    private readonly S3BlobClient _blobs;
    private readonly OnnxSearchService _search;
    private readonly GoogleDriveClient _google;
    private readonly IRpcHostAdapter _host;
    private readonly HttpClient _http;
    private readonly bool _ownsHttpClient;
    private readonly WindowEventHub? _eventHub;
    private readonly long? _subscriberId;
    private readonly string _appHost;
    private readonly AutoExportBibStore _autoExportBibStore;
    private int _disposed;

    public RpcDispatcher(
        VaultSessionCoordinator vault,
        ICredentialStore credentials,
        S3BlobClient blobs,
        OnnxSearchService search,
        GoogleDriveClient google,
        IRpcHostAdapter host,
        HttpClient? httpClient = null,
        string appHost = WebViewOriginPolicy.DefaultAppHost,
        WindowEventHub? eventHub = null,
        long? subscriberId = null,
        string? userConfigPath = null)
    {
        _vault = vault;
        _credentials = credentials;
        _blobs = blobs;
        _search = search;
        _google = google;
        _host = host;
        var savedProxy = _credentials.Get(ProxySettings.Service, ProxySettings.Account);
        if (!string.IsNullOrWhiteSpace(savedProxy))
        {
            try { ProxySettings.Configure(savedProxy); } catch { ProxySettings.Configure(""); }
        }
        _ownsHttpClient = httpClient is null;
        _http = httpClient ?? ProxySettings.CreateHttpClient(TimeSpan.FromSeconds(30));
        _appHost = appHost;
        _eventHub = eventHub;
        _subscriberId = subscriberId;
        _autoExportBibStore = new AutoExportBibStore(userConfigPath);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        if (_ownsHttpClient)
        {
            _http.Dispose();
        }
    }

    /// <summary>
    /// Normalizes omitted, <c>Undefined</c>, or <c>Null</c> RPC params into an empty JSON object
    /// so handlers never crash with <see cref="InvalidOperationException"/> on <see cref="JsonElement.TryGetProperty"/>.
    /// </summary>
    public static JsonElement NormalizeParams(JsonElement? parameters)
    {
        if (!parameters.HasValue)
        {
            return EmptyObject;
        }

        var value = parameters.Value;
        return value.ValueKind switch
        {
            JsonValueKind.Undefined or JsonValueKind.Null => EmptyObject,
            JsonValueKind.Object => value,
            _ => throw new RpcException("RPC params must be a JSON object.", "invalidFormat"),
        };
    }

    /// <summary>
    /// Parses a raw WebMessage JSON string, normalizes <c>params</c>, dispatches the RPC method,
    /// and wraps the outcome into a JSON-RPC reply envelope.
    /// </summary>
    public async Task<RpcReplyEnvelope> HandleMessageAsync(string rawMessageJson, CancellationToken ct = default)
    {
        string id = "";
        try
        {
            string method;
            JsonElement? rawParams = null;
            using (var doc = JsonDocument.Parse(rawMessageJson))
            {
                var root = doc.RootElement;
                if (root.ValueKind != JsonValueKind.Object)
                {
                    throw new RpcException("RPC request must be a JSON object.", "invalidFormat");
                }
                id = root.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String
                    ? idEl.GetString() ?? ""
                    : "";
                if (!root.TryGetProperty("method", out var mEl) || mEl.ValueKind != JsonValueKind.String || string.IsNullOrWhiteSpace(mEl.GetString()))
                {
                    throw new RpcException("RPC method is required.", "invalidFormat");
                }
                method = mEl.GetString()!.Trim();
                if (root.TryGetProperty("params", out var pEl))
                {
                    rawParams = pEl.Clone();
                }
            }

            var result = await DispatchAsync(method, rawParams, ct).ConfigureAwait(false);
            return new RpcReplyEnvelope("reply", new RpcResponsePayload(id, true, result, null));
        }
        catch (RpcException ex)
        {
            return new RpcReplyEnvelope("reply", new RpcResponsePayload(id, false, null, new RpcErrorPayload(ex.Message, ex.Category)));
        }
        catch (CliErrorException ex)
        {
            var category = ex.ExitCode switch
            {
                2 => "invalidFormat",
                4 => "notFound",
                5 => "network",
                _ => "unexpected",
            };
            return new RpcReplyEnvelope("reply", new RpcResponsePayload(id, false, null, new RpcErrorPayload(ex.Message, category)));
        }
        catch (FileNotFoundException ex)
        {
            return new RpcReplyEnvelope("reply", new RpcResponsePayload(id, false, null, new RpcErrorPayload(ex.Message, "notFound")));
        }
        catch (ArgumentException ex)
        {
            return new RpcReplyEnvelope("reply", new RpcResponsePayload(id, false, null, new RpcErrorPayload(ex.Message, "invalidFormat")));
        }
        catch (Exception ex)
        {
            return new RpcReplyEnvelope("reply", new RpcResponsePayload(id, false, null, new RpcErrorPayload(ex.Message, "unexpected")));
        }
    }

    public async Task<object?> DispatchAsync(string method, JsonElement? parameters = null, CancellationToken ct = default)
    {
        var p = NormalizeParams(parameters);

        switch (method)
        {
            case "version":
                return new { version = "0.9.2-win" };

            case "ping":
                return new { pong = true };

            case "settings.get":
                return await RunWithVaultAsync(lease => (object)new
                {
                    appVersion = "0.9.2",
                    appBuild = "win",
                    vault = new
                    {
                        path = lease.Db.VaultRoot,
                        exists = Directory.Exists(lease.Db.VaultRoot),
                        isVault = File.Exists(lease.Db.DbPath),
                        cachePolicy = NullIfEmpty(lease.Db.GetSyncState("cache_policy", "on_demand")),
                        activeBlobBackend = NullIfEmpty(lease.Db.GetSyncState("blob_backend")),
                    },
                    autoExportBib = _autoExportBibStore.GetRules(lease.Db.VaultRoot),
                }).ConfigureAwait(false);

            case "settings.getLanguage":
                return await RunWithVaultAsync(lease => (object)new { language = lease.Db.GetSyncState("language", "zh-CN") }).ConfigureAwait(false);

            case "settings.setLanguage":
            {
                var lang = ReadOptionalString(p, "language") ?? "zh-CN";
                return await RunWithVaultAsync(lease =>
                {
                    lease.Db.SetSyncState("language", lang);
                    return (object)new { ok = true, language = lang };
                }).ConfigureAwait(false);
            }

            case "settings.chooseVault":
            {
                var folder = await _host.PickFolderAsync(ct).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(folder)) return new { cancelled = true };
                var dbPath = await SwitchVaultAsync(folder).ConfigureAwait(false);
                var isVault = await Task.Run(() => File.Exists(dbPath), ct).ConfigureAwait(false);
                return new { cancelled = false, path = folder, exists = true, isVault };
            }

            case "settings.chooseBlobDirectory":
            {
                var folder = await _host.PickFolderAsync(ct).ConfigureAwait(false);
                return string.IsNullOrWhiteSpace(folder) ? new { cancelled = true } : new { cancelled = false, path = folder };
            }

            case "settings.blobConfig":
                return await RunWithVaultAsync(lease => BuildBlobConfigReply(lease.Db)).ConfigureAwait(false);

            case "settings.saveBlobConfig":
                return await RunWithVaultAsync(lease =>
                {
                    if (p.TryGetProperty("activeBlobBackend", out var ab))
                    {
                        var val = ab.ValueKind == JsonValueKind.String ? ab.GetString() ?? "" : "";
                        lease.Db.SetSyncState("blob_backend", val == "none" ? "" : val);
                    }
                    if (p.TryGetProperty("cachePolicy", out var cp) && cp.ValueKind == JsonValueKind.String)
                        lease.Db.SetSyncState("cache_policy", cp.GetString() ?? "on_demand");
                    if (p.TryGetProperty("maxCacheGB", out var mc))
                        lease.Db.SetSyncState("max_cache_gb", mc.ValueKind == JsonValueKind.Number ? mc.GetDouble().ToString() : "");
                    if (p.TryGetProperty("localBlobPath", out var lp))
                    {
                        var rawPath = lp.ValueKind == JsonValueKind.String ? lp.GetString() : null;
                        LocalBlobSettings.SetPath(_credentials, lease.Db.VaultRoot, rawPath);
                    }
                    if (p.TryGetProperty("dismissLegacyLocalBlobPath", out var dismissLegacyLocal) && dismissLegacyLocal.ValueKind == JsonValueKind.True)
                    {
                        LocalBlobSettings.DismissLegacyPath(_credentials, lease.Db);
                    }
                    string? activeEndpoint = PostgresSyncSettings.ResolveEndpoint(_credentials, lease.Db);
                    if (p.TryGetProperty("postgresSyncURL", out var pgUrl))
                    {
                        var rawUrl = pgUrl.ValueKind == JsonValueKind.String ? pgUrl.GetString() : null;
                        activeEndpoint = PostgresSyncSettings.SetEndpoint(_credentials, rawUrl);
                    }
                    if (p.TryGetProperty("dismissLegacyPostgresSyncURL", out var dismissLegacy) && dismissLegacy.ValueKind == JsonValueKind.True)
                    {
                        PostgresSyncSettings.DismissLegacyEndpoint(_credentials, lease.Db);
                    }
                    if (p.TryGetProperty("postgresSyncToken", out var pgTok) && pgTok.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(pgTok.GetString()))
                    {
                        if (string.IsNullOrEmpty(activeEndpoint))
                            throw new RpcException("Configure a PostgreSQL sync endpoint before saving a static sync token.", "invalidFormat");
                        PostgresSyncSettings.SetStaticToken(_credentials, activeEndpoint, pgTok.GetString()!.Trim());
                    }
                    if (p.TryGetProperty("clearPostgresToken", out var clr) && clr.ValueKind == JsonValueKind.True)
                        PostgresSyncSettings.DeleteStaticToken(_credentials, activeEndpoint);
                    if (p.TryGetProperty("proxyURL", out var px))
                    {
                        var rawProxy = px.ValueKind == JsonValueKind.String ? px.GetString() : "";
                        var normalizedProxy = ProxySettings.Validate(rawProxy);
                        if (string.IsNullOrEmpty(normalizedProxy))
                            _credentials.Delete(ProxySettings.Service, ProxySettings.Account);
                        else
                            _credentials.Set(ProxySettings.Service, ProxySettings.Account, normalizedProxy);
                        ProxySettings.Configure(normalizedProxy);
                    }
                    return BuildBlobConfigReply(lease.Db);
                }).ConfigureAwait(false);

            case "settings.testPostgresSync":
                return await RunWithVaultAsync(async lease =>
                {
                    var explicitUrl = ReadOptionalString(p, "postgresSyncURL");
                    var url = explicitUrl ?? PostgresSyncSettings.ResolveEndpoint(_credentials, lease.Db);
                    if (string.IsNullOrWhiteSpace(url))
                        throw new RpcException("PostgreSQL sync endpoint is not configured. Configure it under Account & Sync settings first.", "vault");
                    url = GoogleDriveClient.ValidateSyncEndpoint(url);
                    var manualTok = ReadOptionalString(p, "postgresSyncToken");
                    var (provider, mode) = ResolveSyncTokenProvider(url, manualTok);
                    var el = await lease.Pg.StatusAsync(url, provider, mode == "google", lease.Token).ConfigureAwait(false);
                    return (object)new
                    {
                        ok = true,
                        schemaVersion = el.TryGetProperty("schemaVersion", out var sv) ? sv.GetInt32() : 2,
                        latestSeq = el.TryGetProperty("latestSeq", out var ls) ? ls.GetInt64() : 0,
                        serverTimeMs = el.TryGetProperty("serverTimeMs", out var st) ? st.GetInt64() : 0,
                        userId = el.TryGetProperty("userId", out var uid) && uid.ValueKind == JsonValueKind.String ? uid.GetString() : null,
                        authMode = mode,
                    };
                }).ConfigureAwait(false);

            case "settings.googleDriveStatus":
                return await Task.Run(async () =>
                {
                    if (_google.HasRefreshToken && string.IsNullOrEmpty(_credentials.Get(GoogleDriveClient.Service, "accountEmail")))
                        await _google.RefreshUserProfileAsync().ConfigureAwait(false);
                    return (object)_google.GetStatus();
                }, ct).ConfigureAwait(false);

            case "settings.saveGoogleDriveClient":
            {
                var clientId = RequireString(p, "clientId", "Client ID is required.");
                var clientSecret = ReadOptionalString(p, "clientSecret");
                return await Task.Run(() => (object)_google.SaveCustomClient(clientId, clientSecret), ct).ConfigureAwait(false);
            }

            case "settings.clearGoogleDriveClient":
                return await Task.Run(() => (object)_google.ClearCustomClient(), ct).ConfigureAwait(false);

            case "sync.googleDriveLogin":
            {
                var status = await _google.LoginAsync().ConfigureAwait(false);
                await RunWithVaultAsync(lease =>
                {
                    if (string.IsNullOrEmpty(PostgresSyncSettings.GetEndpoint(_credentials)))
                        PostgresSyncSettings.SetEndpoint(_credentials, DefaultPgSyncUrl);
                    if (string.IsNullOrEmpty(lease.Db.GetSyncState("blob_backend")))
                    {
                        lease.Db.SetSyncState("blob_backend", "gdrive");
                        lease.Db.SetSyncState("cache_policy", "on_demand");
                    }
                    return true;
                }).ConfigureAwait(false);
                return status;
            }

            case "sync.googleDriveCancel":
                _google.CancelLogin();
                return new { cancelled = true };

            case "sync.googleDriveLogout":
                return await Task.Run(() =>
                {
                    _google.Logout();
                    return (object)_google.GetStatus();
                }, ct).ConfigureAwait(false);

            case "sync.status":
                return await RunWithVaultAsync(lease =>
                {
                    var (state, lastSyncedAt, lastError) = lease.GetSyncStatusSnapshot();
                    return (object)new
                    {
                        state,
                        conflicts = lease.Db.ListConflicts().Count,
                        pending = lease.Db.CountPendingSyncChanges(),
                        localSeq = lease.Db.GetSyncState("pg_last_seq", "0"),
                        lastSyncedAt,
                        message = lastError,
                    };
                }).ConfigureAwait(false);

            case "sync.runNow":
                return await RunWithVaultAsync(async lease =>
                {
                    await lease.SyncGate.WaitAsync(lease.Token).ConfigureAwait(false);
                    try
                    {
                        lease.SetSyncStatus("syncing", preserveLastSyncedAt: true);
                        BroadcastEvent("sync.status", new
                        {
                            state = "syncing",
                            conflicts = lease.Db.ListConflicts().Count,
                            pending = lease.Db.CountPendingSyncChanges(),
                            localSeq = lease.Db.GetSyncState("pg_last_seq", "0"),
                        });
                        var url = PostgresSyncSettings.ResolveEndpoint(_credentials, lease.Db);
                        if (string.IsNullOrWhiteSpace(url))
                            throw new RpcException("PostgreSQL sync endpoint is not configured. Configure it under Account & Sync settings first.", "vault");
                        var (provider, mode) = ResolveSyncTokenProvider(url, null);
                        // 1. Metadata pull
                        var (pulled, pulledSeq) = await lease.Pg.PullAsync(url, provider, mode == "google", lease.Token).ConfigureAwait(false);

                        // 2. Attachment file sync (upload, move, discover, download, evict, remote delete cleanup)
                        AttachmentFileSyncReport? filesReport = null;
                        var blobStore = TryResolveBlobStore(lease.Db);
                        if (blobStore is not null)
                        {
                            var cachePolicy = FirstNonEmpty(lease.Db.GetSyncState("cache_policy"), "on_demand");
                            var maxCacheGb = double.TryParse(
                                lease.Db.GetSyncState("max_cache_gb"),
                                System.Globalization.NumberStyles.Float,
                                System.Globalization.CultureInfo.InvariantCulture,
                                out var parsedGb)
                                ? parsedGb
                                : 0.0;
                            filesReport = await AttachmentFileSync.RunAsync(
                                lease.Db,
                                blobStore,
                                cachePolicy,
                                maxCacheGb,
                                dryRun: false,
                                ct: lease.Token).ConfigureAwait(false);
                        }

                        // 3. Metadata push (includes newly uploaded remote_backend / remote_object_key / remote_provider_id)
                        var pushed = await lease.Pg.PushAsync(url, provider, mode == "google", lease.Token).ConfigureAwait(false);

                        var res = new
                        {
                            ok = true,
                            pulled,
                            pushed,
                            seq = Math.Max(pulledSeq, lease.Pg.ReadLastSeq()),
                            files = filesReport,
                        };
                        RunAutoExportBibSafe(lease.Db);
                        var syncedAt = VaultDatabase.NowMs();
                        lease.SetSyncStatus("idle", lastSyncedAt: syncedAt, lastError: null);
                        BroadcastEvent("sync.status", new
                        {
                            state = "idle",
                            conflicts = lease.Db.ListConflicts().Count,
                            pending = lease.Db.CountPendingSyncChanges(),
                            localSeq = lease.Db.GetSyncState("pg_last_seq", "0"),
                            lastSyncedAt = syncedAt,
                        });
                        NotifyVaultChanged(isExternal: true);
                        TriggerBackgroundIndexIfReady(null);
                        return (object)res;
                    }
                    catch (Exception ex)
                    {
                        lease.SetSyncStatus("error", lastError: ex.Message, preserveLastSyncedAt: true);
                        BroadcastEvent("sync.status", new
                        {
                            state = "error",
                            message = ex.Message,
                            conflicts = lease.Db.ListConflicts().Count,
                            pending = lease.Db.CountPendingSyncChanges(),
                            localSeq = lease.Db.GetSyncState("pg_last_seq", "0"),
                        });
                        throw;
                    }
                    finally
                    {
                        lease.SyncGate.Release();
                    }
                }).ConfigureAwait(false);

            case "sync.listConflicts":
                return await RunWithVaultAsync(lease => (object)new { conflicts = lease.Db.ListConflicts() }).ConfigureAwait(false);

            case "sync.resolveConflict":
            {
                var conflictId = RequireString(p, "id", "Missing conflict id.");
                var strategy = RequireString(p, "strategy", "Missing conflict resolution strategy.");
                var mergedContent = p.TryGetProperty("mergedContent", out var mc) && mc.ValueKind == JsonValueKind.String
                    ? mc.GetString()
                    : null;
                var resolved = await RunWithVaultAsync(lease =>
                {
                    lease.Db.ResolveConflict(conflictId, strategy, mergedContent);
                    RunAutoExportBibSafe(lease.Db);
                    return (object)new { id = conflictId, resolved = true };
                }).ConfigureAwait(false);
                NotifyVaultChanged(isExternal: true);
                return resolved;
            }

            case "onboarding.inspect":
                return await Task.Run(() =>
                {
                    var def = _host.GetDefaultVaultDir();
                    var empty = !Directory.Exists(def) || !Directory.EnumerateFileSystemEntries(def).Any();
                    long? free = TryGetFreeBytes(def);
                    return (object)new { defaultPath = def, locationEmpty = empty, freeBytes = free };
                }, ct).ConfigureAwait(false);

            case "onboarding.chooseLocation":
            {
                var folder = await _host.PickFolderAsync(ct).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(folder)) return new { cancelled = true };
                return await Task.Run(() =>
                {
                    var empty = !Directory.Exists(folder) || !Directory.EnumerateFileSystemEntries(folder).Any();
                    long? free = TryGetFreeBytes(folder);
                    return (object)new { cancelled = false, path = folder, empty, freeBytes = free };
                }, ct).ConfigureAwait(false);
            }

            case "onboarding.createEmpty":
            {
                var target = ReadOptionalString(p, "path") ?? _host.GetDefaultVaultDir();
                await SwitchVaultAsync(target).ConfigureAwait(false);
                return new { ok = true, path = target };
            }

            case "onboarding.openExisting":
            {
                var folder = await _host.PickFolderAsync(ct).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(folder)) return new { cancelled = true };
                var isVault = await Task.Run(() => File.Exists(Path.Combine(folder, ".quillore", "library.sqlite")), ct).ConfigureAwait(false);
                if (isVault) await SwitchVaultAsync(folder).ConfigureAwait(false);
                return new { cancelled = false, path = folder, exists = true, isVault };
            }

            case "library.snapshot":
                return await RunWithVaultAsync(lease => lease.Db.GetLibrarySnapshot()).ConfigureAwait(false);

            case "search.query":
            {
                var req = new SearchRequest(
                    Query: ReadOptionalString(p, "query") ?? "",
                    Mode: ReadOptionalString(p, "mode") ?? "hybrid",
                    Top: ReadOptionalInt(p, "top") ?? 20,
                    CollectionKey: ReadOptionalString(p, "collectionKey"),
                    Tag: ReadOptionalString(p, "tag"),
                    Year: ReadOptionalInt(p, "year"),
                    YearSpec: ReadOptionalString(p, "yearSpec"));
                return await RunWithVaultAsync(lease => _search.QueryAsync(lease.Db, req, lease.Token)).ConfigureAwait(false);
            }

            case "model.status":
                return await Task.Run(() => (object)_search.GetModelStatus(), ct).ConfigureAwait(false);

            case "model.install":
            {
                var customUrl = ReadOptionalString(p, "url");
                var skipVerify = ReadOptionalBool(p, "skipVerify") == true;
                var status = await _search.InstallModelAsync(
                    customUrl,
                    skipVerify,
                    (phase, done, total) => BroadcastEvent("model.progress", new { phase, bytesCompleted = done, totalBytes = total })).ConfigureAwait(false);
                TriggerBackgroundIndexIfReady(null);
                return status;
            }

            case "model.cancel":
                _search.CancelModelInstall();
                return new { cancelled = true };

            case "model.uninstall":
                return await Task.Run(() => _search.UninstallModelAsync(), ct).ConfigureAwait(false);

            case "search.indexStatus":
                return await RunWithVaultAsync(lease => (object)_search.GetIndexStatus(lease.Db)).ConfigureAwait(false);

            case "search.reindex":
            {
                var rebuild = ReadOptionalBool(p, "rebuild") == true;
                return await RunWithVaultAsync(lease => _search.IndexLibraryAsync(lease.Db, rebuild, EmitIndexProgress, lease.Token)).ConfigureAwait(false);
            }

            case "search.cancelIndex":
                _search.CancelIndexing();
                return new { cancelled = true };

            case "annotations.list":
            {
                var attachmentKey = RequireString(p, "attachmentKey", "Missing attachmentKey.");
                return await RunWithVaultAsync(lease => (object)new { annotations = lease.Db.ListAnnotations(attachmentKey) }).ConfigureAwait(false);
            }

            case "annotations.create":
            {
                var created = await RunWithVaultAsync(lease => lease.Db.CreateAnnotation(p)).ConfigureAwait(false);
                NotifyVaultChanged();
                return created;
            }

            case "annotations.update":
            {
                var updated = await RunWithVaultAsync(lease =>
                {
                    lease.Db.UpdateAnnotation(p);
                    return (object)new { ok = true };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return updated;
            }

            case "annotations.delete":
            {
                var key = RequireFirstString(p, "Missing annotation key.", "key", "annotationKey");
                var deleted = await RunWithVaultAsync(lease =>
                {
                    lease.Db.DeleteEntity("annotations", "annotation", key);
                    return (object)new { ok = true, key };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return deleted;
            }

            case "notes.get":
            {
                var noteKey = RequireFirstString(p, "Missing noteKey.", "noteKey", "key");
                return await RunWithVaultAsync(lease =>
                {
                    var note = lease.Db.GetNote(noteKey);
                    return note ?? throw new RpcException($"Note not found: {noteKey}", "notFound");
                }).ConfigureAwait(false);
            }

            case "notes.save":
            {
                var saved = await RunWithVaultAsync(lease => lease.Db.SaveNote(p)).ConfigureAwait(false);
                NotifyVaultChanged();
                return saved;
            }

            case "notes.delete":
            {
                var noteKey = RequireFirstString(p, "Missing noteKey.", "noteKey", "key");
                var deleted = await RunWithVaultAsync(lease =>
                {
                    var parentItemKey = lease.Db.GetNoteParentItemKey(noteKey);
                    lease.Db.DeleteEntity("notes", "note", noteKey);
                    var delta = !string.IsNullOrEmpty(parentItemKey) ? lease.Db.BuildItemUpsertDelta(parentItemKey) : null;
                    return (object)new { ok = true, noteKey, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return deleted;
            }

            case "collections.create":
            {
                var name = RequireString(p, "name", "Collection name is required.");
                var parentKey = ReadOptionalString(p, "parentKey");
                var created = await RunWithVaultAsync(lease =>
                {
                    var result = lease.Db.CreateCollection(name, parentKey);
                    RunAutoExportBibSafe(lease.Db);
                    return result;
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return created;
            }

            case "collections.rename":
            {
                var collectionKey = RequireFirstString(p, "Missing collectionKey.", "collectionKey", "key");
                var name = RequireString(p, "name", "Collection name is required.");
                var renamed = await RunWithVaultAsync(lease =>
                {
                    lease.Db.RenameCollection(collectionKey, name);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildCollectionUpsertDelta(collectionKey);
                    return (object)new { ok = true, key = collectionKey, collectionKey, name, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return renamed;
            }

            case "collections.delete":
            {
                var collectionKey = RequireFirstString(p, "Missing collectionKey.", "collectionKey", "key");
                var deleted = await RunWithVaultAsync(lease =>
                {
                    var childKeys = lease.Db.GetChildCollectionKeys(collectionKey);
                    lease.Db.DeleteEntity("collections", "collection", collectionKey);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildCollectionDeleteDelta(collectionKey, childKeys);
                    return (object)new { ok = true, collectionKey, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return deleted;
            }

            case "collections.setAutoExportBib":
                return await HandleSetAutoExportBibAsync(p, ct).ConfigureAwait(false);

            case "items.create":
            {
                var created = await RunWithVaultAsync(lease =>
                {
                    var result = lease.Db.CreateItem(p);
                    RunAutoExportBibSafe(lease.Db);
                    return result;
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return created;
            }

            case "items.update":
            {
                var updated = await RunWithVaultAsync(lease =>
                {
                    var itemKey = lease.Db.UpdateItem(p);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemUpsertDelta(itemKey);
                    return (object)new { ok = true, itemKey, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return updated;
            }

            case "items.updateState":
            {
                var updated = await RunWithVaultAsync(lease =>
                {
                    var itemKey = lease.Db.UpdateItemState(p);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemUpsertDelta(itemKey);
                    return (object)new { ok = true, itemKey, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return updated;
            }

            case "items.organize":
            {
                var itemKey = RequireFirstString(p, "Missing itemKey.", "itemKey", "key");
                var addCols = ReadStringList(p, "addCollections");
                var rmCols = ReadStringList(p, "removeCollections");
                var addTags = ReadStringList(p, "addTags");
                var rmTags = ReadStringList(p, "removeTags");
                var membership = await RunWithVaultAsync(lease =>
                {
                    lease.Db.OrganizeItems(new[] { itemKey }, addCols, rmCols, addTags, rmTags);
                    RunAutoExportBibSafe(lease.Db);
                    return lease.Db.GetItemMembership(itemKey);
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return membership;
            }

            case "items.batchOrganize":
            {
                var itemKeys = RequireItemKeys(p);
                var addCols = ReadStringList(p, "addCollections");
                var rmCols = ReadStringList(p, "removeCollections");
                var addTags = ReadStringList(p, "addTags");
                var rmTags = ReadStringList(p, "removeTags");
                var result = await RunWithVaultAsync(lease =>
                {
                    lease.Db.OrganizeItems(itemKeys, addCols, rmCols, addTags, rmTags);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemsUpsertDelta(itemKeys);
                    return (object)new { ok = true, itemKeys, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "items.trash":
            {
                var itemKeys = RequireItemKeys(p);
                var result = await RunWithVaultAsync(lease =>
                {
                    lease.Db.TrashItems(itemKeys);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemsUpsertDelta(itemKeys);
                    return (object)new { ok = true, itemKeys, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "items.restore":
            {
                var itemKeys = RequireItemKeys(p);
                var result = await RunWithVaultAsync(lease =>
                {
                    lease.Db.RestoreItems(itemKeys);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemsUpsertDelta(itemKeys);
                    return (object)new { ok = true, itemKeys, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "items.purge":
            {
                var itemKeys = RequireItemKeys(p);
                var result = await RunWithVaultAsync(async lease =>
                {
                    lease.Db.PurgeItems(itemKeys);
                    await TryDrainPendingBlobDeletesAsync(lease.Db, lease.Token).ConfigureAwait(false);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemsRemoveDelta(itemKeys);
                    return (object)new { ok = true, itemKeys, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "items.ingest":
                return await HandleIngestAsync(p, ct).ConfigureAwait(false);

            case "items.importPDF":
                return await HandleImportPdfAsync(p, ct).ConfigureAwait(false);

            case "items.refreshMetadata":
                return await HandleRefreshMetadataAsync(p, ct).ConfigureAwait(false);

            case "items.reveal":
                return await HandleRevealItemAsync(p).ConfigureAwait(false);

            case "tags.rename":
            {
                var from = RequireString(p, "from", "Source tag name is required.");
                var to = RequireString(p, "to", "Target tag name is required.");
                var result = await RunWithVaultAsync(lease =>
                {
                    var affectedKeys = lease.Db.GetItemKeysWithTag(from);
                    lease.Db.RenameTag(from, to);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemsUpsertDelta(affectedKeys);
                    return (object)new { ok = true, from, to, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "tags.delete":
            {
                var tag = RequireString(p, "tag", "Tag name is required.");
                var result = await RunWithVaultAsync(lease =>
                {
                    var affectedKeys = lease.Db.GetItemKeysWithTag(tag);
                    lease.Db.DeleteTag(tag);
                    RunAutoExportBibSafe(lease.Db);
                    var delta = lease.Db.BuildItemsUpsertDelta(affectedKeys);
                    return (object)new { ok = true, tag, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "attachments.materialize":
            {
                var key = RequireString(p, "attachmentKey", "Missing attachmentKey.");
                var localState = await RunWithVaultAsync(async lease =>
                {
                    using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, lease.Token);
                    return await EnsureAttachmentDownloadedAsync(lease.Db, key, linkedCts.Token).ConfigureAwait(false);
                }).ConfigureAwait(false);
                TriggerBackgroundIndexIfReady(key);
                NotifyVaultChanged();
                return new { attachmentKey = key, localState };
            }

            case "attachments.attachPDF":
            {
                var itemKey = RequireString(p, "itemKey", "Missing itemKey.");
                var picked = ReadOptionalString(p, "path") ?? await _host.PickPdfAsync(ct).ConfigureAwait(false);
                if (string.IsNullOrWhiteSpace(picked)) return new { cancelled = true };
                var (attKey, delta) = await RunWithVaultAsync(lease =>
                {
                    var key = lease.Db.ImportLocalPdf(itemKey, picked);
                    return (key, lease.Db.BuildItemUpsertDelta(itemKey));
                }).ConfigureAwait(false);
                TriggerBackgroundIndexIfReady(attKey);
                NotifyVaultChanged();
                return new { cancelled = false, attachmentKey = attKey, delta };
            }

            case "attachments.addFile":
            {
                var itemKey = RequireString(p, "itemKey", "Missing itemKey.");
                var paths = ReadStringList(p, "paths");
                if (paths.Count == 0)
                {
                    var single = ReadOptionalString(p, "path");
                    if (!string.IsNullOrWhiteSpace(single))
                    {
                        paths.Add(single);
                    }
                    else
                    {
                        var picked = await _host.PickFilesAsync(ct).ConfigureAwait(false);
                        paths.AddRange(picked.Where(s => !string.IsNullOrWhiteSpace(s)));
                    }
                }
                if (paths.Count == 0) return new { cancelled = true };

                var (keys, delta) = await RunWithVaultAsync(lease =>
                {
                    var added = new List<string>(paths.Count);
                    foreach (var path in paths)
                    {
                        added.Add(lease.Db.ImportLocalFile(itemKey, path));
                    }
                    return (added, lease.Db.BuildItemUpsertDelta(itemKey));
                }).ConfigureAwait(false);

                foreach (var attKey in keys) TriggerBackgroundIndexIfReady(attKey);
                NotifyVaultChanged();
                return new { cancelled = false, attachmentKey = keys[0], attachmentKeys = keys, delta };
            }

            case "attachments.addLink":
            {
                var itemKey = RequireString(p, "itemKey", "Missing itemKey.");
                var url = RequireString(p, "url", "URL is required.");
                var title = ReadOptionalString(p, "title");
                var (attKey, delta) = await RunWithVaultAsync(lease =>
                {
                    var key = lease.Db.AddLinkAttachment(itemKey, url, title);
                    return (key, lease.Db.BuildItemUpsertDelta(itemKey));
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return new { cancelled = false, attachmentKey = attKey, delta };
            }

            case "attachments.rename":
            {
                var attachmentKey = RequireString(p, "attachmentKey", "Missing attachmentKey.");
                var title = RequireString(p, "title", "Attachment title is required.");
                var result = await RunWithVaultAsync(lease =>
                {
                    var parentItemKey = lease.Db.GetAttachmentParentItemKey(attachmentKey);
                    lease.Db.RenameAttachment(attachmentKey, title);
                    var delta = !string.IsNullOrEmpty(parentItemKey) ? lease.Db.BuildItemUpsertDelta(parentItemKey) : null;
                    return (object)new { ok = true, attachmentKey, title, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "attachments.setPrimary":
            {
                var itemKey = RequireString(p, "itemKey", "Missing itemKey.");
                var attachmentKey = RequireString(p, "attachmentKey", "Missing attachmentKey.");
                var result = await RunWithVaultAsync(lease =>
                {
                    lease.Db.SetPrimaryAttachment(itemKey, attachmentKey);
                    var delta = lease.Db.BuildItemUpsertDelta(itemKey);
                    return (object)new { ok = true, itemKey, primaryAttachmentKey = attachmentKey, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "attachments.delete":
            {
                var attachmentKey = RequireString(p, "attachmentKey", "Missing attachmentKey.");
                var result = await RunWithVaultAsync(async lease =>
                {
                    var parentItemKey = lease.Db.GetAttachmentParentItemKey(attachmentKey);
                    lease.Db.DeleteAttachment(attachmentKey);
                    await TryDrainPendingBlobDeletesAsync(lease.Db, lease.Token).ConfigureAwait(false);
                    var delta = !string.IsNullOrEmpty(parentItemKey) ? lease.Db.BuildItemUpsertDelta(parentItemKey) : null;
                    return (object)new { ok = true, attachmentKey, delta };
                }).ConfigureAwait(false);
                NotifyVaultChanged();
                return result;
            }

            case "attachments.open":
                return await HandleOpenAttachmentAsync(p, ct).ConfigureAwait(false);

            case "attachments.reveal":
                return await HandleRevealAttachmentAsync(p).ConfigureAwait(false);

            case "attachments.setDropTarget":
            {
                var itemKey = ReadOptionalString(p, "itemKey");
                RpcDropTargetRect? rect = null;
                if (itemKey is not null && p.TryGetProperty("rect", out var rEl) && rEl.ValueKind == JsonValueKind.Object)
                {
                    var x = ReadOptionalDouble(rEl, "x");
                    var y = ReadOptionalDouble(rEl, "y");
                    var w = ReadOptionalDouble(rEl, "width");
                    var h = ReadOptionalDouble(rEl, "height");
                    if (x.HasValue && y.HasValue && w.HasValue && h.HasValue && w.Value > 0 && h.Value > 0)
                    {
                        rect = new RpcDropTargetRect(x.Value, y.Value, w.Value, h.Value);
                    }
                }
                _host.SetAttachmentDropTarget(rect is not null ? itemKey : null, rect);
                return new { ok = true };
            }

            case "window.openReader":
            {
                var itemKey = RequireString(p, "itemKey", "Missing itemKey.");
                var query = $"standalone=1&item={Uri.EscapeDataString(itemKey)}";
                var page = ReadOptionalInt(p, "page");
                if (page.HasValue) query += $"&page={page.Value}";
                var tab = ReadOptionalString(p, "tab");
                if (tab is not null) query += $"&tab={Uri.EscapeDataString(tab)}";
                var noteKey = ReadOptionalString(p, "noteKey");
                if (noteKey is not null) query += $"&note={Uri.EscapeDataString(noteKey)}";
                var annKey = ReadOptionalString(p, "annotationKey");
                if (annKey is not null) query += $"&annotation={Uri.EscapeDataString(annKey)}";

                _host.OpenReaderWindow(_vault.CurrentVaultRoot, query);
                return new { opened = true };
            }

            case "window.setTitle":
                _host.SetWindowTitle(ReadOptionalString(p, "title") ?? "Quillore");
                return new { ok = true };

            case "window.close":
                _host.CloseWindow();
                return new { ok = true };

            case "system.openExternal":
            {
                var target = RequireString(p, "url", "URL is required.");
                if (WebViewOriginPolicy.TryGetExternalBrowserUri(target, out var uri, _appHost) && uri is not null)
                {
                    _host.OpenExternalUri(uri);
                }
                return new { ok = true };
            }

            case "system.showContextMenu":
            {
                var x = ReadOptionalDouble(p, "x") ?? 0;
                var y = ReadOptionalDouble(p, "y") ?? 0;
                var items = ParseContextMenuItems(p);
                var selectedId = await _host.ShowContextMenuAsync(x, y, items, ct).ConfigureAwait(false);
                return new { selectedId };
            }

            case "cli.status":
                return await Task.Run(() => (object)CliPathInstaller.GetStatus(), ct).ConfigureAwait(false);

            case "cli.install":
            {
                var force = ReadOptionalBool(p, "force") == true;
                return await Task.Run(() => (object)CliPathInstaller.Install(force), ct).ConfigureAwait(false);
            }

            case "cli.uninstall":
                return await Task.Run(() => (object)CliPathInstaller.Uninstall(), ct).ConfigureAwait(false);

            default:
                throw new NotSupportedException($"Method not implemented on Windows: {method}");
        }
    }

    private async Task<object> HandleSetAutoExportBibAsync(JsonElement p, CancellationToken ct)
    {
        var collectionKey = RequireFirstString(p, "Missing collectionKey.", "collectionKey", "key");
        var enabled = ReadOptionalBool(p, "enabled") ?? true;
        var chooseFile = ReadOptionalBool(p, "chooseFile") == true;
        var outputPath = ReadOptionalString(p, "outputPath");

        if (enabled && string.IsNullOrWhiteSpace(outputPath) && chooseFile)
        {
            outputPath = await _host.PickSaveBibFileAsync("refs.bib", ct).ConfigureAwait(false);
            if (string.IsNullOrWhiteSpace(outputPath))
            {
                return new { cancelled = true };
            }
        }

        string? validatedOutputPath = null;
        if (enabled)
        {
            validatedOutputPath = AutoExportBibStore.ValidateOutputPath(outputPath);
        }

        var result = await RunWithVaultAsync(lease =>
        {
            var (rule, rules) = _autoExportBibStore.SetRule(lease.Db.VaultRoot, collectionKey, validatedOutputPath, enabled);
            if (rule is not null)
            {
                TryExportAutoExportBibRule(lease.Db, rule);
            }
            return (object)new { cancelled = false, rule, rules };
        }).ConfigureAwait(false);
        NotifyVaultChanged();
        return result;
    }

    private void RunAutoExportBibSafe(VaultDatabase db)
    {
        List<AutoExportBibRule> rules;
        try
        {
            rules = _autoExportBibStore.GetRules(db.VaultRoot);
        }
        catch
        {
            return;
        }

        foreach (var rule in rules)
        {
            if (!rule.enabled || string.IsNullOrWhiteSpace(rule.outputPath)) continue;
            TryExportAutoExportBibRule(db, rule);
        }
    }

    private static void TryExportAutoExportBibRule(VaultDatabase db, AutoExportBibRule rule)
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

    private async Task<object> HandleIngestAsync(JsonElement p, CancellationToken ct)
    {
        var source = RequireString(p, "source", "Ingest source is required.");
        var collectionKeys = ReadStringList(p, "collectionKeys");
        var tags = ReadStringList(p, "tags");

        var result = await RunWithVaultAsync(async lease =>
        {
            using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, lease.Token);
            var rawResult = await LibraryCliService.IngestAsync(
                lease.Db,
                source,
                collectionKeys,
                tags,
                offline: false,
                dryRun: false,
                http: _http,
                ct: linkedCts.Token).ConfigureAwait(false);

            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(rawResult));
            var root = doc.RootElement;
            var itemKey = ReadOptionalString(root, "item_key") ?? ReadOptionalString(root, "itemKey") ?? "";
            var title = ReadOptionalString(root, "title");
            if (string.IsNullOrEmpty(title) && !string.IsNullOrEmpty(itemKey))
            {
                title = lease.Db.GetItemRefreshSnapshot(itemKey)?.Title ?? source;
            }
            var duplicate = ReadOptionalBool(root, "deduplicated") == true || ReadOptionalBool(root, "duplicate") == true;
            var attKey = ReadOptionalString(root, "attachment_key");
            if (!string.IsNullOrEmpty(attKey))
            {
                TriggerBackgroundIndexIfReady(attKey);
            }
            RunAutoExportBibSafe(lease.Db);
            var delta = !string.IsNullOrEmpty(itemKey) ? lease.Db.BuildItemUpsertDelta(itemKey) : null;
            return (object)new { itemKey, title = title ?? source, duplicate, delta };
        }).ConfigureAwait(false);
        NotifyVaultChanged();
        return result;
    }

    private async Task<object> HandleImportPdfAsync(JsonElement p, CancellationToken ct)
    {
        var collectionKeys = ReadStringList(p, "collectionKeys");
        var tags = ReadStringList(p, "tags");
        var picked = ReadOptionalString(p, "path") ?? await _host.PickPdfAsync(ct).ConfigureAwait(false);
        if (string.IsNullOrWhiteSpace(picked))
        {
            return new { cancelled = true };
        }
        if (!File.Exists(picked))
        {
            throw new RpcException($"PDF file not found: {picked}", "notFound");
        }

        var result = await RunWithVaultAsync(lease =>
        {
            var title = Path.GetFileNameWithoutExtension(picked).Replace('_', ' ').Trim();
            if (string.IsNullOrEmpty(title)) title = "PDF";
            var created = LibraryCliService.CreateItemFull(
                lease.Db,
                title,
                "journalArticle",
                new List<string>(),
                null,
                null,
                null,
                null,
                null,
                null,
                null,
                collectionKeys,
                tags);
            var attKey = lease.Db.ImportLocalPdf(created.item_key, Path.GetFullPath(picked));
            TriggerBackgroundIndexIfReady(attKey);
            RunAutoExportBibSafe(lease.Db);
            var delta = lease.Db.BuildItemUpsertDelta(created.item_key);
            return (object)new
            {
                cancelled = false,
                itemKey = created.item_key,
                attachmentKey = attKey,
                title,
                duplicate = false,
                delta,
            };
        }).ConfigureAwait(false);
        NotifyVaultChanged();
        return result;
    }

    private async Task<object> HandleRefreshMetadataAsync(JsonElement p, CancellationToken ct)
    {
        var itemKey = RequireFirstString(p, "Missing itemKey.", "itemKey", "key");
        var apply = ReadOptionalBool(p, "apply") == true;

        var snapshot = await RunWithVaultAsync(lease => lease.Db.GetItemRefreshSnapshot(itemKey)).ConfigureAwait(false)
            ?? throw new RpcException($"Item not found: {itemKey}", "notFound");

        LibraryCliService.RemoteMeta? fetched = null;
        string source = "";

        if (!string.IsNullOrWhiteSpace(snapshot.Doi))
        {
            var doi = LibraryCliService.NormalizeDoi(snapshot.Doi);
            if (!string.IsNullOrWhiteSpace(doi))
            {
                fetched = await LibraryCliService.FetchCrossrefMetadataAsync(_http, doi, ct).ConfigureAwait(false);
                source = "Crossref";
            }
        }
        else if (!string.IsNullOrWhiteSpace(snapshot.ArxivId))
        {
            var arxiv = LibraryCliService.NormalizeArxivId(snapshot.ArxivId);
            if (!string.IsNullOrWhiteSpace(arxiv))
            {
                fetched = await LibraryCliService.FetchArxivMetadataAsync(_http, arxiv, ct).ConfigureAwait(false);
                source = "arXiv";
            }
        }

        if (fetched is null)
        {
            return new { source = "", changes = Array.Empty<object>(), applied = false };
        }

        var changes = new List<object>();
        void Diff(string field, string? current, string? proposed)
        {
            var cur = (current ?? "").Trim();
            var prop = (proposed ?? "").Trim();
            if (!string.IsNullOrEmpty(prop) && !string.Equals(cur, prop, StringComparison.Ordinal))
            {
                changes.Add(new { field, current = cur, proposed = prop });
            }
        }

        Diff("title", snapshot.Title, fetched.Title);
        Diff("venue", snapshot.Venue, fetched.Venue);
        Diff("year", snapshot.Year?.ToString(), fetched.Year?.ToString());
        Diff("url", snapshot.Url, fetched.Url);
        Diff("abstract", snapshot.Abstract, fetched.Abstract);
        if (fetched.Authors.Count > 0)
        {
            Diff("authors", string.Join(", ", snapshot.Authors), string.Join(", ", fetched.Authors));
        }

        bool applied = false;
        object? delta = null;
        if (apply && changes.Count > 0)
        {
            var patchObj = new Dictionary<string, object?> { ["itemKey"] = itemKey };
            if (!string.IsNullOrWhiteSpace(fetched.Title)) patchObj["title"] = fetched.Title;
            if (!string.IsNullOrWhiteSpace(fetched.Venue)) patchObj["venue"] = fetched.Venue;
            if (fetched.Year.HasValue) patchObj["year"] = fetched.Year.Value;
            if (!string.IsNullOrWhiteSpace(fetched.Url)) patchObj["url"] = fetched.Url;
            if (!string.IsNullOrWhiteSpace(fetched.Abstract)) patchObj["abstract"] = fetched.Abstract;
            if (fetched.Authors.Count > 0) patchObj["authors"] = fetched.Authors;
            using var patchDoc = JsonDocument.Parse(JsonSerializer.Serialize(patchObj));
            var patchEl = patchDoc.RootElement.Clone();
            delta = await RunWithVaultAsync(lease =>
            {
                lease.Db.UpdateItem(patchEl);
                RunAutoExportBibSafe(lease.Db);
                return lease.Db.BuildItemUpsertDelta(itemKey);
            }).ConfigureAwait(false);
            applied = true;
            NotifyVaultChanged();
        }

        return applied
            ? (object)new { source, changes, applied, delta }
            : new { source, changes, applied };
    }

    private async Task<object> HandleRevealItemAsync(JsonElement p)
    {
        var itemKey = ReadOptionalString(p, "itemKey");
        var relPath = ReadOptionalString(p, "relPath");

        if (string.IsNullOrEmpty(itemKey) && string.IsNullOrEmpty(relPath))
        {
            throw new RpcException("Missing itemKey.", "invalidFormat");
        }

        var revealed = await RunWithVaultAsync(lease =>
        {
            string? targetRel = relPath;
            if (!string.IsNullOrEmpty(itemKey))
            {
                var primaryAttKey = lease.Db.GetPrimaryAttachmentKey(itemKey);
                if (!string.IsNullOrEmpty(primaryAttKey))
                {
                    var attRel = lease.Db.GetAttachmentRelPath(primaryAttKey);
                    if (!string.IsNullOrEmpty(attRel))
                    {
                        var attFull = lease.Db.ResolveSafePath(attRel);
                        if (File.Exists(attFull))
                        {
                            return _host.RevealInFileManager(attFull);
                        }
                    }
                }
                targetRel = lease.Db.GetItemFolderRelPath(itemKey)
                    ?? throw new RpcException($"Item not found: {itemKey}", "notFound");
            }

            var full = lease.Db.ResolveSafePath(targetRel!);
            if (!File.Exists(full) && !Directory.Exists(full))
            {
                Directory.CreateDirectory(full);
            }
            return _host.RevealInFileManager(full);
        }).ConfigureAwait(false);

        return new { ok = true, revealed };
    }

    private async Task<object> HandleOpenAttachmentAsync(JsonElement p, CancellationToken ct)
    {
        var attachmentKey = RequireString(p, "attachmentKey", "Missing attachmentKey.");
        var target = await RunWithVaultAsync(lease => lease.Db.GetAttachmentTarget(attachmentKey)).ConfigureAwait(false)
            ?? throw new RpcException($"Attachment not found: {attachmentKey}", "notFound");

        if (string.Equals(target.LinkMode, "linked_url", StringComparison.OrdinalIgnoreCase))
        {
            if (!WebViewOriginPolicy.TryGetExternalBrowserUri(target.Url, out var uri, _appHost) || uri is null)
            {
                throw new RpcException("Attachment URL is invalid; only http:// and https:// links are allowed.", "invalidFormat");
            }
            var openedUrl = _host.OpenExternalUri(uri);
            return new { opened = openedUrl, kind = "url" };
        }

        if (string.IsNullOrWhiteSpace(target.RelPath))
        {
            throw new RpcException("Attachment has no local file path.", "notFound");
        }

        var fullPath = await RunWithVaultAsync(async lease =>
        {
            var resolved = lease.Db.ResolveSafePath(target.RelPath);
            if (!File.Exists(resolved))
            {
                using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, lease.Token);
                await EnsureAttachmentDownloadedAsync(lease.Db, attachmentKey, linkedCts.Token).ConfigureAwait(false);
            }
            if (!File.Exists(resolved))
            {
                throw new RpcException($"Attachment file not found: {attachmentKey}", "notFound");
            }
            return resolved;
        }).ConfigureAwait(false);

        if (SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(fullPath))
        {
            var revealed = _host.RevealInFileManager(fullPath);
            return new { opened = false, revealed, kind = "file" };
        }

        var openedFile = _host.OpenLocalFile(fullPath);
        return new { opened = openedFile, kind = "file" };
    }

    private async Task<object> HandleRevealAttachmentAsync(JsonElement p)
    {
        var attachmentKey = RequireString(p, "attachmentKey", "Missing attachmentKey.");
        var target = await RunWithVaultAsync(lease => lease.Db.GetAttachmentTarget(attachmentKey)).ConfigureAwait(false)
            ?? throw new RpcException($"Attachment not found: {attachmentKey}", "notFound");

        if (string.Equals(target.LinkMode, "linked_url", StringComparison.OrdinalIgnoreCase))
        {
            throw new RpcException("Web link attachments do not have a local file to reveal.", "invalidFormat");
        }

        if (string.IsNullOrWhiteSpace(target.RelPath))
        {
            throw new RpcException("Attachment has no local file path.", "notFound");
        }

        var revealed = await RunWithVaultAsync(lease =>
        {
            var full = lease.Db.ResolveSafePath(target.RelPath);
            if (!File.Exists(full))
            {
                throw new RpcException("Local attachment file does not exist or has not been downloaded yet.", "notFound");
            }
            return _host.RevealInFileManager(full);
        }).ConfigureAwait(false);

        return new { revealed, ok = true };
    }

    private async Task<string> EnsureAttachmentDownloadedAsync(VaultDatabase db, string attachmentKey, CancellationToken ct = default)
    {
        var (rel, remoteKey, providerId, expectedSha256) = db.GetAttachmentBlobInfo(attachmentKey);
        if (string.IsNullOrEmpty(rel)) throw new RpcException($"Attachment not found: {attachmentKey}", "notFound");
        var localPath = db.ResolveSafePath(rel);
        if (File.Exists(localPath))
        {
            var currentState = db.GetAttachmentLocalState(attachmentKey);
            var targetState = string.Equals(currentState, "dirty", StringComparison.Ordinal) ? "dirty" : "present";
            db.MarkAttachmentLocal(attachmentKey, targetState);
            return targetState;
        }

        var blobStore = ResolveBlobStoreOrThrow(db);
        var objectKey = !string.IsNullOrWhiteSpace(remoteKey) ? remoteKey : rel;
        BlobObjectKey.Validate(objectKey);

        BlobDescriptor descriptor;
        try
        {
            descriptor = await blobStore.GetToFileAsync(
                objectKey,
                providerId,
                localPath,
                expectedSha256: expectedSha256,
                ct: ct).ConfigureAwait(false);
        }
        catch (InvalidDataException ex)
        {
            throw new RpcException(ex.Message, "integrity");
        }

        var (sizeBytes, mtimeMs) = BlobFileHelper.GetFileMetadata(localPath);
        var sha = !string.IsNullOrWhiteSpace(descriptor.Sha256)
            ? descriptor.Sha256!
            : BlobFileHelper.ComputeFileDigestAndMetadata(localPath).Sha256;
        db.MarkAttachmentDownloaded(
            attachmentKey,
            blobStore.BackendKind,
            descriptor,
            sha,
            sizeBytes,
            mtimeMs,
            DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            VaultDatabase.NowMs());
        return "present";
    }

    private IBlobStore? TryResolveBlobStore(VaultDatabase db)
    {
        var backend = db.GetSyncState("blob_backend", _google.HasRefreshToken ? "gdrive" : "").Trim();
        if (string.IsNullOrEmpty(backend) || string.Equals(backend, "none", StringComparison.OrdinalIgnoreCase))
            return null;

        if (string.Equals(backend, "gdrive", StringComparison.OrdinalIgnoreCase))
        {
            return _google.HasRefreshToken ? new GoogleDriveBlobStoreAdapter(_google) : null;
        }

        if (string.Equals(backend, "local", StringComparison.OrdinalIgnoreCase))
        {
            var localRoot = LocalBlobSettings.GetPath(_credentials, db.VaultRoot);
            return string.IsNullOrWhiteSpace(localRoot) ? null : new LocalBlobStoreAdapter(_blobs, localRoot);
        }

        if (string.Equals(backend, "s3", StringComparison.OrdinalIgnoreCase))
        {
            var endpoint = _credentials.Get(S3Service, "endpoint");
            var bucket = _credentials.Get(S3Service, "bucket");
            var accessKey = _credentials.Get(S3Service, "accessKeyId");
            var secretKey = _credentials.Get(S3Service, "secretAccessKey");
            if (string.IsNullOrWhiteSpace(endpoint)
                || string.IsNullOrWhiteSpace(bucket)
                || string.IsNullOrWhiteSpace(accessKey)
                || string.IsNullOrWhiteSpace(secretKey))
            {
                return null;
            }
            var region = _credentials.Get(S3Service, "region") ?? "auto";
            var keyPrefix = _credentials.Get(S3Service, "keyPrefix") ?? "";
            return new S3BlobStoreAdapter(_blobs, endpoint, region, bucket, accessKey, secretKey, keyPrefix);
        }

        return null;
    }

    private IBlobStore ResolveBlobStoreOrThrow(VaultDatabase db)
    {
        var backend = db.GetSyncState("blob_backend", _google.HasRefreshToken ? "gdrive" : "").Trim();
        if (string.Equals(backend, "gdrive", StringComparison.OrdinalIgnoreCase))
            return new GoogleDriveBlobStoreAdapter(_google);

        if (string.Equals(backend, "local", StringComparison.OrdinalIgnoreCase))
        {
            var localRoot = LocalBlobSettings.GetPath(_credentials, db.VaultRoot);
            if (string.IsNullOrWhiteSpace(localRoot))
                throw new RpcException("Local blob directory is not configured.", "vault");
            return new LocalBlobStoreAdapter(_blobs, localRoot);
        }

        if (string.Equals(backend, "s3", StringComparison.OrdinalIgnoreCase))
        {
            var endpoint = _credentials.Get(S3Service, "endpoint") ?? throw new RpcException("S3 endpoint missing", "vault");
            var region = _credentials.Get(S3Service, "region") ?? "auto";
            var bucket = _credentials.Get(S3Service, "bucket") ?? throw new RpcException("S3 bucket missing", "vault");
            var accessKey = _credentials.Get(S3Service, "accessKeyId") ?? throw new RpcException("S3 access key missing", "vault");
            var secretKey = _credentials.Get(S3Service, "secretAccessKey") ?? throw new RpcException("S3 secret key missing", "vault");
            var keyPrefix = _credentials.Get(S3Service, "keyPrefix") ?? "";
            return new S3BlobStoreAdapter(_blobs, endpoint, region, bucket, accessKey, secretKey, keyPrefix);
        }

        throw new RpcException("No cloud storage backend configured for attachment downloads.", "vault");
    }

    private async Task TryDrainPendingBlobDeletesAsync(VaultDatabase db, CancellationToken ct)
    {
        try
        {
            var blobStore = TryResolveBlobStore(db);
            if (blobStore is not null)
            {
                await AttachmentFileSync.ProcessPendingDeletesAsync(db, blobStore, dryRun: false, report: null, ct: ct).ConfigureAwait(false);
            }
        }
        catch
        {
            // Keep pending_blob_deletes queued for retry on the next sync.runNow.
        }
    }

    private object BuildBlobConfigReply(VaultDatabase db)
    {
        var endpoint = PostgresSyncSettings.ResolveEndpoint(_credentials, db);
        var pendingLegacy = PostgresSyncSettings.GetPendingLegacyEndpoint(_credentials, db);
        var localBlobPath = LocalBlobSettings.GetPath(_credentials, db.VaultRoot);
        var pendingLegacyLocalBlobPath = LocalBlobSettings.GetPendingLegacyPath(_credentials, db);
        var tokenSet = !string.IsNullOrEmpty(PostgresSyncSettings.GetStaticToken(_credentials, endpoint));
        var authMode = _google.HasRefreshToken ? "google" : (tokenSet ? "token" : "none");
        double? maxGb = double.TryParse(db.GetSyncState("max_cache_gb"), out var g) ? g : null;
        return new
        {
            activeBlobBackend = NullIfEmpty(db.GetSyncState("blob_backend")) ?? "none",
            cachePolicy = NullIfEmpty(db.GetSyncState("cache_policy")) ?? "on_demand",
            maxCacheGB = maxGb,
            localBlobPath,
            pendingLegacyLocalBlobPath,
            postgresSyncURL = endpoint,
            pendingLegacyPostgresSyncURL = pendingLegacy,
            postgresTokenConfigured = tokenSet,
            postgresAuthMode = authMode,
            proxyURL = ProxySettings.MaskCredentials(_credentials.Get(ProxySettings.Service, ProxySettings.Account)),
        };
    }

    private (Func<bool, Task<string>> provider, string mode) ResolveSyncTokenProvider(string endpoint, string? manualOverride)
    {
        var normalized = GoogleDriveClient.ValidateSyncEndpoint(endpoint);
        if (!string.IsNullOrWhiteSpace(manualOverride))
            return (_ => Task.FromResult(manualOverride.Trim()), "token");
        if (_google.HasRefreshToken)
            return (force => _google.ExchangeForSyncJwtAsync(normalized, force), "google");
        var saved = PostgresSyncSettings.GetStaticToken(_credentials, normalized);
        if (!string.IsNullOrWhiteSpace(saved))
            return (_ => Task.FromResult(saved.Trim()), "token");
        throw new RpcException("Please sign in with Google under Account & Sync first.", "vault");
    }

    private async Task<string> SwitchVaultAsync(string newVaultDir)
    {
        var dbPath = await _vault.SwitchVaultAsync(newVaultDir, () => _search.InvalidateVault()).ConfigureAwait(false);
        await Task.Run(() =>
        {
            try { _host.SaveVaultRootConfig(newVaultDir); } catch { }
        }).ConfigureAwait(false);
        _eventHub?.NotifyVaultSwitched(newVaultDir);
        NotifyVaultChanged(isExternal: true);
        return dbPath;
    }

    private void BroadcastEvent(string eventName, object? payload)
    {
        if (_eventHub is not null)
        {
            _eventHub.Broadcast(eventName, payload);
        }
        else
        {
            _host.EmitEvent(eventName, payload);
        }
    }

    private void NotifyVaultChanged(bool isExternal = false)
    {
        if (_eventHub is not null)
        {
            if (isExternal)
            {
                _eventHub.NotifyExternalVaultChanged();
            }
            else
            {
                _eventHub.NotifyLocalVaultChanged(_subscriberId);
            }
            return;
        }

        object payload = isExternal
            ? new { type = "vaultDidChange", source = "external" }
            : new { type = "vaultDidChange", source = "local", mutationToken = Guid.NewGuid().ToString("D") };
        _host.EmitEvent("vaultDidChange", payload);
    }

    private void TriggerBackgroundIndexIfReady(string? singleAttachmentKey)
    {
        var lease = _vault.TryAcquireLease();
        if (lease is null) return;
        _search.TriggerBackgroundIndexIfReady(lease.Db, singleAttachmentKey, EmitIndexProgress, lease);
    }

    private void EmitIndexProgress(IndexProgress progress) =>
        BroadcastEvent("search.indexProgress", progress);

    private Task<T> RunWithVaultAsync<T>(Func<VaultSessionCoordinator.VaultLease, T> work) =>
        Task.Run(() =>
        {
            using var lease = _vault.AcquireLease();
            return work(lease);
        });

    private Task<T> RunWithVaultAsync<T>(Func<VaultSessionCoordinator.VaultLease, Task<T>> work) =>
        Task.Run(async () =>
        {
            using var lease = _vault.AcquireLease();
            return await work(lease).ConfigureAwait(false);
        });

    private static List<RpcContextMenuItem> ParseContextMenuItems(JsonElement p)
    {
        if (!p.TryGetProperty("items", out var itemsEl) || itemsEl.ValueKind != JsonValueKind.Array)
            return new List<RpcContextMenuItem>();
        return ParseContextMenuArray(itemsEl);
    }

    private static List<RpcContextMenuItem> ParseContextMenuArray(JsonElement arr)
    {
        var result = new List<RpcContextMenuItem>();
        foreach (var el in arr.EnumerateArray())
        {
            if (el.ValueKind != JsonValueKind.Object) continue;
            var type = ReadOptionalString(el, "type") ?? "item";
            var id = ReadOptionalString(el, "id");
            var label = ReadOptionalString(el, "label");
            var shortcut = ReadOptionalString(el, "shortcut");
            var danger = ReadOptionalBool(el, "danger") == true;
            var disabled = ReadOptionalBool(el, "disabled") == true;
            var isChecked = ReadOptionalBool(el, "checked") == true;
            IReadOnlyList<RpcContextMenuItem>? children = null;
            if (el.TryGetProperty("children", out var chEl) && chEl.ValueKind == JsonValueKind.Array)
            {
                children = ParseContextMenuArray(chEl);
            }
            result.Add(new RpcContextMenuItem(type, id, label, shortcut, danger, disabled, isChecked, children));
        }
        return result;
    }

    private static List<string> RequireItemKeys(JsonElement p)
    {
        var keys = ReadStringList(p, "itemKeys");
        if (keys.Count == 0)
        {
            var single = ReadOptionalString(p, "itemKey") ?? ReadOptionalString(p, "key");
            if (!string.IsNullOrEmpty(single)) keys.Add(single);
        }
        if (keys.Count == 0)
        {
            throw new RpcException("At least one itemKey is required.", "invalidFormat");
        }
        return keys;
    }

    private static string RequireString(JsonElement p, string prop, string errorMessage)
    {
        var val = ReadOptionalString(p, prop);
        if (string.IsNullOrEmpty(val))
            throw new RpcException(errorMessage, "invalidFormat");
        return val;
    }

    private static string RequireFirstString(JsonElement p, string errorMessage, params string[] props)
    {
        foreach (var prop in props)
        {
            var val = ReadOptionalString(p, prop);
            if (!string.IsNullOrEmpty(val)) return val;
        }
        throw new RpcException(errorMessage, "invalidFormat");
    }

    private static string? ReadOptionalString(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object
        && p.TryGetProperty(name, out var el)
        && el.ValueKind == JsonValueKind.String
        && !string.IsNullOrWhiteSpace(el.GetString())
            ? el.GetString()!.Trim()
            : null;

    private static int? ReadOptionalInt(JsonElement p, string name)
    {
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty(name, out var el)) return null;
        if (el.ValueKind == JsonValueKind.Number && el.TryGetInt32(out var val)) return val;
        if (el.ValueKind == JsonValueKind.String && int.TryParse(el.GetString(), out var parsed)) return parsed;
        return null;
    }

    private static double? ReadOptionalDouble(JsonElement p, string name)
    {
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty(name, out var el)) return null;
        if (el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out var val)) return val;
        if (el.ValueKind == JsonValueKind.String && double.TryParse(el.GetString(), out var parsed)) return parsed;
        return null;
    }

    private static bool? ReadOptionalBool(JsonElement p, string name)
    {
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty(name, out var el)) return null;
        if (el.ValueKind == JsonValueKind.True) return true;
        if (el.ValueKind == JsonValueKind.False) return false;
        return null;
    }

    private static List<string> ReadStringList(JsonElement p, string name)
    {
        var list = new List<string>();
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty(name, out var el) || el.ValueKind != JsonValueKind.Array)
            return list;
        foreach (var item in el.EnumerateArray())
        {
            if (item.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(item.GetString()))
                list.Add(item.GetString()!.Trim());
        }
        return list;
    }

    private static long? TryGetFreeBytes(string path)
    {
        try
        {
            var root = Path.GetPathRoot(path);
            if (!string.IsNullOrEmpty(root))
                return new DriveInfo(root).AvailableFreeSpace;
        }
        catch { }
        return null;
    }

    private static string? NullIfEmpty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();
    private static string FirstNonEmpty(string? a, string b) => !string.IsNullOrWhiteSpace(a) ? a.Trim() : b;

    private static JsonElement CreateEmptyObject()
    {
        using var doc = JsonDocument.Parse("{}");
        return doc.RootElement.Clone();
    }
}
