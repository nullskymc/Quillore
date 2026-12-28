using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Quillore.Windows.Core.Search;

public sealed record RemoteSearchServerConfiguration(
    string VaultRoot,
    string BearerToken,
    string Host = RemoteSearchServer.DefaultHost,
    int Port = RemoteSearchServer.DefaultPort,
    int IdleTimeoutSeconds = RemoteSearchServer.DefaultIdleTimeoutSeconds,
    int MaxRequestBodyBytes = 256 * 1024,
    string Version = "0.10.0-win",
    int MaxConcurrentConnections = RemoteSearchServer.DefaultMaxConcurrentConnections,
    int ConnectionWriteTimeoutSeconds = RemoteSearchServer.DefaultConnectionWriteTimeoutSeconds);

/// <summary>
/// Lightweight HTTP/1.1 + JSON-RPC 2.0 search server backed by <see cref="OnnxSearchService"/>,
/// matching the macOS <c>RemoteSearchServer.swift</c> wire protocol and authentication rules.
/// </summary>
public sealed class RemoteSearchServer : IAsyncDisposable, IDisposable
{
    public const string CredentialService = "com.nullskymc.quillore.remote-search";
    public const string CredentialAccount = "bearer-token";
    public const string DefaultHost = "127.0.0.1";
    public const int DefaultPort = 7420;
    public const int DefaultIdleTimeoutSeconds = 600;
    public const int DefaultMaxConcurrentConnections = 64;
    public const int DefaultConnectionWriteTimeoutSeconds = 10;

    private const int MaxHeaderBytes = 16 * 1024;
    private static readonly TimeSpan ConnectionReadTimeout = TimeSpan.FromSeconds(10);

    private static readonly JsonSerializerOptions WireJsonOptions = new()
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
        Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    private readonly RemoteSearchServerConfiguration _config;
    private readonly OnnxSearchService _searchService;
    private readonly bool _ownsSearchService;
    private readonly bool _ownsDatabase;
    private VaultDatabase? _database;
    private readonly object _lock = new();
    private readonly HashSet<TcpClient> _activeClients = new();
    private readonly HashSet<Task> _activeClientTasks = new();
    private TcpListener? _listener;
    private CancellationTokenSource? _cts;
    private SemaphoreSlim? _connectionSlots;
    private Task? _acceptLoop;
    private bool _stopped;

    public RemoteSearchServerConfiguration Configuration => _config;
    public int BoundPort { get; private set; }
    internal VaultDatabase? ActiveDatabase
    {
        get
        {
            lock (_lock)
            {
                return _database;
            }
        }
    }

    internal int ActiveConnectionCount
    {
        get
        {
            lock (_lock)
            {
                return _activeClients.Count;
            }
        }
    }

    internal Func<NetworkStream, Stream>? WrapResponseStreamForTesting { get; set; }

    public RemoteSearchServer(
        RemoteSearchServerConfiguration configuration,
        OnnxSearchService? searchService = null,
        VaultDatabase? database = null)
    {
        _config = configuration ?? throw new ArgumentNullException(nameof(configuration));
        if (searchService is not null)
        {
            _searchService = searchService;
            _ownsSearchService = false;
        }
        else
        {
            var idle = TimeSpan.FromSeconds(Math.Max(1, configuration.IdleTimeoutSeconds));
            _searchService = new OnnxSearchService(idle);
            _ownsSearchService = true;
        }

        if (database is not null)
        {
            _database = database;
            _ownsDatabase = false;
        }
        else
        {
            _ownsDatabase = true;
        }
    }

