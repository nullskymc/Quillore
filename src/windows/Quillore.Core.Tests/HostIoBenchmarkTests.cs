using System.Diagnostics;
using System.Text.Json;
using Quillore.Windows.Core;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

/// <summary>
/// Compares UI-thread block time and p95 read latency before (shared lock + synchronous UI read + full byte[] range buffer)
/// vs. after (background offload + WAL read-only connection + BoundedFileStream) during simulated indexing writes and 50 MB PDF range reads.
/// </summary>
public sealed class HostIoBenchmarkTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly ITestOutputHelper _output;

    public HostIoBenchmarkTests(ITestOutputHelper output)
    {
        _output = output;
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-bench-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private static double Percentile(List<double> values, double p)
    {
        var sorted = values.OrderBy(v => v).ToList();
        int idx = Math.Clamp((int)Math.Ceiling(p * sorted.Count) - 1, 0, sorted.Count - 1);
        return sorted[idx];
    }

    [Fact]
    public async Task Benchmark_BeforeVsAfter_ConcurrentIndexingAnd50MbPdfRangeReads()
    {
        const int pdfSize = 50 * 1024 * 1024; // 50 MB PDF
        const int rangeSize = 8 * 1024 * 1024; // 8 MB range request
        const int iterations = 12;

        using var db = new VaultDatabase(_tempRoot);

        // Seed 50 items so GetLibrarySnapshot does real multi-table scans.
        string? attKey = null;
        string pdfFullPath = "";
        for (int i = 0; i < 50; i++)
        {
            using var doc = JsonDocument.Parse(
                $$"""{"title":"Paper {{i}} on Neural Scaling","kind":"journalArticle","year":{{2020 + (i % 6)}},"venue":"ICML"}""");
            var item = db.CreateItem(doc.RootElement);
            var itemKey = item.GetType().GetProperty("key")!.GetValue(item)!.ToString()!;
            if (i == 0)
            {
                var relPath = $"library/{itemKey}/large50mb.pdf";
                pdfFullPath = db.ResolveSafePath(relPath);
                Directory.CreateDirectory(Path.GetDirectoryName(pdfFullPath)!);
                using (var fs = File.Create(pdfFullPath))
                {
                    fs.SetLength(pdfSize);
                    fs.Position = 0;
                    fs.Write("%PDF-1.7\n"u8);
                }

                attKey = VaultDatabase.NewZoteroKey();
                lock (db.SyncRoot)
                {
                    using var cmd = db.Connection.CreateCommand();
                    cmd.CommandText = @"
INSERT INTO attachments (zotero_key, parent_item_key, filename, content_type, rel_path, sha256, size_bytes, local_state, zotero_link_mode, version, sync_state, updated_at)
VALUES ($k, $pk, 'large50mb.pdf', 'application/pdf', $rp, 'abc', $sz, 'local', 'imported_file', 0, 'synced', $t)";
                    cmd.Parameters.AddWithValue("$k", attKey);
                    cmd.Parameters.AddWithValue("$pk", itemKey);
                    cmd.Parameters.AddWithValue("$rp", relPath);
                    cmd.Parameters.AddWithValue("$sz", pdfSize);
                    cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                    cmd.ExecuteNonQuery();
                }
            }
        }

        Assert.NotNull(attKey);

        // Simulated background indexer repeatedly holding SyncRoot across 60 ms write transactions.
        using var stopWriter = new CancellationTokenSource();
        var writerTask = Task.Factory.StartNew(() =>
        {
            int seq = 0;
            while (!stopWriter.IsCancellationRequested)
            {
                lock (db.SyncRoot)
                {
                    using var tx = db.Connection.BeginTransaction();
                    using var cmd = db.Connection.CreateCommand();
                    cmd.Transaction = tx;
                    cmd.CommandText = @"
INSERT INTO sync_state (key, value, updated_at) VALUES ('bench_index_seq', $v, $t)
ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at";
                    cmd.Parameters.AddWithValue("$v", (++seq).ToString());
                    cmd.Parameters.AddWithValue("$t", VaultDatabase.NowMs());
                    cmd.ExecuteNonQuery();
                    Thread.Sleep(60);
                    tx.Commit();
                }
                Thread.Sleep(5);
            }
        }, TaskCreationOptions.LongRunning);

        // Give writer a head start to enter its write loop.
        await Task.Delay(30);

        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        try
        {
            // BEFORE (legacy): synchronous on UI thread, waiting on db.SyncRoot, allocating byte[rangeSize] + ReadExactly.
            var beforeUiBlockMs = new List<double>(iterations);
            var beforeReadLatencyMs = new List<double>(iterations);
            long beforePeakAlloc = 0;

            for (int i = 0; i < iterations; i++)
            {
                long offset = (long)(i % 4) * rangeSize;
                long allocStart = GC.GetAllocatedBytesForCurrentThread();
                var sw = Stopwatch.StartNew();

                // Legacy read path blocked on SyncRoot
                string? rel;
                lock (db.SyncRoot)
                {
                    using var cmd = db.Connection.CreateCommand();
                    cmd.CommandText = "SELECT rel_path FROM attachments WHERE zotero_key = $k";
                    cmd.Parameters.AddWithValue("$k", attKey!);
                    rel = cmd.ExecuteScalar() as string;
                }
                var full = db.ResolveSafePath(rel!);
                var buf = new byte[rangeSize];
                using (var fs = File.OpenRead(full))
                {
                    fs.Position = offset;
                    fs.ReadExactly(buf);
                }

                sw.Stop();
                long allocDelta = GC.GetAllocatedBytesForCurrentThread() - allocStart;
                beforePeakAlloc = Math.Max(beforePeakAlloc, allocDelta);
                beforeUiBlockMs.Add(sw.Elapsed.TotalMilliseconds);
                beforeReadLatencyMs.Add(sw.Elapsed.TotalMilliseconds);
            }

            // AFTER (new): UI thread only schedules Task.Run + returns immediately; background uses WAL read-only + BoundedFileStream.
            var afterUiBlockMs = new List<double>(iterations);
            var afterReadLatencyMs = new List<double>(iterations);
            long afterPeakAlloc = 0;

            for (int i = 0; i < iterations; i++)
            {
                long offset = (long)(i % 4) * rangeSize;
                string rangeHeader = $"bytes={offset}-{offset + rangeSize - 1}";

                var uiSw = Stopwatch.StartNew();
                var e2eSw = Stopwatch.StartNew();

                var bgTask = Task.Run(() =>
                {
                    long allocStart = GC.GetAllocatedBytesForCurrentThread();
                    var rel = db.GetAttachmentRelPath(attKey!);
                    var full = db.ResolveSafePath(rel!);
                    using var plan = AssetRangeResponse.PrepareFileResponse(full, "GET", rangeHeader, "application/pdf", origin);
                    long allocDelta = GC.GetAllocatedBytesForCurrentThread() - allocStart;
                    return (plan.StatusCode, plan.ContentLength, allocDelta);
                });

                // UI thread is unblocked immediately after scheduling background task (deferral returned).
                uiSw.Stop();
                afterUiBlockMs.Add(uiSw.Elapsed.TotalMilliseconds);

                var (status, len, allocDelta) = await bgTask;
                e2eSw.Stop();

                Assert.Equal(206, status);
                Assert.Equal(rangeSize, len);
                afterPeakAlloc = Math.Max(afterPeakAlloc, allocDelta);
                afterReadLatencyMs.Add(e2eSw.Elapsed.TotalMilliseconds);
            }

            double beforeUiP95 = Percentile(beforeUiBlockMs, 0.95);
            double afterUiP95 = Percentile(afterUiBlockMs, 0.95);
            double beforeLatencyP95 = Percentile(beforeReadLatencyMs, 0.95);
            double afterLatencyP95 = Percentile(afterReadLatencyMs, 0.95);

            _output.WriteLine("=== Host I/O Benchmark (50 MB PDF, 8 MB Range, 60 ms Concurrent Indexer Writes) ===");
            _output.WriteLine($"BEFORE: UI-thread block p95 = {beforeUiP95:F2} ms | E2E read latency p95 = {beforeLatencyP95:F2} ms | Peak alloc/req = {beforePeakAlloc:N0} B");
            _output.WriteLine($"AFTER : UI-thread block p95 = {afterUiP95:F2} ms | E2E read latency p95 = {afterLatencyP95:F2} ms | Peak alloc/req = {afterPeakAlloc:N0} B");

            // After must dramatically beat Before on UI-thread block time, p95 latency, and memory allocation.
            Assert.True(afterUiP95 < beforeUiP95, $"Expected lower UI-thread block p95: after={afterUiP95:F2}ms vs before={beforeUiP95:F2}ms");
            Assert.True(afterUiP95 < 5.0, $"UI-thread block p95 should be near zero (< 5 ms), got {afterUiP95:F2} ms.");
            Assert.True(afterLatencyP95 < beforeLatencyP95, $"Expected lower p95 read latency: after={afterLatencyP95:F2}ms vs before={beforeLatencyP95:F2}ms");
            Assert.True(afterPeakAlloc < 512 * 1024, $"Expected constant memory (< 512 KB) for BoundedFileStream setup, got {afterPeakAlloc:N0} B.");
        }
        finally
        {
            stopWriter.Cancel();
            await writerTask;
        }
    }
}
