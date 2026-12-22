using System.Diagnostics;
using System.Text.Json;
using Microsoft.Data.Sqlite;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

public sealed class VaultDatabaseWalTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly ITestOutputHelper _output;

    public VaultDatabaseWalTests(ITestOutputHelper output)
    {
        _output = output;
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-wal-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private static (string ItemKey, string AttachmentKey) SeedSampleLibrary(VaultDatabase db)
    {
        using var itemDoc = JsonDocument.Parse("""{"title":"Attention Is All You Need","kind":"conferencePaper","year":2017,"venue":"NeurIPS"}""");
        var itemObj = db.CreateItem(itemDoc.RootElement);
        var itemKey = itemObj.GetType().GetProperty("key")!.GetValue(itemObj)!.ToString()!;

        var pdfPath = Path.Combine(db.VaultRoot, "seed.pdf");
        File.WriteAllBytes(pdfPath, "%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n"u8.ToArray());
        var attKey = db.ImportLocalPdf(itemKey, pdfPath);

        using var annDoc = JsonDocument.Parse(
            $$"""{"attachmentKey":"{{attKey}}","parentItemKey":"{{itemKey}}","annotationType":"highlight","color":"#ffd400","pageIndex":0,"text":"scaled dot-product attention","comment":"core idea","rects":[[10,20,30,40]]}""");
        db.CreateAnnotation(annDoc.RootElement);

        using var noteDoc = JsonDocument.Parse(
            $$"""{"itemKey":"{{itemKey}}","markdown":"# Summary\nTransformer architecture"}""");
        db.SaveNote(noteDoc.RootElement);

        db.SetSyncState("cache_policy", "on_demand");

        // Insert a sample chunk row for VectorMatrix / HybridSearchEngine read checks.
        lock (db.SyncRoot)
        {
            var vecBytes = new byte[4 * sizeof(float)];
            Buffer.BlockCopy(new float[] { 0.5f, 0.5f, 0.5f, 0.5f }, 0, vecBytes, 0, vecBytes.Length);
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = @"
INSERT INTO chunks (chunk_id, item_key, attachment_key, attachment_sha256, page_num, chunk_index, text_content, embedding)
VALUES ('c1', $ik, $ak, 'deadbeef', 1, 0, 'scaled dot product attention transformer', $emb)";
            cmd.Parameters.AddWithValue("$ik", itemKey);
            cmd.Parameters.AddWithValue("$ak", attKey);
            cmd.Parameters.AddWithValue("$emb", vecBytes);
            cmd.ExecuteNonQuery();

            using var fts = db.Connection.CreateCommand();
            fts.CommandText = @"
INSERT INTO fts_chunks (rowid, chunk_id, item_key, text_segmented)
VALUES (last_insert_rowid(), 'c1', $ik, 'scaled dot product attention transformer')";
            fts.Parameters.AddWithValue("$ik", itemKey);
            fts.ExecuteNonQuery();
        }

        return (itemKey, attKey);
    }

    [Fact]
    public void Regression_VaultDatabase_UsesDefaultCacheMode_WalMode_AndReadOnlyQueryConnections()
    {
        using var db = new VaultDatabase(_tempRoot);

        // Regression check: must NOT revert to SqliteCacheMode.Shared.
        var writeCs = new SqliteConnectionStringBuilder(db.Connection.ConnectionString);
        Assert.Equal(SqliteCacheMode.Default, writeCs.Cache);
        Assert.NotEqual(SqliteCacheMode.Shared, writeCs.Cache);

        // Verify WAL journal mode is active.
        lock (db.SyncRoot)
        {
            using var cmd = db.Connection.CreateCommand();
            cmd.CommandText = "PRAGMA journal_mode;";
            var mode = cmd.ExecuteScalar()?.ToString();
            Assert.Equal("wal", mode, ignoreCase: true);
        }

        // Verify read-only connection settings.
        using var readConn = db.OpenReadConnection();
        var readCs = new SqliteConnectionStringBuilder(readConn.ConnectionString);
        Assert.Equal(SqliteOpenMode.ReadOnly, readCs.Mode);
        Assert.Equal(SqliteCacheMode.Default, readCs.Cache);

        using (var pragmaCmd = readConn.CreateCommand())
        {
            pragmaCmd.CommandText = "PRAGMA query_only;";
            Assert.Equal(1L, Convert.ToInt64(pragmaCmd.ExecuteScalar()));
        }

        // Attempting a write on a read-only connection must fail.
        Assert.Throws<SqliteException>(() =>
        {
            using var writeCmd = readConn.CreateCommand();
            writeCmd.CommandText = "INSERT INTO sync_state (key, value, updated_at) VALUES ('bad', 'write', 1);";
            writeCmd.ExecuteNonQuery();
        });
    }

    [Fact]
    public async Task ConcurrentIntegration_ReadsFinishWithoutWaitingForWriteLockOnSyncRoot()
    {
        using var db = new VaultDatabase(_tempRoot);
        var (itemKey, attKey) = SeedSampleLibrary(db);

        using var writerEntered = new ManualResetEventSlim(false);
        using var releaseWriter = new ManualResetEventSlim(false);

        // Hold an active write transaction on VaultDatabase.SyncRoot (simulating LibraryIndexer / PostgresSyncClient).
        var writerTask = Task.Factory.StartNew(() =>
        {
            lock (db.SyncRoot)
            {
                using var tx = db.Connection.BeginTransaction();
                using (var cmd = db.Connection.CreateCommand())
                {
                    cmd.Transaction = tx;
                    cmd.CommandText = @"
INSERT INTO sync_state (key, value, updated_at) VALUES ('in_flight_write', '1', $t)
ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at";
                    cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                    cmd.ExecuteNonQuery();
                }

                writerEntered.Set();
                // Hold the write transaction + SyncRoot open until all readers finish.
                releaseWriter.Wait(TimeSpan.FromSeconds(10));
                tx.Commit();
            }
        }, TaskCreationOptions.LongRunning);

        Assert.True(writerEntered.Wait(TimeSpan.FromSeconds(5)), "Writer failed to acquire SyncRoot.");

        try
        {
            var readTask = Task.Run(() =>
            {
                var sw = Stopwatch.StartNew();

                var snapshot = db.GetLibrarySnapshot();
                Assert.NotNull(snapshot);

                var annotations = db.ListAnnotations(attKey);
                Assert.Single(annotations);

                var relPath = db.GetAttachmentRelPath(attKey);
                Assert.False(string.IsNullOrEmpty(relPath));

                var blobInfo = db.GetAttachmentBlobInfo(attKey);
                Assert.Equal(relPath, blobInfo.relPath);

                var syncState = db.GetSyncState("cache_policy");
                Assert.Equal("on_demand", syncState);

                var fts = db.SearchFts("Attention");
                Assert.NotNull(fts);

                var primaryAtt = db.GetPrimaryAttachmentKey(itemKey);
                Assert.Equal(attKey, primaryAtt);

                var searchRes = HybridSearchEngine.Search(db, new SearchRequest("Attention", Mode: "lexical"), null, null);
                Assert.NotEmpty(searchRes.results);

                var matrix = VectorMatrix.Load(db, dimension: 4);
                Assert.Equal(1, matrix.RowCount);

                var stats = LibraryIndexer.GetStats(db, isIndexing: true);
                Assert.Equal(1, stats.totalChunks);
                Assert.True(LibraryIndexer.HasChunks(db));

                var dataVersion = db.GetDataVersion();
                Assert.True(dataVersion >= 0);

                sw.Stop();
                return sw.Elapsed;
            });

            // All reads MUST complete promptly while SyncRoot is still held by the writer.
            var completed = await Task.WhenAny(readTask, Task.Delay(TimeSpan.FromSeconds(3)));
            Assert.Same(readTask, completed);

            var elapsed = await readTask;
            _output.WriteLine($"All 12 read paths completed concurrently under active write lock in {elapsed.TotalMilliseconds:F2} ms.");
            Assert.True(elapsed < TimeSpan.FromSeconds(2), $"Reads took too long ({elapsed.TotalMilliseconds:F1} ms) while write lock was held.");
        }
        finally
        {
            releaseWriter.Set();
            await writerTask;
        }
    }
}
