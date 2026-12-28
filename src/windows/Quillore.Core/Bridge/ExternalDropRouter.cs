using System.Text.Json;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;

namespace Quillore.Windows.Bridge;

public sealed record ExternalDropTarget(string ItemKey, RpcDropTargetRect Rect);

public sealed record ExternalDragDecision(
    bool Accepted,
    string? AttachmentItemKey,
    IReadOnlyList<string> FilePaths);

/// <summary>
/// WinUI-free controller for external file drag-and-drop hit-testing, hover state
/// emission (<c>window.externalFileDrag</c>), and drop execution (attachment import
/// or library PDF ingest), matching the macOS <c>QuilloreHostView</c> contract.
/// </summary>
public sealed class ExternalDropRouter
{
    public const double DefaultTitleBarOffsetDip = 32.0;

    private readonly object _gate = new();
    private readonly Action<string, object?> _emitLocalEvent;
    private readonly AutoExportBibStore _autoExportBibStore;
    private ExternalDropTarget? _attachmentTarget;
    private string? _activeDragTarget;

    public ExternalDropRouter(
        Action<string, object?> emitLocalEvent,
        AutoExportBibStore? autoExportBibStore = null)
    {
        _emitLocalEvent = emitLocalEvent ?? throw new ArgumentNullException(nameof(emitLocalEvent));
        _autoExportBibStore = autoExportBibStore ?? new AutoExportBibStore();
    }

    public ExternalDropTarget? CurrentAttachmentTarget
    {
        get
        {
            lock (_gate)
            {
                return _attachmentTarget;
            }
        }
    }

