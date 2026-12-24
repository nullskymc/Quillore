using System.Text.Json;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Builds the WebView2 document-created startup script that exposes the local asset host
/// and applies platform/vibrancy attributes safely once <c>document.documentElement</c> exists.
/// </summary>
public static class WebViewStartupScript
{
    /// <summary>
    /// Generates an IIFE suitable for <c>CoreWebView2.AddScriptToExecuteOnDocumentCreatedAsync</c>.
    /// Sets <c>window.__QUILLORE_ASSET_BASE__</c> immediately and defers <c>document.documentElement.dataset</c>
    /// writes until the root element exists (before deferred module scripts run).
    /// </summary>
    public static string BuildStartupScript(string assetHost, bool nativeVibrancySupported)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(assetHost);

        var assetBaseLiteral = JsonSerializer.Serialize($"https://{assetHost.Trim()}");
        var vibrancyValue = nativeVibrancySupported ? "true" : "false";

        return $$"""
            (function () {
              window.__QUILLORE_ASSET_BASE__ = {{assetBaseLiteral}};
              var observer = null;
              function cleanup() {
                document.removeEventListener('readystatechange', apply);
                document.removeEventListener('DOMContentLoaded', apply);
                if (observer) {
                  observer.disconnect();
                  observer = null;
                }
              }
              function apply() {
                var root = document.documentElement;
                if (!root || !root.dataset) {
                  return false;
                }
                root.dataset.platform = 'windows';
                root.dataset.nativeVibrancy = '{{vibrancyValue}}';
                cleanup();
                return true;
              }
              if (!apply()) {
                document.addEventListener('readystatechange', apply);
                document.addEventListener('DOMContentLoaded', apply, { once: true });
                if (typeof MutationObserver === 'function') {
                  observer = new MutationObserver(apply);
                  observer.observe(document, { childList: true });
                }
              }
            })();
            """;
    }
}