    public int Start()
    {
        var token = (_config.BearerToken ?? "").Trim();
        if (token.Length == 0)
        {
            throw new CliErrorException(2, "Remote search server requires a non-empty Bearer token.");
        }

        if (_config.Port < 0 || _config.Port > 65535)
        {
            throw new CliErrorException(2, $"Invalid port: {_config.Port}");
        }

        if (_config.MaxConcurrentConnections <= 0)
        {
            throw new CliErrorException(
                2,
                $"MaxConcurrentConnections must be greater than 0 (got {_config.MaxConcurrentConnections}).");
        }

        if (_config.ConnectionWriteTimeoutSeconds <= 0)
        {
            throw new CliErrorException(
                2,
                $"ConnectionWriteTimeoutSeconds must be greater than 0 (got {_config.ConnectionWriteTimeoutSeconds}).");
        }

        var ip = ResolveHost(_config.Host);
        var listener = new TcpListener(ip, _config.Port);
        if (OperatingSystem.IsWindows())
        {
            // Enforce SO_EXCLUSIVEADDRUSE on Winsock so another local process cannot
            // hijack the port with SO_REUSEADDR and steal the static Bearer token.
            listener.ExclusiveAddressUse = true;
        }
        // On non-Windows hosts, TcpListener already enables SO_REUSEADDR by default for
        // TIME_WAIT restarts; explicitly setting SocketOptionName.ReuseAddress in .NET
        // would also enable SO_REUSEPORT and permit duplicate active listeners.

        try
        {
            listener.Start();
        }
        catch
        {
            listener.Stop();
            throw;
        }

        var endpoint = (IPEndPoint)listener.LocalEndpoint;
        BoundPort = endpoint.Port;

        var cts = new CancellationTokenSource();
        var connectionSlots = new SemaphoreSlim(
            _config.MaxConcurrentConnections,
            _config.MaxConcurrentConnections);
        lock (_lock)
        {
            _listener = listener;
            _cts = cts;
            _connectionSlots = connectionSlots;
            _stopped = false;
        }

        _acceptLoop = Task.Run(() => AcceptLoopAsync(listener, connectionSlots, cts.Token));
        return BoundPort;
    }

    public async Task StopAsync()
    {
        TcpListener? listener;
        CancellationTokenSource? cts;
        SemaphoreSlim? connectionSlots;
        TcpClient[] clients;
        Task[] activeClientTasks;
        Task? acceptLoop;

        lock (_lock)
        {
            if (_stopped) return;
            _stopped = true;
            listener = _listener;
            _listener = null;
            cts = _cts;
            _cts = null;
            connectionSlots = _connectionSlots;
            _connectionSlots = null;
            clients = _activeClients.ToArray();
            _activeClients.Clear();
            activeClientTasks = _activeClientTasks.ToArray();
            acceptLoop = _acceptLoop;
            _acceptLoop = null;
        }

        try { cts?.Cancel(); } catch { }
        try { listener?.Stop(); } catch { }
        foreach (var client in clients)
        {
            try { client.Dispose(); } catch { }
        }

        if (acceptLoop is not null)
        {
            try { await acceptLoop.ConfigureAwait(false); } catch { }
        }

        if (activeClientTasks.Length > 0)
        {
            try { await Task.WhenAll(activeClientTasks).ConfigureAwait(false); } catch { }
        }

        cts?.Dispose();
        connectionSlots?.Dispose();
        await _searchService.UnloadAsync().ConfigureAwait(false);

        VaultDatabase? ownedDatabase = null;
        lock (_lock)
        {
            if (_ownsDatabase && _database is not null)
            {
                ownedDatabase = _database;
                _database = null;
            }
        }
        ownedDatabase?.Dispose();
    }

    public async ValueTask DisposeAsync()
    {
        await StopAsync().ConfigureAwait(false);
        if (_ownsSearchService)
        {
            _searchService.Dispose();
        }
    }

    public void Dispose()
    {
        StopAsync().GetAwaiter().GetResult();
        if (_ownsSearchService)
        {
            _searchService.Dispose();
        }
    }

