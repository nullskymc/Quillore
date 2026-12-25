using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;

namespace Quillore.Windows.Bridge;

public enum DeepLinkRouteKind
{
    Ignore,
    OpenNewWindow,
    NativeIngest,
    DeliverToWebView,
}

public sealed record DeepLinkIngestPrompt(
    string Title,
    string Message,
    string Source,
    string? Collection,
    IReadOnlyList<string> Tags,
    string ConfirmButtonText,
    string CancelButtonText);

/// <summary>
/// WinUI-free coordinator for routing <c>quillore://</c> deep links and executing
/// native <c>quillore://ingest</c> requests on Windows, mirroring macOS
/// <c>AppDelegate.handleDeepLink</c> and <c>IngestQueueManager</c>.
/// </summary>
public sealed class DeepLinkIngestCoordinator
{
    private readonly VaultSessionCoordinator _vault;
    private readonly OnnxSearchService _search;
    private readonly HttpClient _httpClient;
    private readonly WindowEventHub _eventHub;
    private readonly AutoExportBibStore _autoExportBibStore;

    public DeepLinkIngestCoordinator(
        VaultSessionCoordinator vault,
        OnnxSearchService search,
        HttpClient httpClient,
        WindowEventHub eventHub,
        AutoExportBibStore? autoExportBibStore = null)
    {
        _vault = vault ?? throw new ArgumentNullException(nameof(vault));
        _search = search ?? throw new ArgumentNullException(nameof(search));
        _httpClient = httpClient ?? throw new ArgumentNullException(nameof(httpClient));
        _eventHub = eventHub ?? throw new ArgumentNullException(nameof(eventHub));
        _autoExportBibStore = autoExportBibStore ?? new AutoExportBibStore();
    }

    public static DeepLinkRouteKind ClassifyRoute(QuilloreDeepLink? deepLink)
    {
        if (deepLink is null)
        {
            return DeepLinkRouteKind.Ignore;
        }

        if (string.Equals(deepLink.Action, "ingest", StringComparison.Ordinal))
        {
            return !string.IsNullOrWhiteSpace(deepLink.Source)
                && QuilloreDeepLink.IsAllowedIngestSource(deepLink.Source)
                ? DeepLinkRouteKind.NativeIngest
                : DeepLinkRouteKind.Ignore;
        }

        if (string.Equals(deepLink.Action, "open", StringComparison.Ordinal))
        {
            if (string.IsNullOrWhiteSpace(deepLink.ItemKey))
            {
                return DeepLinkRouteKind.Ignore;
            }
            return deepLink.NewWindow
                ? DeepLinkRouteKind.OpenNewWindow
                : DeepLinkRouteKind.DeliverToWebView;
        }

        if (string.Equals(deepLink.Action, "search", StringComparison.Ordinal))
        {
            return string.IsNullOrWhiteSpace(deepLink.Query)
                ? DeepLinkRouteKind.Ignore
                : DeepLinkRouteKind.DeliverToWebView;
        }

        return DeepLinkRouteKind.Ignore;
    }

    public static DeepLinkIngestPrompt BuildConfirmationPrompt(QuilloreDeepLink deepLink)
    {
        ArgumentNullException.ThrowIfNull(deepLink);
        var source = (deepLink.Source ?? "").Trim();
        var collection = string.IsNullOrWhiteSpace(deepLink.Collection) ? null : deepLink.Collection.Trim();
        var tags = (deepLink.Tags ?? Array.Empty<string>())
            .Where(t => !string.IsNullOrWhiteSpace(t))
            .Select(t => t.Trim())
            .ToArray();

        var lines = new List<string> { $"Source: {source}" };
        if (!string.IsNullOrEmpty(collection))
        {
            lines.Add($"Collection: {collection}");
        }
        if (tags.Length > 0)
        {
            lines.Add($"Tags: {string.Join(", ", tags)}");
        }

        return new DeepLinkIngestPrompt(
            Title: "Import Paper from External Link?",
            Message: string.Join("\n", lines),
            Source: source,
            Collection: collection,
            Tags: tags,
            ConfirmButtonText: "Import",
            CancelButtonText: "Cancel");
    }

