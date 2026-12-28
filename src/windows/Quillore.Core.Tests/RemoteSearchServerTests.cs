using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class RemoteSearchServerTests : IDisposable
{
    private readonly string _tempRoot;

    public RemoteSearchServerTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-remote-search-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        RestoreWritableRecursive(_tempRoot);
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private string NewVaultDir(string name)
    {
        var dir = Path.Combine(_tempRoot, name);
        Directory.CreateDirectory(dir);
        return dir;
    }

    private static void EnsureCollectionPath(VaultDatabase db, string path)
    {
        string? parentKey = null;
        string builtPath = "";
        foreach (var segment in path.Split('/', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            builtPath = builtPath.Length == 0 ? segment : $"{builtPath}/{segment}";
            try
            {
                parentKey = LibraryCliService.ResolveCollectionKey(db, builtPath);
            }
            catch (CliErrorException)
            {
                var (createdKey, _, _) = db.CreateCollectionTuple(segment, parentKey);
                parentKey = createdKey;
            }
        }
    }

    private static string SeedPaper(
        VaultDatabase db,
        string title,
        string citeKey,
        int year,
        string abs,
        List<string>? collections = null)
    {
        if (collections is not null)
        {
            foreach (var col in collections)
            {
                EnsureCollectionPath(db, col);
            }
        }

        var created = LibraryCliService.CreateItemFull(
            db,
            title: title,
            itemType: "conferencePaper",
            authors: new List<string> { "Ashish Vaswani" },
            year: year,
            venue: "NeurIPS",
            doi: null,
            arxiv: null,
            url: null,
            abs: abs,
            citeKey: citeKey,
            cols: collections ?? new List<string>(),
            tags: new List<string>());
        return created.GetType().GetProperty("item_key")!.GetValue(created)!.ToString()!;
    }

    private static void SeedChunk(VaultDatabase db, string itemKey, int pageNum, string text)
    {
        var pdfPath = Path.Combine(db.VaultRoot, $"seed-{itemKey}.pdf");
        File.WriteAllBytes(pdfPath, "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n"u8.ToArray());
        var attKey = db.ImportLocalPdf(itemKey, pdfPath);

        lock (db.SyncRoot)
        {
            var vecBytes = new byte[4 * sizeof(float)];
            Buffer.BlockCopy(new float[] { 0.5f, 0.5f, 0.5f, 0.5f }, 0, vecBytes, 0, vecBytes.Length);
            var chunkId = $"chunk-{itemKey}-{pageNum}";

            using (var cmd = db.Connection.CreateCommand())
            {
                cmd.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ($cid, $ik, $ak, 'deadbeef', $pg, 0, $txt, $emb)";
                cmd.Parameters.AddWithValue("$cid", chunkId);
                cmd.Parameters.AddWithValue("$ik", itemKey);
                cmd.Parameters.AddWithValue("$ak", attKey);
                cmd.Parameters.AddWithValue("$pg", pageNum);
                cmd.Parameters.AddWithValue("$txt", text);
                cmd.Parameters.AddWithValue("$emb", vecBytes);
                cmd.ExecuteNonQuery();
            }

            using (var fts = db.Connection.CreateCommand())
            {
                fts.CommandText = @"
INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
VALUES (last_insert_rowid(), $cid, $ik, $seg)";
                fts.Parameters.AddWithValue("$cid", chunkId);
                fts.Parameters.AddWithValue("$ik", itemKey);
                fts.Parameters.AddWithValue("$seg", SearchTextTokenizer.TokenizeForIndex(text));
                fts.ExecuteNonQuery();
            }
        }
    }

    private static async Task<JsonDocument> PostRpcAsync(HttpClient http, string token, object payload)
    {
        var json = JsonSerializer.Serialize(payload);
        using var req = new HttpRequestMessage(HttpMethod.Post, "/rpc")
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        var resp = await http.SendAsync(req);
        Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
        return JsonDocument.Parse(await resp.Content.ReadAsStringAsync());
    }

    private static void SetReadOnly(string path)
    {
        if (OperatingSystem.IsWindows())
        {
            if (File.Exists(path))
            {
                File.SetAttributes(path, File.GetAttributes(path) | FileAttributes.ReadOnly);
            }
        }
        else
        {
            if (File.Exists(path))
            {
                File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.GroupRead | UnixFileMode.OtherRead);
            }
            else if (Directory.Exists(path))
            {
                File.SetUnixFileMode(
                    path,
                    UnixFileMode.UserRead | UnixFileMode.UserExecute
                    | UnixFileMode.GroupRead | UnixFileMode.GroupExecute
                    | UnixFileMode.OtherRead | UnixFileMode.OtherExecute);
            }
        }
    }

    private static void RestoreWritableRecursive(string root)
    {
        if (!Directory.Exists(root)) return;

        if (!OperatingSystem.IsWindows())
        {
            try
            {
                File.SetUnixFileMode(
                    root,
                    UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            }
            catch { }
        }

        foreach (var dir in Directory.GetDirectories(root))
        {
            RestoreWritableRecursive(dir);
        }

        foreach (var file in Directory.GetFiles(root))
        {
            try
            {
                if (OperatingSystem.IsWindows())
                {
                    File.SetAttributes(file, File.GetAttributes(file) & ~FileAttributes.ReadOnly);
                }
                else
                {
                    File.SetUnixFileMode(file, UnixFileMode.UserRead | UnixFileMode.UserWrite);
                }
            }
            catch { }
        }
    }

    [Fact]
    public void VaultDatabase_ReadOnlyMode_SkipsDirectoryCreationAndSchemaWrites()
    {
        var emptyDir = NewVaultDir("missing-vault");
        Assert.Throws<SqliteException>(() => new VaultDatabase(emptyDir, readOnly: true));
        Assert.False(Directory.Exists(Path.Combine(emptyDir, ".quillore")));

        var vaultDir = NewVaultDir("ro-vault");
        string itemKey;
        using (var rw = new VaultDatabase(vaultDir))
        {
            itemKey = SeedPaper(
                rw,
                title: "Read-Only Vault Paper",
                citeKey: "ReadOnly2025",
                year: 2025,
                abs: "Verifying read-only vault access without schema writes.",
                collections: new List<string> { "Systems/Storage" });
        }

        var metaDir = Path.Combine(vaultDir, ".quillore");
        var dbPath = Path.Combine(metaDir, "library.sqlite");
        SetReadOnly(dbPath);
        SetReadOnly(metaDir);

        try
        {
            using var ro = new VaultDatabase(vaultDir, readOnly: true);
            Assert.True(ro.IsReadOnly);
            Assert.Throws<InvalidOperationException>(() => _ = ro.Connection);
            Assert.True(ro.GetChunkGeneration() >= 0);

            var colKey = LibraryCliService.ResolveCollectionKey(ro, "Systems/Storage");
            Assert.False(string.IsNullOrWhiteSpace(colKey));

            var metadata = LibraryCliService.LoadSearchHitMetadata(ro, new[] { itemKey });
            Assert.True(metadata.TryGetValue(itemKey, out var info));
            Assert.Equal("ReadOnly2025", info.CiteKey);
            Assert.Equal("Read-Only Vault Paper", info.Title);
            Assert.Equal(2025, info.Year);
            Assert.StartsWith(Path.Combine(ro.VaultRoot, "library"), info.FolderPath);
        }
        finally
        {
            RestoreWritableRecursive(vaultDir);
        }
    }

    [Fact]
    public async Task ResolveCollectionKey_UsesReadOnlyConnection_WithoutBlockingOnSyncRoot()
    {
        var vaultDir = NewVaultDir("col-concurrent");
        using var db = new VaultDatabase(vaultDir);
        SeedPaper(
            db,
            title: "Collection Concurrency Paper",
            citeKey: "Col2025",
            year: 2025,
            abs: "Testing collection resolution under active write lock.",
            collections: new List<string> { "ML/Transformers" });

        using var writerEntered = new ManualResetEventSlim(false);
        using var releaseWriter = new ManualResetEventSlim(false);

        var writerTask = Task.Factory.StartNew(() =>
        {
            lock (db.SyncRoot)
            {
                using var tx = db.Connection.BeginTransaction();
                writerEntered.Set();
                releaseWriter.Wait(TimeSpan.FromSeconds(10));
                tx.Rollback();
            }
        }, TaskCreationOptions.LongRunning);

        Assert.True(writerEntered.Wait(TimeSpan.FromSeconds(5)));

        try
        {
            var resolveTask = Task.Run(() => LibraryCliService.ResolveCollectionKey(db, "ML/Transformers"));
            var completed = await Task.WhenAny(resolveTask, Task.Delay(TimeSpan.FromSeconds(3)));
            Assert.Same(resolveTask, completed);
            Assert.False(string.IsNullOrWhiteSpace(await resolveTask));
        }
        finally
        {
            releaseWriter.Set();
            await writerTask;
        }
    }

    [Fact]
    public void LoadSearchHitMetadata_UsesSingleReadConnection_AndConfinesEscapedFolderPaths()
    {
        var vaultDir = NewVaultDir("batch-meta");
        using var db = new VaultDatabase(vaultDir);

        var key1 = SeedPaper(db, "First Paper", "First2021", 2021, "Alpha abstract");
        var key2 = SeedPaper(db, "Second Paper", "Second2022", 2022, "Beta abstract");
        var keyEscaped = SeedPaper(db, "Escaped Path Paper", "Escaped2023", 2023, "Gamma abstract");

        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "UPDATE items SET folder_rel_path = '../outside-vault' WHERE zotero_key = $k";
            cmd.Parameters.AddWithValue("$k", keyEscaped);
            cmd.ExecuteNonQuery();
        }

        int readOpens = 0;
        db.OnReadConnectionOpened = _ => Interlocked.Increment(ref readOpens);

        var metadata = LibraryCliService.LoadSearchHitMetadata(db, new[] { key1, key2, keyEscaped, key1 });

        Assert.Equal(1, readOpens);
        Assert.Equal(3, metadata.Count);
        Assert.Equal("First2021", metadata[key1].CiteKey);
        Assert.Equal("First Paper", metadata[key1].Title);
        Assert.Equal(2021, metadata[key1].Year);
        Assert.StartsWith(Path.Combine(db.VaultRoot, "library"), metadata[key1].FolderPath);

        Assert.Equal("Second2022", metadata[key2].CiteKey);
        Assert.Equal("Escaped2023", metadata[keyEscaped].CiteKey);
        Assert.Equal(db.VaultRoot, metadata[keyEscaped].FolderPath);
    }

    [Fact]
    public async Task RemoteSearchServer_ReusesSingleOwnedReadOnlyDatabase_AcrossConcurrentQueries_AndDisposesOnStop()
    {
        var vaultDir = NewVaultDir("concurrent-server");
        using (var rw = new VaultDatabase(vaultDir))
        {
            for (int i = 0; i < 6; i++)
            {
                SeedPaper(
                    rw,
                    title: $"Concurrent Transformer Study {i}",
                    citeKey: $"Study{2020 + i}",
                    year: 2020 + i,
                    abs: $"Parallel retrieval benchmark for transformer attention study {i}.",
                    collections: new List<string> { "Benchmarks" });
            }
        }

        await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: vaultDir,
            BearerToken: "concurrent-token",
            Host: "127.0.0.1",
            Port: 0));
        int port = server.Start();
        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        // Run 12 concurrent search.query RPCs with collection filtering.
        var tasks = Enumerable.Range(0, 12).Select(async i =>
        {
            using var doc = await PostRpcAsync(http, "concurrent-token", new
            {
                jsonrpc = "2.0",
                id = i + 1,
                method = "search.query",
                @params = new
                {
                    query = "Concurrent Transformer Study",
                    mode = "lexical",
                    top = 6,
                    collection = "Benchmarks",
                },
            });

            var res = doc.RootElement.GetProperty("result");
            var hits = res.GetProperty("results");
            Assert.Equal(6, hits.GetArrayLength());
            foreach (var hit in hits.EnumerateArray())
            {
                var itemKey = hit.GetProperty("item_key").GetString();
                var deepLink = hit.GetProperty("deep_link").GetString();
                Assert.False(string.IsNullOrWhiteSpace(itemKey));
                Assert.Equal($"quillore://open?item={Uri.EscapeDataString(itemKey!)}", deepLink);
            }
        });

        await Task.WhenAll(tasks);

        var ownedDb = server.ActiveDatabase;
        Assert.NotNull(ownedDb);
        Assert.True(ownedDb!.IsReadOnly);

        // A follow-up query must reuse the exact same server-scoped VaultDatabase instance.
        using (var doc = await PostRpcAsync(http, "concurrent-token", new
        {
            jsonrpc = "2.0",
            id = 99,
            method = "search.query",
            @params = new { query = "Concurrent Transformer", mode = "lexical", top = 3 },
        }))
        {
            Assert.Equal(3, doc.RootElement.GetProperty("result").GetProperty("results").GetArrayLength());
        }
        Assert.Same(ownedDb, server.ActiveDatabase);

        // Owned database is disposed on StopAsync.
        await server.StopAsync();
        Assert.Null(server.ActiveDatabase);
        Assert.Throws<ObjectDisposedException>(() => ownedDb.OpenReadConnection());
    }

    [Fact]
    public async Task RemoteSearchServer_InjectedDatabase_IsReused_UsesBatchHydration_AndNotDisposedOnStop()
    {
        var vaultDir = NewVaultDir("injected-db");
        using (var rw = new VaultDatabase(vaultDir))
        {
            for (int i = 0; i < 8; i++)
            {
                SeedPaper(
                    rw,
                    title: $"Batch Hydration Paper {i}",
                    citeKey: $"Batch{i}",
                    year: 2024,
                    abs: $"Testing batch metadata lookup efficiency for paper {i}.");
            }
        }

        using var sharedDb = new VaultDatabase(vaultDir, readOnly: true);
        int readConnectionOpens = 0;
        sharedDb.OnReadConnectionOpened = _ => Interlocked.Increment(ref readConnectionOpens);

        var server = new RemoteSearchServer(
            new RemoteSearchServerConfiguration(
                VaultRoot: vaultDir,
                BearerToken: "injected-token",
                Host: "127.0.0.1",
                Port: 0),
            database: sharedDb);

        int port = server.Start();
        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        using (var doc = await PostRpcAsync(http, "injected-token", new
        {
            jsonrpc = "2.0",
            id = 1,
            method = "search.query",
            @params = new { query = "Batch Hydration Paper", mode = "lexical", top = 8 },
        }))
        {
            var hits = doc.RootElement.GetProperty("result").GetProperty("results");
            Assert.Equal(8, hits.GetArrayLength());
        }

        // Lexical search opens 1 read connection in HybridSearchEngine + 1 in LoadSearchHitMetadata.
        // Crucially, it must NOT scale with the 8 returned hits (no per-hit ShowItem calls).
        Assert.InRange(readConnectionOpens, 1, 3);
        Assert.Same(sharedDb, server.ActiveDatabase);

        await server.DisposeAsync();

        // Injected VaultDatabase must remain usable after server disposal.
        using var conn = sharedDb.OpenReadConnection();
        Assert.Equal(System.Data.ConnectionState.Open, conn.State);
    }

    [Fact]
    public async Task RemoteSearchServer_SucceedsOnReadOnlyVaultDirectory()
    {
        var vaultDir = NewVaultDir("ro-server-vault");
        string itemKey;
        using (var rw = new VaultDatabase(vaultDir))
        {
            itemKey = SeedPaper(
                rw,
                title: "Immutable Archive Retrieval",
                citeKey: "Archive2026",
                year: 2026,
                abs: "Querying a read-only archive vault over remote search.",
                collections: new List<string> { "Archives" });
        }

        var metaDir = Path.Combine(vaultDir, ".quillore");
        var dbPath = Path.Combine(metaDir, "library.sqlite");
        SetReadOnly(dbPath);
        SetReadOnly(metaDir);
        SetReadOnly(vaultDir);

        try
        {
            await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
                VaultRoot: vaultDir,
                BearerToken: "ro-token",
                Host: "127.0.0.1",
                Port: 0));
            int port = server.Start();
            using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

            using var doc = await PostRpcAsync(http, "ro-token", new
            {
                jsonrpc = "2.0",
                id = 1,
                method = "search.query",
                @params = new
                {
                    query = "Immutable Archive Retrieval",
                    mode = "lexical",
                    top = 5,
                    collection = "Archives",
                },
            });

            var hits = doc.RootElement.GetProperty("result").GetProperty("results");
            Assert.Equal(1, hits.GetArrayLength());
            var hit = hits[0];
            Assert.Equal(itemKey, hit.GetProperty("item_key").GetString());
            Assert.Equal("Archive2026", hit.GetProperty("cite_key").GetString());
            Assert.Equal("Immutable Archive Retrieval", hit.GetProperty("title").GetString());
            Assert.Equal(2026, hit.GetProperty("year").GetInt32());
            Assert.Equal($"quillore://open?item={Uri.EscapeDataString(itemKey)}", hit.GetProperty("deep_link").GetString());
        }
        finally
        {
            RestoreWritableRecursive(vaultDir);
        }
    }

    [Fact]
    public async Task RemoteSearchServer_FormatsDeepLinks_WithAndWithoutPageNumber()
    {
        var vaultDir = NewVaultDir("deep-links");
        string chunkItemKey;
        string metaOnlyItemKey;
        using (var rw = new VaultDatabase(vaultDir))
        {
            chunkItemKey = SeedPaper(
                rw,
                title: "Chunked Quantum Circuit Paper",
                citeKey: "Quantum2024",
                year: 2024,
                abs: "Overview of fault-tolerant qubits.");
            SeedChunk(rw, chunkItemKey, pageNum: 3, text: "fault tolerant syndrome decoding lattice surgery");

            metaOnlyItemKey = SeedPaper(
                rw,
                title: "Metadata Only Superconductor Review",
                citeKey: "Super2023",
                year: 2023,
                abs: "Comprehensive review of cryogenic superconducting resonators.");
        }

        await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: vaultDir,
            BearerToken: "deeplink-token",
            Host: "127.0.0.1",
            Port: 0));
        int port = server.Start();
        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        // Hit with page_num (body chunk match) -> includes page and tab=read
        using (var doc = await PostRpcAsync(http, "deeplink-token", new
        {
            jsonrpc = "2.0",
            id = 1,
            method = "search.query",
            @params = new { query = "syndrome decoding lattice surgery", mode = "lexical", top = 5 },
        }))
        {
            var hits = doc.RootElement.GetProperty("result").GetProperty("results");
            Assert.Equal(1, hits.GetArrayLength());
            var hit = hits[0];
            Assert.Equal(chunkItemKey, hit.GetProperty("item_key").GetString());
            Assert.Equal(3, hit.GetProperty("page_num").GetInt32());
            Assert.Equal(
                $"quillore://open?item={Uri.EscapeDataString(chunkItemKey)}&page=3&tab=read",
                hit.GetProperty("deep_link").GetString());
        }

        // Hit without page_num (metadata-only match) -> omits page and tab
        using (var doc = await PostRpcAsync(http, "deeplink-token", new
        {
            jsonrpc = "2.0",
            id = 2,
            method = "search.query",
            @params = new { query = "cryogenic superconducting resonators", mode = "lexical", top = 5 },
        }))
        {
            var hits = doc.RootElement.GetProperty("result").GetProperty("results");
            Assert.Equal(1, hits.GetArrayLength());
            var hit = hits[0];
            Assert.Equal(metaOnlyItemKey, hit.GetProperty("item_key").GetString());
            Assert.False(hit.TryGetProperty("page_num", out var pg) && pg.ValueKind != JsonValueKind.Null);
            Assert.Equal(
                $"quillore://open?item={Uri.EscapeDataString(metaOnlyItemKey)}",
                hit.GetProperty("deep_link").GetString());
        }
    }

    private static async Task WaitUntilAsync(Func<bool> condition, TimeSpan timeout)
    {
        var deadline = DateTime.UtcNow + timeout;
        while (!condition())
        {
            if (DateTime.UtcNow >= deadline)
            {
                throw new TimeoutException($"Condition was not met within {timeout.TotalMilliseconds:F0}ms.");
            }
            await Task.Delay(15);
        }
    }

    private static async Task<TcpClient> OpenPartialHttpClientAsync(int port)
    {
        var client = new TcpClient();
        await client.ConnectAsync(IPAddress.Loopback, port);
        var partialRequest = Encoding.ASCII.GetBytes("GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n");
        await client.GetStream().WriteAsync(partialRequest);
        await client.GetStream().FlushAsync();
        return client;
    }

    private static void CloseClient(TcpClient client)
    {
        try { client.Client.Shutdown(SocketShutdown.Both); } catch { }
        client.Dispose();
    }

    private sealed class StallingResponseStream : Stream
    {
        private readonly Stream _inner;
        private readonly TaskCompletionSource<bool> _stallEntered;
        private readonly TaskCompletionSource<bool> _writeCanceled;
        private int _writeCalls;

        public StallingResponseStream(
            Stream inner,
            TaskCompletionSource<bool> stallEntered,
            TaskCompletionSource<bool> writeCanceled)
        {
            _inner = inner;
            _stallEntered = stallEntered;
            _writeCanceled = writeCanceled;
        }

        public override bool CanRead => false;
        public override bool CanSeek => false;
        public override bool CanWrite => true;
        public override long Length => throw new NotSupportedException();
        public override long Position
        {
            get => throw new NotSupportedException();
            set => throw new NotSupportedException();
        }

        public override void Flush() => _inner.Flush();
        public override Task FlushAsync(CancellationToken cancellationToken) => _inner.FlushAsync(cancellationToken);
        public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
        public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
        public override void SetLength(long value) => throw new NotSupportedException();
        public override void Write(byte[] buffer, int offset, int count) => _inner.Write(buffer, offset, count);

        public override async ValueTask WriteAsync(
            ReadOnlyMemory<byte> buffer,
            CancellationToken cancellationToken = default)
        {
            if (Interlocked.Increment(ref _writeCalls) == 1)
            {
                // Write and flush the HTTP headers so the peer observes a partial 200 OK response.
                await _inner.WriteAsync(buffer, cancellationToken).ConfigureAwait(false);
                await _inner.FlushAsync(cancellationToken).ConfigureAwait(false);
                return;
            }

            _stallEntered.TrySetResult(true);
            try
            {
                await Task.Delay(Timeout.Infinite, cancellationToken).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                _writeCanceled.TrySetResult(true);
                throw;
            }
        }

        public override Task WriteAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) =>
            WriteAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();
    }

    [Theory]
    [InlineData(0, 10)]
    [InlineData(-1, 10)]
    [InlineData(64, 0)]
    [InlineData(64, -5)]
    public async Task RemoteSearchServer_Start_RejectsNonPositiveLimits(
        int maxConcurrentConnections,
        int connectionWriteTimeoutSeconds)
    {
        var vaultDir = NewVaultDir($"invalid-limits-{maxConcurrentConnections}-{connectionWriteTimeoutSeconds}");
        await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: vaultDir,
            BearerToken: "limits-token",
            Host: "127.0.0.1",
            Port: 0,
            MaxConcurrentConnections: maxConcurrentConnections,
            ConnectionWriteTimeoutSeconds: connectionWriteTimeoutSeconds));

        var ex = Assert.Throws<CliErrorException>(() => server.Start());
        Assert.Equal(2, ex.ExitCode);
    }

    [Fact]
    public async Task RemoteSearchServer_ConcurrencyLimit_BlocksExcessHandlersUntilSlotFrees()
    {
        var vaultDir = NewVaultDir("concurrency-cap");
        await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: vaultDir,
            BearerToken: "cap-token",
            Host: "127.0.0.1",
            Port: 0,
            MaxConcurrentConnections: 2));
        int port = server.Start();

        using var held1 = await OpenPartialHttpClientAsync(port);
        using var held2 = await OpenPartialHttpClientAsync(port);
        await WaitUntilAsync(() => server.ActiveConnectionCount == 2, TimeSpan.FromSeconds(5));

        using var http = new HttpClient
        {
            BaseAddress = new Uri($"http://127.0.0.1:{port}"),
            Timeout = TimeSpan.FromSeconds(10),
        };

        var thirdRequestTask = http.GetAsync("/healthz");

        // While both connection slots are occupied, the 3rd request must stay blocked.
        var earlyResult = await Task.WhenAny(thirdRequestTask, Task.Delay(350));
        Assert.NotSame(thirdRequestTask, earlyResult);
        Assert.Equal(2, server.ActiveConnectionCount);

        // Releasing one active client frees a slot so the 3rd request completes promptly.
        CloseClient(held1);
        var completed = await Task.WhenAny(thirdRequestTask, Task.Delay(TimeSpan.FromSeconds(5)));
        Assert.Same(thirdRequestTask, completed);

        using var resp = await thirdRequestTask;
        Assert.Equal(HttpStatusCode.OK, resp.StatusCode);

        // Releasing the second held client returns active connections to zero.
        CloseClient(held2);
        await WaitUntilAsync(() => server.ActiveConnectionCount == 0, TimeSpan.FromSeconds(5));
    }

    [Fact]
    public async Task RemoteSearchServer_StalledResponseWrite_TimesOutAndReleasesSlot()
    {
        var vaultDir = NewVaultDir("stalled-write");
        var stallEntered = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var writeCanceled = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        int wrappedConnections = 0;

        await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: vaultDir,
            BearerToken: "write-timeout-token",
            Host: "127.0.0.1",
            Port: 0,
            MaxConcurrentConnections: 1,
            ConnectionWriteTimeoutSeconds: 1));
        server.WrapResponseStreamForTesting = inner =>
            Interlocked.Increment(ref wrappedConnections) == 1
                ? new StallingResponseStream(inner, stallEntered, writeCanceled)
                : inner;
        int port = server.Start();

        using var http = new HttpClient
        {
            BaseAddress = new Uri($"http://127.0.0.1:{port}"),
            Timeout = TimeSpan.FromSeconds(8),
        };

        // Connect a raw peer that sends a valid HTTP request whose response body write will stall
        // deterministically inside StallingResponseStream until the 1-second write timeout fires.
        using var stalledPeer = new TcpClient();
        await stalledPeer.ConnectAsync(IPAddress.Loopback, port);
        var peerStream = stalledPeer.GetStream();
        var rawRequest = Encoding.ASCII.GetBytes("GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        await peerStream.WriteAsync(rawRequest);
        await peerStream.FlushAsync();

        var entered = await Task.WhenAny(stallEntered.Task, Task.Delay(TimeSpan.FromSeconds(5)));
        Assert.Same(stallEntered.Task, entered);
        Assert.Equal(1, server.ActiveConnectionCount);

        // With MaxConcurrentConnections = 1, a follow-up /healthz request must remain blocked
        // while the stalled write holds the sole slot, then succeed once the 1s write timeout
        // cancels the stalled write, closes the stalled socket, and releases its slot.
        var followUpTask = http.GetAsync("/healthz");
        var earlyResult = await Task.WhenAny(followUpTask, Task.Delay(250));
        Assert.NotSame(followUpTask, earlyResult);

        var canceled = await Task.WhenAny(writeCanceled.Task, Task.Delay(TimeSpan.FromSeconds(5)));
        Assert.Same(writeCanceled.Task, canceled);

        var completed = await Task.WhenAny(followUpTask, Task.Delay(TimeSpan.FromSeconds(5)));
        Assert.Same(followUpTask, completed);

        using var resp = await followUpTask;
        Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
        await WaitUntilAsync(() => server.ActiveConnectionCount == 0, TimeSpan.FromSeconds(5));

        // Drain whatever partial data arrived on the stalled peer socket and verify the server
        // sent the 200 OK headers with a non-zero Content-Length and closed the connection
        // before sending the response body.
        var received = new MemoryStream();
        var drainBuf = new byte[4096];
        try
        {
            using var drainCts = new CancellationTokenSource(TimeSpan.FromSeconds(3));
            while (true)
            {
                int n = await peerStream.ReadAsync(drainBuf, drainCts.Token);
                if (n <= 0) break;
                received.Write(drainBuf, 0, n);
            }
        }
        catch (IOException)
        {
            // Expected if the server aborted the socket with RST.
        }
        catch (SocketException)
        {
            // Expected if the server aborted the socket with RST.
        }

        var receivedBytes = received.ToArray();
        var receivedText = Encoding.ASCII.GetString(receivedBytes);
        Assert.StartsWith("HTTP/1.1 200 OK\r\n", receivedText);
        var headerEnd = receivedText.IndexOf("\r\n\r\n", StringComparison.Ordinal);
        Assert.True(headerEnd > 0, "Expected complete HTTP response headers before write timeout.");
        var contentLengthLine = receivedText[..headerEnd]
            .Split("\r\n")
            .FirstOrDefault(l => l.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase));
        Assert.NotNull(contentLengthLine);
        int declaredLength = int.Parse(contentLengthLine!.Split(':')[1].Trim());
        Assert.True(declaredLength > 0);
        int receivedBodyBytes = receivedBytes.Length - (headerEnd + 4);
        Assert.True(
            receivedBodyBytes < declaredLength,
            $"Expected stalled response write to abort before full {declaredLength} bytes, but read {receivedBodyBytes} body bytes.");
    }

    [Fact]
    public async Task RemoteSearchServer_StopAsync_ShutsDownCleanlyWhileAtCapacity()
    {
        var vaultDir = NewVaultDir("stop-at-capacity");
        await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: vaultDir,
            BearerToken: "stop-token",
            Host: "127.0.0.1",
            Port: 0,
            MaxConcurrentConnections: 2));
        int port = server.Start();

        using var held1 = await OpenPartialHttpClientAsync(port);
        using var held2 = await OpenPartialHttpClientAsync(port);
        await WaitUntilAsync(() => server.ActiveConnectionCount == 2, TimeSpan.FromSeconds(5));

        // Queue an extra connection in the TCP backlog while AcceptLoopAsync is blocked on SemaphoreSlim.WaitAsync.
        using var queued = new TcpClient();
        await queued.ConnectAsync(IPAddress.Loopback, port);

        var stopTask = server.StopAsync();
        var completed = await Task.WhenAny(stopTask, Task.Delay(TimeSpan.FromSeconds(5)));
        Assert.Same(stopTask, completed);
        await stopTask;

        Assert.Equal(0, server.ActiveConnectionCount);
    }
}
