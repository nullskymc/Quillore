using System.Net;
using System.Net.Http.Headers;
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
}
