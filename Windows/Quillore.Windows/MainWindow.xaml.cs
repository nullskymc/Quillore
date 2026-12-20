using Microsoft.UI.Composition.SystemBackdrops;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;
using Microsoft.Web.WebView2.Core;
using Quillore.Windows.Bridge;
using System.Text.Json;

namespace Quillore.Windows;

public sealed partial class MainWindow : Window
{
    private const string VirtualHost = "quillore.local";
    private AppServerClient? _appServer;

    public MainWindow()
    {
        InitializeComponent();
        ConfigureWindowChrome();
        Closed += OnWindowClosed;
        _ = InitializeWebViewAndCoreAsync();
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

        // Inject platform attributes and asset base before any page script executes.
        await core.AddScriptToExecuteOnDocumentCreatedAsync(
            "document.documentElement.dataset.platform = 'windows';" +
            "document.documentElement.dataset.nativeVibrancy = 'true';" +
            "window.__QUILLORE_ASSET_BASE__ = 'https://quillore.local';"
        );

        core.WebMessageReceived += OnWebMessageReceived;

        var vaultDir = Environment.GetEnvironmentVariable("QUILLORE_VAULT")
            ?? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Quillore",
                "Vault");
        Directory.CreateDirectory(vaultDir);

        var quilloreExe = ResolveQuilloreExePath();
        if (File.Exists(quilloreExe))
        {
            _appServer = new AppServerClient(quilloreExe, vaultDir);
            _appServer.OnFeedEvent += (eventName, payload) =>
            {
                DispatcherQueue.TryEnqueue(() =>
                {
                    var envelope = JsonSerializer.Serialize(new { type = "event", name = eventName, payload });
                    core.PostWebMessageAsJson(envelope);
                });
            };
            await _appServer.StartAsync();
        }

        core.Navigate($"https://{VirtualHost}/index.html");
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

            if (_appServer is null)
            {
                ReplyToWeb(sender, id, false, null, new { message = "app-server not running", category = "unavailable" });
                return;
            }

            var (ok, result, error) = await _appServer.CallAsync(method, paramsEl);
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

    private static string ResolveWebAppDistPath()
    {
        var baseDir = AppContext.BaseDirectory;
        var bundled = Path.Combine(baseDir, "WebApp");
        if (Directory.Exists(bundled)) return bundled;
        var repoDist = Path.GetFullPath(Path.Combine(baseDir, "..", "..", "..", "..", "..", "WebApp", "dist"));
        return Directory.Exists(repoDist) ? repoDist : baseDir;
    }

    private static string ResolveQuilloreExePath()
    {
        var baseDir = AppContext.BaseDirectory;
        var bundled = Path.Combine(baseDir, "quillore.exe");
        if (File.Exists(bundled)) return bundled;
        return Path.GetFullPath(Path.Combine(baseDir, "..", "..", "..", "..", "..", "Rust", "target", "release", "quillore.exe"));
    }

    private async void OnWindowClosed(object sender, WindowEventArgs args)
    {
        if (_appServer is not null)
        {
            await _appServer.DisposeAsync();
            _appServer = null;
        }
    }
}
