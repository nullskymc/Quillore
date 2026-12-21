using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.Web.WebView2.Core;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Quillore.Windows;

/// <summary>
/// Native WinUI 3 + WebView2 host backed directly by in-process C# Core
/// (VaultDatabase SQLite/FTS5 + PostgresSyncClient + S3BlobClient + DPAPI).
/// Zero Rust dependency, zero Named Pipe child processes.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const string AppHost = "quillore.local";
    private const string AssetHost = "quillore-asset.local";
    private const string PgService = "com.nullskymc.quillore.postgres-sync";
    private const string S3Service = "com.nullskymc.quillore.s3";

    private readonly DpapiCredentialStore _credentials = new();
    private readonly S3BlobClient _blobs = new();
    private VaultDatabase _db;
    private PostgresSyncClient _pg;
    private bool _isReady;

    public MainWindow() : this(DefaultVaultDir()) { }

    public MainWindow(string vaultDir)
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragRegion);
        TrySetMicaBackdrop();

        _db = new VaultDatabase(vaultDir);
        _pg = new PostgresSyncClient(_db);

        Closed += (_, _) => _db.Dispose();
        _ = InitializeWebViewAsync();
    }

    private static string DefaultVaultDir()
    {
        return Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Quillore",
            "Vault");
    }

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
        core.WebMessageReceived += OnWebMessageReceived;

        core.Navigate($"https://{AppHost}/index.html");
        _isReady = true;
    }

    private void EmitEvent(string eventName, object? payload)
    {
        if (!_isReady || WebView.CoreWebView2 is null) return;
        // Exact envelope expected by WebApp/src/lib/transport.ts normalizeInboundMessage()
        var json = JsonSerializer.Serialize(new { kind = "event", @event = eventName, payload });
        DispatcherQueue.TryEnqueue(() => WebView.CoreWebView2.PostWebMessageAsJson(json));
    }

    private void SendReply(string id, bool ok, object? result = null, object? error = null)
    {
        var json = JsonSerializer.Serialize(new { kind = "reply", id, ok, result, error });
        DispatcherQueue.TryEnqueue(() => WebView.CoreWebView2.PostWebMessageAsJson(json));
    }

    private async void OnWebMessageReceived(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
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
            case "library.snapshot":
                return _db.GetLibrarySnapshot();
            case "search.query":
                return _db.SearchFts(p.TryGetProperty("query", out var q) ? q.GetString() ?? "" : "");
            case "annotations.list":
                return new { annotations = _db.ListAnnotations(p.GetProperty("attachmentKey").GetString()!) };
            case "annotations.create":
                return _db.CreateAnnotation(p);
            case "notes.save":
                return _db.SaveNote(p);
            case "notes.delete":
                _db.DeleteEntity("notes", "note", p.GetProperty("key").GetString()!);
                return new { ok = true };
            case "items.trash":
            case "items.purge":
                _db.DeleteEntity("items", "item", p.GetProperty("key").GetString()!);
                return new { ok = true };
            case "settings.blobConfig":
                return new
                {
                    activeBlobBackend = _db.GetSyncState("blob_backend"),
                    postgresSyncURL = _db.GetSyncState("pg_sync_url"),
                    postgresTokenConfigured = !string.IsNullOrEmpty(_credentials.Get(PgService, "jwt")),
                };
            case "settings.saveBlobConfig":
                if (p.TryGetProperty("postgresSyncURL", out var pgUrl))
                    _db.SetSyncState("pg_sync_url", pgUrl.ValueKind == JsonValueKind.String ? pgUrl.GetString() ?? "" : "");
                if (p.TryGetProperty("postgresSyncToken", out var pgTok) && pgTok.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(pgTok.GetString()))
                    _credentials.Set(PgService, "jwt", pgTok.GetString()!.Trim());
                if (p.TryGetProperty("clearPostgresToken", out var clr) && clr.ValueKind == JsonValueKind.True)
                    _credentials.Delete(PgService, "jwt");
                return new { ok = true };
            case "settings.testPostgresSync":
            {
                var url = p.TryGetProperty("postgresSyncURL", out var u) && u.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(u.GetString())
                    ? u.GetString()!
                    : _db.GetSyncState("pg_sync_url");
                var jwt = p.TryGetProperty("postgresSyncToken", out var t) && t.ValueKind == JsonValueKind.String && !string.IsNullOrWhiteSpace(t.GetString())
                    ? t.GetString()!
                    : _credentials.Get(PgService, "jwt") ?? "";
                return await _pg.StatusAsync(url, jwt);
            }
            case "sync.status":
                return new { state = "idle", localSeq = _db.GetSyncState("pg_last_seq", "0") };
            case "sync.runNow":
            {
                var url = _db.GetSyncState("pg_sync_url");
                var jwt = _credentials.Get(PgService, "jwt") ?? "";
                if (string.IsNullOrEmpty(url) || string.IsNullOrEmpty(jwt))
                    throw new InvalidOperationException("PostgreSQL sync is not configured.");
                EmitEvent("sync.status", new { state = "syncing" });
                var res = await _pg.SyncAsync(url, jwt);
                EmitEvent("sync.status", new { state = "idle" });
                EmitEvent("vaultDidChange", new { });
                return res;
            }
            case "attachments.materialize":
            {
                var key = p.GetProperty("attachmentKey").GetString()!;
                await EnsureAttachmentDownloadedAsync(key);
                return new { attachmentKey = key, localState = "local" };
            }
            case "attachments.attachPDF":
            {
                var itemKey = p.GetProperty("itemKey").GetString()!;
                var picked = await PickPdfAsync();
                if (picked is null) return new { cancelled = true };
                var attKey = _db.ImportLocalPdf(itemKey, picked);
                return new { cancelled = false, attachmentKey = attKey };
            }
            case "system.openExternal":
            {
                var target = p.GetProperty("url").GetString()!;
                if (Uri.TryCreate(target, UriKind.Absolute, out var uri) && uri.Scheme is "https" or "http")
                    Process.Start(new ProcessStartInfo(uri.ToString()) { UseShellExecute = true });
                return new { ok = true };
            }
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
            case "window.setTitle":
                Title = p.TryGetProperty("title", out var tt) ? tt.GetString() ?? "Quillore" : "Quillore";
                return new { ok = true };
            case "window.close":
                Close();
                return new { ok = true };
            default:
                throw new NotSupportedException($"Method not implemented on Windows: {method}");
        }
    }

    private async Task EnsureAttachmentDownloadedAsync(string attachmentKey)
    {
        var (rel, remoteKey, _) = _db.GetAttachmentBlobInfo(attachmentKey);
        if (string.IsNullOrEmpty(rel)) throw new FileNotFoundException($"Attachment not found: {attachmentKey}");
        var localPath = _db.ResolveSafePath(rel);
        if (File.Exists(localPath))
        {
            _db.MarkAttachmentLocal(attachmentKey);
            return;
        }
        if (string.IsNullOrEmpty(remoteKey)) throw new FileNotFoundException($"Attachment has no remote blob key: {attachmentKey}");

        var endpoint = _credentials.Get(S3Service, "endpoint") ?? throw new InvalidOperationException("S3 endpoint missing");
        var region = _credentials.Get(S3Service, "region") ?? "auto";
        var bucket = _credentials.Get(S3Service, "bucket") ?? throw new InvalidOperationException("S3 bucket missing");
        var accessKey = _credentials.Get(S3Service, "accessKeyId") ?? throw new InvalidOperationException("S3 access key missing");
        var secretKey = _credentials.Get(S3Service, "secretAccessKey") ?? throw new InvalidOperationException("S3 secret key missing");

        var bytes = await _blobs.GetObjectAsync(endpoint, region, bucket, remoteKey, accessKey, secretKey);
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
        var file = await picker.PickSingleFileAsync();
        return file?.Path;
    }

    private static string FindWebDist()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        var bundled = Path.Combine(dir.FullName, "WebDist");
        if (Directory.Exists(bundled)) return bundled;
        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "WebApp", "dist");
            if (Directory.Exists(candidate)) return candidate;
            dir = dir.Parent;
        }
        return AppContext.BaseDirectory;
    }
}
