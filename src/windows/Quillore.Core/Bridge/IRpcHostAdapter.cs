namespace Quillore.Windows.Bridge;

public sealed record RpcContextMenuItem(
    string Type,
    string? Id,
    string? Label,
    string? Shortcut,
    bool Danger,
    bool Disabled,
    bool Checked,
    IReadOnlyList<RpcContextMenuItem>? Children);

public sealed record RpcDropTargetRect(double X, double Y, double Width, double Height);

/// <summary>
/// Narrow UI and OS shell adapter injected into <see cref="RpcDispatcher"/> so
/// <c>Quillore.Core</c> stays completely free of WinUI/WPF dependencies.
/// </summary>
public interface IRpcHostAdapter
{
    Task<string?> PickFolderAsync(CancellationToken ct = default);
    Task<string?> PickPdfAsync(CancellationToken ct = default);
    Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default);
    Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default);
    Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default);
    bool OpenExternalUri(Uri uri);
    bool OpenLocalFile(string fullPath);
    bool RevealInFileManager(string fullPath);
    void OpenReaderWindow(string vaultRoot, string query);
    void SetWindowTitle(string title);
    void CloseWindow();
    void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect);
    void EmitEvent(string eventName, object? payload);
    void SaveVaultRootConfig(string vaultDir);
    string GetDefaultVaultDir();
}
