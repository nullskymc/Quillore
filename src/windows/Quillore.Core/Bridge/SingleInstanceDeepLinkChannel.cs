using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Per-user single-instance IPC channel backed by a named pipe so secondary
/// <c>Quillore.exe "quillore://..."</c> invocations forward activation URIs to
/// the running desktop instance and exit cleanly.
/// </summary>
public sealed class SingleInstanceDeepLinkChannel : IDisposable
{
    public const string DefaultChannelPrefix = "quillore-deeplink-";

    private readonly string _pipeName;
    private readonly Mutex _mutex;
    private readonly CancellationTokenSource _cts = new();
    private Task? _listenTask;
    private int _disposed;

    private SingleInstanceDeepLinkChannel(string pipeName, Mutex mutex)
    {
        _pipeName = pipeName;
        _mutex = mutex;
    }

    public static string BuildDefaultPipeName()
    {
        var user = $"{Environment.UserDomainName}\\{Environment.UserName}";
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(user.ToLowerInvariant()));
        var suffix = Convert.ToHexString(hash.AsSpan(0, 8)).ToLowerInvariant();
        return $"{DefaultChannelPrefix}{suffix}";
    }

    /// <summary>
    /// Attempts to claim ownership of the single-instance channel. Returns the
    /// active channel if this process is the primary instance, or <c>null</c>
    /// if another instance already owns it.
    /// </summary>
    public static SingleInstanceDeepLinkChannel? TryAcquirePrimary(string? pipeName = null)
    {
        var resolvedName = string.IsNullOrWhiteSpace(pipeName) ? BuildDefaultPipeName() : pipeName;
        var mutex = new Mutex(initiallyOwned: true, name: $"Local\\{resolvedName}", out bool createdNew);
        if (!createdNew)
        {
            mutex.Dispose();
            return null;
        }
        return new SingleInstanceDeepLinkChannel(resolvedName, mutex);
    }

    /// <summary>
    /// Starts listening for forwarded <c>quillore://</c> URIs on the named pipe.
    /// </summary>
    public void StartListening(Action<string> onUriReceived)
    {
        ArgumentNullException.ThrowIfNull(onUriReceived);
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (_listenTask is not null) return;

        _listenTask = Task.Run(() => ListenLoopAsync(onUriReceived, _cts.Token));
    }

    /// <summary>
    /// Forwards a <c>quillore://</c> URI to an already-running primary instance.
    /// </summary>
    public static bool TryForwardUri(string uri, string? pipeName = null, int timeoutMs = 1500)
    {
        if (string.IsNullOrWhiteSpace(uri)) return false;
        var resolvedName = string.IsNullOrWhiteSpace(pipeName) ? BuildDefaultPipeName() : pipeName;

        try
        {
            using var client = new NamedPipeClientStream(".", resolvedName, PipeDirection.Out, PipeOptions.None);
            client.Connect(timeoutMs);
            var payload = Encoding.UTF8.GetBytes(uri.Trim() + "\n");
            client.Write(payload, 0, payload.Length);
            client.Flush();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private async Task ListenLoopAsync(Action<string> onUriReceived, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await using var server = new NamedPipeServerStream(
                    _pipeName,
                    PipeDirection.In,
                    NamedPipeServerStream.MaxAllowedServerInstances,
                    PipeTransmissionMode.Byte,
                    PipeOptions.Asynchronous);

                await server.WaitForConnectionAsync(ct).ConfigureAwait(false);
                using var reader = new StreamReader(server, Encoding.UTF8, detectEncodingFromByteOrderMarks: false, bufferSize: 1024, leaveOpen: true);
                var line = await reader.ReadLineAsync(ct).ConfigureAwait(false);
                if (!string.IsNullOrWhiteSpace(line))
                {
                    try { onUriReceived(line.Trim()); } catch { }
                }
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch
            {
                if (ct.IsCancellationRequested) break;
                try { await Task.Delay(50, ct).ConfigureAwait(false); } catch { break; }
            }
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        try { _cts.Cancel(); } catch { }
        try { _mutex.ReleaseMutex(); } catch { }
        _mutex.Dispose();
        _cts.Dispose();
    }
}
