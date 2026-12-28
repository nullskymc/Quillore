using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.Web.WebView2.Core;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Windows.ApplicationModel.DataTransfer;
using Windows.Foundation;
using Windows.Storage;
using Windows.Storage.Pickers;
using WinRT.Interop;

namespace Quillore.Windows;

/// <summary>
/// Native WinUI 3 + WebView2 host backed directly by shared app-level C# Core services
/// (<see cref="VaultServices"/>): VaultDatabase (SQLite WAL + FTS5 + chunks)
/// + OnnxSearchService (DirectML/CPU Qwen3-Embedding) + GoogleDriveClient
/// + PostgresSyncClient + S3BlobClient + DPAPI. Zero Rust dependency.
/// </summary>
public sealed partial class MainWindow : Window
{
    private const string AppHost = WebViewOriginPolicy.DefaultAppHost;
    private const string AssetHost = "quillore-asset.local";

    private readonly App _app;
    private readonly VaultServices _services;
    private readonly bool _isPrimary;
    private readonly RpcDispatcher _rpc;
    private readonly ExternalDropRouter _dropRouter;
    private readonly DeepLinkIngestCoordinator _deepLinkIngest;
    private readonly WindowEventSubscription _hubSubscription;
    private readonly WebViewBridgeCoordinator _bridge;
    private readonly string? _startQuery;
    private readonly bool _nativeVibrancySupported;
    private readonly TaskCompletionSource _contentLoadedTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly SemaphoreSlim _ingestDialogGate = new(1, 1);

    private CoreWebView2? _coreWebView;
    private bool _webViewEventsAttached;
    private bool _fallbackNewWindowAttached;
    private bool _webViewClosed;
    private bool _navigationCompleted;
    private QuilloreDeepLink? _pendingDeepLink;
    private volatile bool _isClosing;

    internal MainWindow(App app, VaultServices services, bool isPrimary, string? startQuery = null)
    {
        InitializeComponent();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragRegion);
        TrySetAppIcon();
        _nativeVibrancySupported = TrySetMicaBackdrop();

