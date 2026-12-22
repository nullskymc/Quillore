using System.Diagnostics;
using Quillore.Windows.Core;
using Xunit;
using Xunit.Abstractions;

namespace Quillore.Core.Tests;

public sealed class BoundedFileStreamTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly ITestOutputHelper _output;

    public BoundedFileStreamTests(ITestOutputHelper output)
    {
        _output = output;
        _tempRoot = Path.Combine(Path.GetTempPath(), "quillore-stream-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    private string CreatePatternFile(string name, int sizeBytes)
    {
        var path = Path.Combine(_tempRoot, name);
        var buf = new byte[Math.Min(sizeBytes, 64 * 1024)];
        using var fs = File.Create(path);
        int written = 0;
        while (written < sizeBytes)
        {
            int chunk = Math.Min(buf.Length, sizeBytes - written);
            for (int i = 0; i < chunk; i++)
            {
                buf[i] = (byte)((written + i) % 251);
            }
            fs.Write(buf, 0, chunk);
            written += chunk;
        }
        return path;
    }

    [Fact]
    public void PrepareFileResponse_FullGet_StreamsExactBytesAndHeaders()
    {
        var path = CreatePatternFile("sample.pdf", 4096);
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        using var resp = AssetRangeResponse.PrepareFileResponse(path, "GET", null, "application/pdf", origin);

        Assert.Equal(200, resp.StatusCode);
        Assert.Equal("OK", resp.ReasonPhrase);
        Assert.Equal(4096, resp.ContentLength);
        Assert.Contains("Access-Control-Expose-Headers: Accept-Ranges, Content-Length, Content-Range", resp.Headers);
        Assert.Contains("Content-Type: application/pdf", resp.Headers);
        Assert.Contains("Accept-Ranges: bytes", resp.Headers);
        Assert.Contains("Content-Length: 4096", resp.Headers);
        Assert.DoesNotContain("Content-Range:", resp.Headers);
        Assert.NotNull(resp.Stream);
        Assert.IsType<BoundedFileStream>(resp.Stream);

        using var ms = new MemoryStream();
        resp.Stream!.CopyTo(ms);
        Assert.Equal(File.ReadAllBytes(path), ms.ToArray());
    }

    [Fact]
    public void PrepareFileResponse_RangeGet_StreamsExactSliceAndSupportsSeek()
    {
        var path = CreatePatternFile("range.pdf", 10_000);
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        using var resp = AssetRangeResponse.PrepareFileResponse(path, "GET", "bytes=1000-2499", "application/pdf", origin);

        Assert.Equal(206, resp.StatusCode);
        Assert.Equal("Partial Content", resp.ReasonPhrase);
        Assert.Equal(1500, resp.ContentLength);
        Assert.Contains("Access-Control-Expose-Headers: Accept-Ranges, Content-Length, Content-Range", resp.Headers);
        Assert.Contains("Content-Length: 1500", resp.Headers);
        Assert.Contains("Content-Range: bytes 1000-2499/10000", resp.Headers);
        Assert.NotNull(resp.Stream);
        Assert.Equal(1500, resp.Stream!.Length);

        var expected = File.ReadAllBytes(path).AsSpan(1000, 1500).ToArray();
        var actual = new byte[1500];
        int totalRead = 0;
        while (totalRead < actual.Length)
        {
            int n = resp.Stream.Read(actual, totalRead, Math.Min(256, actual.Length - totalRead));
            if (n == 0) break;
            totalRead += n;
        }
        Assert.Equal(1500, totalRead);
        Assert.Equal(0, resp.Stream.Read(new byte[16], 0, 16));
        Assert.Equal(expected, actual);

        // Verify Seek works relative to bounded slice.
        resp.Stream.Seek(500, SeekOrigin.Begin);
        Assert.Equal(500, resp.Stream.Position);
        var tail = new byte[10];
        Assert.Equal(10, resp.Stream.Read(tail, 0, 10));
        Assert.Equal(expected.AsSpan(500, 10).ToArray(), tail);
    }

    [Fact]
    public void PrepareFileResponse_OpenEndedAndSuffixRanges_Work()
    {
        var path = CreatePatternFile("open.pdf", 500);
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        using (var resp = AssetRangeResponse.PrepareFileResponse(path, "GET", "bytes=400-", "application/pdf", origin))
        {
            Assert.Equal(206, resp.StatusCode);
            Assert.Equal(100, resp.ContentLength);
            Assert.Contains("Content-Range: bytes 400-499/500", resp.Headers);
        }

        using (var resp = AssetRangeResponse.PrepareFileResponse(path, "GET", "bytes=-50", "application/pdf", origin))
        {
            Assert.Equal(206, resp.StatusCode);
            Assert.Equal(50, resp.ContentLength);
            Assert.Contains("Content-Range: bytes 450-499/500", resp.Headers);
        }
    }

    [Fact]
    public void PrepareFileResponse_InvalidRange_Returns416()
    {
        var path = CreatePatternFile("small.pdf", 256);
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        using var resp = AssetRangeResponse.PrepareFileResponse(path, "GET", "bytes=300-400", "application/pdf", origin);
        Assert.Equal(416, resp.StatusCode);
        Assert.Equal("Range Not Satisfiable", resp.ReasonPhrase);
        Assert.Contains("Access-Control-Expose-Headers: Accept-Ranges, Content-Length, Content-Range", resp.Headers);
        Assert.Contains("Content-Range: bytes */256", resp.Headers);
        Assert.Null(resp.Stream);
    }

    [Fact]
    public void PrepareFileResponse_HeadRequest_DoesNotOpenFileBody()
    {
        var path = CreatePatternFile("head.pdf", 2048);
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        using var resp = AssetRangeResponse.PrepareFileResponse(path, "HEAD", null, "application/pdf", origin);
        Assert.Equal(200, resp.StatusCode);
        Assert.Equal(2048, resp.ContentLength);
        Assert.Contains("Access-Control-Expose-Headers: Accept-Ranges, Content-Length, Content-Range", resp.Headers);
        Assert.Contains("Content-Length: 2048", resp.Headers);
        Assert.Null(resp.Stream);

        using var rangeHead = AssetRangeResponse.PrepareFileResponse(path, "HEAD", "bytes=0-1023", "application/pdf", origin);
        Assert.Equal(206, rangeHead.StatusCode);
        Assert.Equal(1024, rangeHead.ContentLength);
        Assert.Contains("Access-Control-Expose-Headers: Accept-Ranges, Content-Length, Content-Range", rangeHead.Headers);
        Assert.Contains("Content-Range: bytes 0-1023/2048", rangeHead.Headers);
        Assert.Null(rangeHead.Stream);
    }

    [Fact]
    public void PrepareFileResponse_MissingAndEmptyFiles_HandledCleanly()
    {
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";
        using var missing = AssetRangeResponse.PrepareFileResponse(Path.Combine(_tempRoot, "nope.pdf"), "GET", null, "application/pdf", origin);
        Assert.Equal(404, missing.StatusCode);
        Assert.Null(missing.Stream);

        var emptyPath = Path.Combine(_tempRoot, "empty.pdf");
        File.WriteAllBytes(emptyPath, Array.Empty<byte>());
        using var empty = AssetRangeResponse.PrepareFileResponse(emptyPath, "GET", null, "application/pdf", origin);
        Assert.Equal(200, empty.StatusCode);
        Assert.Equal(0, empty.ContentLength);
        Assert.Null(empty.Stream);
    }

    [Fact]
    public void BoundedFileStream_50MbRange_UsesConstantMemoryOverhead()
    {
        const int fileSize = 50 * 1024 * 1024;
        var path = CreatePatternFile("large50mb.pdf", fileSize);
        var origin = "Access-Control-Allow-Origin: https://quillore.local\r\n";

        // Warm up JIT
        using (var warm = AssetRangeResponse.PrepareFileResponse(path, "GET", "bytes=0-65535", "application/pdf", origin))
        {
            var b = new byte[65536];
            _ = warm.Stream!.Read(b, 0, b.Length);
        }

        long beforeAlloc = GC.GetAllocatedBytesForCurrentThread();
        using var resp = AssetRangeResponse.PrepareFileResponse(path, "GET", $"bytes=0-{fileSize - 1}", "application/pdf", origin);
        Assert.Equal(206, resp.StatusCode);
        Assert.NotNull(resp.Stream);

        var chunk = new byte[64 * 1024];
        long totalRead = 0;
        int n;
        while ((n = resp.Stream!.Read(chunk, 0, chunk.Length)) > 0)
        {
            totalRead += n;
        }
        long afterAlloc = GC.GetAllocatedBytesForCurrentThread();
        long allocatedBytes = afterAlloc - beforeAlloc;

        Assert.Equal(fileSize, totalRead);
        _output.WriteLine($"Streamed 50 MB via BoundedFileStream with {allocatedBytes:N0} bytes allocated (vs 52,428,800 bytes for full-range byte[]).");
        Assert.True(allocatedBytes < 2 * 1024 * 1024, $"Expected constant memory (< 2 MB), got {allocatedBytes:N0} bytes.");
    }
}
