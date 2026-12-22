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
    private readonly string? _startQuery;
    private VaultDatabase _db;
    private PostgresSyncClient _pg;
    private bool _isReady;

    public MainWindow() : this(VaultConfigStore.ResolveVaultRoot(null), null) { }

    public MainWindow(string vaultDir, string? startQuery = null)
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragRegion);
        TrySetMicaBackdrop();

        _startQuery = startQuery;
        _google = new GoogleDriveClient(_credentials);
        _db = new VaultDatabase(vaultDir);
        _pg = new PostgresSyncClient(_db);

        Closed += (_, _) =>
        {
            _search.Dispose();
            _db.Dispose();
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

    private async Task InitializeWebViewAsync()
    {
        await WebView.EnsureCoreWebView2Async();
        var core = WebView.CoreWebView2;

        var webDist = FindWebDist();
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
        if (!_isReady || WebView.CoreWebView2 is null) return;
        var json = JsonSerializer.Serialize(new { kind = "event", @event = eventName, payload });
        DispatcherQueue.TryEnqueue(() =>
        {
            var core = WebView.CoreWebView2;
            if (core is null || !WebViewOriginPolicy.IsTrustedAppOrigin(core.Source, AppHost)) return;
            core.PostWebMessageAsJson(json);
        });
    }

    private void SendReply(string id, bool ok, object? result = null, object? error = null)
    {
        if (WebView.CoreWebView2 is null) return;
        var json = JsonSerializer.Serialize(new { kind = "reply", response = new { id, ok, result, error } });
        DispatcherQueue.TryEnqueue(() =>
        {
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
            using var doc = JsonDocument.Parse(args.WebMessageAsJson);
            var root = doc.RootElement;
            id = root.TryGetProperty("id", out var idEl) ? idEl.GetString() ?? "" : "";
            var method = root.GetProperty("method").GetString() ?? "";
            var @params = root.TryGetProperty("params", out var pEl) ? pEl : default;

            var result = await DispatchAsync(method, @params);
            SendReply(id, true, result);
        }
        catch (Exception ex)
        {
            SendReply(id, false, null, new { message = ex.Message, category = "unexpected" });
        }
    }

    private async Task<object?> DispatchAsync(string method, JsonElement p)
    {
        switch (method)
        {
            case "version":
                return new { version = "0.8.0-win" };
            case "settings.get":
                return new
                {
                    appVersion = "0.8.0",
                    appBuild = "win",
                    vault = new
                    {
                        path = _db.VaultRoot,
                        exists = Directory.Exists(_db.VaultRoot),
                        isVault = File.Exists(_db.DbPath),
                        cachePolicy = NullIfEmpty(_db.GetSyncState("cache_policy", "on_demand")),
                        activeBlobBackend = NullIfEmpty(_db.GetSyncState("blob_backend")),
                    },
                };
            case "settings.getLanguage":
                return new { language = _db.GetSyncState("language", "zh-CN") };
            case "settings.setLanguage":
                _db.SetSyncState("language", p.TryGetProperty("language", out var lg) ? lg.GetString() ?? "zh-CN" : "zh-CN");
                return new { ok = true };
            case "settings.chooseVault":
            {
                var folder = await PickFolderAsync();
                if (folder is null) return new { cancelled = true };
                SwitchVault(folder);
                return new { cancelled = false, path = folder, exists = true, isVault = File.Exists(_db.DbPath) };
            }
            case "settings.chooseBlobDirectory":
            {
                var folder = await PickFolderAsync();
                return folder is null ? new { cancelled = true } : new { cancelled = false, path = folder };
            }
            case "settings.blobConfig":
                return BuildBlobConfigReply();
            case "settings.saveBlobConfig":
            {
                if (p.TryGetProperty("activeBlobBackend", out var ab))
                {
                    var val = ab.ValueKind == JsonValueKind.String ? ab.GetString() ?? "" : "";
                    _db.SetSyncState("blob_backend", val == "none" ? "" : val);
                }
                if (p.TryGetProperty("cachePolicy", out var cp) && cp.ValueKind == JsonValueKind.String)
                    _db.SetSyncState("cache_policy", cp.GetString() ?? "on_demand");
                if (p.TryGetProperty("maxCacheGB", out var mc))
                    _db.SetSyncState("max_cache_gb", mc.ValueKind == JsonValueKind.Number ? mc.GetDouble().ToString() : "");
                if (p.TryGetProperty("localBlobPath", out var lp))
                    _db.SetSyncState("local_blob_path", lp.ValueKind == JsonValueKind.String ? lp.GetString() ?? "" : "");
                if (p.TryGetProperty("postgresSyncURL", out var pgUrl))
                    _db.SetSyncState("pg_sync_url", pgUrl.ValueKind == JsonValueKind.String ? pgUrl.GetString() ?? "" : "");
                if (p.TryGetProperty("postgresSyncToken", out var pgTok) && pgTok.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(pgTok.GetString()))
                    _credentials.Set(PgService, "jwt", pgTok.GetString()!.Trim());
                if (p.TryGetProperty("clearPostgresToken", out var clr) && clr.ValueKind == JsonValueKind.True)
                    _credentials.Delete(PgService, "jwt");
                return BuildBlobConfigReply();
            }
            case "settings.testPostgresSync":
            {
                var url = p.TryGetProperty("postgresSyncURL", out var u) && u.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(u.GetString())
                    ? u.GetString()!.Trim()
                    : FirstNonEmpty(_db.GetSyncState("pg_sync_url"), DefaultPgSyncUrl);
                var manualTok = p.TryGetProperty("postgresSyncToken", out var t) && t.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(t.GetString())
                    ? t.GetString()!.Trim()
                    : null;
                var (provider, mode) = ResolveSyncTokenProvider(url, manualTok);
                var el = await _pg.StatusAsync(url, provider, mode == "google");
                return new
                {
                    ok = true,
                    schemaVersion = el.TryGetProperty("schemaVersion", out var sv) ? sv.GetInt32() : 2,
                    latestSeq = el.TryGetProperty("latestSeq", out var ls) ? ls.GetInt64() : 0,
                    serverTimeMs = el.TryGetProperty("serverTimeMs", out var st) ? st.GetInt64() : 0,
                    userId = el.TryGetProperty("userId", out var uid) && uid.ValueKind == JsonValueKind.String ? uid.GetString() : null,
                    authMode = mode,
                };
            }
            case "settings.googleDriveStatus":
            {
                if (_google.HasRefreshToken && string.IsNullOrEmpty(_credentials.Get(GoogleDriveClient.Service, "accountEmail")))
                    await _google.RefreshUserProfileAsync();
                return _google.GetStatus();
            }
            case "settings.saveGoogleDriveClient":
                return _google.SaveCustomClient(
                    p.GetProperty("clientId").GetString() ?? "",
                    p.TryGetProperty("clientSecret", out var cs) ? cs.GetString() : null);
            case "settings.clearGoogleDriveClient":
                return _google.ClearCustomClient();
            case "sync.googleDriveLogin":
            {
                var status = await _google.LoginAsync();
                if (string.IsNullOrEmpty(_db.GetSyncState("pg_sync_url")))
                    _db.SetSyncState("pg_sync_url", DefaultPgSyncUrl);
                if (string.IsNullOrEmpty(_db.GetSyncState("blob_backend")))
                {
                    _db.SetSyncState("blob_backend", "gdrive");
                    _db.SetSyncState("cache_policy", "on_demand");
                }
                return status;
            }
            case "sync.googleDriveCancel":
                _google.CancelLogin();
                return new { cancelled = true };
            case "sync.googleDriveLogout":
                _google.Logout();
                return _google.GetStatus();
            case "sync.status":
                return new { state = "idle", conflicts = 0, pending = 0, localSeq = _db.GetSyncState("pg_last_seq", "0") };
            case "sync.runNow":
            {
                var url = FirstNonEmpty(_db.GetSyncState("pg_sync_url"), DefaultPgSyncUrl);
                var (provider, mode) = ResolveSyncTokenProvider(url, null);
                EmitEvent("sync.status", new { state = "syncing" });
                try
                {
                    var res = await _pg.SyncAsync(url, provider, mode == "google");
                    EmitEvent("sync.status", new { state = "idle", conflicts = 0, pending = 0, lastSyncedAt = VaultDatabase.NowMs() });
                    EmitEvent("vaultDidChange", new { });
                    _search.TriggerBackgroundIndexIfReady(_db, null, EmitIndexProgress);
                    return res;
                }
                catch (Exception ex)
                {
                    EmitEvent("sync.status", new { state = "error", message = ex.Message });
                    throw;
                }
            }
            case "onboarding.inspect":
            {
                var def = DefaultVaultDir();
                var empty = !Directory.Exists(def) || !Directory.EnumerateFileSystemEntries(def).Any();
                long? free = null;
                try { free = new DriveInfo(Path.GetPathRoot(def)!).AvailableFreeSpace; } catch { }
                return new { defaultPath = def, locationEmpty = empty, freeBytes = free };
            }
            case "onboarding.chooseLocation":
            {
                var folder = await PickFolderAsync();
                if (folder is null) return new { cancelled = true };
                var empty = !Directory.Exists(folder) || !Directory.EnumerateFileSystemEntries(folder).Any();
                long? free = null;
                try { free = new DriveInfo(Path.GetPathRoot(folder)!).AvailableFreeSpace; } catch { }
                return new { cancelled = false, path = folder, empty, freeBytes = free };
            }
            case "onboarding.createEmpty":
            {
                var target = p.TryGetProperty("path", out var pt) && !string.IsNullOrWhiteSpace(pt.GetString())
                    ? pt.GetString()!
                    : DefaultVaultDir();
                SwitchVault(target);
                return new { ok = true, path = target };
            }
            case "onboarding.openExisting":
            {
                var folder = await PickFolderAsync();
                if (folder is null) return new { cancelled = true };
                var isVault = File.Exists(Path.Combine(folder, ".quillore", "library.sqlite"));
                if (isVault) SwitchVault(folder);
                return new { cancelled = false, path = folder, exists = true, isVault };
            }
            case "library.snapshot":
                return _db.GetLibrarySnapshot();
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
                return await _search.QueryAsync(_db, req);
            }
            case "model.status":
                return _search.GetModelStatus();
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
                _search.TriggerBackgroundIndexIfReady(_db, null, EmitIndexProgress);
                return status;
            }
            case "model.cancel":
                _search.CancelModelInstall();
                return new { cancelled = true };
            case "model.uninstall":
                return await _search.UninstallModelAsync();
            case "search.indexStatus":
                return _search.GetIndexStatus(_db);
            case "search.reindex":
            {
                var rebuild = p.ValueKind == JsonValueKind.Object
                    && p.TryGetProperty("rebuild", out var rb)
                    && rb.ValueKind == JsonValueKind.True;
                return await _search.IndexLibraryAsync(_db, rebuild, EmitIndexProgress);
            }
            case "search.cancelIndex":
                _search.CancelIndexing();
                return new { cancelled = true };
            case "annotations.list":
                return new { annotations = _db.ListAnnotations(p.GetProperty("attachmentKey").GetString()!) };
            case "annotations.create":
                return _db.CreateAnnotation(p);
            case "annotations.update":
                _db.UpdateAnnotation(p);
                return new { ok = true };
            case "annotations.delete":
                _db.DeleteEntity("annotations", "annotation", p.GetProperty("key").GetString()!);
                return new { ok = true };
            case "notes.save":
                return _db.SaveNote(p);
            case "notes.delete":
                _db.DeleteEntity("notes", "note", p.GetProperty("key").GetString()!);
                return new { ok = true };
            case "collections.create":
                return _db.CreateCollection(
                    p.GetProperty("name").GetString() ?? "Collection",
                    p.TryGetProperty("parentKey", out var pk) && pk.ValueKind == JsonValueKind.String ? pk.GetString() : null);
            case "collections.rename":
                _db.RenameCollection(p.GetProperty("key").GetString()!, p.GetProperty("name").GetString() ?? "");
                return new { ok = true };
            case "collections.delete":
                _db.DeleteEntity("collections", "collection", p.GetProperty("key").GetString()!);
                return new { ok = true };
            case "items.create":
                return _db.CreateItem(p);
            case "items.updateState":
                _db.UpdateItemState(p);
                return new { ok = true };
            case "items.restore":
                _db.RestoreItem(p.GetProperty("key").GetString()!);
                return new { ok = true };
            case "items.trash":
            case "items.purge":
                _db.DeleteEntity("items", "item", p.GetProperty("key").GetString()!);
                return new { ok = true };
            case "attachments.materialize":
            {
                var key = p.GetProperty("attachmentKey").GetString()!;
                await EnsureAttachmentDownloadedAsync(key);
                _search.TriggerBackgroundIndexIfReady(_db, key, EmitIndexProgress);
                return new { attachmentKey = key, localState = "local" };
            }
            case "attachments.attachPDF":
            {
                var itemKey = p.GetProperty("itemKey").GetString()!;
                var picked = await PickPdfAsync();
                if (picked is null) return new { cancelled = true };
                var attKey = _db.ImportLocalPdf(itemKey, picked);
                _search.TriggerBackgroundIndexIfReady(_db, attKey, EmitIndexProgress);
                return new { cancelled = false, attachmentKey = attKey };
            }
            case "window.openReader":
            {
                var itemKey = p.TryGetProperty("itemKey", out var ik) ? ik.GetString() ?? "" : "";
                var query = $"standalone=1&item={Uri.EscapeDataString(itemKey)}";
                if (p.TryGetProperty("page", out var pg) && pg.ValueKind == JsonValueKind.Number)
                    query += $"&page={pg.GetInt32()}";
                DispatcherQueue.TryEnqueue(() =>
                {
                    var reader = new MainWindow(_db.VaultRoot, query);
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
                return CliPathInstaller.GetStatus();
            case "cli.install":
            {
                var force = p.ValueKind == JsonValueKind.Object
                    && p.TryGetProperty("force", out var f)
                    && f.ValueKind == JsonValueKind.True;
                return CliPathInstaller.Install(force);
            }
            case "cli.uninstall":
                return CliPathInstaller.Uninstall();
            case "items.reveal":
            {
                var rel = p.TryGetProperty("relPath", out var rp) ? rp.GetString() : null;
                if (!string.IsNullOrEmpty(rel))
                {
                    var full = _db.ResolveSafePath(rel);
                    if (File.Exists(full))
                        Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{full}\"") { UseShellExecute = true });
                }
                return new { ok = true };
            }
            default:
                throw new NotSupportedException($"Method not implemented on Windows: {method}");
        }
    }

    private object BuildBlobConfigReply()
    {
        var tokenSet = !string.IsNullOrEmpty(_credentials.Get(PgService, "jwt"));
        var authMode = _google.HasRefreshToken ? "google" : (tokenSet ? "token" : "none");
        double? maxGb = double.TryParse(_db.GetSyncState("max_cache_gb"), out var g) ? g : null;
        return new
        {
            activeBlobBackend = NullIfEmpty(_db.GetSyncState("blob_backend")) ?? "none",
            cachePolicy = NullIfEmpty(_db.GetSyncState("cache_policy")) ?? "on_demand",
            maxCacheGB = maxGb,
            localBlobPath = NullIfEmpty(_db.GetSyncState("local_blob_path")),
            postgresSyncURL = NullIfEmpty(_db.GetSyncState("pg_sync_url")),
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

    private void SwitchVault(string newVaultDir)
    {
        _search.InvalidateVault();
        _db.Dispose();
        _db = new VaultDatabase(newVaultDir);
        _pg = new PostgresSyncClient(_db);
        try { VaultConfigStore.SaveVaultRoot(newVaultDir); } catch { }
        EmitEvent("vaultDidChange", new { });
    }

    private void EmitIndexProgress(IndexProgress progress) =>
        EmitEvent("search.indexProgress", progress);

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

    private async Task EnsureAttachmentDownloadedAsync(string attachmentKey)
    {
        var (rel, remoteKey, providerId, _) = _db.GetAttachmentBlobInfo(attachmentKey);
        if (string.IsNullOrEmpty(rel)) throw new FileNotFoundException($"Attachment not found: {attachmentKey}");
        var localPath = _db.ResolveSafePath(rel);
        if (File.Exists(localPath))
        {
            _db.MarkAttachmentLocal(attachmentKey);
            return;
        }

        var backend = _db.GetSyncState("blob_backend", _google.HasRefreshToken ? "gdrive" : "");
        byte[] bytes;
        if (backend == "gdrive")
        {
            bytes = await _google.DownloadFileAsync(providerId, remoteKey);
        }
        else if (backend == "local")
        {
            var localRoot = _db.GetSyncState("local_blob_path");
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
        _db.MarkAttachmentLocal(attachmentKey);
    }

    private void OnAssetRequested(CoreWebView2 sender, CoreWebView2WebResourceRequestedEventArgs args)
    {
        if (!Uri.TryCreate(args.Request.Uri, UriKind.Absolute, out var uri)) return;
        var originHeader = $"Access-Control-Allow-Origin: https://{AppHost}\r\n";

        if (args.Request.Method.Equals("OPTIONS", StringComparison.OrdinalIgnoreCase))
        {
            args.Response = sender.Environment.CreateWebResourceResponse(
                null, 204, "No Content",
                originHeader + "Access-Control-Allow-Headers: Range\r\nAccess-Control-Allow-Methods: GET, HEAD, OPTIONS");
            return;
        }

        var path = uri.AbsolutePath;
        if (path.StartsWith("/pdf/", StringComparison.OrdinalIgnoreCase))
        {
            var attKey = Uri.UnescapeDataString(path["/pdf/".Length..]);
            var rel = _db.GetAttachmentRelPath(attKey);
            if (string.IsNullOrEmpty(rel)) { args.Response = NotFound(sender, originHeader); return; }
            ServeFileWithRange(sender, args, _db.ResolveSafePath(rel), "application/pdf", originHeader);
            return;
        }

        if (path.StartsWith("/figure/", StringComparison.OrdinalIgnoreCase))
        {
            var annKey = Uri.UnescapeDataString(path["/figure/".Length..]);
            var figRel = Path.Combine(".quillore", "figures", $"{annKey}.png");
            ServeFileWithRange(sender, args, _db.ResolveSafePath(figRel), "image/png", originHeader);
            return;
        }

        args.Response = NotFound(sender, originHeader);
    }

    private static void ServeFileWithRange(
        CoreWebView2 sender,
        CoreWebView2WebResourceRequestedEventArgs args,
        string fullPath,
        string contentType,
        string originHeader)
    {
        if (!File.Exists(fullPath)) { args.Response = NotFound(sender, originHeader); return; }
        var total = new FileInfo(fullPath).Length;
        var rangeHeader = args.Request.Headers.Contains("Range") ? args.Request.Headers.GetHeader("Range") : null;
        long start = 0, end = Math.Max(0, total - 1);
        int status = 200;
        string reason = "OK";

        if (!string.IsNullOrEmpty(rangeHeader) && rangeHeader.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase))
        {
            var parts = rangeHeader["bytes=".Length..].Split('-', 2);
            if (long.TryParse(parts[0], out var s)) start = s;
            if (parts.Length > 1 && long.TryParse(parts[1], out var e)) end = Math.Min(e, total - 1);
            if (start >= total || start > end)
            {
                args.Response = sender.Environment.CreateWebResourceResponse(null, 416, "Range Not Satisfiable", originHeader + $"Content-Range: bytes */{total}");
                return;
            }
            status = 206;
            reason = "Partial Content";
        }

        var len = total == 0 ? 0 : (end - start + 1);
        var buf = new byte[len];
        using (var fs = File.OpenRead(fullPath))
        {
            fs.Position = start;
            if (len > 0) fs.ReadExactly(buf);
        }
        var headers = originHeader + $"Content-Type: {contentType}\r\nAccept-Ranges: bytes\r\nContent-Length: {len}";
        if (status == 206) headers += $"\r\nContent-Range: bytes {start}-{end}/{total}";
        args.Response = sender.Environment.CreateWebResourceResponse(buf.AsBuffer().AsStream().AsRandomAccessStream(), status, reason, headers);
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

    private static string FindWebDist()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        var bundled = Path.Combine(dir.FullName, "WebDist");
        if (Directory.Exists(bundled)) return bundled;
        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "src", "web", "dist");
            if (Directory.Exists(candidate)) return candidate;
            dir = dir.Parent;
        }
        return AppContext.BaseDirectory;
    }
}