    private async Task AcceptLoopAsync(TcpListener listener, SemaphoreSlim connectionSlots, CancellationToken ct)
    {
        while (!ct.IsCancellationRequested)
        {
            try
            {
                await connectionSlots.WaitAsync(ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                break;
            }
            catch (ObjectDisposedException)
            {
                break;
            }

            TcpClient client;
            try
            {
                client = await listener.AcceptTcpClientAsync(ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                connectionSlots.Release();
                break;
            }
            catch (ObjectDisposedException)
            {
                connectionSlots.Release();
                break;
            }
            catch (SocketException)
            {
                connectionSlots.Release();
                if (ct.IsCancellationRequested) break;
                continue;
            }
            catch
            {
                connectionSlots.Release();
                if (ct.IsCancellationRequested) break;
                continue;
            }

            Task clientTask;
            bool handedOff = false;
            try
            {
                lock (_lock)
                {
                    if (_stopped)
                    {
                        client.Dispose();
                        break;
                    }
                    _activeClients.Add(client);
                    clientTask = Task.Run(() => HandleClientAsync(client, connectionSlots, ct));
                    _activeClientTasks.Add(clientTask);
                    handedOff = true;
                }
            }
            finally
            {
                if (!handedOff)
                {
                    connectionSlots.Release();
                }
            }

            _ = clientTask.ContinueWith(
                static (t, state) =>
                {
                    var self = (RemoteSearchServer)state!;
                    lock (self._lock)
                    {
                        self._activeClientTasks.Remove(t);
                    }
                },
                this,
                CancellationToken.None,
                TaskContinuationOptions.ExecuteSynchronously,
                TaskScheduler.Default);
        }
    }

    private async Task HandleClientAsync(TcpClient client, SemaphoreSlim connectionSlots, CancellationToken serverCt)
    {
        try
        {
            using (client)
            using (var stream = client.GetStream())
            using (var readCts = CancellationTokenSource.CreateLinkedTokenSource(serverCt))
            {
                readCts.CancelAfter(ConnectionReadTimeout);

                var (readStatus, request) = await ReadHttpRequestAsync(stream, readCts.Token).ConfigureAwait(false);
                var responseStream = WrapResponseStreamForTesting?.Invoke(stream) ?? stream;
                if (readStatus != 0)
                {
                    var (reason, msg) = readStatus switch
                    {
                        408 => ("Request Timeout", "request timed out"),
                        413 => ("Payload Too Large", "request body exceeds limit"),
                        431 => ("Request Header Fields Too Large", "headers too large"),
                        _ => ("Bad Request", "malformed HTTP request"),
                    };
                    await SendJsonResponseAsync(responseStream, readStatus, reason, ErrorBody(msg), serverCt).ConfigureAwait(false);
                    return;
                }

                var (status, reasonPhrase, responseBody) = await RouteAsync(request!, serverCt).ConfigureAwait(false);
                await SendJsonResponseAsync(responseStream, status, reasonPhrase, responseBody, serverCt).ConfigureAwait(false);
            }
        }
        catch
        {
            // Connection dropped or aborted during shutdown.
        }
        finally
        {
            lock (_lock)
            {
                _activeClients.Remove(client);
            }
            connectionSlots.Release();
        }
    }

    private sealed record ParsedHttpRequest(
        string Method,
        string Path,
        Dictionary<string, string> Headers,
        byte[] Body);

    private async Task<(int ErrorStatus, ParsedHttpRequest? Request)> ReadHttpRequestAsync(
        NetworkStream stream,
        CancellationToken ct)
    {
        var buffer = new MemoryStream();
        var chunk = new byte[4096];
        int headerEndIndex = -1;

        while (headerEndIndex < 0)
        {
            int n;
            try
            {
                n = await stream.ReadAsync(chunk, ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return (408, null);
            }

            if (n <= 0)
            {
                return (400, null);
            }

            buffer.Write(chunk, 0, n);
            headerEndIndex = FindHeaderDelimiter(buffer.GetBuffer(), (int)buffer.Length);
            if (headerEndIndex < 0 && buffer.Length > MaxHeaderBytes)
            {
                return (431, null);
            }
        }

        if (headerEndIndex > MaxHeaderBytes)
        {
            return (431, null);
        }

        var rawBuf = buffer.GetBuffer();
        var headerText = Encoding.UTF8.GetString(rawBuf, 0, headerEndIndex);
        var lines = headerText.Split("\r\n");
        if (lines.Length == 0 || string.IsNullOrWhiteSpace(lines[0]))
        {
            return (400, null);
        }

        var reqParts = lines[0].Split(' ', StringSplitOptions.RemoveEmptyEntries);
        if (reqParts.Length < 2)
        {
            return (400, null);
        }

        var method = reqParts[0].ToUpperInvariant();
        var rawTarget = reqParts[1];
        var qIdx = rawTarget.IndexOf('?');
        var path = qIdx >= 0 ? rawTarget[..qIdx] : rawTarget;

        var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        for (int i = 1; i < lines.Length; i++)
        {
            var colon = lines[i].IndexOf(':');
            if (colon <= 0) continue;
            var name = lines[i][..colon].Trim().ToLowerInvariant();
            var value = lines[i][(colon + 1)..].Trim();
            headers[name] = value;
        }

        if (headers.TryGetValue("transfer-encoding", out var te)
            && te.Contains("chunked", StringComparison.OrdinalIgnoreCase))
        {
            return (400, null);
        }

        int contentLength = 0;
        if (headers.TryGetValue("content-length", out var rawLen))
        {
            if (!int.TryParse(rawLen, out contentLength) || contentLength < 0)
            {
                return (400, null);
            }

            int maxBody = Math.Max(1024, _config.MaxRequestBodyBytes);
            if (contentLength > maxBody)
            {
                return (413, null);
            }
        }

        int bodyStart = headerEndIndex + 4;
        int initialBodyCount = (int)buffer.Length - bodyStart;
        var body = new byte[contentLength];
        int copied = Math.Min(initialBodyCount, contentLength);
        if (copied > 0)
        {
            Buffer.BlockCopy(rawBuf, bodyStart, body, 0, copied);
        }

        while (copied < contentLength)
        {
            int n;
            try
            {
                n = await stream.ReadAsync(body.AsMemory(copied, contentLength - copied), ct).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return (408, null);
            }

            if (n <= 0)
            {
                return (400, null);
            }

            copied += n;
        }

        return (0, new ParsedHttpRequest(method, path, headers, body));
    }

    private async Task<(int Status, string Reason, byte[] Body)> RouteAsync(ParsedHttpRequest request, CancellationToken ct)
    {
        if (request.Path == "/healthz")
        {
            if (request.Method != "GET")
            {
                return (405, "Method Not Allowed", ErrorBody("method not allowed"));
            }

            return (200, "OK", JsonSerializer.SerializeToUtf8Bytes(BuildHealthz(), WireJsonOptions));
        }

        if (request.Path == "/rpc")
        {
            if (request.Method != "POST")
            {
                return (405, "Method Not Allowed", ErrorBody("method not allowed"));
            }

            request.Headers.TryGetValue("authorization", out var authHeader);
            if (!IsAuthorized(authHeader))
            {
                return (401, "Unauthorized", ErrorBody("unauthorized"));
            }

            var rpcBody = await HandleRpcAsync(request.Body, ct).ConfigureAwait(false);
            return (200, "OK", rpcBody);
        }

        return (404, "Not Found", ErrorBody("not found"));
    }

    private object BuildHealthz()
    {
        var (modelLoaded, matrixLoaded, idleSeconds) = _searchService.GetServerStatus();
        return new
        {
            status = "ok",
            version = _config.Version,
            model_loaded = modelLoaded,
            matrix_loaded = matrixLoaded,
            idle_seconds = idleSeconds,
        };
    }

    private async Task<byte[]> HandleRpcAsync(byte[] body, CancellationToken ct)
    {
        JsonDocument doc;
        try
        {
            doc = JsonDocument.Parse(body);
        }
        catch
        {
            return EncodeRpcError(null, -32700, "Parse error");
        }

        using (doc)
        {
            if (doc.RootElement.ValueKind != JsonValueKind.Object)
            {
                return EncodeRpcError(null, -32600, "Invalid Request");
            }

            object? rpcId = null;
            if (doc.RootElement.TryGetProperty("id", out var idElem))
            {
                switch (idElem.ValueKind)
                {
                    case JsonValueKind.Null:
                        rpcId = null;
                        break;
                    case JsonValueKind.String:
                        rpcId = idElem.GetString();
                        break;
                    case JsonValueKind.Number when idElem.TryGetInt64(out var intId):
                        rpcId = intId;
                        break;
                    default:
                        return EncodeRpcError(null, -32600, "Invalid Request id");
                }
            }

            if (!doc.RootElement.TryGetProperty("jsonrpc", out var verElem)
                || verElem.ValueKind != JsonValueKind.String
                || verElem.GetString() != "2.0"
                || !doc.RootElement.TryGetProperty("method", out var methodElem)
                || methodElem.ValueKind != JsonValueKind.String)
            {
                return EncodeRpcError(rpcId, -32600, "Invalid Request");
            }

            var method = methodElem.GetString() ?? "";
            if (method.Length == 0)
            {
                return EncodeRpcError(rpcId, -32600, "Invalid Request");
            }

            switch (method)
            {
                case "health.ping":
                    return EncodeRpcResult(rpcId, BuildHealthz());

                case "search.query":
                    return await HandleSearchQueryAsync(rpcId, doc.RootElement, ct).ConfigureAwait(false);

                default:
                    return EncodeRpcError(rpcId, -32601, $"Method not found: {method}");
            }
        }
    }

    private async Task<byte[]> HandleSearchQueryAsync(object? rpcId, JsonElement root, CancellationToken ct)
    {
        if (!root.TryGetProperty("params", out var paramsElem) || paramsElem.ValueKind != JsonValueKind.Object)
        {
            return EncodeRpcError(rpcId, -32602, "Invalid params");
        }

        if (!paramsElem.TryGetProperty("query", out var queryElem) || queryElem.ValueKind != JsonValueKind.String)
        {
            return EncodeRpcError(rpcId, -32602, "Invalid params");
        }

        var query = queryElem.GetString() ?? "";
        var mode = "hybrid";
        if (paramsElem.TryGetProperty("mode", out var modeElem) && modeElem.ValueKind != JsonValueKind.Null)
        {
            if (modeElem.ValueKind != JsonValueKind.String)
            {
                return EncodeRpcError(rpcId, -32602, "Invalid params");
            }
            mode = (modeElem.GetString() ?? "hybrid").Trim().ToLowerInvariant();
            if (mode is not ("hybrid" or "semantic" or "lexical"))
            {
                return EncodeRpcError(rpcId, -32602, $"Invalid search mode: {mode}");
            }
        }

        int top = 8;
        if (paramsElem.TryGetProperty("top", out var topElem) && topElem.ValueKind != JsonValueKind.Null)
        {
            if (topElem.ValueKind != JsonValueKind.Number || !topElem.TryGetInt32(out top) || top < 1)
            {
                return EncodeRpcError(rpcId, -32602, "Invalid params: top must be >= 1");
            }
        }

        string? collection = ReadOptionalString(paramsElem, "collection");
        string? tag = ReadOptionalString(paramsElem, "tag");
        string? year = ReadOptionalString(paramsElem, "year");

        try
        {
            var db = GetOrCreateDatabase();
            string? colKey = null;
            if (!string.IsNullOrWhiteSpace(collection))
            {
                colKey = LibraryCliService.ResolveCollectionKey(db, collection);
            }

            var req = new SearchRequest(
                Query: query,
                Mode: mode,
                Top: top,
                CollectionKey: colKey,
                Tag: tag,
                YearSpec: year);

            var response = await _searchService.QueryAsync(db, req, ct).ConfigureAwait(false);
            var metadataByKey = LibraryCliService.LoadSearchHitMetadata(
                db,
                response.results.Select(r => r.itemKey).ToList());
            var hits = new List<object>(response.results.Count);
            foreach (var hit in response.results)
            {
                metadataByKey.TryGetValue(hit.itemKey, out var info);
                hits.Add(new
                {
                    item_key = hit.itemKey,
                    cite_key = info?.CiteKey,
                    title = info?.Title ?? "",
                    year = info?.Year,
                    score = hit.score,
                    dense_score = hit.denseScore,
                    lexical_score = hit.lexicalScore,
                    folder_path = info?.FolderPath ?? db.VaultRoot,
                    page_num = hit.page,
                    text = hit.snippet,
                    deep_link = LibraryCliService.MakeDeepLink(hit.itemKey, hit.page, hit.page.HasValue ? "read" : null),
                    passages = hit.passages.Select(p => new
                    {
                        page_num = p.page,
                        text = p.text,
                        score = p.score,
                    }).ToList(),
                });
            }

            var rpcResult = new
            {
                query,
                mode = response.mode,
                took_ms = response.elapsedMs,
                results = hits,
                warning = response.warning,
            };

            return EncodeRpcResult(rpcId, rpcResult);
        }
        catch (CliErrorException ex) when (ex.ExitCode is 2 or 4)
        {
            return EncodeRpcError(rpcId, -32602, ex.Message);
        }
        catch (ArgumentException ex)
        {
            return EncodeRpcError(rpcId, -32602, ex.Message);
        }
        catch (Exception ex)
        {
            return EncodeRpcError(rpcId, -32603, ex.Message);
        }
    }

    private VaultDatabase GetOrCreateDatabase()
    {
        lock (_lock)
        {
            if (_stopped)
            {
                throw new ObjectDisposedException(nameof(RemoteSearchServer));
            }
            if (_database is not null)
            {
                return _database;
            }
            _database = new VaultDatabase(_config.VaultRoot, readOnly: true);
            return _database;
        }
    }

    private static string? ReadOptionalString(JsonElement obj, string name)
    {
        if (!obj.TryGetProperty(name, out var elem) || elem.ValueKind == JsonValueKind.Null)
        {
            return null;
        }
        return elem.ValueKind == JsonValueKind.String ? elem.GetString() : null;
    }

    internal bool IsAuthorized(string? headerValue)
    {
        if (string.IsNullOrWhiteSpace(headerValue)) return false;
        var trimmed = headerValue.Trim();
        if (trimmed.Length <= 7 || !trimmed.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        var provided = Encoding.UTF8.GetBytes(trimmed[7..]);
        var expected = Encoding.UTF8.GetBytes(_config.BearerToken.Trim());
        return provided.Length == expected.Length
            && CryptographicOperations.FixedTimeEquals(provided, expected);
    }

    private static byte[] EncodeRpcResult(object? id, object result) =>
        JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object?>
        {
            ["jsonrpc"] = "2.0",
            ["id"] = id,
            ["result"] = result,
        }, WireJsonOptions);

    private static byte[] EncodeRpcError(object? id, int code, string message) =>
        JsonSerializer.SerializeToUtf8Bytes(new Dictionary<string, object?>
        {
            ["jsonrpc"] = "2.0",
            ["id"] = id,
            ["error"] = new { code, message },
        }, WireJsonOptions);

    private static byte[] ErrorBody(string message) =>
        JsonSerializer.SerializeToUtf8Bytes(new { error = message }, WireJsonOptions);

    private async Task SendJsonResponseAsync(
        Stream stream,
        int status,
        string reason,
        byte[] body,
        CancellationToken serverCt)
    {
        var header = $"HTTP/1.1 {status} {reason}\r\n"
            + "Content-Type: application/json; charset=utf-8\r\n"
            + $"Content-Length: {body.Length}\r\n"
            + "Connection: close\r\n"
            + "Cache-Control: no-store\r\n\r\n";
        var headerBytes = Encoding.ASCII.GetBytes(header);
        using var writeCts = CancellationTokenSource.CreateLinkedTokenSource(serverCt);
        writeCts.CancelAfter(TimeSpan.FromSeconds(_config.ConnectionWriteTimeoutSeconds));
        await stream.WriteAsync(headerBytes, writeCts.Token).ConfigureAwait(false);
        await stream.WriteAsync(body, writeCts.Token).ConfigureAwait(false);
        await stream.FlushAsync(writeCts.Token).ConfigureAwait(false);
    }

    private static int FindHeaderDelimiter(byte[] buffer, int length)
    {
        for (int i = 0; i <= length - 4; i++)
        {
            if (buffer[i] == 13 && buffer[i + 1] == 10 && buffer[i + 2] == 13 && buffer[i + 3] == 10)
            {
                return i;
            }
        }
        return -1;
    }

    private static IPAddress ResolveHost(string host)
    {
        var trimmed = (host ?? "").Trim();
        if (trimmed.Length == 0)
        {
            throw new CliErrorException(2, "Invalid listen host: (empty)");
        }
        if (string.Equals(trimmed, "localhost", StringComparison.OrdinalIgnoreCase))
        {
            return IPAddress.Loopback;
        }
        if (IPAddress.TryParse(trimmed, out var ip))
        {
            return ip;
        }
        throw new CliErrorException(2, $"Invalid listen host: {host}");
    }
}
