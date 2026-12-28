using Microsoft.UI.Xaml;
using Microsoft.Web.WebView2.Core;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;

namespace Quillore.Windows;

public partial class App : Application
{
    private readonly object _windowsLock = new();
    private readonly object _webViewEnvironmentLock = new();
    private readonly HashSet<MainWindow> _childWindows = new();
    private VaultServices? _services;
    private MainWindow? _primaryWindow;
    private SingleInstanceDeepLinkChannel? _deepLinkChannel;
    private Task<CoreWebView2Environment>? _webViewEnvironmentTask;

    public App()
    {
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var launchArgs = CollectLaunchArguments(args);
        bool hasInitialDeepLink = QuilloreDeepLink.TryParseFromCommandLineArgs(launchArgs, out var initialDeepLink);

        _deepLinkChannel = SingleInstanceDeepLinkChannel.TryAcquirePrimary();
        if (_deepLinkChannel is null && hasInitialDeepLink && initialDeepLink is not null)
        {
            if (SingleInstanceDeepLinkChannel.TryForwardUri(initialDeepLink.RawUri))
            {
                Environment.Exit(0);
                return;
            }
        }

        CliPathInstaller.TryRegisterProtocol();

        var vaultDir = VaultConfigStore.ResolveVaultRoot(null);
        _services = new VaultServices(vaultDir);
        _services.EventHub.VaultSwitched += _ => CloseAllChildWindows();

        _deepLinkChannel?.StartListening(rawUri =>
        {
            if (QuilloreDeepLink.TryParse(rawUri, out var incoming) && incoming is not null)
            {
                HandleDeepLink(incoming);
            }
        });

        var primary = new MainWindow(this, _services, isPrimary: true);
        primary.Activate();

        if (hasInitialDeepLink && initialDeepLink is not null)
        {
            HandleDeepLink(initialDeepLink);
        }
    }

    internal void HandleDeepLink(QuilloreDeepLink deepLink)
    {
        var services = _services;
        if (services is null || services.IsDisposing) return;

        var route = DeepLinkIngestCoordinator.ClassifyRoute(deepLink);
        if (route == DeepLinkRouteKind.Ignore) return;

        MainWindow? primary;
        lock (_windowsLock)
        {
            primary = _primaryWindow;
        }

        if (primary is null) return;

        primary.DispatcherQueue.TryEnqueue(() =>
        {
            switch (route)
            {
                case DeepLinkRouteKind.OpenNewWindow:
                    OpenReaderWindow(deepLink.ToStandaloneReaderQuery());
                    break;
                case DeepLinkRouteKind.NativeIngest:
                    primary.HandleIngestDeepLink(deepLink);
                    break;
                case DeepLinkRouteKind.DeliverToWebView:
                    primary.FocusAndDeliverDeepLink(deepLink);
                    break;
            }
        });
    }

    private static IEnumerable<string> CollectLaunchArguments(LaunchActivatedEventArgs args)
    {
        var cmdArgs = Environment.GetCommandLineArgs();
        for (int i = 1; i < cmdArgs.Length; i++)
        {
            yield return cmdArgs[i];
        }

        if (!string.IsNullOrWhiteSpace(args.Arguments))
        {
            yield return args.Arguments;
        }
    }

    internal WindowEventSubscription RegisterWindow(MainWindow window, bool isPrimary)
    {
        var services = _services ?? throw new InvalidOperationException("VaultServices has not been initialized.");
        lock (_windowsLock)
        {
            if (isPrimary)
            {
                _primaryWindow = window;
            }
            else
            {
                _childWindows.Add(window);
            }
        }
        return services.EventHub.Register(window.EmitEvent);
    }

    internal void OpenReaderWindow(string query)
    {
        var services = _services;
        if (services is null || services.IsDisposing) return;

        var reader = new MainWindow(this, services, isPrimary: false, startQuery: query);
        reader.Activate();
    }

    internal Task<CoreWebView2Environment> GetWebViewEnvironmentAsync()
    {
        Task<CoreWebView2Environment> task;
        lock (_webViewEnvironmentLock)
        {
            if (_webViewEnvironmentTask is { IsFaulted: false, IsCanceled: false })
            {
                return _webViewEnvironmentTask;
            }

            task = CreateWebViewEnvironmentAsync();
            _webViewEnvironmentTask = task;
        }

        _ = task.ContinueWith(
            completed =>
            {
                lock (_webViewEnvironmentLock)
                {
                    if (ReferenceEquals(_webViewEnvironmentTask, completed))
                    {
                        _webViewEnvironmentTask = null;
                    }
                }
            },
            CancellationToken.None,
            TaskContinuationOptions.NotOnRanToCompletion | TaskContinuationOptions.ExecuteSynchronously,
            TaskScheduler.Default);

        return task;
    }

    private static async Task<CoreWebView2Environment> CreateWebViewEnvironmentAsync()
    {
        var userDataFolder = WebViewUserDataFolder.Resolve();
        Directory.CreateDirectory(userDataFolder);
        return await CoreWebView2Environment.CreateWithOptionsAsync(
            browserExecutableFolder: string.Empty,
            userDataFolder: userDataFolder,
            options: null);
    }

    internal void OnWindowClosed(MainWindow window, bool isPrimary)
    {
        MainWindow[] childrenToClose = Array.Empty<MainWindow>();
        bool shouldDisposeServices;

        lock (_windowsLock)
        {
            if (isPrimary)
            {
                if (ReferenceEquals(_primaryWindow, window))
                {
                    _primaryWindow = null;
                }
                if (_childWindows.Count > 0)
                {
                    childrenToClose = _childWindows.ToArray();
                }
            }
            else
            {
                _childWindows.Remove(window);
            }

            shouldDisposeServices = _primaryWindow is null && _childWindows.Count == 0;
        }

        foreach (var child in childrenToClose)
        {
            child.RequestClose();
        }

        if (shouldDisposeServices)
        {
            _deepLinkChannel?.Dispose();
            _deepLinkChannel = null;
            _services?.BeginDispose();
        }
    }

    internal void CloseAllChildWindows()
    {
        MainWindow[] childrenToClose;
        lock (_windowsLock)
        {
            if (_childWindows.Count == 0) return;
            childrenToClose = _childWindows.ToArray();
        }

        foreach (var child in childrenToClose)
        {
            child.RequestClose();
        }
    }
}