    public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect)
    {
        lock (_gate)
        {
            if (string.IsNullOrWhiteSpace(itemKey) || rect is null || rect.Width <= 0 || rect.Height <= 0)
            {
                _attachmentTarget = null;
                return;
            }
            _attachmentTarget = new ExternalDropTarget(itemKey.Trim(), rect);
        }
    }

    /// <summary>
    /// Converts window-root coordinates into WebView CSS/DIP coordinates (accounting for
    /// DPI scaling and the custom titlebar offset) and hit-tests against the active
    /// <see cref="RpcDropTargetRect"/> reported by <c>AttachmentList.tsx</c>.
    /// </summary>
    public string? HitTestAttachmentItemKey(
        double rootX,
        double rootY,
        double titleBarOffsetDip = DefaultTitleBarOffsetDip,
        double dpiScale = 1.0)
    {
        ExternalDropTarget? target;
        lock (_gate)
        {
            target = _attachmentTarget;
        }
        if (target is null) return null;

        var effectiveScale = dpiScale > 0 ? dpiScale : 1.0;
        var webX = rootX / effectiveScale;
        var webY = (rootY / effectiveScale) - titleBarOffsetDip;
        if (webY < 0) return null;

        var r = target.Rect;
        return webX >= r.X
            && webX <= r.X + r.Width
            && webY >= r.Y
            && webY <= r.Y + r.Height
            ? target.ItemKey
            : null;
    }

    /// <summary>
    /// Evaluates a drag-over event, emits <c>window.externalFileDrag</c> on target state
    /// transitions, and returns whether the drop should be accepted.
    /// </summary>
    public ExternalDragDecision HandleDragOver(
        IReadOnlyList<string> candidatePaths,
        double rootX,
        double rootY,
        double titleBarOffsetDip = DefaultTitleBarOffsetDip,
        double dpiScale = 1.0)
    {
        var itemKey = HitTestAttachmentItemKey(rootX, rootY, titleBarOffsetDip, dpiScale);
        if (itemKey is not null)
        {
            var anyFiles = FilterRegularFiles(candidatePaths);
            if (anyFiles.Count > 0)
            {
                var targetKey = $"attachment:{itemKey}";
                bool shouldEmit;
                lock (_gate)
                {
                    shouldEmit = !string.Equals(_activeDragTarget, targetKey, StringComparison.Ordinal);
                    if (shouldEmit) _activeDragTarget = targetKey;
                }
                if (shouldEmit)
                {
                    _emitLocalEvent("window.externalFileDrag", new
                    {
                        active = true,
                        count = anyFiles.Count,
                        extensions = ExtractExtensions(anyFiles),
                        target = "attachment",
                        itemKey,
                    });
                }
                return new ExternalDragDecision(true, itemKey, anyFiles);
            }
        }

        var libraryFiles = FilterLibraryFiles(candidatePaths);
        if (libraryFiles.Count > 0)
        {
            bool shouldEmit;
            lock (_gate)
            {
                shouldEmit = !string.Equals(_activeDragTarget, "library", StringComparison.Ordinal);
                if (shouldEmit) _activeDragTarget = "library";
            }
            if (shouldEmit)
            {
                _emitLocalEvent("window.externalFileDrag", new
                {
                    active = true,
                    count = libraryFiles.Count,
                    extensions = ExtractExtensions(libraryFiles),
                });
            }
            return new ExternalDragDecision(true, null, libraryFiles);
        }

        HandleDragLeave();
        return new ExternalDragDecision(false, null, Array.Empty<string>());
    }

    public void HandleDragLeave()
    {
        bool wasActive;
        lock (_gate)
        {
            wasActive = _activeDragTarget is not null;
            _activeDragTarget = null;
        }
        if (wasActive)
        {
            _emitLocalEvent("window.externalFileDrag", new
            {
                active = false,
                count = 0,
                extensions = Array.Empty<string>(),
            });
        }
    }

    /// <summary>
    /// Resolves the drop target for a release event, clears the active drag overlay,
    /// and returns the concrete drop decision to execute.
    /// </summary>
    public ExternalDragDecision ResolveDrop(
        IReadOnlyList<string> candidatePaths,
        double rootX,
        double rootY,
        double titleBarOffsetDip = DefaultTitleBarOffsetDip,
        double dpiScale = 1.0)
    {
        var itemKey = HitTestAttachmentItemKey(rootX, rootY, titleBarOffsetDip, dpiScale);
        HandleDragLeave();

        if (itemKey is not null)
        {
            var anyFiles = FilterRegularFiles(candidatePaths);
            if (anyFiles.Count > 0)
            {
                return new ExternalDragDecision(true, itemKey, anyFiles);
            }
        }

        var libraryFiles = FilterLibraryFiles(candidatePaths);
        if (libraryFiles.Count > 0)
        {
            return new ExternalDragDecision(true, null, libraryFiles);
        }

        return new ExternalDragDecision(false, null, Array.Empty<string>());
    }

    /// <summary>
    /// Executes a resolved external file drop against the shared vault services:
    /// attaches regular files to the targeted item or ingests dropped PDFs into the library,
    /// runs BibTeX auto-export, triggers background indexing for persisted attachments,
    /// and notifies all open windows via coalesced <c>vaultDidChange</c>.
    /// Per-file failures are isolated so earlier persisted files still index, export, and refresh.
    /// </summary>
    public async Task<bool> ExecuteDropAsync(
        ExternalDragDecision decision,
        VaultSessionCoordinator vault,
        OnnxSearchService search,
        HttpClient httpClient,
        WindowEventHub eventHub,
        CancellationToken ct = default)
    {
        if (!decision.Accepted || decision.FilePaths.Count == 0)
        {
            return false;
        }

        try
        {
            var addedAttachmentKeys = new List<string>();
            var errors = new List<string>();
            var succeededCount = 0;

            if (!string.IsNullOrEmpty(decision.AttachmentItemKey))
            {
                var itemKey = decision.AttachmentItemKey;
                await Task.Run(() =>
                {
                    using var lease = vault.AcquireLease();
                    using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, lease.Token);
                    var token = linkedCts.Token;
                    foreach (var path in decision.FilePaths)
                    {
                        token.ThrowIfCancellationRequested();
                        try
                        {
                            addedAttachmentKeys.Add(lease.Db.ImportLocalFile(itemKey, path));
                            succeededCount++;
                        }
                        catch (OperationCanceledException)
                        {
                            throw;
                        }
                        catch (Exception ex)
                        {
                            errors.Add(FormatExceptionMessage(ex));
                        }
                    }

                    if (succeededCount > 0 && !token.IsCancellationRequested)
                    {
                        VaultSyncService.RunAutoExportBibSafe(lease.Db, _autoExportBibStore, token);
                    }
                }, ct).ConfigureAwait(false);
            }
            else
            {
                var emptyCols = new List<string>();
                var emptyTags = new List<string>();
                await Task.Run(async () =>
                {
                    using var lease = vault.AcquireLease();
                    using var linkedCts = CancellationTokenSource.CreateLinkedTokenSource(ct, lease.Token);
                    var token = linkedCts.Token;
                    foreach (var path in decision.FilePaths)
                    {
                        token.ThrowIfCancellationRequested();
                        try
                        {
                            var rawResult = await LibraryCliService.IngestAsync(
                                lease.Db,
                                path,
                                emptyCols,
                                emptyTags,
                                offline: false,
                                dryRun: false,
                                http: httpClient,
                                ct: token).ConfigureAwait(false);

                            succeededCount++;
                            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(rawResult));
                            if (doc.RootElement.TryGetProperty("attachment_key", out var attEl)
                                && attEl.ValueKind == JsonValueKind.String
                                && !string.IsNullOrEmpty(attEl.GetString()))
                            {
                                addedAttachmentKeys.Add(attEl.GetString()!);
                            }
                        }
                        catch (OperationCanceledException)
                        {
                            throw;
                        }
                        catch (Exception ex)
                        {
                            errors.Add(FormatExceptionMessage(ex));
                        }
                    }

                    if (succeededCount > 0 && !token.IsCancellationRequested)
                    {
                        VaultSyncService.RunAutoExportBibSafe(lease.Db, _autoExportBibStore, token);
                    }
                }, ct).ConfigureAwait(false);
            }

            foreach (var attKey in addedAttachmentKeys)
            {
                var lease = vault.TryAcquireLease();
                if (lease is not null)
                {
                    search.TriggerBackgroundIndexIfReady(
                        lease.Db,
                        attKey,
                        progress => eventHub.Broadcast("search.indexProgress", progress),
                        lease);
                }
            }

            if (succeededCount > 0)
            {
                eventHub.NotifyExternalVaultChanged();
            }

            if (errors.Count > 0)
            {
                _emitLocalEvent("window.externalDropError", new { message = string.Join("; ", errors) });
                return false;
            }

            return succeededCount > 0;
        }
        catch (OperationCanceledException)
        {
            return false;
        }
        catch (Exception ex)
        {
            _emitLocalEvent("window.externalDropError", new { message = FormatExceptionMessage(ex) });
            return false;
        }
    }

    private static string FormatExceptionMessage(Exception ex) =>
        string.IsNullOrWhiteSpace(ex.Message) ? ex.GetType().Name : ex.Message;

    internal static List<string> FilterRegularFiles(IReadOnlyList<string> paths)
    {
        var result = new List<string>(paths.Count);
        foreach (var path in paths)
        {
            if (!string.IsNullOrWhiteSpace(path) && File.Exists(path))
            {
                result.Add(path);
            }
        }
        return result;
    }

    internal static List<string> FilterLibraryFiles(IReadOnlyList<string> paths)
    {
        var result = new List<string>(paths.Count);
        foreach (var path in paths)
        {
            if (!string.IsNullOrWhiteSpace(path)
                && File.Exists(path)
                && path.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase))
            {
                result.Add(path);
            }
        }
        return result;
    }

    internal static string[] ExtractExtensions(IReadOnlyList<string> paths) =>
        paths
            .Select(p => Path.GetExtension(p).TrimStart('.').ToLowerInvariant())
            .Where(ext => !string.IsNullOrEmpty(ext))
            .Distinct(StringComparer.Ordinal)
            .OrderBy(ext => ext, StringComparer.Ordinal)
            .ToArray();
}
