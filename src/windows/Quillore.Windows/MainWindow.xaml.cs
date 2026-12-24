using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.Web.WebView2.Core;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Windows.Foundation;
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
    private const string AppHost = WebViewOriginPolicy.DefaultAppHost;
    private const string AssetHost = "quillore-asset.local";

    private readonly DpapiCredentialStore _credentials = new();
    private readonly S3BlobClient _blobs;
    private readonly OnnxSearchService _search;
    private readonly GoogleDriveClient _google;
    private readonly VaultSessionCoordinator _vault;
    private readonly RpcDispatcher _rpc;
    private readonly WebViewBridgeCoordinator _bridge;
    private readonly string? _startQuery;

    public MainWindow() : this(VaultConfigStore.ResolveVaultRoot(null), null) { }

    public MainWindow(string vaultDir, string? startQuery = null)
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragRegion);
        TrySetAppIcon();
        TrySetMicaBackdrop();

        _startQuery = startQuery;
        _bridge = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action => DispatcherQueue.TryEnqueue(() => action()),
            getMessageTarget: () => WebView.CoreWebView2 is { } core ? new CoreWebView2MessageTarget(core) : null,
            appHost: AppHost,
            onError: LogBridgeError);

        var savedProxy = _credentials.Get(ProxySettings.Service, ProxySettings.Account);
        if (!string.IsNullOrWhiteSpace(savedProxy))
        {
            try { ProxySettings.Configure(savedProxy); } catch { ProxySettings.Configure(""); }
        }

        _blobs = new S3BlobClient();
        _search = new OnnxSearchService();
        _google = new GoogleDriveClient(_credentials);
        _vault = new VaultSessionCoordinator(vaultDir);
        _rpc = new RpcDispatcher(
            _vault,
            _credentials,
            _blobs,
            _search,
            _google,
            new WinUiRpcHostAdapter(this),
            appHost: AppHost);

        Closed += (_, _) =>
        {
            _bridge.MarkClosing();
            var drainTask = _vault.BeginClose(() => _search.InvalidateVault());
            _ = drainTask.ContinueWith(_ => _search.Dispose(), TaskScheduler.Default);
        };
        _ = InitializeWebViewAsync();
    }

    private void TrySetAppIcon()
    {
        var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico");
        if (File.Exists(iconPath))
            AppWindow.SetIcon(iconPath);
    }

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

    private Task InitializeWebViewAsync()
    {
        return _bridge.InitializeAsync(
            initializeCoreAsync: async () =>
            {
                WebViewRetryButton.IsEnabled = false;
                await WebView.EnsureCoreWebView2Async();
                if (_bridge.IsClosing)
                {
                    return false;
                }

                var core = WebView.CoreWebView2
                    ?? throw new InvalidOperationException("CoreWebView2 was not initialized.");
                ConfigureWebViewSettings(core.Settings);

                var webDist = FindWebDist();
                if (webDist is null)
                {
                    core.Settings.IsScriptEnabled = false;
                    core.Settings.IsWebMessageEnabled = false;
                    core.NewWindowRequested -= OnNewWindowRequested;
                    core.NewWindowRequested += OnNewWindowRequested;
                    ShowWebViewSurface();
                    core.NavigateToString(MissingWebDistErrorHtml);
                    return false;
                }

                core.SetVirtualHostNameToFolderMapping(AppHost, webDist, CoreWebView2HostResourceAccessKind.Allow);

                await core.AddScriptToExecuteOnDocumentCreatedAsync(
                    $"window.__QUILLORE_ASSET_BASE__ = 'https://{AssetHost}';" +
                    "document.documentElement.dataset.platform = 'windows';" +
                    "document.documentElement.dataset.nativeVibrancy = 'true';");
                if (_bridge.IsClosing)
                {
                    return false;
                }

                core.AddWebResourceRequestedFilter($"https://{AssetHost}/*", CoreWebView2WebResourceContext.All);
                core.WebResourceRequested -= OnAssetRequested;
                core.WebResourceRequested += OnAssetRequested;
                core.NavigationStarting -= OnNavigationStarting;
                core.NavigationStarting += OnNavigationStarting;
                core.NewWindowRequested -= OnNewWindowRequested;
                core.NewWindowRequested += OnNewWindowRequested;
                core.WebMessageReceived -= OnWebMessageReceived;
                core.WebMessageReceived += OnWebMessageReceived;

                ShowWebViewSurface();
                var url = string.IsNullOrEmpty(_startQuery)
                    ? $"https://{AppHost}/index.html"
                    : $"https://{AppHost}/index.html?{_startQuery}";
                core.Navigate(url);
                return true;
            },
            onStartupFailure: ShowWebViewInitializationError);
    }

    private void ShowWebViewSurface()
    {
        WebViewErrorPanel.Visibility = Visibility.Collapsed;
        WebView.Visibility = Visibility.Visible;
        WebViewRetryButton.IsEnabled = true;
    }

    private void ShowWebViewInitializationError(Exception ex)
    {
        if (_bridge.IsClosing)
        {
            return;
        }

        WebView.Visibility = Visibility.Collapsed;
        WebViewErrorDetails.Text = string.IsNullOrWhiteSpace(ex.Message)
            ? ex.GetType().Name
            : $"Details: {ex.Message}";
        WebViewRetryButton.IsEnabled = true;
        WebViewErrorPanel.Visibility = Visibility.Visible;
    }

    private void OnRetryWebViewClick(object sender, RoutedEventArgs e)
    {
        _ = InitializeWebViewAsync();
    }

    private static void LogBridgeError(string operation, Exception ex)
    {
        Debug.WriteLine($"[Quillore.Windows] {operation} failed: {ex}");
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

    private static bool TryOpenExternalBrowser(Uri uri)
    {
        try
        {
            Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
            return true;
        }
        catch
        {
            return false;
        }
    }

    private void EmitEvent(string eventName, object? payload)
    {
        _bridge.EmitEvent(eventName, payload);
    }

    private Task SendReplyEnvelopeAsync(RpcReplyEnvelope reply)
    {
        return _bridge.SendReplyEnvelopeAsync(reply);
    }

    private async void OnWebMessageReceived(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        try
        {
            await _bridge.HandleWebMessageAsync(
                args.Source,
                () => args.WebMessageAsJson,
                rawJson => _rpc.HandleMessageAsync(rawJson));
        }
        catch (Exception ex)
        {
            LogBridgeError("OnWebMessageReceived", ex);
        }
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

            if (_bridge.IsClosing)
            {
                plan.Dispose();
                return;
            }

            ServeFileWithRange(sender, args, plan);
        }
        catch
        {
            plan?.Dispose();
            if (!_bridge.IsClosing)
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

    private Task<T> RunOnUiThreadAsync<T>(Func<Task<T>> action)
    {
        var tcs = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                tcs.TrySetResult(await action());
            }
            catch (Exception ex)
            {
                tcs.TrySetException(ex);
            }
        }))
        {
            tcs.TrySetCanceled();
        }
        return tcs.Task;
    }

    private Task<string?> PickPdfAsync() => RunOnUiThreadAsync(async () =>
    {
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add(".pdf");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        return (await picker.PickSingleFileAsync())?.Path;
    });

    private Task<IReadOnlyList<string>> PickFilesAsync() => RunOnUiThreadAsync<IReadOnlyList<string>>(async () =>
    {
        var picker = new FileOpenPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        var files = await picker.PickMultipleFilesAsync();
        return files is null ? Array.Empty<string>() : files.Select(f => f.Path).ToArray();
    });

    private Task<string?> PickFolderAsync() => RunOnUiThreadAsync(async () =>
    {
        var picker = new FolderPicker();
        picker.FileTypeFilter.Add("*");
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        return (await picker.PickSingleFolderAsync())?.Path;
    });

    private Task<string?> PickSaveBibFileAsync(string suggestedFileName) => RunOnUiThreadAsync(async () =>
    {
        var picker = new FileSavePicker
        {
            SuggestedFileName = string.IsNullOrWhiteSpace(suggestedFileName) ? "refs.bib" : suggestedFileName,
        };
        picker.FileTypeChoices.Add("BibTeX", new List<string> { ".bib" });
        InitializeWithWindow.Initialize(picker, WindowNative.GetWindowHandle(this));
        return (await picker.PickSaveFileAsync())?.Path;
    });

    private Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items)
    {
        if (items.Count == 0 || _bridge.IsClosing)
        {
            return Task.FromResult<string?>(null);
        }

        var tcs = new TaskCompletionSource<string?>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!DispatcherQueue.TryEnqueue(() =>
        {
            if (_bridge.IsClosing)
            {
                tcs.TrySetResult(null);
                return;
            }
            try
            {
                var flyout = new MenuFlyout();
                PopulateFlyoutItems(flyout.Items, items, selectedId => tcs.TrySetResult(selectedId));
                flyout.Closed += (_, _) => tcs.TrySetResult(null);
                flyout.ShowAt(WebView, new FlyoutShowOptions { Position = new Point(x, y) });
            }
            catch
            {
                tcs.TrySetResult(null);
            }
        }))
        {
            tcs.TrySetResult(null);
        }
        return tcs.Task;
    }

    private static void PopulateFlyoutItems(
        IList<MenuFlyoutItemBase> target,
        IReadOnlyList<RpcContextMenuItem> items,
        Action<string> onSelected)
    {
        foreach (var entry in items)
        {
            if (string.Equals(entry.Type, "separator", StringComparison.OrdinalIgnoreCase))
            {
                target.Add(new MenuFlyoutSeparator());
                continue;
            }

            if (entry.Children is { Count: > 0 })
            {
                var sub = new MenuFlyoutSubItem
                {
                    Text = entry.Label ?? "",
                    IsEnabled = !entry.Disabled,
                };
                PopulateFlyoutItems(sub.Items, entry.Children, onSelected);
                target.Add(sub);
                continue;
            }

            if (entry.Checked)
            {
                var toggle = new ToggleMenuFlyoutItem
                {
                    Text = entry.Label ?? "",
                    IsEnabled = !entry.Disabled,
                    IsChecked = true,
                };
                if (!string.IsNullOrEmpty(entry.Id))
                {
                    var id = entry.Id;
                    toggle.Click += (_, _) => onSelected(id);
                }
                target.Add(toggle);
                continue;
            }

            var item = new MenuFlyoutItem
            {
                Text = entry.Label ?? "",
                IsEnabled = !entry.Disabled,
            };
            if (!string.IsNullOrEmpty(entry.Id))
            {
                var id = entry.Id;
                item.Click += (_, _) => onSelected(id);
            }
            target.Add(item);
        }
    }

    private static string? FindWebDist() =>
        WebViewAssetPolicy.TryFindWebDist(AppContext.BaseDirectory);

    private sealed class CoreWebView2MessageTarget : IWebViewMessageTarget
    {
        private readonly CoreWebView2 _core;

        public CoreWebView2MessageTarget(CoreWebView2 core)
        {
            _core = core;
        }

        public string? Source => _core.Source;

        public void PostWebMessageAsJson(string messageJson) => _core.PostWebMessageAsJson(messageJson);
    }

    private sealed class WinUiRpcHostAdapter : IRpcHostAdapter
    {
        private readonly MainWindow _window;

        public WinUiRpcHostAdapter(MainWindow window)
        {
            _window = window;
        }

        public Task<string?> PickFolderAsync(CancellationToken ct = default) => _window.PickFolderAsync();
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => _window.PickPdfAsync();
        public Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default) => _window.PickFilesAsync();
        public Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default) => _window.PickSaveBibFileAsync(suggestedFileName);
        public Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default) =>
            _window.ShowContextMenuAsync(x, y, items);

        public bool OpenExternalUri(Uri uri) => TryOpenExternalBrowser(uri);

        public bool OpenLocalFile(string fullPath)
        {
            if (SafeFileOpenPolicy.ShouldRevealInsteadOfOpen(fullPath))
            {
                RevealInFileManager(fullPath);
                return false;
            }

            try
            {
                Process.Start(new ProcessStartInfo(fullPath) { UseShellExecute = true });
                return true;
            }
            catch
            {
                return false;
            }
        }

        public bool RevealInFileManager(string fullPath)
        {
            try
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{fullPath}\"") { UseShellExecute = true });
                return true;
            }
            catch
            {
                return false;
            }
        }

        public void OpenReaderWindow(string vaultRoot, string query)
        {
            _window.DispatcherQueue.TryEnqueue(() =>
            {
                var reader = new MainWindow(vaultRoot, query);
                reader.Activate();
            });
        }

        public void SetWindowTitle(string title)
        {
            _window.DispatcherQueue.TryEnqueue(() => _window.Title = title);
        }

        public void CloseWindow()
        {
            _window.DispatcherQueue.TryEnqueue(() => _window.Close());
        }

        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect)
        {
            // Native drag-and-drop hit-target bookkeeping is handled on Windows via WebView2 drop events.
        }

        public void EmitEvent(string eventName, object? payload) => _window.EmitEvent(eventName, payload);
        public void SaveVaultRootConfig(string vaultDir) => VaultConfigStore.SaveVaultRoot(vaultDir);
        public string GetDefaultVaultDir() => VaultConfigStore.DefaultVaultDir();
    }
}
