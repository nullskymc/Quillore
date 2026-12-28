using System.Text.Json;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Minimal WinUI-free abstraction over a WebView2 message target so
/// <see cref="WebViewBridgeCoordinator"/> can validate origin and post JSON
/// strictly on the UI thread and be unit-tested without WinUI 3.
/// </summary>
public interface IWebViewMessageTarget
{
    string? Source { get; }
    void PostWebMessageAsJson(string messageJson);
}

/// <summary>
/// Coordinates WebView2 readiness gating, UI-thread dispatch, trusted-origin checks,
/// startup fallback handling, and exception containment for the Windows host window.
/// </summary>
public sealed class WebViewBridgeCoordinator : IDisposable
{
    private readonly Func<Action, bool> _enqueueOnUiThread;
    private readonly Func<IWebViewMessageTarget?> _getMessageTarget;
    private readonly string _appHost;
    private readonly Action<string, Exception>? _onError;

    private readonly CancellationTokenSource _closingCts = new();
    private volatile bool _isReady;
    private volatile bool _isClosing;
    private int _isInitializing;
    private int _disposed;

    public WebViewBridgeCoordinator(
        Func<Action, bool> enqueueOnUiThread,
        Func<IWebViewMessageTarget?> getMessageTarget,
        string appHost = WebViewOriginPolicy.DefaultAppHost,
        Action<string, Exception>? onError = null)
    {
        _enqueueOnUiThread = enqueueOnUiThread ?? throw new ArgumentNullException(nameof(enqueueOnUiThread));
        _getMessageTarget = getMessageTarget ?? throw new ArgumentNullException(nameof(getMessageTarget));
        _appHost = string.IsNullOrWhiteSpace(appHost) ? WebViewOriginPolicy.DefaultAppHost : appHost;
        _onError = onError;
    }

    public bool IsReady => _isReady;
    public bool IsClosing => _isClosing;

    public CancellationToken ClosingToken
    {
        get
        {
            if (Volatile.Read(ref _disposed) != 0)
            {
                return new CancellationToken(canceled: true);
            }

            try
            {
                return _closingCts.Token;
            }
            catch (ObjectDisposedException)
            {
                return new CancellationToken(canceled: true);
            }
        }
    }

    public void MarkReady()
    {
        if (!_isClosing)
        {
            _isReady = true;
        }
    }

    public void MarkClosing()
    {
        _isClosing = true;
        _isReady = false;
        if (Volatile.Read(ref _disposed) == 0)
        {
            try { _closingCts.Cancel(); } catch (ObjectDisposedException) { }
        }
    }

    public void Dispose()
    {
        MarkClosing();
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        _closingCts.Dispose();
    }

    /// <summary>
    /// Serializes a bridge event and enqueues delivery onto the UI thread without
    /// touching the WebView2 target on the caller's thread.
    /// </summary>
    public bool EmitEvent(string eventName, object? payload)
    {
        if (_isClosing || !_isReady)
        {
            return false;
        }

        string json;
        try
        {
            json = JsonSerializer.Serialize(new { kind = "event", @event = eventName, payload });
        }
        catch (Exception ex)
        {
            _onError?.Invoke("EmitEvent.Serialize", ex);
            return false;
        }

        return PostJsonOnUiThread(json, "EmitEvent");
    }

    /// <summary>
    /// Serializes an RPC reply envelope off the UI thread and posts it back onto
    /// the UI thread with closing, origin, and exception guards.
    /// </summary>
    public async Task<bool> SendReplyEnvelopeAsync(RpcReplyEnvelope reply)
    {
        if (_isClosing)
        {
            return false;
        }

        string json;
        try
        {
            json = await Task.Run(() => JsonSerializer.Serialize(reply)).ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            _onError?.Invoke("SendReplyEnvelope.Serialize", ex);
            return false;
        }

        if (_isClosing)
        {
            return false;
        }

        return PostJsonOnUiThread(json, "SendReplyEnvelope");
    }

    /// <summary>
    /// Validates the incoming message origin, dispatches the RPC message, and posts
    /// the reply while containing all unexpected exceptions so async void handlers
    /// never crash the host process.
    /// </summary>
    public async Task HandleWebMessageAsync(
        string? source,
        Func<string> getMessageJson,
        Func<string, Task<RpcReplyEnvelope>> handleMessageAsync)
    {
        try
        {
            if (_isClosing || !WebViewOriginPolicy.IsTrustedAppOrigin(source, _appHost))
            {
                return;
            }

            var rawMessageJson = getMessageJson();
            var reply = await handleMessageAsync(rawMessageJson).ConfigureAwait(false);
            await SendReplyEnvelopeAsync(reply).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (_isClosing)
        {
        }
        catch (Exception ex)
        {
            _onError?.Invoke("OnWebMessageReceived", ex);
        }
    }

    /// <summary>
    /// Runs WebView2 startup initialization while preventing overlapping retries,
    /// keeping readiness false on failure, and suppressing fallback UI updates if
    /// the window is already closing.
    /// </summary>
    public async Task<bool> InitializeAsync(
        Func<Task<bool>> initializeCoreAsync,
        Action<Exception> onStartupFailure)
    {
        if (_isClosing)
        {
            return false;
        }

        if (Interlocked.CompareExchange(ref _isInitializing, 1, 0) != 0)
        {
            return false;
        }

        try
        {
            _isReady = false;
            var ready = await initializeCoreAsync();
            if (_isClosing)
            {
                _isReady = false;
                return false;
            }

            _isReady = ready;
            return ready;
        }
        catch (Exception ex)
        {
            _isReady = false;
            _onError?.Invoke("InitializeWebViewAsync", ex);

            if (!_isClosing)
            {
                try
                {
                    onStartupFailure(ex);
                }
                catch (Exception callbackEx)
                {
                    _onError?.Invoke("InitializeWebViewAsync.Fallback", callbackEx);
                }
            }

            return false;
        }
        finally
        {
            Interlocked.Exchange(ref _isInitializing, 0);
        }
    }

    private bool PostJsonOnUiThread(string json, string operation)
    {
        if (_isClosing)
        {
            return false;
        }

        try
        {
            return _enqueueOnUiThread(() =>
            {
                if (_isClosing)
                {
                    return;
                }

                try
                {
                    var target = _getMessageTarget();
                    if (target is null || !WebViewOriginPolicy.IsTrustedAppOrigin(target.Source, _appHost))
                    {
                        return;
                    }

                    target.PostWebMessageAsJson(json);
                }
                catch (Exception ex)
                {
                    _onError?.Invoke(operation, ex);
                }
            });
        }
        catch (Exception ex)
        {
            _onError?.Invoke($"{operation}.Enqueue", ex);
            return false;
        }
    }
}
