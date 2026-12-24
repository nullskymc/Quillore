using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;

namespace Quillore.Windows.Bridge;

/// <summary>
/// App-level shared service container owned by <c>App</c> and reused across the primary
/// window and all detached reader windows. Holds one shared <see cref="VaultSessionCoordinator"/>,
/// <see cref="OnnxSearchService"/>, <see cref="ICredentialStore"/>, <see cref="S3BlobClient"/>,
/// <see cref="GoogleDriveClient"/>, <see cref="WindowEventHub"/>, and shared <see cref="HttpClient"/>
/// instances so opening and closing reader windows never duplicates SQLite connections, ONNX
/// sessions, or socket handles.
/// </summary>
public sealed class VaultServices : IAsyncDisposable, IDisposable
{
    private readonly bool _ownsApiHttpClient;
    private readonly bool _ownsTransferHttpClient;
    private int _disposeStarted;
    private Task? _disposeTask;

    public ICredentialStore Credentials { get; }
    public HttpClient ApiHttpClient { get; }
    public HttpClient TransferHttpClient { get; }
    public S3BlobClient Blobs { get; }
    public OnnxSearchService Search { get; }
    public GoogleDriveClient Google { get; }
    public VaultSessionCoordinator Vault { get; }
    public WindowEventHub EventHub { get; }

    public bool IsDisposing => Volatile.Read(ref _disposeStarted) != 0;

    public VaultServices(string vaultDir)
        : this(vaultDir, credentials: null, apiHttpClient: null, transferHttpClient: null, searchService: null)
    {
    }

    internal VaultServices(
        string vaultDir,
        ICredentialStore? credentials = null,
        HttpClient? apiHttpClient = null,
        HttpClient? transferHttpClient = null,
        OnnxSearchService? searchService = null)
    {
        Credentials = credentials ?? new DpapiCredentialStore();

        var savedProxy = Credentials.Get(ProxySettings.Service, ProxySettings.Account);
        if (!string.IsNullOrWhiteSpace(savedProxy))
        {
            try { ProxySettings.Configure(savedProxy); } catch { ProxySettings.Configure(""); }
        }

        _ownsApiHttpClient = apiHttpClient is null;
        _ownsTransferHttpClient = transferHttpClient is null;

        ApiHttpClient = apiHttpClient ?? ProxySettings.CreateHttpClient(TimeSpan.FromSeconds(30));
        TransferHttpClient = transferHttpClient ?? ProxySettings.CreateHttpClient(TimeSpan.FromMinutes(2));

        Blobs = new S3BlobClient(TransferHttpClient);
        Search = searchService ?? new OnnxSearchService();
        Google = new GoogleDriveClient(Credentials, TransferHttpClient);
        Vault = new VaultSessionCoordinator(vaultDir, ApiHttpClient);
        EventHub = new WindowEventHub();
    }

    /// <summary>
    /// Initiates non-blocking shutdown suitable for WinUI window <c>Closed</c> handlers:
    /// drains <see cref="VaultSessionCoordinator"/> off the UI thread, then disposes
    /// <see cref="OnnxSearchService"/>, cloud clients, and owned <see cref="HttpClient"/>
    /// instances on the thread pool.
    /// </summary>
    public Task BeginDispose()
    {
        if (Interlocked.Exchange(ref _disposeStarted, 1) != 0)
        {
            return _disposeTask ?? Task.CompletedTask;
        }

        var drainTask = Vault.BeginClose(() => Search.InvalidateVault());
        _disposeTask = drainTask.ContinueWith(
            _ => DisposeResourcesAfterDrain(),
            CancellationToken.None,
            TaskContinuationOptions.None,
            TaskScheduler.Default);
        return _disposeTask;
    }

    public async ValueTask DisposeAsync()
    {
        await BeginDispose().ConfigureAwait(false);
    }

    public void Dispose()
    {
        BeginDispose().GetAwaiter().GetResult();
    }

    private void DisposeResourcesAfterDrain()
    {
        try { EventHub.Dispose(); } catch { }
        try { Search.Dispose(); } catch { }
        try { Google.Dispose(); } catch { }
        try { Blobs.Dispose(); } catch { }
        try { Vault.Dispose(); } catch { }
        if (_ownsApiHttpClient)
        {
            try { ApiHttpClient.Dispose(); } catch { }
        }
        if (_ownsTransferHttpClient)
        {
            try { TransferHttpClient.Dispose(); } catch { }
        }
    }
}
