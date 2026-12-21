using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Microsoft.Web.WebView2.Core;
using Quillore.Windows.Bridge;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text.Json;
using Windows.Storage.Pickers;
using Windows.Storage.Streams;
using WinRT.Interop;

namespace Quillore.Windows;

public sealed partial class MainWindow : Window
{
    private const string VirtualHost = "quillore.local";
    private const string AssetHost = "quillore-asset.local";
    private const int RangeStreamBufferSize = 65536;

    private AppServerClient? _appServer;
    private Action<string, JsonElement>? _feedHandler;
    private string _vaultDir = "";
    private readonly AppServerClient? _sharedAppServer;
    private readonly string? _readerQuery;

    // Shared AppServerClient reference counting across main & standalone reader windows
    private static readonly object LifecycleLock = new();
    private static readonly HashSet<MainWindow> ActiveWindows = new();
    private static readonly Dictionary<AppServerClient, int> AppServerRefCounts = new();

    // In-memory attachmentKey -> full local PDF path cache (invalidated on vault switch or miss)
    private static readonly object CacheLock = new();
    private static readonly ConcurrentDictionary<string, string> AttachmentPathCache = new(StringComparer.Ordinal);
    private static string _cachedVaultRoot = "";

    public MainWindow() : this(null, null, null)
    {
    }

    /// <summary>
    /// Standalone reader window. Shares the library window's app-server connection and vault,
    /// and loads index.html with the standalone reader query.
    /// </summary>
    private MainWindow(AppServerClient? sharedAppServer, string? vaultDir, string? readerQuery)
    {
        _sharedAppServer = sharedAppServer;
        _vaultDir = vaultDir ?? "";
        _readerQuery = readerQuery;

        lock (LifecycleLock)
        {
            ActiveWindows.Add(this);
            if (sharedAppServer is not null)
            {
                AcquireAppServerRefLocked(sharedAppServer);
            }
        }

        InitializeComponent();
        ConfigureWindowChrome();
        Closed += OnWindowClosed;
        _ = InitializeWebViewAndCoreAsync();
    }

    private static void AcquireAppServerRefLocked(AppServerClient client)
    {
        if (AppServerRefCounts.TryGetValue(client, out var count))
        {
            AppServerRefCounts[client] = count + 1;
        }
        else
        {
            AppServerRefCounts[client] = 1;
        }
    }

    private static bool ReleaseAppServerRefLocked(AppServerClient client)
    {
        if (!AppServerRefCounts.TryGetValue(client, out var count)) return false;
        if (count <= 1)
        {
            AppServerRefCounts.Remove(client);
            return true;
        }
        AppServerRefCounts[client] = count - 1;
        return false;
    }

    private static void InvalidateAttachmentCacheIfVaultChanged(string vaultRoot)
    {
        var normalized = string.IsNullOrWhiteSpace(vaultRoot) ? "" : Path.GetFullPath(vaultRoot);
        lock (CacheLock)
        {
            if (!string.Equals(_cachedVaultRoot, normalized, StringComparison.OrdinalIgnoreCase))
            {
                AttachmentPathCache.Clear();
                _cachedVaultRoot = normalized;
            }
        }
    }

    private static void ClearAttachmentCache()
    {
        lock (CacheLock)
        {
            AttachmentPathCache.Clear();
        }
    }

    private void ConfigureWindowChrome()
    {
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragRegion);

