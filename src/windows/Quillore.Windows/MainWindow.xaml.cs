using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.Web.WebView2.Core;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Quillore.Windows;

/// <summary>
/// Native WinUI 3 + WebView2 host backed directly by in-process C# Core:
/// VaultDatabase (SQLite WAL + FTS5 + chunks) + OnnxSearchService (DirectML/CPU Qwen3-Embedding)
/// + GoogleDriveClient (OAuth PKCE + Drive blobs + /auth/google JWT)
/// + PostgresSyncClient + S3BlobClient + DPAPI. Zero Rust dependency.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const string AppHost = "quillore.local";
    private const string AssetHost = "quillore-asset.local";
    private const string DefaultPgSyncUrl = "https://quillore-sync.nullskymc.site";
    private const string PgService = "com.nullskymc.quillore.postgres-sync";
    private const string S3Service = "com.nullskymc.quillore.s3";

    private readonly DpapiCredentialStore _credentials = new();
    private readonly S3BlobClient _blobs = new();
    private readonly OnnxSearchService _search = new();
    private readonly GoogleDriveClient _google;
    private readonly VaultSessionCoordinator _vault;
    private readonly string? _startQuery;
    private volatile bool _isReady;
    private volatile bool _isClosing;

    public MainWindow() : this(VaultConfigStore.ResolveVaultRoot(null), null) { }

    public MainWindow(string vaultDir, string? startQuery = null)
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragRegion);
        TrySetMicaBackdrop();

        _startQuery = startQuery;
        _google = new GoogleDriveClient(_credentials);
        _vault = new VaultSessionCoordinator(vaultDir);

        Closed += (_, _) =>
        {
            _isClosing = true;
            var drainTask = _vault.BeginClose(() => _search.InvalidateVault());
            _ = drainTask.ContinueWith(_ => _search.Dispose(), TaskScheduler.Default);
        };
        _ = InitializeWebViewAsync();
    }

    private static string DefaultVaultDir() =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Quillore",
            "Vault");

    private void TrySetMicaBackdrop()
    {
        if (MicaController.IsSupported())
            SystemBackdrop = new Microsoft.UI.Xaml.Media.MicaBackdrop();
    }

    private const string MissingWebDistErrorHtml = """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8" />
          <title>Quillore — Missing Web Bundle</title>
          <style>
            body { font-family: "Segoe UI", system-ui, sans-serif; margin: 48px; color: #1f2328; background: #ffffff; }
            h1 { font-size: 20px; margin-bottom: 12px; }
            p { font-size: 14px; line-height: 1.5; max-width: 560px; color: #57606a; }
            code { font-family: Consolas, monospace; background: #f6f8fa; padding: 2px 6px; border-radius: 4px; }
          </style>
        </head>
        <body>
          <h1>Quillore could not locate its web bundle</h1>
          <p>Neither <code>WebDist</code> nor <code>src/web/dist</code> was found. Startup was aborted safely to avoid exposing the application binary directory.</p>
          <p>Rebuild the web bundle or reinstall Quillore and try again.</p>
        </body>
        </html>
        """;

    private static void ConfigureWebViewSettings(CoreWebView2Settings settings)
    {
        settings.AreDefaultContextMenusEnabled = false;
        settings.IsStatusBarEnabled = false;
        settings.IsBuiltInErrorPageEnabled = false;
        settings.AreHostObjectsAllowed = false;
#if DEBUG
        settings.AreDevToolsEnabled = true;
#else
        settings.AreDevToolsEnabled = false;
#endif
    }

    private async Task InitializeWebViewAsync()
    {
        await WebView.EnsureCoreWebView2Async();
        var core = WebView.CoreWebView2;
        ConfigureWebViewSettings(core.Settings);

        var webDist = FindWebDist();
        if (webDist is null)
        {
            core.Settings.IsScriptEnabled = false;
            core.Settings.IsWebMessageEnabled = false;
            core.NewWindowRequested += OnNewWindowRequested;
            core.NavigateToString(MissingWebDistErrorHtml);
            return;
        }

        core.SetVirtualHostNameToFolderMapping(AppHost, webDist, CoreWebView2HostResourceAccessKind.Allow);

        await core.AddScriptToExecuteOnDocumentCreatedAsync(
            $"window.__QUILLORE_ASSET_BASE__ = 'https://{AssetHost}';" +
            "document.documentElement.dataset.platform = 'windows';" +
            "document.documentElement.dataset.nativeVibrancy = 'true';");

        core.AddWebResourceRequestedFilter($"https://{AssetHost}/*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += OnAssetRequested;
        core.NavigationStarting += OnNavigationStarting;
        core.NewWindowRequested += OnNewWindowRequested;
        core.WebMessageReceived += OnWebMessageReceived;

        var url = string.IsNullOrEmpty(_startQuery)
            ? $"https://{AppHost}/index.html"
            : $"https://{AppHost}/index.html?{_startQuery}";
        core.Navigate(url);
        _isReady = true;
    }

    private void OnNavigationStarting(CoreWebView2 sender, CoreWebView2NavigationStartingEventArgs args)
    {
        var decision = WebViewOriginPolicy.EvaluateNavigation(args.Uri, args.IsUserInitiated, out var externalUri, AppHost);
        if (decision == WebViewNavigationDecision.Allow)
        {
            return;
        }

        args.Cancel = true;
        if (decision == WebViewNavigationDecision.CancelAndOpenExternal && externalUri is not null)
        {
            TryOpenExternalBrowser(externalUri);
        }
    }

    private void OnNewWindowRequested(CoreWebView2 sender, CoreWebView2NewWindowRequestedEventArgs args)
    {
        args.Handled = true;
        if (WebViewOriginPolicy.TryEvaluateNewWindow(args.Uri, out var externalUri, AppHost) && externalUri is not null)
        {
            TryOpenExternalBrowser(externalUri);
        }
    }

    private static void TryOpenExternalBrowser(Uri uri)
    {
        try
        {
            Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
        }
        catch
        {
            // Ignore OS shell launch failures for external links.
        }
    }

    private void EmitEvent(string eventName, object? payload)
    {
        if (_isClosing || !_isReady || WebView.CoreWebView2 is null) return;
        _ = Task.Run(() =>
        {
            if (_isClosing) return;
            var json = JsonSerializer.Serialize(new { kind = "event", @event = eventName, payload });
            DispatcherQueue.TryEnqueue(() =>
            {
                if (_isClosing) return;
                var core = WebView.CoreWebView2;
                if (core is null || !WebViewOriginPolicy.IsTrustedAppOrigin(core.Source, AppHost)) return;
                core.PostWebMessageAsJson(json);
            });
        });
    }

    private async Task SendReplyAsync(string id, bool ok, object? result = null, object? error = null)
    {
        if (_isClosing) return;
        var json = await Task.Run(() =>
            JsonSerializer.Serialize(new { kind = "reply", response = new { id, ok, result, error } })
        ).ConfigureAwait(false);
        if (_isClosing) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosing) return;
            var core = WebView.CoreWebView2;
            if (core is null || !WebViewOriginPolicy.IsTrustedAppOrigin(core.Source, AppHost)) return;
            core.PostWebMessageAsJson(json);
        });
    }

    private async void OnWebMessageReceived(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        if (!WebViewOriginPolicy.IsTrustedAppOrigin(args.Source, AppHost))
        {
            return;
        }

        string id = "";
        try
        {
            string method;
            JsonElement @params;
            using (var doc = JsonDocument.Parse(args.WebMessageAsJson))
            {
                var root = doc.RootElement;
                id = root.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "";
                method = root.GetProperty("method").GetString() ?? "";
                @params = root.TryGetProperty("params", out var pEl) ? pEl.Clone() : default;
            }

            var result = await DispatchAsync(method, @params).ConfigureAwait(false);
            await SendReplyAsync(id, true, result).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            await SendReplyAsync(id, false, null, new { message = ex.Message, category = "unexpected" }).ConfigureAwait(false);
        }
    }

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
            return await work(lease);
        });

    private void TriggerBackgroundIndexIfReady(string? singleAttachmentKey)
    {
        var lease = _vault.TryAcquireLease();
        if (lease is null) return;
        _search.TriggerBackgroundIndexIfReady(lease.Db, singleAttachmentKey, EmitIndexProgress, lease);
    }

    private async Task<object?> DispatchAsync(string method, JsonElement p)
    {
        switch (method)
        {
            case "version":
                return new { version = "0.8.0-win" };
            case "settings.get":
                return await RunWithVaultAsync(lease => (object)new
                {
                    appVersion = "0.8.0",
                    appBuild = "win",
                    vault = new
                    {
                        path = lease.Db.VaultRoot,
                        exists = Directory.Exists(lease.Db.VaultRoot),
                        isVault = File.Exists(lease.Db.DbPath),
                        cachePolicy = NullIfEmpty(lease.Db.GetSyncState("cache_policy", "on_demand")),
                        activeBlobBackend = NullIfEmpty(lease.Db.GetSyncState("blob_backend")),
                    },
                });
            case "settings.getLanguage":
                return await RunWithVaultAsync(lease => (object)new { language = lease.Db.GetSyncState("language", "zh-CN") });
            case "settings.setLanguage":
            {
                var lang = p.TryGetProperty("language", out var lg) ? lg.GetString() ?? "zh-CN" : "zh-CN";
                return await RunWithVaultAsync(lease =>
                {
                    lease.Db.SetSyncState("language", lang);
                    return (object)new { ok = true };
                });
            }
            case "settings.chooseVault":
            {
                var folder = await PickFolderAsync();
                if (folder is null) return new { cancelled = true };
                var dbPath = await SwitchVaultAsync(folder);
                var isVault = await Task.Run(() => File.Exists(dbPath));
                return new { cancelled = false, path = folder, exists = true, isVault };
            }
            case "settings.chooseBlobDirectory":
            {
                var folder = await PickFolderAsync();
                return folder is null ? new { cancelled = true } : new { cancelled = false, path = folder };
            }
            case "settings.blobConfig":
                return await RunWithVaultAsync(lease => BuildBlobConfigReply(lease.Db));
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
                        lease.Db.SetSyncState("local_blob_path", lp.ValueKind == JsonValueKind.String ? lp.GetString() ?? "" : "");
                    if (p.TryGetProperty("postgresSyncURL", out var pgUrl))
                        lease.Db.SetSyncState("pg_sync_url", pgUrl.ValueKind == JsonValueKind.String ? pgUrl.GetString() ?? "" : "");
                    if (p.TryGetProperty("postgresSyncToken", out var pgTok) && pgTok.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(pgTok.GetString()))
                        _credentials.Set(PgService, "jwt", pgTok.GetString()!.Trim());
                    if (p.TryGetProperty("clearPostgresToken", out var clr) && clr.ValueKind == JsonValueKind.True)
                        _credentials.Delete(PgService, "jwt");
                    return BuildBlobConfigReply(lease.Db);
                });
            case "settings.testPostgresSync":
                return await RunWithVaultAsync(async lease =>
                {
                    var url = p.TryGetProperty("postgresSyncURL", out var u) && u.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(u.GetString())
                        ? u.GetString()!.Trim()
                        : FirstNonEmpty(lease.Db.GetSyncState("pg_sync_url"), DefaultPgSyncUrl);
                    var manualTok = p.TryGetProperty("postgresSyncToken", out var t) && t.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(t.GetString())
                        ? t.GetString()!.Trim()
                        : null;
                    var (provider, mode) = ResolveSyncTokenProvider(url, manualTok);
                    var el = await lease.Pg.StatusAsync(url, provider, mode == "google", lease.Token);
                    return (object)new
                    {
                        ok = true,
                        schemaVersion = el.TryGetProperty("schemaVersion", out var sv) ? sv.GetInt32() : 2,
                        latestSeq = el.TryGetProperty("latestSeq", out var ls) ? ls.GetInt64() : 0,
                        serverTimeMs = el.TryGetProperty("serverTimeMs", out var st) ? st.GetInt64() : 0,
                        userId = el.TryGetProperty("userId", out var uid) && uid.ValueKind == JsonValueKind.String ? uid.GetString() : null,
                        authMode = mode,
                    };
                });
            case "settings.googleDriveStatus":
                return await Task.Run(async () =>
                {
                    if (_google.HasRefreshToken && string.IsNullOrEmpty(_credentials.Get(GoogleDriveClient.Service, "accountEmail")))
                        await _google.RefreshUserProfileAsync();
                    return (object)_google.GetStatus();
                });
            case "settings.saveGoogleDriveClient":
            {
                var clientId = p.GetProperty("clientId").GetString() ?? "";
                var clientSecret = p.TryGetProperty("clientSecret", out var cs) ? cs.GetString() : null;
                return await Task.Run(() => (object)_google.SaveCustomClient(clientId, clientSecret));
            }
            case "settings.clearGoogleDriveClient":
                return await Task.Run(() => (object)_google.ClearCustomClient());
            case "sync.googleDriveLogin":
            {
                var status = await _google.LoginAsync();
                await RunWithVaultAsync(lease =>
                {
                    if (string.IsNullOrEmpty(lease.Db.GetSyncState("pg_sync_url")))
                        lease.Db.SetSyncState("pg_sync_url", DefaultPgSyncUrl);
                    if (string.IsNullOrEmpty(lease.Db.GetSyncState("blob_backend")))
                    {
                        lease.Db.SetSyncState("blob_backend", "gdrive");
                        lease.Db.SetSyncState("cache_policy", "on_demand");
                    }
                    return true;
                });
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
                });
            case "sync.status":
                return await RunWithVaultAsync(lease => (object)new { state = "idle", conflicts = 0, pending = 0, localSeq = lease.Db.GetSyncState("pg_last_seq", "0") });
            case "sync.runNow":
                return await RunWithVaultAsync(async lease =>
                {
                    var url = FirstNonEmpty(lease.Db.GetSyncState("pg_sync_url"), DefaultPgSyncUrl);
                    var (provider, mode) = ResolveSyncTokenProvider(url, null);
                    EmitEvent("sync.status", new { state = "syncing" });
                    try
                    {
                        var res = await lease.Pg.SyncAsync(url, provider, mode == "google", lease.Token);
                        EmitEvent("sync.status", new { state = "idle", conflicts = 0, pending = 0, lastSyncedAt = VaultDatabase.NowMs() });
                        EmitEvent("vaultDidChange", new { });
                        TriggerBackgroundIndexIfReady(null);
                        return res;
                    }
                    catch (Exception ex)
                    {
                        EmitEvent("sync.status", new { state = "error", message = ex.Message });
                        throw;
                    }
                });
            case "onboarding.inspect":
                return await Task.Run(() =>
                {
                    var def = DefaultVaultDir();
                    var empty = !Directory.Exists(def) || !Directory.EnumerateFileSystemEntries(def).Any();
                    long? free = null;
                    try { free = new DriveInfo(Path.GetPathRoot(def)!).AvailableFreeSpace; } catch { }
                    return (object)new { defaultPath = def, locationEmpty = empty, freeBytes = free };
                });
            case "onboarding.chooseLocation":
            {
                var folder = await PickFolderAsync();
                if (folder is null) return new { cancelled = true };
                return await Task.Run(() =>
                {
                    var empty = !Directory.Exists(folder) || !Directory.EnumerateFileSystemEntries(folder).Any();
                    long? free = null;
                    try { free = new DriveInfo(Path.GetPathRoot(folder)!).AvailableFreeSpace; } catch { }
                    return (object)new { cancelled = false, path = folder, empty, freeBytes = free };
                });
            }
            case "onboarding.createEmpty":
            {
                var target = p.TryGetProperty("path", out var pt) && !string.IsNullOrWhiteSpace(pt.GetString())
                    ? pt.GetString()!
                    : DefaultVaultDir();
                await SwitchVaultAsync(target);
                return new { ok = true, path = target };
            }
            case "onboarding.openExisting":
            {
                var folder = await PickFolderAsync();
                if (folder is null) return new { cancelled = true };
                var isVault = await Task.Run(() => File.Exists(Path.Combine(folder, ".quillore", "library.sqlite")));
                if (isVault) await SwitchVaultAsync(folder);
                return new { cancelled = false, path = folder, exists = true, isVault };
            }
            case "library.snapshot":
                return await RunWithVaultAsync(lease => lease.Db.GetLibrarySnapshot());
            case "search.query":
            {
                var req = new SearchRequest(
                    Query: p.TryGetProperty("query", out var q) && q.ValueKind == JsonValueKind.String ? q.GetString() ?? "" : "",
                    Mode: p.TryGetProperty("mode", out var md) && md.ValueKind == JsonValueKind.String ? md.GetString() ?? "hybrid" : "hybrid",
                    Top: ReadOptionalInt(p, "top") ?? 20,
                    CollectionKey: ReadOptionalString(p, "collectionKey"),
                    Tag: ReadOptionalString(p, "tag"),
                    Year: ReadOptionalInt(p, "year"),
                    YearSpec: ReadOptionalString(p, "yearSpec"));
                return await RunWithVaultAsync(lease => _search.QueryAsync(lease.Db, req, lease.Token));
            }
            case "model.status":
                return await Task.Run(() => (object)_search.GetModelStatus());
            case "model.install":
            {
                var customUrl = ReadOptionalString(p, "url");
                var skipVerify = p.ValueKind == JsonValueKind.Object
                    && p.TryGetProperty("skipVerify", out var sv)
                    && sv.ValueKind == JsonValueKind.True;
                var status = await _search.InstallModelAsync(
                    customUrl,
                    skipVerify,
                    (phase, done, total) => EmitEvent("model.progress", new { phase, bytesCompleted = done, totalBytes = total }));
                TriggerBackgroundIndexIfReady(null);
                return status;
            }
            case "model.cancel":
                _search.CancelModelInstall();
                return new { cancelled = true };
            case "model.uninstall":
                return await Task.Run(() => _search.UninstallModelAsync());
            case "search.indexStatus":
                return await RunWithVaultAsync(lease => (object)_search.GetIndexStatus(lease.Db));
            case "search.reindex":
            {
                var rebuild = p.ValueKind == JsonValueKind.Object
                    && p.TryGetProperty("rebuild", out var rb)
                    && rb.ValueKind == JsonValueKind.True;
                return await RunWithVaultAsync(lease => _search.IndexLibraryAsync(lease.Db, rebuild, EmitIndexProgress, lease.Token));
            }
            case "search.cancelIndex":
                _search.CancelIndexing();
                return new { cancelled = true };
            case "annotations.list":
            {
                var attachmentKey = p.GetProperty("attachmentKey").GetString()!;
                return await RunWithVaultAsync(lease => (object)new { annotations = lease.Db.ListAnnotations(attachmentKey) });
            }
            case "annotations.create":
                return await RunWithVaultAsync(lease => lease.Db.CreateAnnotation(p));
            case "annotations.update":
                return await RunWithVaultAsync(lease =>
                {
                    lease.Db.UpdateAnnotation(p);
                    return (object)new { ok = true };
                });
            case "annotations.delete":
            {
                var key = p.GetProperty("key").GetString()!;
                return await RunWithVaultAsync(lease =>
                {
                    lease.Db.DeleteEntity("annotations", "annotation", key);
                    return (object)new { ok = true };
                });
            }
            case "notes.get":
            {
                var noteKey = ReadRequiredKey(p, "noteKey", "key");
                return await RunWithVaultAsync(lease =>
                    lease.Db.GetNote(noteKey) ?? throw new KeyNotFoundException($"Note not found: {noteKey}"));
            }
            case "notes.save":
                return await RunWithVaultAsync(lease => lease.Db.SaveNote(p));
            case "notes.delete":
            {
                var key = ReadRequiredKey(p, "noteKey", "key");
                return await RunWithVaultAsync(lease =>
                {
                    var parentItemKey = lease.Db.GetNoteParentItemKey(key);
                    lease.Db.DeleteEntity("notes", "note", key);
                    if (!string.IsNullOrEmpty(parentItemKey))
                    {
                        lock (lease.Db.SyncRoot) { lease.Db.RefreshFtsItem(null, parentItemKey); }
                    }
                    return (object)new
                    {
                        ok = true,
                        delta = !string.IsNullOrEmpty(parentItemKey) ? lease.Db.BuildItemUpsertDelta(parentItemKey) : null,
                    };
                });
            }
            case "collections.create":
            {
                var name = p.GetProperty("name").GetString() ?? "Collection";
                var parentKey = p.TryGetProperty("parentKey", out var pk) && pk.ValueKind == JsonValueKind.String ? pk.GetString() : null;
                return await RunWithVaultAsync(lease => lease.Db.CreateCollection(name, parentKey));
            }
            case "collections.rename":
            {
                var key = ReadRequiredKey(p, "collectionKey", "key");
                var name = p.GetProperty("name").GetString() ?? "";
                return await RunWithVaultAsync(lease =>
                {
                    lease.Db.RenameCollection(key, name);
                    var updated = lease.Db.GetCollection(key);
                    return (object)new
                    {
                        ok = true,
                        delta = new
                        {
                            upsertCollections = updated is not null ? new[] { updated } : Array.Empty<object>(),
                        },
                    };
                });
            }
            case "collections.delete":
            {
                var key = ReadRequiredKey(p, "collectionKey", "key");
                return await RunWithVaultAsync(lease =>
                {
                    var childKeys = lease.Db.GetChildCollectionKeys(key);
                    lease.Db.DeleteEntity("collections", "collection", key);
                    var updatedChildren = childKeys
                        .Select(k => lease.Db.GetCollection(k))
                        .Where(c => c is not null)
                        .Cast<object>()
                        .ToList();
                    return (object)new
                    {
                        ok = true,
                        delta = new
                        {
                            removeCollectionKeys = new[] { key },
                            upsertCollections = updatedChildren,
                        },
                    };
                });
            }
            case "items.create":
                return await RunWithVaultAsync(lease => lease.Db.CreateItem(p));
            case "items.updateState":
            {
                var itemKey = ReadRequiredKey(p, "itemKey", "key");
                return await RunWithVaultAsync(lease =>
                {
                    lease.Db.UpdateItemState(p);
                    return (object)new
                    {
                        ok = true,
                        delta = lease.Db.BuildItemUpsertDelta(itemKey),
                    };
                });
            }
            case "items.restore":
            {
                var keys = ReadKeyList(p, "itemKeys", "itemKey", "key");
                return await RunWithVaultAsync(lease =>
                {
                    foreach (var k in keys) lease.Db.RestoreItem(k);
                    return (object)new
                    {
                        ok = true,
                        delta = lease.Db.BuildItemsUpsertDelta(keys),
                    };
                });
            }
            case "items.trash":
            {
                var keys = ReadKeyList(p, "itemKeys", "itemKey", "key");
                return await RunWithVaultAsync(lease =>
                {
                    foreach (var k in keys) lease.Db.TrashItem(k);
                    return (object)new
                    {
                        ok = true,
                        delta = lease.Db.BuildItemsUpsertDelta(keys),
                    };
                });
            }
            case "items.purge":
            {
                var keys = ReadKeyList(p, "itemKeys", "itemKey", "key");
                return await RunWithVaultAsync(lease =>
                {
                    foreach (var k in keys) lease.Db.DeleteEntity("items", "item", k);
                    return (object)new
                    {
                        ok = true,
                        delta = new { removeItemKeys = keys },
                    };
                });
            }
            case "attachments.materialize":
            {
                var key = p.GetProperty("attachmentKey").GetString()!;
                await RunWithVaultAsync(async lease =>
                {
                    await EnsureAttachmentDownloadedAsync(lease.Db, key);
                    return true;
                });
                TriggerBackgroundIndexIfReady(key);
                return new { attachmentKey = key, localState = "local" };
            }
            case "attachments.attachPDF":
            {
                var itemKey = p.GetProperty("itemKey").GetString()!;
                var picked = await PickPdfAsync();
                if (picked is null) return new { cancelled = true };
                var (attKey, delta) = await RunWithVaultAsync(lease =>
                {
                    var key = lease.Db.ImportLocalPdf(itemKey, picked);
                    return (key, lease.Db.BuildItemUpsertDelta(itemKey));
                });
                TriggerBackgroundIndexIfReady(attKey);
                return new { cancelled = false, attachmentKey = attKey, delta };
            }
            case "window.openReader":
            {
                var itemKey = p.TryGetProperty("itemKey", out var ik) ? ik.GetString() ?? "" : "";
                var query = $"standalone=1&item={Uri.EscapeDataString(itemKey)}";
                if (p.TryGetProperty("page", out var pg) && pg.ValueKind == JsonValueKind.Number)
                    query += $"&page={pg.GetInt32()}";
                var vaultRoot = _vault.CurrentVaultRoot;
                DispatcherQueue.TryEnqueue(() =>
                {
                    var reader = new MainWindow(vaultRoot, query);
                    reader.Activate();
                });
                return new { opened = true };
            }
            case "window.setTitle":
                Title = p.TryGetProperty("title", out var tt) ? tt.GetString() ?? "Quillore" : "Quillore";
                return new { ok = true };
            case "window.close":
                Close();
                return new { ok = true };
            case "system.openExternal":
            {
                var target = p.GetProperty("url").GetString();
                if (WebViewOriginPolicy.TryGetExternalBrowserUri(target, out var uri, AppHost) && uri is not null)
                    TryOpenExternalBrowser(uri);
                return new { ok = true };
            }
            case "cli.status":
                return await Task.Run(() => (object)CliPathInstaller.GetStatus());
            case "cli.install":
            {
                var force = p.ValueKind == JsonValueKind.Object
                    && p.TryGetProperty("force", out var f)
                    && f.ValueKind == JsonValueKind.True;
                return await Task.Run(() => (object)CliPathInstaller.Install(force));
            }
            case "cli.uninstall":
                return await Task.Run(() => (object)CliPathInstaller.Uninstall());
            case "items.reveal":
            {
                var rel = p.TryGetProperty("relPath", out var rp) ? rp.GetString() : null;
                if (!string.IsNullOrEmpty(rel))
                {
                    await RunWithVaultAsync(lease =>
                    {
                        var full = lease.Db.ResolveSafePath(rel);
                        if (File.Exists(full))
                            Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{full}\"") { UseShellExecute = true });
                        return true;
                    });
                }
                return new { ok = true };
            }
            default:
                throw new NotSupportedException($"Method not implemented on Windows: {method}");
        }
    }

    private object BuildBlobConfigReply(VaultDatabase db)
    {
        var tokenSet = !string.IsNullOrEmpty(_credentials.Get(PgService, "jwt"));
        var authMode = _google.HasRefreshToken ? "google" : (tokenSet ? "token" : "none");
        double? maxGb = double.TryParse(db.GetSyncState("max_cache_gb"), out var g) ? g : null;
        return new
        {
            activeBlobBackend = NullIfEmpty(db.GetSyncState("blob_backend")) ?? "none",
            cachePolicy = NullIfEmpty(db.GetSyncState("cache_policy")) ?? "on_demand",
            maxCacheGB = maxGb,
            localBlobPath = NullIfEmpty(db.GetSyncState("local_blob_path")),
            postgresSyncURL = NullIfEmpty(db.GetSyncState("pg_sync_url")),
            postgresTokenConfigured = tokenSet,
            postgresAuthMode = authMode,
        };
    }

    private (Func<bool, Task<string>> provider, string mode) ResolveSyncTokenProvider(string endpoint, string? manualOverride)
    {
        if (!string.IsNullOrWhiteSpace(manualOverride))
            return (_ => Task.FromResult(manualOverride.Trim()), "token");
        if (_google.HasRefreshToken)
            return (force => _google.ExchangeForSyncJwtAsync(endpoint, force), "google");
        var saved = _credentials.Get(PgService, "jwt");
        if (!string.IsNullOrWhiteSpace(saved))
            return (_ => Task.FromResult(saved.Trim()), "token");
        throw new InvalidOperationException("Please sign in with Google under Account & Sync first.");
    }

    private async Task<string> SwitchVaultAsync(string newVaultDir)
    {
        var dbPath = await _vault.SwitchVaultAsync(newVaultDir, () => _search.InvalidateVault());
        await Task.Run(() =>
        {
            try { VaultConfigStore.SaveVaultRoot(newVaultDir); } catch { }
        });
        EmitEvent("vaultDidChange", new { });
        return dbPath;
    }

    private void EmitIndexProgress(IndexProgress progress) =>
        EmitEvent("search.indexProgress", progress);

    private static string ReadRequiredKey(JsonElement p, string primaryProp, string legacyProp)
    {
        if (p.ValueKind == JsonValueKind.Object)
        {
            if (p.TryGetProperty(primaryProp, out var el) && el.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(el.GetString()))
                return el.GetString()!;
            if (p.TryGetProperty(legacyProp, out var leg) && leg.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(leg.GetString()))
                return leg.GetString()!;
        }
        throw new ArgumentException($"Missing required property '{primaryProp}'.");
    }

    private static List<string> ReadKeyList(JsonElement p, string arrayProp, string singleProp, string legacyProp)
    {
        var keys = new List<string>();
        if (p.ValueKind == JsonValueKind.Object)
        {
            if (p.TryGetProperty(arrayProp, out var arr) && arr.ValueKind == JsonValueKind.Array)
            {
                foreach (var el in arr.EnumerateArray())
                {
                    if (el.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(el.GetString()))
                        keys.Add(el.GetString()!);
                }
            }
            else if (p.TryGetProperty(singleProp, out var single) && single.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(single.GetString()))
            {
                keys.Add(single.GetString()!);
            }
            else if (p.TryGetProperty(legacyProp, out var leg) && leg.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(leg.GetString()))
            {
                keys.Add(leg.GetString()!);
            }
        }
        if (keys.Count == 0)
            throw new ArgumentException($"Missing required property '{arrayProp}' or '{singleProp}'.");
        return keys;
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

    private async Task EnsureAttachmentDownloadedAsync(VaultDatabase db, string attachmentKey)
    {
        var (rel, remoteKey, providerId, _) = db.GetAttachmentBlobInfo(attachmentKey);
        if (string.IsNullOrEmpty(rel)) throw new FileNotFoundException($"Attachment not found: {attachmentKey}");
        var localPath = db.ResolveSafePath(rel);
        if (File.Exists(localPath))
        {
            db.MarkAttachmentLocal(attachmentKey);
            return;
        }

        var backend = db.GetSyncState("blob_backend", _google.HasRefreshToken ? "gdrive" : "");
        byte[] bytes;
        if (backend == "gdrive")
        {
            bytes = await _google.DownloadFileAsync(providerId, remoteKey);
        }
        else if (backend == "local")
        {
            var localRoot = db.GetSyncState("local_blob_path");
            if (string.IsNullOrEmpty(localRoot) || string.IsNullOrEmpty(remoteKey))
                throw new FileNotFoundException($"Local blob missing for {attachmentKey}");
            bytes = await _blobs.GetFromLocalAsync(localRoot, remoteKey);
        }
        else if (backend == "s3")
        {
            if (string.IsNullOrEmpty(remoteKey)) throw new FileNotFoundException($"Missing remote object key for {attachmentKey}");
            var endpoint = _credentials.Get(S3Service, "endpoint") ?? throw new InvalidOperationException("S3 endpoint missing");
            var region = _credentials.Get(S3Service, "region") ?? "auto";
            var bucket = _credentials.Get(S3Service, "bucket") ?? throw new InvalidOperationException("S3 bucket missing");
            var accessKey = _credentials.Get(S3Service, "accessKeyId") ?? throw new InvalidOperationException("S3 access key missing");
            var secretKey = _credentials.Get(S3Service, "secretAccessKey") ?? throw new InvalidOperationException("S3 secret key missing");
            bytes = await _blobs.GetObjectAsync(endpoint, region, bucket, remoteKey, accessKey, secretKey);
        }
        else
        {
            throw new InvalidOperationException("No cloud storage backend configured for attachment downloads.");
        }

        Directory.CreateDirectory(Path.GetDirectoryName(localPath)!);
        await File.WriteAllBytesAsync(localPath, bytes);
        db.MarkAttachmentLocal(attachmentKey);
    }

    private async void OnAssetRequested(CoreWebView2 sender, CoreWebView2WebResourceRequestedEventArgs args)
    {
        if (!Uri.TryCreate(args.Request.Uri, UriKind.Absolute, out var uri)) return;
        var originHeader = $"Access-Control-Allow-Origin: https://{AppHost}\r\n";

        var method = args.Request.Method;
        if (method.Equals("OPTIONS", StringComparison.OrdinalIgnoreCase))
        {
            args.Response = sender.Environment.CreateWebResourceResponse(
                null, 204, "No Content",
                originHeader + "Access-Control-Allow-Headers: Range\r\nAccess-Control-Allow-Methods: GET, HEAD, OPTIONS");
            return;
        }

        var path = uri.AbsolutePath;
        bool isPdf = path.StartsWith("/pdf/", StringComparison.OrdinalIgnoreCase);
        bool isFigure = !isPdf && path.StartsWith("/figure/", StringComparison.OrdinalIgnoreCase);
        if (!isPdf && !isFigure)
        {
            args.Response = NotFound(sender, originHeader);
            return;
        }

        var rangeHeader = args.Request.Headers.Contains("Range") ? args.Request.Headers.GetHeader("Range") : null;
        var deferral = args.GetDeferral();
        AssetRangeResponse? plan = null;
        try
        {
            plan = await Task.Run(() =>
            {
                using var lease = _vault.TryAcquireLease();
                if (lease is null) return AssetRangeResponse.NotFound(originHeader);

                if (isPdf)
                {
                    var attKey = Uri.UnescapeDataString(path["/pdf/".Length..]);
                    var rel = lease.Db.GetAttachmentRelPath(attKey);
                    if (string.IsNullOrEmpty(rel)) return AssetRangeResponse.NotFound(originHeader);
                    try
                    {
                        return AssetRangeResponse.PrepareFileResponse(
                            lease.Db.ResolveSafePath(rel),
                            method,
                            rangeHeader,
                            "application/pdf",
                            originHeader);
                    }
                    catch (UnauthorizedAccessException)
                    {
                        return AssetRangeResponse.Forbidden(originHeader);
                    }
                }

                var annKey = Uri.UnescapeDataString(path["/figure/".Length..]);
                try
                {
                    return AssetRangeResponse.PrepareFileResponse(
                        lease.Db.ResolveSafeFigurePath(annKey),
                        method,
                        rangeHeader,
                        "image/png",
                        originHeader);
                }
                catch (UnauthorizedAccessException)
                {
                    return AssetRangeResponse.Forbidden(originHeader);
                }
            });

            if (_isClosing)
            {
                plan.Dispose();
                return;
            }

            ServeFileWithRange(sender, args, plan);
        }
        catch
        {
            plan?.Dispose();
            if (!_isClosing)
            {
                try { args.Response = NotFound(sender, originHeader); } catch { }
            }
        }
        finally
        {
            deferral.Complete();
        }
    }

    private static void ServeFileWithRange(
        CoreWebView2 sender,
        CoreWebView2WebResourceRequestedEventArgs args,
        AssetRangeResponse plan)
    {
        var stream = plan.DetachStream();
        try
        {
            args.Response = sender.Environment.CreateWebResourceResponse(
                stream?.AsRandomAccessStream(),
                plan.StatusCode,
                plan.ReasonPhrase,
                plan.Headers);
        }
        catch
        {
            stream?.Dispose();
            throw;
        }
    }

    private static CoreWebView2WebResourceResponse NotFound(CoreWebView2 sender, string originHeader)
        => sender.Environment.CreateWebResourceResponse(null, 404, "Not Found", originHeader);

    private async Task<string?> PickPdfAsync()
    {
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add(".pdf");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        return (await picker.PickSingleFileAsync())?.Path;
    }

    private async Task<string?> PickFolderAsync()
    {
        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        return (await picker.PickSingleFolderAsync())?.Path;
    }

    private static string? NullIfEmpty(string? value) => string.IsNullOrWhiteSpace(value) ? null : value.Trim();
    private static string FirstNonEmpty(string? a, string b) => !string.IsNullOrWhiteSpace(a) ? a.Trim() : b;

    private static string? FindWebDist() =>
        WebViewAssetPolicy.TryFindWebDist(AppContext.BaseDirectory);
}
