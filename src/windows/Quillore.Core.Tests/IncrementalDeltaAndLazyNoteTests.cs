using System.Diagnostics;
using System.Text.Json;
using Quillore.Windows.Core;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

public sealed class IncrementalDeltaAndLazyNoteTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly ITestOutputHelper _output;

    public IncrementalDeltaAndLazyNoteTests(ITestOutputHelper output)
    {
        _output = output;
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-delta-test-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Fact]
    public void SnapshotOmitsFullNoteMarkdownAndGetNoteReturnsFullBody()
    {
        using var db = new VaultDatabase(_tempRoot);

        const string expectedAbstract = "A concise academic abstract verifying single-field serialization without duplicate abstractText payloads.";
        using var itemDoc = JsonDocument.Parse(JsonSerializer.Serialize(new
        {
            title = "Lazy Note Paper",
            kind = "journalArticle",
            year = 2025,
            venue = "ICML",
            @abstract = expectedAbstract,
        }));
        var created = db.CreateItem(itemDoc.RootElement);
        var createdJson = JsonSerializer.SerializeToElement(created);
        var itemKey = createdJson.GetProperty("itemKey").GetString()!;
        Assert.True(createdJson.TryGetProperty("delta", out var createDelta));
        Assert.Equal(1, createDelta.GetProperty("upsertItems").GetArrayLength());

        var longMarkdown = "# Literature Review\n\n" + string.Join("\n\n", Enumerable.Range(0, 40)
            .Select(i => $"Section {i}: **Key finding** with [citation](https://example.com/{i}) and details."));

        using var noteDoc = JsonDocument.Parse(JsonSerializer.Serialize(new
        {
            itemKey,
            markdown = longMarkdown,
        }));
        var saved = db.SaveNote(noteDoc.RootElement);
        var savedJson = JsonSerializer.SerializeToElement(saved);
        var noteKey = savedJson.GetProperty("noteKey").GetString()!;
        Assert.Equal(longMarkdown, savedJson.GetProperty("markdown").GetString());
        Assert.True(savedJson.TryGetProperty("delta", out var saveDelta));
        Assert.Equal(1, saveDelta.GetProperty("upsertItems").GetArrayLength());

        // Snapshot should omit abstractText, keep abstract, omit full markdown, and include 200-char preview.
        var snapshotJson = JsonSerializer.SerializeToElement(db.GetLibrarySnapshot());
        var snapItem = snapshotJson.GetProperty("items")[0];
        Assert.False(snapItem.TryGetProperty("abstractText", out _), "Snapshot items must omit duplicate abstractText");
        Assert.Equal(expectedAbstract, snapItem.GetProperty("abstract").GetString());
        var snapNote = snapItem.GetProperty("notes")[0];
        Assert.Equal(noteKey, snapNote.GetProperty("key").GetString());
        Assert.False(snapNote.TryGetProperty("markdown", out _), "Snapshot notes must omit full markdown body");
        var preview = snapNote.GetProperty("preview").GetString()!;
        Assert.False(string.IsNullOrWhiteSpace(preview));
        Assert.True(preview.Length <= 201);
        Assert.EndsWith("…", preview);
        Assert.Contains("Literature Review", preview);
        Assert.DoesNotContain("**", preview);

        // Single-item delta should match snapshot item shape and also omit abstractText and markdown.
        var deltaItem = JsonSerializer.SerializeToElement(db.GetLibraryItem(itemKey)!);
        Assert.False(deltaItem.TryGetProperty("abstractText", out _), "Delta items must omit duplicate abstractText");
        Assert.Equal(expectedAbstract, deltaItem.GetProperty("abstract").GetString());
        var deltaNote = deltaItem.GetProperty("notes")[0];
        Assert.False(deltaNote.TryGetProperty("markdown", out _));
        Assert.Equal(preview, deltaNote.GetProperty("preview").GetString());

        // notes.get returns full markdown without data loss.
        var fetched = db.GetNote(noteKey);
        Assert.NotNull(fetched);
        var fetchedJson = JsonSerializer.SerializeToElement(fetched!);
        Assert.Equal(noteKey, fetchedJson.GetProperty("key").GetString());
        Assert.Equal(itemKey, fetchedJson.GetProperty("itemKey").GetString());
        Assert.Equal(longMarkdown, fetchedJson.GetProperty("markdown").GetString());
        Assert.Equal(preview, fetchedJson.GetProperty("preview").GetString());
    }

    [Fact]
    public void Benchmark_2000ItemsWithMultiKbNotes_DeltaLatencyAndSnapshotPayloadSize()
    {
        const int itemCount = 2000;
        using var db = new VaultDatabase(_tempRoot);

        // Bulk-insert 2,000 items with attachments, annotations, tags, and ~4 KB notes each (~8 MB raw markdown).
        var noteBody = "# Deep Reading Notes\n\n" + string.Join("\n\n", Enumerable.Range(0, 35)
            .Select(i => $"Paragraph {i}: Evaluating incremental delta synchronization and lazy note loading across large academic libraries with multi-kilobyte markdown bodies."));
        var abstractText = "We study incremental library synchronization and bounded SQLite note prefix reads for large academic reference vaults, demonstrating substantial reductions in snapshot JSON payload size, overflow-page I/O, and serialization latency without sacrificing lossless lazy note editing or search accuracy.";
        var now = VaultDatabase.NowMs();
        var itemKeys = new List<string>(itemCount);

        lock (db.SyncRoot)
        {
            using var tx = db.Connection.BeginTransaction();
            using var itemCmd = db.Connection.CreateCommand();
            itemCmd.Transaction = tx;
            itemCmd.CommandText = @"
INSERT INTO items (zotero_key, item_type, title, creators_json, year, venue, abstract, folder_rel_path, raw_zotero_json, version, sync_state, created_at, updated_at)
VALUES ($k, 'conferencePaper', $ti, '[{""firstName"":""Ada"",""lastName"":""Lovelace""}]', $yr, 'NeurIPS', $ab, $fp, '{}', 0, 'synced', $t, $t)";
            var pItemKey = itemCmd.Parameters.Add("$k", Microsoft.Data.Sqlite.SqliteType.Text);
            var pTitle = itemCmd.Parameters.Add("$ti", Microsoft.Data.Sqlite.SqliteType.Text);
            var pYear = itemCmd.Parameters.Add("$yr", Microsoft.Data.Sqlite.SqliteType.Integer);
            var pAbstract = itemCmd.Parameters.Add("$ab", Microsoft.Data.Sqlite.SqliteType.Text);
            var pFolder = itemCmd.Parameters.Add("$fp", Microsoft.Data.Sqlite.SqliteType.Text);
            var pTime = itemCmd.Parameters.Add("$t", Microsoft.Data.Sqlite.SqliteType.Integer);
            pAbstract.Value = abstractText;
            pTime.Value = now;

            using var noteCmd = db.Connection.CreateCommand();
            noteCmd.Transaction = tx;
            noteCmd.CommandText = @"
INSERT INTO notes (zotero_key, parent_item_key, title, markdown, version, sync_state, updated_at)
VALUES ($nk, $pk, 'Deep Reading Notes', $md, 0, 'synced', $t)";
            var pNoteKey = noteCmd.Parameters.Add("$nk", Microsoft.Data.Sqlite.SqliteType.Text);
            var pParentKey = noteCmd.Parameters.Add("$pk", Microsoft.Data.Sqlite.SqliteType.Text);
            var pMarkdown = noteCmd.Parameters.Add("$md", Microsoft.Data.Sqlite.SqliteType.Text);
            var pNoteTime = noteCmd.Parameters.Add("$t", Microsoft.Data.Sqlite.SqliteType.Integer);
            pMarkdown.Value = noteBody;
            pNoteTime.Value = now;

            using var attCmd = db.Connection.CreateCommand();
            attCmd.Transaction = tx;
            attCmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($ak, $pk, 'paper.pdf', 'application/pdf', $rp, 'local', 'imported_file', 0, 'synced', $t)";
            var pAttKey = attCmd.Parameters.Add("$ak", Microsoft.Data.Sqlite.SqliteType.Text);
            var pAttParent = attCmd.Parameters.Add("$pk", Microsoft.Data.Sqlite.SqliteType.Text);
            var pRelPath = attCmd.Parameters.Add("$rp", Microsoft.Data.Sqlite.SqliteType.Text);
            var pAttTime = attCmd.Parameters.Add("$t", Microsoft.Data.Sqlite.SqliteType.Integer);
            pAttTime.Value = now;

            for (int i = 0; i < itemCount; i++)
            {
                var k = $"ITM{i:D5}";
                itemKeys.Add(k);
                pItemKey.Value = k;
                pTitle.Value = $"Paper {i}: Scalable Literature Indexing";
                pYear.Value = 2015 + (i % 12);
                pFolder.Value = $"library/{k}";
                itemCmd.ExecuteNonQuery();

                pNoteKey.Value = $"NOT{i:D5}";
                pParentKey.Value = k;
                noteCmd.ExecuteNonQuery();

                pAttKey.Value = $"ATT{i:D5}";
                pAttParent.Value = k;
                pRelPath.Value = $"library/{k}/paper.pdf";
                attCmd.ExecuteNonQuery();
            }

            tx.Commit();
        }

        // Warm up once.
        _ = db.GetLibraryItem(itemKeys[0]);

        // Measure full snapshot + JSON serialization.
        var swSnap = Stopwatch.StartNew();
        var snapshot = db.GetLibrarySnapshot();
        var snapshotBytes = JsonSerializer.SerializeToUtf8Bytes(snapshot);
        swSnap.Stop();

        // Compare against raw markdown size that was excluded from snapshot.
        long excludedMarkdownBytes = (long)itemCount * System.Text.Encoding.UTF8.GetByteCount(noteBody);
        double payloadReductionPct = 100.0 * excludedMarkdownBytes / (snapshotBytes.Length + excludedMarkdownBytes);

        // Measure 20 single-item delta reads + JSON serialization.
        var deltaLatenciesMs = new List<double>();
        int singleDeltaBytes = 0;
        for (int i = 0; i < 20; i++)
        {
            var targetKey = itemKeys[(i * 97) % itemCount];
            var swDelta = Stopwatch.StartNew();
            var delta = db.BuildItemUpsertDelta(targetKey);
            var bytes = JsonSerializer.SerializeToUtf8Bytes(delta);
            swDelta.Stop();
            deltaLatenciesMs.Add(swDelta.Elapsed.TotalMilliseconds);
            singleDeltaBytes = bytes.Length;
        }
        deltaLatenciesMs.Sort();
        var medianDeltaMs = deltaLatenciesMs[deltaLatenciesMs.Count / 2];

        _output.WriteLine($"2,000-item vault benchmark:");
        _output.WriteLine($"  Snapshot JSON size (lazy notes): {snapshotBytes.Length / 1024.0:F1} KB (excluded markdown: {excludedMarkdownBytes / 1024.0:F1} KB, reduction: {payloadReductionPct:F1}%)");
        _output.WriteLine($"  Full snapshot + serialize time : {swSnap.Elapsed.TotalMilliseconds:F2} ms");
        _output.WriteLine($"  Single-item delta JSON size    : {singleDeltaBytes} bytes");
        _output.WriteLine($"  Single-item delta median time  : {medianDeltaMs:F2} ms");

        // Lazy notes exclude multi-KB note bodies -> huge payload savings (>75%).
        Assert.True(payloadReductionPct > 75.0, $"Expected >75% payload reduction, got {payloadReductionPct:F1}%");
        // Single-item delta should be orders of magnitude smaller and faster than full snapshot.
        Assert.True(singleDeltaBytes < 2048, $"Expected single-item delta < 2 KB, got {singleDeltaBytes} bytes");
        Assert.True(medianDeltaMs < swSnap.Elapsed.TotalMilliseconds,
            $"Expected single-item delta ({medianDeltaMs:F2} ms) to be faster than full snapshot ({swSnap.Elapsed.TotalMilliseconds:F2} ms)");
    }
}