        if (MicaController.IsSupported())
        {
            SystemBackdrop = new MicaBackdrop { Kind = MicaKind.Base };
        }
        else if (DesktopAcrylicController.IsSupported())
        {
            SystemBackdrop = new DesktopAcrylicBackdrop();
        }
    }

    private async Task InitializeWebViewAndCoreAsync()
    {
        await WebView.EnsureCoreWebView2Async();
        var core = WebView.CoreWebView2;

        var distDir = ResolveWebAppDistPath();
        core.SetVirtualHostNameToFolderMapping(
            VirtualHost,
            distDir,
            CoreWebView2HostResourceAccessKind.Allow);

        // Inject the asset base and platform attributes before any page script executes.
        // window exists at document creation, but document.documentElement may not yet.
        await core.AddScriptToExecuteOnDocumentCreatedAsync(
            "window.__QUILLORE_ASSET_BASE__ = 'https://" + AssetHost + "';" +
            "(function(){function apply(){var el=document.documentElement;if(!el){return false;}" +
            "el.dataset.platform='windows';el.dataset.nativeVibrancy='true';return true;}" +
            "if(!apply()){document.addEventListener('readystatechange',function onReady(){" +
            "if(apply()){document.removeEventListener('readystatechange',onReady);}});" +
            "document.addEventListener('DOMContentLoaded',apply);}})();"
        );

        // PDFs are served from a separate host: quillore.local is folder-mapped to dist/,
        // and folder-mapped hosts do not raise WebResourceRequested.
        core.AddWebResourceRequestedFilter($"https://{AssetHost}/*", CoreWebView2WebResourceContext.All);
        core.WebResourceRequested += OnAssetWebResourceRequested;

        core.WebMessageReceived += OnWebMessageReceived;

        var vaultDir = !string.IsNullOrWhiteSpace(_vaultDir)
            ? _vaultDir
            : (Environment.GetEnvironmentVariable("QUILLORE_VAULT")
                ?? Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "Quillore",
                    "Vault"));
        Directory.CreateDirectory(vaultDir);
        _vaultDir = vaultDir;
        InvalidateAttachmentCacheIfVaultChanged(vaultDir);

        _feedHandler = (eventName, payload) =>
        {
            DispatcherQueue.TryEnqueue(() =>
            {
                try
                {
                    var envelope = JsonSerializer.Serialize(new { type = "event", name = eventName, payload });
                    core.PostWebMessageAsJson(envelope);
                }
                catch
                {
                    // Window/WebView may already be closing
                }
            });
        };

        if (_sharedAppServer is not null)
        {
            _appServer = _sharedAppServer;
            _appServer.OnFeedEvent += _feedHandler;
        }
        else
        {
            var quilloreExe = ResolveQuilloreExePath();
            if (File.Exists(quilloreExe))
            {
                var client = new AppServerClient(quilloreExe, vaultDir);
                client.OnFeedEvent += _feedHandler;
                lock (LifecycleLock)
                {
                    AcquireAppServerRefLocked(client);
                }
                _appServer = client;
                await client.StartAsync();
            }
        }

        var query = string.IsNullOrEmpty(_readerQuery) ? "" : "?" + _readerQuery;
        core.Navigate($"https://{VirtualHost}/index.html{query}");
    }

    private async void OnWebMessageReceived(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        try
        {
            using var doc = JsonDocument.Parse(args.WebMessageAsJson);
            var root = doc.RootElement;
            var id = root.TryGetProperty("id", out var idProp) ? idProp.GetString() ?? "" : "";
            var method = root.TryGetProperty("method", out var mProp) ? mProp.GetString() ?? "" : "";
            var hasParams = root.TryGetProperty("params", out var paramsProp);
            var paramsEl = hasParams ? paramsProp.Clone() : JsonDocument.Parse("{}").RootElement;

            if (method == "window.setTitle" && paramsEl.TryGetProperty("title", out var titleProp))
            {
                Title = titleProp.GetString() ?? "Quillore";
                ReplyToWeb(sender, id, true, new { ok = true }, null);
                return;
            }
            if (method == "window.close")
            {
                Close();
                return;
            }

            if (method == "window.openReader")
            {
                OpenReaderWindow(paramsEl);
                ReplyToWeb(sender, id, true, new { ok = true }, null);
                return;
            }

            if (method.StartsWith("pdf.", StringComparison.Ordinal))
            {
                await HandlePdfBridgeAsync(sender, id, method, paramsEl);
                return;
            }

            if (method.StartsWith("onboarding.", StringComparison.Ordinal))
            {
                await HandleOnboardingAsync(sender, id, method, paramsEl);
                return;
            }

            if (_appServer is null)
            {
                ReplyToWeb(sender, id, false, null, new { message = "app-server not running", category = "unavailable" });
                return;
            }

            var (ok, result, error) = await _appServer.CallAsync(method, paramsEl);
            if (method == "library.snapshot" && !ok)
            {
                // Older Rust builds lack library.snapshot: compose it from items.list + collections.list.
                var shim = await ComposeLibrarySnapshotAsync();
                if (shim is not null)
                {
                    ReplyToWeb(sender, id, true, shim, null);
                    return;
                }
            }
            if (ok && (method == "attachments.addFile" || method == "attachments.attachPDF" ||
                       method == "attachments.delete" || method == "attachments.rename"))
            {
                ClearAttachmentCache();
            }
            ReplyToWeb(sender, id, ok, result, error);
        }
        catch (Exception ex)
        {
            var errPayload = JsonSerializer.Serialize(new
            {
                type = "reply",
                id = "",
                ok = false,
                error = new { message = ex.Message, category = "unexpected" }
            });
            sender.PostWebMessageAsJson(errPayload);
        }
    }

    private static void ReplyToWeb(CoreWebView2 core, string id, bool ok, object? result, object? error)
    {
        var payload = JsonSerializer.Serialize(new { type = "reply", id, ok, result, error });
        core.PostWebMessageAsJson(payload);
    }

    /// <summary>
    /// Walks up from the app directory looking for <paramref name="relative"/> so dev builds work
    /// regardless of output depth (bin\x64\Release\net8.0-windows..., with or without a RID folder).
    /// </summary>
    private static string? FindInAncestors(string relative, bool directory)
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        for (var depth = 0; dir is not null && depth < 10; depth++, dir = dir.Parent)
        {
            var candidate = Path.Combine(dir.FullName, relative);
            if (directory ? Directory.Exists(candidate) : File.Exists(candidate))
            {
                return candidate;
            }
        }
        return null;
    }

    private static string ResolveWebAppDistPath()
    {
        var baseDir = AppContext.BaseDirectory;
        var bundled = Path.Combine(baseDir, "WebApp");
        if (Directory.Exists(bundled)) return bundled;
        return FindInAncestors(Path.Combine("WebApp", "dist"), directory: true) ?? baseDir;
    }

    private static string ResolveQuilloreExePath()
    {
        var baseDir = AppContext.BaseDirectory;

        // Windows file names are case-insensitive: the WinUI shell is Quillore.exe, so a bundled
        // Rust "quillore.exe" beside it is the shell itself. Never launch ourselves as app-server.
        var selfPath = Environment.ProcessPath;
        foreach (var name in new[] { "quillore-core.exe", "quillore-rust.exe", "quillore.exe" })
        {
            var bundled = Path.GetFullPath(Path.Combine(baseDir, name));
            if (!File.Exists(bundled)) continue;
            if (selfPath is not null &&
                string.Equals(bundled, Path.GetFullPath(selfPath), StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }
            return bundled;
        }

        foreach (var profile in new[] { "release", "debug" })
        {
            var dev = FindInAncestors(Path.Combine("Rust", "target", profile, "quillore.exe"), directory: false);
            if (dev is not null) return dev;
        }
        return Path.Combine(baseDir, "quillore-core.exe");
    }

    private async Task<JsonElement?> ComposeLibrarySnapshotAsync()
    {
        if (_appServer is null) return null;
        var empty = JsonDocument.Parse("{}").RootElement;
        var (itemsOk, itemsRes, _) = await _appServer.CallAsync("items.list", empty);
        var (colsOk, colsRes, _) = await _appServer.CallAsync("collections.list", empty);
        if (!itemsOk || !colsOk) return null;

        var items = new List<Dictionary<string, object?>>();
        if (itemsRes is { ValueKind: JsonValueKind.Array } itemsArr)
        {
            foreach (var it in itemsArr.EnumerateArray())
            {
                var key = Str(it, "key");
                if (string.IsNullOrEmpty(key)) continue;
                var authors = new List<string>();
                if (it.TryGetProperty("creators", out var creators) && creators.ValueKind == JsonValueKind.Array)
                {
                    foreach (var c in creators.EnumerateArray())
                    {
                        var name = Str(c, "name");
                        if (string.IsNullOrWhiteSpace(name))
                        {
                            name = $"{Str(c, "firstName")} {Str(c, "lastName")}".Trim();
                        }
                        if (!string.IsNullOrWhiteSpace(name)) authors.Add(name);
                    }
                }
                var notes = new List<JsonElement>();
                var attachments = new List<Dictionary<string, object?>>();
                using var keyDoc = JsonDocument.Parse(JsonSerializer.Serialize(new { itemKey = key }));
                var (notesOk, notesRes, _) = await _appServer.CallAsync("notes.list", keyDoc.RootElement);
                if (notesOk && notesRes is { ValueKind: JsonValueKind.Array } notesArr)
                {
                    notes.AddRange(notesArr.EnumerateArray().Select(n => n.Clone()));
                }
                using var attDoc = JsonDocument.Parse(JsonSerializer.Serialize(new { itemKey = key }));
                // attachments are fetched per item through items.get (includes notes + attachments).
                var (getOk, getRes, _) = await _appServer.CallAsync("items.get", attDoc.RootElement);
                if (getOk && getRes is { } detail && detail.TryGetProperty("attachments", out var atts) &&
                    atts.ValueKind == JsonValueKind.Array)
                {
                    foreach (var a in atts.EnumerateArray())
                    {
                        var filename = Str(a, "filename");
                        attachments.Add(new Dictionary<string, object?>
                        {
                            ["key"] = Str(a, "key"),
                            ["title"] = string.IsNullOrWhiteSpace(Str(a, "title")) ? filename : Str(a, "title"),
                            ["filename"] = string.IsNullOrWhiteSpace(filename) ? null : filename,
                            ["contentType"] = Str(a, "contentType") ?? "application/pdf",
                            ["linkMode"] = Str(a, "linkMode") ?? "imported_file",
                            ["localState"] = Str(a, "localState") ?? "missing",
                            ["remoteBackend"] = Str(a, "remoteBackend"),
                            ["url"] = Str(a, "url"),
                            ["sizeBytes"] = Num(a, "sizeBytes"),
                            ["pageCount"] = Num(a, "pageCount"),
                            ["annotationCount"] = 0,
                        });
                    }
                }
                items.Add(new Dictionary<string, object?>
                {
                    ["key"] = key,
                    ["title"] = Str(it, "title") ?? "",
                    ["authors"] = authors,
                    ["year"] = Num(it, "year") ?? 0,
                    ["venue"] = Str(it, "venue") ?? "",
                    ["kind"] = Str(it, "itemType") ?? "document",
                    ["doi"] = Str(it, "doi"),
                    ["arxiv"] = Str(it, "arxivId"),
                    ["abstract"] = Str(it, "abstractText") ?? "",
                    ["tags"] = StrArray(it, "tags"),
                    ["collectionKeys"] = StrArray(it, "collections"),
                    ["attachments"] = attachments,
                    ["notes"] = notes,
                    ["recent"] = false,
                    ["starred"] = it.TryGetProperty("starred", out var st) && st.ValueKind == JsonValueKind.True,
                    ["readStatus"] = Str(it, "readStatus"),
                });
            }
        }

        var collections = new List<Dictionary<string, object?>>();
        if (colsRes is { ValueKind: JsonValueKind.Array } colsArr)
        {
            foreach (var c in colsArr.EnumerateArray())
            {
                collections.Add(new Dictionary<string, object?>
                {
                    ["key"] = Str(c, "key"),
                    ["name"] = Str(c, "name") ?? "",
                    ["parentKey"] = Str(c, "parentKey"),
                });
            }
        }

        var snapshot = new Dictionary<string, object?>
        {
            ["vaultRoot"] = _vaultDir,
            ["vaultPath"] = _vaultDir,
            ["collections"] = collections,
            ["items"] = items,
        };
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(snapshot));
        return doc.RootElement.Clone();
    }

    private static string? Str(JsonElement el, string name) =>
        el.ValueKind == JsonValueKind.Object && el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String
            ? v.GetString()
            : null;

    private static double? Num(JsonElement el, string name) =>
        el.ValueKind == JsonValueKind.Object && el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Number
            ? v.GetDouble()
            : null;

    private static List<string> StrArray(JsonElement el, string name)
    {
        var list = new List<string>();
        if (el.ValueKind == JsonValueKind.Object && el.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.Array)
        {
            list.AddRange(v.EnumerateArray().Where(x => x.ValueKind == JsonValueKind.String).Select(x => x.GetString()!));
        }
        return list;
    }

    private static bool IsAbsentOrEmpty(string path) =>
        !Directory.Exists(path) || !Directory.EnumerateFileSystemEntries(path).Any();

    private static long? FreeBytes(string path)
    {
        try
        {
            var probe = Path.GetFullPath(path);
            while (!Directory.Exists(probe))
            {
                var parent = Path.GetDirectoryName(probe);
                if (string.IsNullOrEmpty(parent) || parent == probe) return null;
                probe = parent;
            }
            return new DriveInfo(Path.GetPathRoot(probe)!).AvailableFreeSpace;
        }
        catch
        {
            return null;
        }
    }

    private async Task<string?> PickFolderAsync()
    {
        var picker = new FolderPicker
        {
            SuggestedStartLocation = PickerLocationId.DocumentsLibrary,
            ViewMode = PickerViewMode.List,
        };
        picker.FileTypeFilter.Add("*");
        var hwnd = WindowNative.GetWindowHandle(this);
        InitializeWithWindow.Initialize(picker, hwnd);
        var folder = await picker.PickSingleFolderAsync();
        return folder?.Path;
    }

    private static async Task<(bool ok, string? error)> InitializeEmptyVaultAsync(string fullPath)
    {
        Directory.CreateDirectory(fullPath);
        var quilloreExe = ResolveQuilloreExePath();
        if (!File.Exists(quilloreExe))
        {
            return (false, $"quillore core binary not found at {quilloreExe}");
        }

        var psi = new ProcessStartInfo
        {
            FileName = quilloreExe,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
        };
        psi.ArgumentList.Add("--vault");
        psi.ArgumentList.Add(fullPath);
        psi.ArgumentList.Add("init");

        using var proc = Process.Start(psi);
        if (proc is null)
        {
            return (false, "failed to start quillore init process");
        }
        var stderrTask = proc.StandardError.ReadToEndAsync();
        var stdoutTask = proc.StandardOutput.ReadToEndAsync();
        await proc.WaitForExitAsync();
        var stderr = (await stderrTask).Trim();
        _ = await stdoutTask;

        if (proc.ExitCode != 0)
        {
            var reason = string.IsNullOrWhiteSpace(stderr) ? $"quillore init exited with code {proc.ExitCode}" : stderr;
            return (false, reason);
        }

        var sqlitePath = Path.Combine(fullPath, ".quillore", "library.sqlite");
        return File.Exists(sqlitePath)
            ? (true, null)
            : (false, "vault initialization completed but library.sqlite was not created");
    }

    private async Task HandleOnboardingAsync(CoreWebView2 sender, string id, string method, JsonElement paramsEl)
    {
        switch (method)
        {
            case "onboarding.inspect":
                ReplyToWeb(sender, id, true, new
                {
                    defaultPath = _vaultDir,
                    locationEmpty = IsAbsentOrEmpty(_vaultDir),
                    freeBytes = FreeBytes(_vaultDir),
                }, null);
                return;
            case "onboarding.pickFolder":
            {
                var picked = await PickFolderAsync();
                if (string.IsNullOrWhiteSpace(picked))
                {
                    ReplyToWeb(sender, id, true, new { cancelled = true, path = (string?)null, empty = true, freeBytes = (long?)null }, null);
                    return;
                }
                var full = Path.GetFullPath(picked);
                ReplyToWeb(sender, id, true, new { cancelled = false, path = full, empty = IsAbsentOrEmpty(full), freeBytes = FreeBytes(full) }, null);
                return;
            }
            case "onboarding.chooseLocation":
            {
                var path = Str(paramsEl, "path");
                if (string.IsNullOrWhiteSpace(path))
                {
                    path = await PickFolderAsync();
                }
                if (string.IsNullOrWhiteSpace(path))
                {
                    ReplyToWeb(sender, id, true, new { cancelled = true, path = (string?)null, empty = true, freeBytes = (long?)null }, null);
                    return;
                }
                var full = Path.GetFullPath(path);
                ReplyToWeb(sender, id, true, new { cancelled = false, path = full, empty = IsAbsentOrEmpty(full), freeBytes = FreeBytes(full) }, null);
                return;
            }
            case "onboarding.createEmpty":
            {
                var path = Str(paramsEl, "path");
                if (string.IsNullOrWhiteSpace(path))
                {
                    ReplyToWeb(sender, id, false, null, new { message = "missing path", category = "invalidFormat" });
                    return;
                }
                try
                {
                    var full = Path.GetFullPath(path);
                    var (initOk, initErr) = await InitializeEmptyVaultAsync(full);
                    if (!initOk)
                    {
                        ReplyToWeb(sender, id, false, null, new { message = initErr ?? "failed to initialize vault", category = "vault" });
                        return;
                    }
                    _vaultDir = full;
                    InvalidateAttachmentCacheIfVaultChanged(full);
                    ReplyToWeb(sender, id, true, new { cancelled = false, path = full, exists = true, isVault = true }, null);
                }
                catch (Exception ex)
                {
                    ReplyToWeb(sender, id, false, null, new { message = ex.Message, category = "vault" });
                }
                return;
            }
            case "onboarding.openExisting":
            {
                var path = Str(paramsEl, "path");
                if (string.IsNullOrWhiteSpace(path))
                {
                    path = await PickFolderAsync();
                    if (string.IsNullOrWhiteSpace(path))
                    {
                        ReplyToWeb(sender, id, true, new { cancelled = true, path = (string?)null, exists = false, isVault = false }, null);
                        return;
                    }
                }
                var full = Path.GetFullPath(path);
                var isVault = File.Exists(Path.Combine(full, ".quillore", "library.sqlite"));
                if (!isVault)
                {
                    ReplyToWeb(sender, id, false, null, new { message = "not a Quillore vault", category = "vault" });
                    return;
                }
                _vaultDir = full;
                InvalidateAttachmentCacheIfVaultChanged(full);
                ReplyToWeb(sender, id, true, new { cancelled = false, path = full, exists = true, isVault = true }, null);
                return;
            }
            default:
                ReplyToWeb(sender, id, false, null, new { message = $"Unknown method: {method}", category = "invalidFormat" });
                return;
        }
    }

    private async void OnWindowClosed(object sender, WindowEventArgs args)
    {
        var server = _appServer;
        _appServer = null;

        if (server is not null && _feedHandler is not null)
        {
            server.OnFeedEvent -= _feedHandler;
        }
        _feedHandler = null;

        var shouldDispose = false;
        lock (LifecycleLock)
        {
            ActiveWindows.Remove(this);
            if (server is not null)
            {
                shouldDispose = ReleaseAppServerRefLocked(server);
            }
        }

        if (shouldDispose && server is not null)
        {
            await server.DisposeAsync();
        }
    }

    // MARK: - Standalone reader windows

    private void OpenReaderWindow(JsonElement paramsEl)
    {
        var itemKey = Str(paramsEl, "itemKey") ?? Str(paramsEl, "item");
        if (string.IsNullOrWhiteSpace(itemKey)) return;

        var search = new List<string> { "standalone=1", "item=" + Uri.EscapeDataString(itemKey) };
        var tab = Str(paramsEl, "tab");
        search.Add("tab=" + Uri.EscapeDataString(string.IsNullOrWhiteSpace(tab) ? "read" : tab));
        if (paramsEl.ValueKind == JsonValueKind.Object && paramsEl.TryGetProperty("page", out var pageProp) &&
            pageProp.ValueKind == JsonValueKind.Number && pageProp.GetInt32() >= 1)
        {
            search.Add("page=" + pageProp.GetInt32());
        }
        var noteKey = Str(paramsEl, "noteKey");
        if (!string.IsNullOrWhiteSpace(noteKey)) search.Add("note=" + Uri.EscapeDataString(noteKey));
        var annotationKey = Str(paramsEl, "annotationKey");
        if (!string.IsNullOrWhiteSpace(annotationKey)) search.Add("annotation=" + Uri.EscapeDataString(annotationKey));

        var reader = new MainWindow(_appServer, _vaultDir, string.Join("&", search));
        reader.Activate();
    }

    // MARK: - pdf.* bridge calls (PDF.js renders; the shell only reports availability)

    private async Task HandlePdfBridgeAsync(CoreWebView2 sender, string id, string method, JsonElement paramsEl)
    {
        switch (method)
        {
            case "pdf.open":
            {
                var attachmentKey = Str(paramsEl, "attachmentKey") ?? "";
                var path = await ResolveAttachmentPathAsync(attachmentKey);
                if (path is null)
                {
                    ReplyToWeb(sender, id, true, new { status = "missing", downloadable = false }, null);
                    return;
                }
                var initialPage = 1;
                if (paramsEl.ValueKind == JsonValueKind.Object && paramsEl.TryGetProperty("initialPage", out var ip) &&
                    ip.ValueKind == JsonValueKind.Number && ip.GetInt32() >= 1)
                {
                    initialPage = ip.GetInt32();
                }
                ReplyToWeb(sender, id, true, new
                {
                    status = "ready",
                    currentPage = initialPage,
                    pageCount = 0,
                    scale = 1.0,
                    fitMode = true,
                    zoomMode = "fit-width",
                    canGoBack = false,
                    canGoForward = false,
                }, null);
                return;
            }
            case "pdf.outline":
                ReplyToWeb(sender, id, true, new { items = Array.Empty<object>() }, null);
                return;
            case "pdf.find":
            case "pdf.findNext":
            case "pdf.findPrevious":
                ReplyToWeb(sender, id, true, new { query = Str(paramsEl, "query") ?? "", current = 0, total = 0, page = (int?)null }, null);
                return;
            default:
                // pdf.close, pdf.layout, pdf.goToPage, pdf.zoom, pdf.clearFind, pdf.syncAnnotations,
                // pdf.setHighlightStyle, pdf.focusAnnotation, pdf.setViewOptions: handled by PDF.js in the page.
                ReplyToWeb(sender, id, true, new { ok = true }, null);
                return;
        }
    }

    /// <summary>
    /// Maps an attachment key to an existing local PDF path inside the vault,
    /// using an in-memory cache that only queries library.snapshot on cache miss or vault switch.
    /// </summary>
    private async Task<string?> ResolveAttachmentPathAsync(string attachmentKey)
    {
        if (string.IsNullOrWhiteSpace(attachmentKey) || _appServer is null) return null;

        InvalidateAttachmentCacheIfVaultChanged(_vaultDir);

        if (AttachmentPathCache.TryGetValue(attachmentKey, out var cachedPath))
        {
            if (File.Exists(cachedPath)) return cachedPath;
            AttachmentPathCache.TryRemove(attachmentKey, out _);
        }

        try
        {
            using var emptyDoc = JsonDocument.Parse("{}");
            var (ok, snapshot, _) = await _appServer.CallAsync("library.snapshot", emptyDoc.RootElement);
            if (!ok || snapshot is not { } snap || !snap.TryGetProperty("attachments", out var atts) ||
                atts.ValueKind != JsonValueKind.Array)
            {
                return null;
            }

            var root = Path.GetFullPath(_vaultDir);
            string? resolved = null;
            foreach (var att in atts.EnumerateArray())
            {
                var key = Str(att, "key");
                var rel = Str(att, "relPath");
                if (string.IsNullOrWhiteSpace(key) || string.IsNullOrWhiteSpace(rel)) continue;
                var full = Path.GetFullPath(Path.Combine(root, rel.Replace('/', Path.DirectorySeparatorChar)));
                if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase)) continue;
                if (!File.Exists(full)) continue;

                AttachmentPathCache[key] = full;
                if (string.Equals(key, attachmentKey, StringComparison.Ordinal))
                {
                    resolved = full;
                }
            }
            return resolved;
        }
        catch
        {
        }
        return null;
    }

    private static async Task<IRandomAccessStream> ReadFileRangeToStreamAsync(string path, long start, long length)
    {
        var ms = new MemoryStream((int)Math.Min(length, int.MaxValue));
        await using var fs = new FileStream(
            path,
            FileMode.Open,
            FileAccess.Read,
            FileShare.ReadWrite,
            bufferSize: RangeStreamBufferSize,
            useAsync: true);
        fs.Seek(start, SeekOrigin.Begin);

        var buffer = new byte[Math.Min(RangeStreamBufferSize, (int)Math.Max(1, Math.Min(length, RangeStreamBufferSize)))];
        var remaining = length;
        while (remaining > 0)
        {
            var toRead = (int)Math.Min(buffer.Length, remaining);
            var read = await fs.ReadAsync(buffer.AsMemory(0, toRead));
            if (read <= 0) break;
            ms.Write(buffer, 0, read);
            remaining -= read;
        }
        ms.Position = 0;
        return ms.AsRandomAccessStream();
    }

    // MARK: - https://quillore-asset.local/pdf/<key>

    private async void OnAssetWebResourceRequested(CoreWebView2 sender, CoreWebView2WebResourceRequestedEventArgs args)
    {
        var deferral = args.GetDeferral();
        try
        {
            const string cors = "Access-Control-Allow-Origin: *\r\n" +
                                "Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n" +
                                "Access-Control-Allow-Headers: Range, Content-Type\r\n" +
                                "Access-Control-Expose-Headers: Accept-Ranges, Content-Range, Content-Length\r\n";
            var method = args.Request.Method?.ToUpperInvariant() ?? "GET";
            if (method == "OPTIONS")
            {
                args.Response = sender.Environment.CreateWebResourceResponse(null, 204, "No Content", cors);
                return;
            }

            var uri = new Uri(args.Request.Uri);
            var segments = uri.AbsolutePath.Trim('/').Split('/');
            if (segments.Length != 2 || segments[0] != "pdf")
            {
                args.Response = sender.Environment.CreateWebResourceResponse(null, 404, "Not Found", cors);
                return;
            }
            var key = Uri.UnescapeDataString(segments[1]);
            var path = await ResolveAttachmentPathAsync(key);
            if (path is null)
            {
                args.Response = sender.Environment.CreateWebResourceResponse(null, 404, "Not Found", cors);
                return;
            }

            var totalLength = new FileInfo(path).Length;
            long start = 0;
            long end = Math.Max(0, totalLength - 1);
            var partial = false;
            if (args.Request.Headers.Contains("Range"))
            {
                var range = args.Request.Headers.GetHeader("Range") ?? "";
                if (TryParseRange(range, totalLength, out var rs, out var re))
                {
                    start = rs;
                    end = re;
                    partial = true;
                }
                else if (range.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase))
                {
                    args.Response = sender.Environment.CreateWebResourceResponse(
                        null, 416, "Range Not Satisfiable",
                        cors + $"Content-Range: bytes */{totalLength}\r\n");
                    return;
                }
            }

            var length = totalLength > 0 ? (end - start + 1) : 0;
            IRandomAccessStream? body = null;
            if (method != "HEAD" && length > 0)
            {
                body = await ReadFileRangeToStreamAsync(path, start, length);
            }
            var headers = cors +
                          "Content-Type: application/pdf\r\n" +
                          "Accept-Ranges: bytes\r\n" +
                          $"Content-Length: {Math.Max(0, length)}\r\n" +
                          (partial ? $"Content-Range: bytes {start}-{end}/{totalLength}\r\n" : "");
            args.Response = sender.Environment.CreateWebResourceResponse(
                body, partial ? 206 : 200, partial ? "Partial Content" : "OK", headers);
        }
        catch
        {
            try
            {
                args.Response = sender.Environment.CreateWebResourceResponse(null, 500, "Internal Server Error", "Access-Control-Allow-Origin: *");
            }
            catch
            {
            }
        }
        finally
        {
            deferral.Complete();
        }
    }

    private static bool TryParseRange(string header, long total, out long start, out long end)
    {
        start = 0;
        end = total - 1;
        if (total <= 0 || !header.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase)) return false;
        var spec = header.Substring(6).Split(',')[0].Trim();
        var dash = spec.IndexOf('-');
        if (dash < 0) return false;
        var startText = spec.Substring(0, dash).Trim();
        var endText = spec.Substring(dash + 1).Trim();
        if (startText.Length == 0)
        {
            if (!long.TryParse(endText, out var suffix) || suffix <= 0) return false;
            start = Math.Max(0, total - suffix);
            end = total - 1;
            return true;
        }
        if (!long.TryParse(startText, out start) || start < 0 || start >= total) return false;
        if (endText.Length == 0)
        {
            end = total - 1;
        }
        else if (!long.TryParse(endText, out end))
        {
            return false;
        }
        end = Math.Min(end, total - 1);
        return end >= start;
    }
}
