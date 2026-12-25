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
    internal const int DefaultReadTimeoutMs = 1000;
    internal const int MaxPayloadBytes = 4096;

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
    public void StartListening(Action<string> onUriReceived) =>
        StartListening(onUriReceived, DefaultReadTimeoutMs, MaxPayloadBytes);

    internal void StartListening(Action<string> onUriReceived, int readTimeoutMs, int maxPayloadBytes = MaxPayloadBytes)
    {
        ArgumentNullException.ThrowIfNull(onUriReceived);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(readTimeoutMs);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxPayloadBytes);
        ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed) != 0, this);
        if (_listenTask is not null) return;

        var readTimeout = TimeSpan.FromMilliseconds(readTimeoutMs);
        _listenTask = Task.Run(() => ListenLoopAsync(onUriReceived, readTimeout, maxPayloadBytes, _cts.Token));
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
            using var client = new NamedPipeClientStream(".", resolvedName, PipeDirection.Out, PipeOptions.CurrentUserOnly);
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

    private async Task ListenLoopAsync(
        Action<string> onUriReceived,
        TimeSpan readTimeout,
        int maxPayloadBytes,
        CancellationToken ct)
    {
        var serverOptions = PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly;
        if (OperatingSystem.IsWindows())
        {
            serverOptions |= PipeOptions.FirstPipeInstance;
        }

        while (!ct.IsCancellationRequested)
        {
            try
            {
                await using var server = new NamedPipeServerStream(
                    _pipeName,
                    PipeDirection.In,
                    maxNumberOfServerInstances: 1,
                    PipeTransmissionMode.Byte,
                    serverOptions);

                while (!ct.IsCancellationRequested)
                {
                    await server.WaitForConnectionAsync(ct).ConfigureAwait(false);
                    try
                    {
                        var line = await ReadBoundedLineAsync(server, maxPayloadBytes, readTimeout, ct).ConfigureAwait(false);
                        if (!string.IsNullOrWhiteSpace(line))
                        {
                            try { onUriReceived(line.Trim()); } catch { }
                        }
                    }
                    finally
                    {
                        if (server.IsConnected)
                        {
                            try { server.Disconnect(); } catch { }
                        }
                    }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                break;
            }
            catch (UnauthorizedAccessException)
            {
                if (ct.IsCancellationRequested) break;
                try { await Task.Delay(200, ct).ConfigureAwait(false); } catch { break; }
            }
            catch (IOException)
            {
                if (ct.IsCancellationRequested) break;
                try { await Task.Delay(50, ct).ConfigureAwait(false); } catch { break; }
            }
            catch
            {
                if (ct.IsCancellationRequested) break;
                try { await Task.Delay(50, ct).ConfigureAwait(false); } catch { break; }
            }
        }
    }

    internal static async Task<string?> ReadBoundedLineAsync(
        Stream stream,
        int maxPayloadBytes,
        TimeSpan readTimeout,
        CancellationToken ct)
    {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(maxPayloadBytes);

        using var readCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        readCts.CancelAfter(readTimeout);

        var buffer = new byte[maxPayloadBytes + 1];
        int totalRead = 0;

        try
        {
            while (totalRead < buffer.Length)
            {
                int bytesRead = await stream
                    .ReadAsync(buffer.AsMemory(totalRead, buffer.Length - totalRead), readCts.Token)
                    .ConfigureAwait(false);
                if (bytesRead == 0)
                {
                    break;
                }

                int relativeNewline = buffer.AsSpan(totalRead, bytesRead).IndexOf((byte)'\n');
                if (relativeNewline >= 0)
                {
                    int lineLength = totalRead + relativeNewline;
                    if (lineLength > maxPayloadBytes)
                    {
                        return null;
                    }
                    if (lineLength > 0 && buffer[lineLength - 1] == (byte)'\r')
                    {
                        lineLength--;
                    }
                    return Encoding.UTF8.GetString(buffer, 0, lineLength);
                }

                totalRead += bytesRead;
                if (totalRead > maxPayloadBytes)
                {
                    return null;
                }
            }

            if (totalRead == 0 || totalRead > maxPayloadBytes)
            {
                return null;
            }

            int eofLength = totalRead;
            if (buffer[eofLength - 1] == (byte)'\r')
            {
                eofLength--;
            }
            return Encoding.UTF8.GetString(buffer, 0, eofLength);
        }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested)
        {
            return null;
        }
        catch (IOException)
        {
            return null;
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