    /// <summary>
    /// Validates a <c>quillore://ingest</c> deep link, prompts the user via
    /// <paramref name="confirmAsync"/>, and upon approval executes background ingestion
    /// while broadcasting <c>ingest.progress</c> events, triggering attachment indexing,
    /// running BibTeX auto-export, and notifying open windows of vault changes.
    /// </summary>
    public async Task<bool> HandleIngestAsync(
        QuilloreDeepLink deepLink,
        Func<DeepLinkIngestPrompt, CancellationToken, Task<bool>> confirmAsync,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(confirmAsync);

        if (ClassifyRoute(deepLink) != DeepLinkRouteKind.NativeIngest)
        {
            return false;
        }

        var prompt = BuildConfirmationPrompt(deepLink);
        bool confirmed;
        try
        {
            confirmed = await confirmAsync(prompt, ct).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return false;
        }

        if (!confirmed || ct.IsCancellationRequested)
        {
            return false;
        }

        var jobId = $"dl-{Guid.NewGuid():N}";
        var source = prompt.Source;
        var collectionKeys = string.IsNullOrEmpty(prompt.Collection)
            ? new List<string>()
            : new List<string> { prompt.Collection };
        var tags = prompt.Tags.ToList();

        EmitProgress(jobId, source, source, "queued");

        try
        {
            var outcome = await Task.Run(async () =>
            {
                EmitProgress(jobId, source, source, "running");

                using var lease = _vault.AcquireLease();
                using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, lease.Token);
                var rawResult = await LibraryCliService.IngestAsync(
                    lease.Db,
                    source,
                    collectionKeys,
                    tags,
                    offline: false,
                    dryRun: false,
                    http: _httpClient,
                    ct: linkedCts.Token).ConfigureAwait(false);

                using var doc = JsonDocument.Parse(JsonSerializer.Serialize(rawResult));
                var root = doc.RootElement;
                var itemKey = ReadOptionalString(root, "item_key") ?? ReadOptionalString(root, "itemKey") ?? "";
                var title = ReadOptionalString(root, "title");
                if (string.IsNullOrEmpty(title) && !string.IsNullOrEmpty(itemKey))
                {
                    title = lease.Db.GetItemRefreshSnapshot(itemKey)?.Title ?? source;
                }
                var duplicate = ReadOptionalBool(root, "deduplicated") == true
                    || ReadOptionalBool(root, "duplicate") == true;
                var attKey = ReadOptionalString(root, "attachment_key");

                if (!string.IsNullOrEmpty(attKey))
                {
                    var indexLease = _vault.TryAcquireLease();
                    if (indexLease is not null)
                    {
                        _search.TriggerBackgroundIndexIfReady(
                            indexLease.Db,
                            attKey,
                            progress => _eventHub.Broadcast("search.indexProgress", progress),
                            indexLease);
                    }
                }

                VaultSyncService.RunAutoExportBibSafe(lease.Db, _autoExportBibStore);
                return (
                    ItemKey: string.IsNullOrEmpty(itemKey) ? null : itemKey,
                    Title: string.IsNullOrWhiteSpace(title) ? source : title!,
                    Duplicate: duplicate);
            }, ct).ConfigureAwait(false);

            EmitProgress(
                jobId,
                source,
                outcome.Title,
                "done",
                itemKey: outcome.ItemKey,
                duplicate: outcome.Duplicate);
            _eventHub.NotifyExternalVaultChanged();
            return true;
        }
        catch (OperationCanceledException)
        {
            EmitProgress(jobId, source, source, "failed", error: "Cancelled");
            return false;
        }
        catch (Exception ex)
        {
            var message = string.IsNullOrWhiteSpace(ex.Message) ? ex.GetType().Name : ex.Message;
            EmitProgress(jobId, source, source, "failed", error: message);
            return false;
        }
    }

    private void EmitProgress(
        string jobId,
        string source,
        string title,
        string status,
        string? itemKey = null,
        bool? duplicate = null,
        string? error = null)
    {
        var payload = new Dictionary<string, object?>
        {
            ["jobId"] = jobId,
            ["source"] = source,
            ["title"] = title,
            ["status"] = status,
        };
        if (!string.IsNullOrEmpty(itemKey)) payload["itemKey"] = itemKey;
        if (duplicate.HasValue) payload["duplicate"] = duplicate.Value;
        if (!string.IsNullOrEmpty(error)) payload["error"] = error;
        _eventHub.Broadcast("ingest.progress", payload);
    }

    private static string? ReadOptionalString(JsonElement p, string name) =>
        p.ValueKind == JsonValueKind.Object
        && p.TryGetProperty(name, out var el)
        && el.ValueKind == JsonValueKind.String
        && !string.IsNullOrWhiteSpace(el.GetString())
            ? el.GetString()!.Trim()
            : null;

    private static bool? ReadOptionalBool(JsonElement p, string name)
    {
        if (p.ValueKind != JsonValueKind.Object || !p.TryGetProperty(name, out var el)) return null;
        if (el.ValueKind == JsonValueKind.True) return true;
        if (el.ValueKind == JsonValueKind.False) return false;
        return null;
    }
}
