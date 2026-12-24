using Microsoft.UI.Xaml;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;

namespace Quillore.Windows;

public partial class App : Application
{
    private readonly object _windowsLock = new();
    private readonly HashSet<MainWindow> _childWindows = new();
    private VaultServices? _services;
    private MainWindow? _primaryWindow;

    public App()
    {
        InitializeComponent();
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        var vaultDir = VaultConfigStore.ResolveVaultRoot(null);
        _services = new VaultServices(vaultDir);
        _services.EventHub.VaultSwitched += _ => CloseAllChildWindows();

        var primary = new MainWindow(this, _services, isPrimary: true);
        primary.Activate();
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