        _app = app;
        _services = services;
        _isPrimary = isPrimary;
        _startQuery = startQuery;
        _bridge = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action => DispatcherQueue.TryEnqueue(() => action()),
            getMessageTarget: () => (_coreWebView ?? WebView.CoreWebView2) is { } core ? new CoreWebView2MessageTarget(core) : null,
            appHost: AppHost,
            onError: LogBridgeError);
        _dropRouter = new ExternalDropRouter(EmitEvent);
        _deepLinkIngest = new DeepLinkIngestCoordinator(
            _services.Vault,
            _services.Search,
            _services.ApiHttpClient,
            _services.EventHub);
        _hubSubscription = _app.RegisterWindow(this, _isPrimary);

        var savedProxy = _services.Credentials.Get(ProxySettings.Service, ProxySettings.Account);
        if (!string.IsNullOrWhiteSpace(savedProxy))
        {
            try { ProxySettings.Configure(savedProxy); } catch { ProxySettings.Configure(""); }
        }

        _rpc = new RpcDispatcher(
            _services.Vault,
            _services.Credentials,
            _services.Blobs,
            _services.Search,
            _services.Google,
            new WinUiRpcHostAdapter(this),
            httpClient: _services.ApiHttpClient,
            appHost: AppHost,
            eventHub: _services.EventHub,
            subscriberId: _hubSubscription.SubscriberId);

        if (RootGrid.XamlRoot is not null)
        {
            _contentLoadedTcs.TrySetResult();
        }
        else
        {
            RootGrid.Loaded += OnRootGridLoaded;
        }

        Closed += OnWindowClosed;
        _ = InitializeWebViewAsync();
    }

    private void OnRootGridLoaded(object sender, RoutedEventArgs e)
    {
        RootGrid.Loaded -= OnRootGridLoaded;
        _contentLoadedTcs.TrySetResult();
    }

    private void OnWindowClosed(object sender, WindowEventArgs args)
    {
        _isClosing = true;
        RootGrid.Loaded -= OnRootGridLoaded;
        _contentLoadedTcs.TrySetCanceled();
        _bridge.MarkClosing();
        _dropRouter.HandleDragLeave();

        CloseWebView();
        _bridge.Dispose();
        _hubSubscription.Dispose();
        _rpc.Dispose();
        _app.OnWindowClosed(this, _isPrimary);
    }

    private void CloseWebView()
    {
        DetachWebViewEvents();
        if (_webViewClosed)
        {
            return;
        }

        try
        {
            if (WebView.CoreWebView2 is null)
            {
                return;
            }

            _webViewClosed = true;
            WebView.Close();
        }
        catch (Exception ex)
        {
            LogBridgeError("CloseWebView", ex);
        }
    }

    private void DetachWebViewEvents()
    {
        var core = _coreWebView;
        _coreWebView = null;
        if (core is null) return;

        if (_webViewEventsAttached)
        {
            core.WebResourceRequested -= OnAssetRequested;
            core.NavigationStarting -= OnNavigationStarting;
            core.NavigationCompleted -= OnNavigationCompleted;
            core.NewWindowRequested -= OnNewWindowRequested;
            core.WebMessageReceived -= OnWebMessageReceived;
            _webViewEventsAttached = false;
        }
        else if (_fallbackNewWindowAttached)
        {
            core.NewWindowRequested -= OnNewWindowRequested;
            _fallbackNewWindowAttached = false;
        }
    }

    internal void RequestClose()
    {
        if (_isClosing) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosing) return;
            Close();
        });
    }

    internal void FocusAndDeliverDeepLink(QuilloreDeepLink deepLink)
    {
        if (_isClosing) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosing) return;
            Activate();
            if (_navigationCompleted && _bridge.IsReady)
            {
                EmitEvent("app.deepLink", deepLink.ToBridgePayload());
            }
            else
            {
                _pendingDeepLink = deepLink;
            }
        });
    }

    internal void HandleIngestDeepLink(QuilloreDeepLink deepLink)
    {
        if (_isClosing) return;
        _ = HandleIngestDeepLinkAsync(deepLink);
    }

    private async Task HandleIngestDeepLinkAsync(QuilloreDeepLink deepLink)
    {
        try
        {
            await _deepLinkIngest.HandleIngestAsync(
                deepLink,
                ConfirmDeepLinkIngestAsync,
                _bridge.ClosingToken);
        }
        catch (Exception ex)
        {
            LogBridgeError("HandleIngestDeepLink", ex);
        }
    }

    private async Task<bool> ConfirmDeepLinkIngestAsync(DeepLinkIngestPrompt prompt, CancellationToken ct)
    {
        if (_isClosing) return false;

        try
        {
            await _contentLoadedTcs.Task.WaitAsync(ct);
        }
        catch (OperationCanceledException)
        {
            return false;
        }

        if (_isClosing) return false;

        try
        {
            await _ingestDialogGate.WaitAsync(ct);
        }
        catch (OperationCanceledException)
        {
            return false;
        }

        try
        {
            if (_isClosing) return false;
            return await RunOnUiThreadAsync(async () =>
            {
                if (_isClosing || RootGrid.XamlRoot is null)
                {
                    return false;
                }

                Activate();
                var dialog = new ContentDialog
                {
                    XamlRoot = RootGrid.XamlRoot,
                    Title = prompt.Title,
                    Content = new TextBlock
                    {
                        Text = prompt.Message,
                        TextWrapping = TextWrapping.Wrap,
                    },
                    PrimaryButtonText = prompt.ConfirmButtonText,
                    CloseButtonText = prompt.CancelButtonText,
                    DefaultButton = ContentDialogButton.Primary,
                };
                var result = await dialog.ShowAsync();
                return result == ContentDialogResult.Primary;
            });
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        finally
        {
            _ingestDialogGate.Release();
        }
    }

    internal void UpdateWindowTitle(string title)
    {
        var resolved = string.IsNullOrWhiteSpace(title) ? "Quillore" : title;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (_isClosing) return;
            Title = resolved;
            TitleBarText.Text = resolved;
        });
    }

    private void TrySetAppIcon()
    {
        var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico");
        if (File.Exists(iconPath))
            AppWindow.SetIcon(iconPath);
    }

    private bool TrySetMicaBackdrop()
    {
        if (!MicaController.IsSupported())
        {
            return false;
        }

        SystemBackdrop = new MicaBackdrop();
        return true;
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
                var environment = await _app.GetWebViewEnvironmentAsync();
                if (_bridge.IsClosing || _isClosing)
                {
                    return false;
                }

                await WebView.EnsureCoreWebView2Async(environment);
                if (_bridge.IsClosing || _isClosing)
                {
                    CloseWebView();
                    return false;
                }

                var core = WebView.CoreWebView2
                    ?? throw new InvalidOperationException("CoreWebView2 was not initialized.");
                _coreWebView = core;
                ConfigureWebViewSettings(core.Settings);

                var webDist = FindWebDist();
                if (webDist is null)
                {
                    core.Settings.IsScriptEnabled = false;
                    core.Settings.IsWebMessageEnabled = false;
                    core.NewWindowRequested -= OnNewWindowRequested;
                    core.NewWindowRequested += OnNewWindowRequested;
                    _fallbackNewWindowAttached = true;
                    ShowWebViewSurface();
                    core.NavigateToString(MissingWebDistErrorHtml);
                    return false;
                }

                core.SetVirtualHostNameToFolderMapping(AppHost, webDist, CoreWebView2HostResourceAccessKind.Allow);

                await core.AddScriptToExecuteOnDocumentCreatedAsync(
                    WebViewStartupScript.BuildStartupScript(AssetHost, _nativeVibrancySupported));
                if (_bridge.IsClosing || _isClosing)
                {
                    CloseWebView();
                    return false;
                }

                core.AddWebResourceRequestedFilter($"https://{AssetHost}/*", CoreWebView2WebResourceContext.All);
                core.WebResourceRequested -= OnAssetRequested;
                core.WebResourceRequested += OnAssetRequested;
                core.NavigationStarting -= OnNavigationStarting;
                core.NavigationStarting += OnNavigationStarting;
                core.NavigationCompleted -= OnNavigationCompleted;
                core.NavigationCompleted += OnNavigationCompleted;
                core.NewWindowRequested -= OnNewWindowRequested;
                core.NewWindowRequested += OnNewWindowRequested;
                core.WebMessageReceived -= OnWebMessageReceived;
                core.WebMessageReceived += OnWebMessageReceived;
                _webViewEventsAttached = true;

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
        if (_bridge.IsClosing || _isClosing)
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

    private double CurrentTitleBarOffsetDip()
    {
        var actual = TitleBarDragRegion.ActualHeight;
        return actual > 0 ? actual : ExternalDropRouter.DefaultTitleBarOffsetDip;
    }

    private async void OnDragOver(object sender, DragEventArgs e)
    {
        if (_isClosing || !e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            return;
        }

        // Capture WinUI DIP coordinates synchronously before yielding on GetStorageItemsAsync.
        var pos = e.GetPosition(RootGrid);
        var titleBarOffset = CurrentTitleBarOffsetDip();
        var deferral = e.GetDeferral();
        try
        {
            var items = await e.DataView.GetStorageItemsAsync();
            if (_isClosing)
            {
                e.AcceptedOperation = DataPackageOperation.None;
                return;
            }

            var paths = ExtractStorageFilePaths(items);
            var decision = _dropRouter.HandleDragOver(paths, pos.X, pos.Y, titleBarOffset, dpiScale: 1.0);
            e.AcceptedOperation = decision.Accepted ? DataPackageOperation.Copy : DataPackageOperation.None;
        }
        catch
        {
            e.AcceptedOperation = DataPackageOperation.None;
        }
        finally
        {
            deferral.Complete();
        }
    }

    private void OnDragLeave(object sender, DragEventArgs e)
    {
        _dropRouter.HandleDragLeave();
    }

    private async void OnDrop(object sender, DragEventArgs e)
    {
        if (_isClosing || !e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            _dropRouter.HandleDragLeave();
            return;
        }

        var pos = e.GetPosition(RootGrid);
        var titleBarOffset = CurrentTitleBarOffsetDip();
        var deferral = e.GetDeferral();
        ExternalDragDecision decision = new(false, null, Array.Empty<string>());
        try
        {
            var items = await e.DataView.GetStorageItemsAsync();
            if (!_isClosing)
            {
                var paths = ExtractStorageFilePaths(items);
                decision = _dropRouter.ResolveDrop(paths, pos.X, pos.Y, titleBarOffset, dpiScale: 1.0);
                e.AcceptedOperation = decision.Accepted ? DataPackageOperation.Copy : DataPackageOperation.None;
            }
        }
        catch
        {
            _dropRouter.HandleDragLeave();
            e.AcceptedOperation = DataPackageOperation.None;
        }
        finally
        {
            deferral.Complete();
        }

        if (decision.Accepted && !_isClosing)
        {
            _ = _dropRouter.ExecuteDropAsync(
                decision,
                _services.Vault,
                _services.Search,
                _services.ApiHttpClient,
                _services.EventHub,
                _bridge.ClosingToken);
        }
    }

    private static List<string> ExtractStorageFilePaths(IReadOnlyList<IStorageItem> items)
    {
        var paths = new List<string>(items.Count);
        foreach (var item in items)
        {
            if (item is StorageFile file && !string.IsNullOrWhiteSpace(file.Path))
            {
                paths.Add(file.Path);
            }
        }
        return paths;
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

    private void OnNavigationCompleted(CoreWebView2 sender, CoreWebView2NavigationCompletedEventArgs args)
    {
        if (_isClosing || !args.IsSuccess) return;
        _navigationCompleted = true;
        var pending = _pendingDeepLink;
        if (pending is not null)
        {
            _pendingDeepLink = null;
            EmitEvent("app.deepLink", pending.ToBridgePayload());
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

    internal void EmitEvent(string eventName, object? payload)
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
                rawJson => _rpc.HandleMessageAsync(rawJson, _bridge.ClosingToken));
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
                using var lease = _services.Vault.TryAcquireLease();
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
                PopulateFlyoutItems(flyout.Items, items, selectedId => tcs.TrySetResult(selectedId), ResolveDangerBrush());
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

    private static Brush ResolveDangerBrush()
    {
        if (Application.Current?.Resources.TryGetValue("SystemFillColorCriticalBrush", out var resource) == true
            && resource is Brush criticalBrush)
        {
            return criticalBrush;
        }
        return new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xC4, 0x2B, 0x1C));
    }

    private static void PopulateFlyoutItems(
        IList<MenuFlyoutItemBase> target,
        IReadOnlyList<RpcContextMenuItem> items,
        Action<string> onSelected,
        Brush dangerBrush)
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
                if (entry.Danger)
                {
                    sub.Foreground = dangerBrush;
                }
                PopulateFlyoutItems(sub.Items, entry.Children, onSelected, dangerBrush);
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
                ApplyFlyoutItemMetadata(toggle, entry, dangerBrush);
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
            ApplyFlyoutItemMetadata(item, entry, dangerBrush);
            if (!string.IsNullOrEmpty(entry.Id))
            {
                var id = entry.Id;
                item.Click += (_, _) => onSelected(id);
            }
            target.Add(item);
        }
    }

    private static void ApplyFlyoutItemMetadata(MenuFlyoutItem item, RpcContextMenuItem entry, Brush dangerBrush)
    {
        if (!string.IsNullOrWhiteSpace(entry.Shortcut))
        {
            item.KeyboardAcceleratorTextOverride = entry.Shortcut;
        }
        if (entry.Danger)
        {
            item.Foreground = dangerBrush;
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
                if (_window._isClosing) return;
                _window._app.OpenReaderWindow(query);
            });
        }

        public void SetWindowTitle(string title) => _window.UpdateWindowTitle(title);

        public void CloseWindow() => _window.RequestClose();

        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect) =>
            _window._dropRouter.SetAttachmentDropTarget(itemKey, rect);

        public void EmitEvent(string eventName, object? payload) => _window.EmitEvent(eventName, payload);
        public void SaveVaultRootConfig(string vaultDir) => VaultConfigStore.SaveVaultRoot(vaultDir);
        public string GetDefaultVaultDir() => VaultConfigStore.DefaultVaultDir();
    }
}
