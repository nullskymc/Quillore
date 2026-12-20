using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Pipes;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Quillore.Windows.Bridge;

/// <summary>
/// Spawns <c>quillore.exe app-server</c> over a Windows Named Pipe, authenticates with a
/// 32-byte hex token, validates the protocol identity fingerprint, and multiplexes
/// JSON-Lines RPCs, streaming feeds (seq -1), and reverse requests (seq &lt;= -2).
/// </summary>
public sealed class AppServerClient : IAsyncDisposable
{
    public const string ExpectedIdentityFingerprint =
        "7536d55ebcbd3839ca93e07c69c22023911cbce8721d54fcd4ffc47f41191a88";

    private readonly string _quilloreExe;
    private readonly string _vaultDir;
    private readonly string _pipeName;
    private readonly string _tokenHex;
    private Process? _process;
    private NamedPipeClientStream? _pipe;
    private StreamReader? _reader;
    private StreamWriter? _writer;
    private readonly SemaphoreSlim _writeLock = new(1, 1);
    private readonly ConcurrentDictionary<long, TaskCompletionSource<(bool ok, JsonElement? result, JsonElement? error)>> _pending = new();
    private long _nextSeq = 1;
    private CancellationTokenSource? _cts;

    public event Action<string, JsonElement>? OnFeedEvent;

    public AppServerClient(string quilloreExe, string vaultDir)
    {
        _quilloreExe = quilloreExe;
        _vaultDir = vaultDir;
        _pipeName = $"quillore-{Convert.ToHexString(RandomNumberGenerator.GetBytes(8)).ToLowerInvariant()}";
        _tokenHex = Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();
    }

    public async Task StartAsync(CancellationToken ct = default)
    {
        var fullPipePath = $@"\\.\pipe\{_pipeName}";
        _process = new Process
        {
            StartInfo = new ProcessStartInfo
            {
                FileName = _quilloreExe,
                Arguments = $"--vault \"{_vaultDir}\" app-server --socket \"{fullPipePath}\" --token {_tokenHex}",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardError = true,
            }
        };
        _process.Start();

        _pipe = new NamedPipeClientStream(".", _pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
        await _pipe.ConnectAsync(5000, ct);
        _reader = new StreamReader(_pipe, Encoding.UTF8, leaveOpen: true);
        _writer = new StreamWriter(_pipe, new UTF8Encoding(false), leaveOpen: true) { AutoFlush = true };

        // First-line 32B hex token authentication
        await _writer.WriteLineAsync(_tokenHex);

        var handshakeLine = await _reader.ReadLineAsync(ct)
            ?? throw new IOException("app-server closed connection before handshake");
        using var hsDoc = JsonDocument.Parse(handshakeLine);
        var identity = hsDoc.RootElement.GetProperty("result").GetProperty("identity").GetString();
        if (!string.Equals(identity, ExpectedIdentityFingerprint, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException($"Protocol identity mismatch: {identity}");
        }

        _cts = new CancellationTokenSource();
        _ = Task.Run(() => ReadLoopAsync(_cts.Token));
    }

    public async Task<(bool ok, JsonElement? result, JsonElement? error)> CallAsync(string method, JsonElement paramsEl)
    {
        if (_writer is null) throw new InvalidOperationException("app-server not started");
        var seq = Interlocked.Increment(ref _nextSeq);
        var tcs = new TaskCompletionSource<(bool, JsonElement?, JsonElement?)>(TaskCreationOptions.RunContinuationsAsynchronously);
        _pending[seq] = tcs;

        var frame = JsonSerializer.Serialize(new { sequence = seq, method, @params = paramsEl });
        await SendLineAsync(frame);
        return await tcs.Task;
    }

    private async Task SendLineAsync(string line)
    {
        if (_writer is null) return;
        await _writeLock.WaitAsync();
        try
        {
            await _writer.WriteLineAsync(line);
        }
        finally
        {
            _writeLock.Release();
        }
    }

    private async Task ReadLoopAsync(CancellationToken ct)
    {
        if (_reader is null) return;
        try
        {
            while (!ct.IsCancellationRequested)
            {
                var line = await _reader.ReadLineAsync(ct);
                if (line is null) break;
                if (string.IsNullOrWhiteSpace(line)) continue;

                using var doc = JsonDocument.Parse(line);
                var root = doc.RootElement;
                var seq = root.GetProperty("sequence").GetInt64();

                if (seq == -1)
                {
                    var method = root.TryGetProperty("method", out var m) ? m.GetString() ?? "" : "";
                    var payload = root.TryGetProperty("params", out var p) ? p.Clone() : JsonDocument.Parse("{}").RootElement;
                    OnFeedEvent?.Invoke(method, payload);
                }
                else if (seq <= -2)
                {
                    // Reverse request from Rust core (e.g. embed.compute); Windows delegates back as unsupported so Rust uses ONNX/remote
                    var reply = JsonSerializer.Serialize(new
                    {
                        sequence = seq,
                        ok = false,
                        error = new { message = "Windows shell delegates embeddings to Rust/ONNX", category = "unavailable" }
                    });
                    await SendLineAsync(reply);
                }
                else if (seq > 0 && _pending.TryRemove(seq, out var tcs))
                {
                    var ok = root.TryGetProperty("ok", out var okProp) && okProp.GetBoolean();
                    JsonElement? res = root.TryGetProperty("result", out var rProp) ? rProp.Clone() : null;
                    JsonElement? err = root.TryGetProperty("error", out var eProp) ? eProp.Clone() : null;
                    tcs.TrySetResult((ok, res, err));
                }
            }
        }
        catch (OperationCanceledException) { }
    }

    public async ValueTask DisposeAsync()
    {
        try
        {
            if (_writer is not null)
            {
                await SendLineAsync(JsonSerializer.Serialize(new { sequence = 0, method = "shutdown", @params = new { } }));
            }
        }
        catch { }

        _cts?.Cancel();
        _writer?.Dispose();
        _reader?.Dispose();
        _pipe?.Dispose();
        if (_process is { HasExited: false })
        {
            try { _process.WaitForExit(1500); } catch { }
            if (!_process.HasExited) _process.Kill();
        }
        _process?.Dispose();
        _writeLock.Dispose();
    }
}
