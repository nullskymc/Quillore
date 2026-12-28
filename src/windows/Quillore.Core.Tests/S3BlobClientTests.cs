using System.Net;
using System.Text;
using Quillore.Windows.Core;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class S3BlobClientTests : IDisposable
{
    private readonly string _tempDir;

    public S3BlobClientTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), "quillore-s3-tests-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempDir, recursive: true); } catch { }
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> _handler;

        public StubHttpMessageHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        {
            _handler = handler;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
            => _handler(request, cancellationToken);
    }

    [Fact]
    public async Task GetFromLocalAsync_NormalizesLocalRootWithRelativeSegments()
    {
        var nestedDir = Path.Combine(_tempDir, "nested");
        var blobsDir = Path.Combine(_tempDir, "blobs");
        Directory.CreateDirectory(nestedDir);
        Directory.CreateDirectory(blobsDir);
        var filePath = Path.Combine(blobsDir, "paper.pdf");
        await File.WriteAllBytesAsync(filePath, Encoding.UTF8.GetBytes("hello-blob"));

        // Unnormalized localRoot containing ".." that resolves to blobsDir.
        var unnormalizedRoot = Path.Combine(nestedDir, "..", "blobs");
        var client = new S3BlobClient();

        var data = await client.GetFromLocalAsync(unnormalizedRoot, "paper.pdf");
        Assert.Equal("hello-blob", Encoding.UTF8.GetString(data));
    }

    [Theory]
    [InlineData("../outside.pdf")]
    [InlineData("sub/../../outside.pdf")]
    [InlineData("..")]
    [InlineData(@"sub\file.pdf")]
    [InlineData(@"..\outside.pdf")]
    public async Task GetFromLocalAsync_RejectsTraversalAndBackslashes(string badKey)
    {
        var client = new S3BlobClient();
        await Assert.ThrowsAsync<ArgumentException>(() => client.GetFromLocalAsync(_tempDir, badKey));
    }

    [Theory]
    [InlineData("http://s3.example.com")]
    [InlineData("http://r2.cloudflarestorage.com")]
    [InlineData("http://127.0.0.1.evil.invalid")]
    [InlineData("ftp://s3.example.com")]
    [InlineData("file:///C:/blobs")]
    [InlineData("https://user:pass@s3.example.com")]
    [InlineData("not-a-uri")]
    [InlineData("")]
    public async Task GetObjectAsync_RejectsNonHttpsOrInvalidRemoteEndpoints(string endpoint)
    {
        var requestSent = false;
        using var http = new HttpClient(new StubHttpMessageHandler((_, _) =>
        {
            requestSent = true;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
        }));

        var client = new S3BlobClient(http);
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.GetObjectAsync(endpoint, "us-east-1", "bucket", "blobs/paper.pdf", "ak", "sk"));
        Assert.False(requestSent);
    }

    [Theory]
    [InlineData("../secret.pdf")]
    [InlineData("blobs/../secret.pdf")]
    [InlineData("blobs/..")]
    [InlineData("..")]
    [InlineData(@"blobs\paper.pdf")]
    [InlineData("")]
    [InlineData("   ")]
    public async Task GetObjectAsync_RejectsTraversalSegmentsAndBackslashesInObjectKey(string badKey)
    {
        var requestSent = false;
        using var http = new HttpClient(new StubHttpMessageHandler((_, _) =>
        {
            requestSent = true;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
        }));

        var client = new S3BlobClient(http);
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.GetObjectAsync("https://s3.example.com", "us-east-1", "bucket", badKey, "ak", "sk"));
        Assert.False(requestSent);
    }

    [Theory]
    [InlineData("https://s3.example.com", "blobs/paper..v2.pdf")]
    [InlineData("http://localhost:9000", "blobs/paper.pdf")]
    [InlineData("http://127.0.0.1:9000", "blobs/paper.pdf")]
    public async Task GetObjectAsync_AllowsValidEndpointsAndKeys(string endpoint, string validKey)
    {
        Uri? requestedUri = null;
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            requestedUri = req.RequestUri;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(Encoding.UTF8.GetBytes("s3-bytes")),
            });
        }));

        var client = new S3BlobClient(http);
        var bytes = await client.GetObjectAsync(endpoint, "us-east-1", "my-bucket", validKey, "access", "secret");

        Assert.Equal("s3-bytes", Encoding.UTF8.GetString(bytes));
        Assert.NotNull(requestedUri);
        Assert.Contains("/my-bucket/", requestedUri!.AbsolutePath);
    }

    [Fact]
    public async Task S3Operations_PrependKeyPrefix_AndSetSha256Header()
    {
        var requests = new List<(string Method, string Path, string? MetaSha, string? CopySource)>();
        var localFile = Path.Combine(_tempDir, "doc.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.4\ns3 payload\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            var metaSha = req.Headers.TryGetValues("x-amz-meta-sha256", out var ms) ? ms.FirstOrDefault() : null;
            var copySrc = req.Headers.TryGetValues("x-amz-copy-source", out var cs) ? cs.FirstOrDefault() : null;
            requests.Add((req.Method.Method, req.RequestUri!.AbsolutePath, metaSha, copySrc));

            if (req.Method == HttpMethod.Head)
            {
                var headResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Array.Empty<byte>()),
                };
                headResp.Content.Headers.ContentLength = payload.Length;
                headResp.Headers.TryAddWithoutValidation("ETag", "\"etag-1\"");
                headResp.Headers.TryAddWithoutValidation("x-amz-meta-sha256", sha);
                return Task.FromResult(headResp);
            }

            if (req.Method == HttpMethod.Get)
            {
                var getResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(payload),
                };
                getResp.Headers.TryAddWithoutValidation("ETag", "\"etag-1\"");
                getResp.Headers.TryAddWithoutValidation("x-amz-meta-sha256", sha);
                return Task.FromResult(getResp);
            }

            if (req.Method == HttpMethod.Put)
            {
                var putResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("<CopyObjectResult><ETag>\"etag-2\"</ETag></CopyObjectResult>", Encoding.UTF8, "application/xml"),
                };
                putResp.Headers.TryAddWithoutValidation("ETag", "\"etag-1\"");
                return Task.FromResult(putResp);
            }

            if (req.Method == HttpMethod.Delete)
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new S3BlobClient(http);
        const string prefix = "vault-prod/";

        var putDesc = await client.PutObjectAsync(
            "https://s3.example.com", "us-east-1", "my-bucket", "library/A/doc.pdf",
            localFile, "application/pdf", sha, "ak", "sk", prefix);
        Assert.Equal("etag-1", putDesc.Etag);
        Assert.Equal(sha, putDesc.Sha256);

        var headDesc = await client.HeadObjectAsync(
            "https://s3.example.com", "us-east-1", "my-bucket", "library/A/doc.pdf",
            "ak", "sk", prefix);
        Assert.NotNull(headDesc);
        Assert.Equal(payload.Length, headDesc!.SizeBytes);

        var destPath = Path.Combine(_tempDir, "downloaded.pdf");
        var getDesc = await client.GetObjectToFileAsync(
            "https://s3.example.com", "us-east-1", "my-bucket", "library/A/doc.pdf",
            "ak", "sk", destPath, prefix, expectedSha256: sha);
        Assert.Equal(sha, getDesc.Sha256);
        Assert.Equal(payload, await File.ReadAllBytesAsync(destPath));

        var movedDesc = await client.MoveObjectAsync(
            "https://s3.example.com", "us-east-1", "my-bucket", "library/A/doc.pdf", "library/B/doc2.pdf",
            "ak", "sk", prefix);
        Assert.Equal("library/B/doc2.pdf", movedDesc.ObjectKey);

        await client.DeleteObjectAsync(
            "https://s3.example.com", "us-east-1", "my-bucket", "library/B/doc2.pdf",
            "ak", "sk", prefix);

        Assert.Contains(requests, r => r.Method == "PUT" && r.Path == "/my-bucket/vault-prod/library/A/doc.pdf" && r.MetaSha == sha);
        Assert.Contains(requests, r => r.Method == "HEAD" && r.Path == "/my-bucket/vault-prod/library/A/doc.pdf");
        Assert.Contains(requests, r => r.Method == "GET" && r.Path == "/my-bucket/vault-prod/library/A/doc.pdf");
        Assert.Contains(requests, r => r.Method == "PUT" && r.Path == "/my-bucket/vault-prod/library/B/doc2.pdf" && r.CopySource == "/my-bucket/vault-prod/library/A/doc.pdf");
        Assert.Contains(requests, r => r.Method == "DELETE" && r.Path == "/my-bucket/vault-prod/library/A/doc.pdf");
        Assert.Contains(requests, r => r.Method == "DELETE" && r.Path == "/my-bucket/vault-prod/library/B/doc2.pdf");
    }

    [Fact]
    public async Task LocalBlobBackend_SupportsPutStatGetMoveAndDelete()
    {
        var blobRoot = Path.Combine(_tempDir, "local-blobs");
        var srcFile = Path.Combine(_tempDir, "src.pdf");
        var payload = Encoding.UTF8.GetBytes("local-blob-payload");
        await File.WriteAllBytesAsync(srcFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var client = new S3BlobClient();

        var putDesc = await client.PutToLocalAsync(blobRoot, "library/ITEM1/src.pdf", srcFile, sha);
        Assert.Equal(sha, putDesc.Sha256);

        var statDesc = await client.StatLocalAsync(blobRoot, "library/ITEM1/src.pdf");
        Assert.NotNull(statDesc);
        Assert.Equal(payload.Length, statDesc!.SizeBytes);

        var movedDesc = await client.MoveLocalAsync(blobRoot, "library/ITEM1/src.pdf", "library/ITEM1/renamed.pdf");
        Assert.Equal("library/ITEM1/renamed.pdf", movedDesc.ObjectKey);
        Assert.Null(await client.StatLocalAsync(blobRoot, "library/ITEM1/src.pdf"));

        var downloadedPath = Path.Combine(_tempDir, "dl.pdf");
        await client.GetFromLocalToFileAsync(blobRoot, "library/ITEM1/renamed.pdf", downloadedPath, expectedSha256: sha);
        Assert.Equal(payload, await File.ReadAllBytesAsync(downloadedPath));

        await client.DeleteFromLocalAsync(blobRoot, "library/ITEM1/renamed.pdf");
        Assert.Null(await client.StatLocalAsync(blobRoot, "library/ITEM1/renamed.pdf"));
    }

    [Theory]
    [InlineData("<Error><Code>InternalError</Code><Message>We encountered an internal error. Please try again.</Message></Error>", "InternalError", "We encountered an internal error. Please try again.")]
    [InlineData("   \n\n<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Error xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><Code>SlowDown</Code><Message>Reduce your request rate.</Message></Error>", "SlowDown", "Reduce your request rate.")]
    public async Task MoveObjectAsync_ThrowsAndDoesNotDeleteSource_WhenCopyReturnsHttp200WithXmlError(
        string errorXml,
        string expectedCode,
        string expectedMessage)
    {
        var requests = new List<(string Method, string Path)>();
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            requests.Add((req.Method.Method, req.RequestUri!.AbsolutePath));

            if (req.Method == HttpMethod.Head)
            {
                var headResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Array.Empty<byte>()),
                };
                headResp.Content.Headers.ContentLength = 128;
                headResp.Headers.TryAddWithoutValidation("ETag", "\"source-etag\"");
                headResp.Headers.TryAddWithoutValidation("x-amz-meta-sha256", "abc123");
                return Task.FromResult(headResp);
            }

            if (req.Method == HttpMethod.Put)
            {
                var copyResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(errorXml, Encoding.UTF8, "application/xml"),
                };
                // Even if an HTTP ETag header is present, an <Error> body must fail the move.
                copyResp.Headers.TryAddWithoutValidation("ETag", "\"header-etag\"");
                return Task.FromResult(copyResp);
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
        }));

        var client = new S3BlobClient(http);
        var ex = await Assert.ThrowsAsync<HttpRequestException>(() =>
            client.MoveObjectAsync(
                "https://s3.example.com", "us-east-1", "my-bucket",
                "library/A/doc.pdf", "library/B/doc.pdf", "ak", "sk"));

        Assert.Contains(expectedCode, ex.Message);
        Assert.Contains(expectedMessage, ex.Message);
        Assert.DoesNotContain(requests, r => r.Method == "DELETE");
    }

    [Theory]
    [InlineData("")]
    [InlineData("   \n\t  ")]
    [InlineData("<CopyObjectResult><ETag>\"truncated\"")]
    [InlineData("not xml at all")]
    [InlineData("<UnexpectedResult><ETag>\"etag-1\"</ETag></UnexpectedResult>")]
    [InlineData("<CopyObjectResult><LastModified>2026-01-01T00:00:00.000Z</LastModified></CopyObjectResult>")]
    [InlineData("<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><ETag></ETag></CopyObjectResult>")]
    [InlineData("<CopyObjectResult><ETag>\"\"</ETag></CopyObjectResult>")]
    [InlineData("<CopyObjectResult><ETag>\"   \"</ETag></CopyObjectResult>")]
    public async Task MoveObjectAsync_ThrowsAndDoesNotDeleteSource_WhenCopyBodyIsEmptyMalformedOrMissingEtag(string copyBody)
    {
        var requests = new List<(string Method, string Path)>();
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            requests.Add((req.Method.Method, req.RequestUri!.AbsolutePath));

            if (req.Method == HttpMethod.Head)
            {
                var headResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Array.Empty<byte>()),
                };
                headResp.Content.Headers.ContentLength = 64;
                headResp.Headers.TryAddWithoutValidation("ETag", "\"source-etag\"");
                headResp.Headers.TryAddWithoutValidation("x-amz-meta-sha256", "abc123");
                return Task.FromResult(headResp);
            }

            if (req.Method == HttpMethod.Put)
            {
                var copyResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(copyBody, Encoding.UTF8, "application/xml"),
                };
                // An HTTP ETag header must not mask a missing or invalid CopyObjectResult body.
                copyResp.Headers.TryAddWithoutValidation("ETag", "\"header-etag\"");
                return Task.FromResult(copyResp);
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
        }));

        var client = new S3BlobClient(http);
        await Assert.ThrowsAsync<HttpRequestException>(() =>
            client.MoveObjectAsync(
                "https://s3.example.com", "us-east-1", "my-bucket",
                "library/A/doc.pdf", "library/B/doc.pdf", "ak", "sk"));

        Assert.DoesNotContain(requests, r => r.Method == "DELETE");
    }

    [Theory]
    [InlineData("<CopyObjectResult><ETag>\"copied-etag-plain\"</ETag></CopyObjectResult>", "copied-etag-plain")]
    [InlineData("  \n\n<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><LastModified>2026-01-01T00:00:00.000Z</LastModified><ETag>&quot;copied-etag-ns&quot;</ETag></CopyObjectResult>", "copied-etag-ns")]
    public async Task MoveObjectAsync_SucceedsAndDeletesSource_WhenCopyReturnsValidCopyObjectResult(
        string copyXml,
        string expectedEtag)
    {
        var requests = new List<(string Method, string Path)>();
        using var http = new HttpClient(new StubHttpMessageHandler((req, _) =>
        {
            requests.Add((req.Method.Method, req.RequestUri!.AbsolutePath));

            if (req.Method == HttpMethod.Head)
            {
                var headResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(Array.Empty<byte>()),
                };
                headResp.Content.Headers.ContentLength = 256;
                headResp.Headers.TryAddWithoutValidation("ETag", "\"source-etag\"");
                headResp.Headers.TryAddWithoutValidation("x-amz-meta-sha256", "sha-256-val");
                return Task.FromResult(headResp);
            }

            if (req.Method == HttpMethod.Put)
            {
                var copyResp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(copyXml, Encoding.UTF8, "application/xml"),
                };
                copyResp.Headers.TryAddWithoutValidation("ETag", "\"header-etag\"");
                return Task.FromResult(copyResp);
            }

            if (req.Method == HttpMethod.Delete)
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new S3BlobClient(http);
        var moved = await client.MoveObjectAsync(
            "https://s3.example.com", "us-east-1", "my-bucket",
            "library/A/doc.pdf", "library/B/doc.pdf", "ak", "sk");

        Assert.Equal("library/B/doc.pdf", moved.ObjectKey);
        Assert.Equal(expectedEtag, moved.Etag);
        Assert.Equal(256, moved.SizeBytes);
        Assert.Equal("sha-256-val", moved.Sha256);
        Assert.Equal(new[] { "HEAD", "PUT", "DELETE" }, requests.Select(r => r.Method).ToArray());
        Assert.Equal("/my-bucket/library/A/doc.pdf", requests[2].Path);
    }

    [Fact]
    public async Task PutObjectAsync_StreamsViaStreamContent_WithExplicitContentLength_AndReusesDigest()
    {
        var localFile = Path.Combine(_tempDir, "streamed.pdf");
        var payload = new byte[512 * 1024 + 137];
        new Random(42).NextBytes(payload);
        await File.WriteAllBytesAsync(localFile, payload);
        var expectedSha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        HttpContent? capturedContent = null;
        long? capturedContentLength = null;
        string? capturedPayloadHash = null;
        string? capturedMetaSha = null;
        byte[]? uploadedBytes = null;

        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            capturedContent = req.Content;
            capturedContentLength = req.Content?.Headers.ContentLength;
            capturedPayloadHash = req.Headers.TryGetValues("x-amz-content-sha256", out var ph) ? ph.FirstOrDefault() : null;
            capturedMetaSha = req.Headers.TryGetValues("x-amz-meta-sha256", out var ms) ? ms.FirstOrDefault() : null;
            uploadedBytes = await req.Content!.ReadAsByteArrayAsync(ct);

            var resp = new HttpResponseMessage(HttpStatusCode.OK);
            resp.Headers.TryAddWithoutValidation("ETag", "\"streamed-etag\"");
            return resp;
        }));

        var hashCalls = 0;
        BlobFileHelper.SetFileHashObserver((_, _) => Interlocked.Increment(ref hashCalls));
        try
        {
            var client = new S3BlobClient(http);
            var desc = await client.PutObjectAsync(
                "https://s3.example.com", "auto", "my-bucket", "library/ITEM1/streamed.pdf",
                localFile, "application/pdf", expectedSha, "ak", "sk", keyPrefix: null, expectedSizeBytes: payload.LongLength);

            Assert.Equal("streamed-etag", desc.Etag);
            Assert.Equal(expectedSha, desc.Sha256);
            Assert.Equal(payload.LongLength, desc.SizeBytes);
            Assert.Equal(0, hashCalls);
            Assert.IsType<StreamContent>(capturedContent);
            Assert.Equal(payload.LongLength, capturedContentLength);
            Assert.Equal(expectedSha, capturedPayloadHash);
            Assert.Equal(expectedSha, capturedMetaSha);
            Assert.Equal(payload, uploadedBytes);
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }
    }

    [Fact]
    public async Task PutObjectAsync_WithoutPrecomputedSha_FallsBackToSingleStreamingHashPass()
    {
        var localFile = Path.Combine(_tempDir, "fallback.pdf");
        var payload = Encoding.UTF8.GetBytes("%PDF-1.7\nfallback-digest\n%%EOF");
        await File.WriteAllBytesAsync(localFile, payload);
        var expectedSha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        string? capturedPayloadHash = null;
        using var http = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            capturedPayloadHash = req.Headers.TryGetValues("x-amz-content-sha256", out var ph) ? ph.FirstOrDefault() : null;
            await req.Content!.CopyToAsync(Stream.Null, ct);
            var resp = new HttpResponseMessage(HttpStatusCode.OK);
            resp.Headers.TryAddWithoutValidation("ETag", "\"fallback-etag\"");
            return resp;
        }));

        var hashCalls = 0;
        BlobFileHelper.SetFileHashObserver((_, _) => Interlocked.Increment(ref hashCalls));
        try
        {
            var client = new S3BlobClient(http);
            var desc = await client.PutObjectAsync(
                "https://s3.example.com", "us-east-1", "my-bucket", "library/ITEM1/fallback.pdf",
                localFile, "application/pdf", sha256: "", "ak", "sk");

            Assert.Equal(1, hashCalls);
            Assert.Equal(expectedSha, desc.Sha256);
            Assert.Equal(expectedSha, capturedPayloadHash);
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }
    }

    [Fact]
    public async Task PutObjectAsync_FailsOnExpectedSizeMismatch_BeforeSendingRequest()
    {
        var localFile = Path.Combine(_tempDir, "changed.pdf");
        var payload = Encoding.UTF8.GetBytes("modified-content-longer");
        await File.WriteAllBytesAsync(localFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var sent = false;
        using var http = new HttpClient(new StubHttpMessageHandler((_, _) =>
        {
            sent = true;
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK));
        }));

        var client = new S3BlobClient(http);
        await Assert.ThrowsAsync<InvalidDataException>(() => client.PutObjectAsync(
            "https://s3.example.com", "us-east-1", "my-bucket", "library/ITEM1/changed.pdf",
            localFile, "application/pdf", sha, "ak", "sk", keyPrefix: null, expectedSizeBytes: payload.LongLength - 5));
        Assert.False(sent);
    }

    [Fact]
    public async Task Benchmark_50MbS3Upload_BeforeBufferedVsAfterStreaming()
    {
        const int fileSize = 50 * 1024 * 1024;
        var localFile = Path.Combine(_tempDir, "bench-50mb.pdf");
        var block = new byte[1024 * 1024];
        new Random(1234).NextBytes(block);
        await using (var fs = new FileStream(localFile, FileMode.Create, FileAccess.Write, FileShare.None, 81920, useAsync: true))
        {
            for (var i = 0; i < 50; i++)
                await fs.WriteAsync(block);
        }

        HttpContent? capturedContent = null;
        long? capturedContentLength = null;
        using var sinkHttp = new HttpClient(new StubHttpMessageHandler(async (req, ct) =>
        {
            capturedContent = req.Content;
            capturedContentLength = req.Content?.Headers.ContentLength;
            if (req.Content is not null)
                await req.Content.CopyToAsync(Stream.Null, ct);
            var resp = new HttpResponseMessage(HttpStatusCode.OK);
            resp.Headers.TryAddWithoutValidation("ETag", "\"bench-etag\"");
            return resp;
        }));

        // BEFORE (legacy): caller hashes once, then PutObjectAsync calls File.ReadAllBytesAsync + ComputeBytesSha256Hex + SendSignedAsync HexHash + ByteArrayContent
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        var proc = System.Diagnostics.Process.GetCurrentProcess();
        var beforeAllocStart = GC.GetTotalAllocatedBytes(precise: true);
        var beforeCpuStart = proc.TotalProcessorTime;
        var beforeSw = System.Diagnostics.Stopwatch.StartNew();
        {
            var (callerSha, _, _) = BlobFileHelper.ComputeFileDigestAndMetadata(localFile);
            var buffered = await File.ReadAllBytesAsync(localFile);
            var secondSha = BlobFileHelper.ComputeBytesSha256Hex(buffered);
            BlobFileHelper.VerifyDigest("library/ITEM1/bench-50mb.pdf", secondSha, callerSha);
            _ = BlobFileHelper.ComputeBytesSha256Hex(buffered); // 3rd hash for x-amz-content-sha256
            using var content = new ByteArrayContent(buffered);
            await content.CopyToAsync(Stream.Null);
        }
        beforeSw.Stop();
        var beforeCpuMs = (proc.TotalProcessorTime - beforeCpuStart).TotalMilliseconds;
        var beforeAllocBytes = GC.GetTotalAllocatedBytes(precise: true) - beforeAllocStart;

        // AFTER (streaming): caller hashes once, then S3BlobClient.PutObjectAsync streams FileStream via StreamContent and reuses caller digest
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
        var afterAllocStart = GC.GetTotalAllocatedBytes(precise: true);
        var afterCpuStart = proc.TotalProcessorTime;
        var afterSw = System.Diagnostics.Stopwatch.StartNew();
        var hashCalls = 0;
        BlobFileHelper.SetFileHashObserver((_, _) => Interlocked.Increment(ref hashCalls));
        try
        {
            var (callerSha, sizeBytes, _) = BlobFileHelper.ComputeFileDigestAndMetadata(localFile);
            var client = new S3BlobClient(sinkHttp);
            var desc = await client.PutObjectAsync(
                "https://s3.example.com", "auto", "my-bucket", "library/ITEM1/bench-50mb.pdf",
                localFile, "application/pdf", callerSha, "ak", "sk", keyPrefix: null, expectedSizeBytes: sizeBytes);
            Assert.Equal(fileSize, desc.SizeBytes);
            Assert.Equal(callerSha, desc.Sha256);
        }
        finally
        {
            BlobFileHelper.SetFileHashObserver(null);
        }
        afterSw.Stop();
        var afterCpuMs = (proc.TotalProcessorTime - afterCpuStart).TotalMilliseconds;
        var afterAllocBytes = GC.GetTotalAllocatedBytes(precise: true) - afterAllocStart;

        Console.WriteLine(
            $"[S3UploadBenchmark 50MB] BEFORE: alloc={beforeAllocBytes / (1024.0 * 1024.0):F2} MiB cpu={beforeCpuMs:F1}ms wall={beforeSw.Elapsed.TotalMilliseconds:F1}ms | " +
            $"AFTER: alloc={afterAllocBytes / (1024.0 * 1024.0):F2} MiB cpu={afterCpuMs:F1}ms wall={afterSw.Elapsed.TotalMilliseconds:F1}ms");

        Assert.IsType<StreamContent>(capturedContent);
        Assert.Equal(fileSize, capturedContentLength);
        Assert.Equal(1, hashCalls);
    }

    private static bool PathEquals(string a, string b) =>
        string.Equals(
            Path.GetFullPath(a).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
            Path.GetFullPath(b).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar),
            OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal);

    [Fact]
    public async Task LocalBlobBackend_RejectsInteriorSymlinkDirectory_AcrossAllOperations()
    {
        var blobRoot = Path.Combine(_tempDir, "blobs-dir-symlink");
        var libraryDir = Path.Combine(blobRoot, "library");
        var realItemDir = Path.Combine(libraryDir, "REAL");
        Directory.CreateDirectory(realItemDir);

        var outsideDir = Path.Combine(_tempDir, "outside-dir-target");
        Directory.CreateDirectory(outsideDir);
        var outsideFile = Path.Combine(outsideDir, "secret.pdf");
        await File.WriteAllTextAsync(outsideFile, "outside-secret");

        var realBlobFile = Path.Combine(realItemDir, "real.pdf");
        await File.WriteAllTextAsync(realBlobFile, "real-blob");

        var linkedSubdir = Path.Combine(libraryDir, "LINKED");
        Directory.CreateSymbolicLink(linkedSubdir, outsideDir);

        var srcFile = Path.Combine(_tempDir, "upload-src.pdf");
        var srcBytes = Encoding.UTF8.GetBytes("upload-payload");
        await File.WriteAllBytesAsync(srcFile, srcBytes);
        var srcSha = BlobFileHelper.ComputeBytesSha256Hex(srcBytes);
        var destFile = Path.Combine(_tempDir, "download-dest.pdf");

        var client = new S3BlobClient();

        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.GetFromLocalAsync(blobRoot, "library/LINKED/secret.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.StatLocalAsync(blobRoot, "library/LINKED/secret.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.PutToLocalAsync(blobRoot, "library/LINKED/new.pdf", srcFile, srcSha));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.GetFromLocalToFileAsync(blobRoot, "library/LINKED/secret.pdf", destFile));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.MoveLocalAsync(blobRoot, "library/LINKED/secret.pdf", "library/REAL/moved.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.MoveLocalAsync(blobRoot, "library/REAL/real.pdf", "library/LINKED/moved.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.DeleteFromLocalAsync(blobRoot, "library/LINKED/secret.pdf"));

        // Outside files must remain untouched
        Assert.Equal("outside-secret", await File.ReadAllTextAsync(outsideFile));
        Assert.False(File.Exists(Path.Combine(outsideDir, "new.pdf")));
        Assert.False(File.Exists(Path.Combine(outsideDir, "moved.pdf")));
        Assert.False(File.Exists(destFile));
        Assert.True(File.Exists(realBlobFile));
    }

    [Fact]
    public async Task LocalBlobBackend_RejectsSymlinkLeafFile_AcrossAllOperations()
    {
        var blobRoot = Path.Combine(_tempDir, "blobs-file-symlink");
        var itemDir = Path.Combine(blobRoot, "library", "ITEM1");
        Directory.CreateDirectory(itemDir);

        var outsideDir = Path.Combine(_tempDir, "outside-file-target");
        Directory.CreateDirectory(outsideDir);
        var outsideFile = Path.Combine(outsideDir, "secret.pdf");
        await File.WriteAllTextAsync(outsideFile, "outside-leaf-secret");

        var realBlobFile = Path.Combine(itemDir, "real.pdf");
        await File.WriteAllTextAsync(realBlobFile, "real-leaf");

        var linkedLeaf = Path.Combine(itemDir, "linked.pdf");
        File.CreateSymbolicLink(linkedLeaf, outsideFile);

        var srcFile = Path.Combine(_tempDir, "upload-leaf-src.pdf");
        var srcBytes = Encoding.UTF8.GetBytes("overwrite-attempt");
        await File.WriteAllBytesAsync(srcFile, srcBytes);
        var srcSha = BlobFileHelper.ComputeBytesSha256Hex(srcBytes);
        var destFile = Path.Combine(_tempDir, "download-leaf-dest.pdf");

        var client = new S3BlobClient();

        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.GetFromLocalAsync(blobRoot, "library/ITEM1/linked.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.StatLocalAsync(blobRoot, "library/ITEM1/linked.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.PutToLocalAsync(blobRoot, "library/ITEM1/linked.pdf", srcFile, srcSha));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.GetFromLocalToFileAsync(blobRoot, "library/ITEM1/linked.pdf", destFile));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.MoveLocalAsync(blobRoot, "library/ITEM1/linked.pdf", "library/ITEM1/moved.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.MoveLocalAsync(blobRoot, "library/ITEM1/real.pdf", "library/ITEM1/linked.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.DeleteFromLocalAsync(blobRoot, "library/ITEM1/linked.pdf"));

        Assert.Equal("outside-leaf-secret", await File.ReadAllTextAsync(outsideFile));
        Assert.False(File.Exists(destFile));
        Assert.True(File.Exists(realBlobFile));
    }

    [Fact]
    public async Task LocalBlobBackend_RejectsSimulatedNtfsMountPoint_ViaTestProbe()
    {
        var blobRoot = Path.Combine(_tempDir, "blobs-junction");
        var junctionDir = Path.Combine(blobRoot, "library", "JUNCTION");
        var realDir = Path.Combine(blobRoot, "library", "REAL");
        Directory.CreateDirectory(junctionDir);
        Directory.CreateDirectory(realDir);

        var junctionFile = Path.Combine(junctionDir, "paper.pdf");
        await File.WriteAllTextAsync(junctionFile, "junction-content");
        var realFile = Path.Combine(realDir, "real.pdf");
        await File.WriteAllTextAsync(realFile, "real-content");

        var srcFile = Path.Combine(_tempDir, "junction-upload.pdf");
        var srcBytes = Encoding.UTF8.GetBytes("junction-upload");
        await File.WriteAllBytesAsync(srcFile, srcBytes);
        var srcSha = BlobFileHelper.ComputeBytesSha256Hex(srcBytes);
        var destFile = Path.Combine(_tempDir, "junction-download.pdf");

        using var _ = FileSystemSafety.UseTestProbe(
            getAttributes: p => PathEquals(p, junctionDir)
                ? FileAttributes.Directory | FileAttributes.ReparsePoint
                : null,
            readReparseTag: p => PathEquals(p, junctionDir)
                ? FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagMountPoint)
                : null);

        var client = new S3BlobClient();

        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.GetFromLocalAsync(blobRoot, "library/JUNCTION/paper.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.StatLocalAsync(blobRoot, "library/JUNCTION/paper.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.PutToLocalAsync(blobRoot, "library/JUNCTION/new.pdf", srcFile, srcSha));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.GetFromLocalToFileAsync(blobRoot, "library/JUNCTION/paper.pdf", destFile));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.MoveLocalAsync(blobRoot, "library/JUNCTION/paper.pdf", "library/REAL/moved.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.MoveLocalAsync(blobRoot, "library/REAL/real.pdf", "library/JUNCTION/moved.pdf"));
        await Assert.ThrowsAsync<UnauthorizedAccessException>(() =>
            client.DeleteFromLocalAsync(blobRoot, "library/JUNCTION/paper.pdf"));
    }

    [Fact]
    public async Task LocalBlobBackend_AllowsCloudFilterPlaceholders_ForRootAndInteriorSegments()
    {
        var oneDriveAncestor = Path.Combine(_tempDir, "OneDrive");
        var blobRoot = Path.Combine(oneDriveAncestor, "Quillore", "blobs");
        var libraryDir = Path.Combine(blobRoot, "library");
        var itemDir = Path.Combine(libraryDir, "ITEM1");
        Directory.CreateDirectory(itemDir);

        var srcFile = Path.Combine(_tempDir, "cloud-src.pdf");
        var payload = Encoding.UTF8.GetBytes("cloud-placeholder-payload");
        await File.WriteAllBytesAsync(srcFile, payload);
        var sha = BlobFileHelper.ComputeBytesSha256Hex(payload);

        var blobPath = Path.Combine(itemDir, "paper.pdf");
        var renamedPath = Path.Combine(itemDir, "renamed.pdf");
        var cloudPaths = new[] { oneDriveAncestor, blobRoot, libraryDir, itemDir, blobPath, renamedPath };

        using var _ = FileSystemSafety.UseTestProbe(
            getAttributes: p => cloudPaths.Any(c => PathEquals(p, c))
                ? (Directory.Exists(p) ? FileAttributes.Directory : FileAttributes.Normal) | FileAttributes.ReparsePoint
                : null,
            readReparseTag: p => cloudPaths.Any(c => PathEquals(p, c))
                ? FileSystemSafety.ReparseTagLookupResult.FromTag(FileSystemSafety.IoReparseTagCloud)
                : null);

        var client = new S3BlobClient();

        var putDesc = await client.PutToLocalAsync(blobRoot, "library/ITEM1/paper.pdf", srcFile, sha);
        Assert.Equal(sha, putDesc.Sha256);

        var statDesc = await client.StatLocalAsync(blobRoot, "library/ITEM1/paper.pdf");
        Assert.NotNull(statDesc);
        Assert.Equal(payload.Length, statDesc!.SizeBytes);

        var readBytes = await client.GetFromLocalAsync(blobRoot, "library/ITEM1/paper.pdf");
        Assert.Equal(payload, readBytes);

        var movedDesc = await client.MoveLocalAsync(blobRoot, "library/ITEM1/paper.pdf", "library/ITEM1/renamed.pdf");
        Assert.Equal("library/ITEM1/renamed.pdf", movedDesc.ObjectKey);

        var downloadedPath = Path.Combine(_tempDir, "cloud-dl.pdf");
        await client.GetFromLocalToFileAsync(blobRoot, "library/ITEM1/renamed.pdf", downloadedPath, expectedSha256: sha);
        Assert.Equal(payload, await File.ReadAllBytesAsync(downloadedPath));

        await client.DeleteFromLocalAsync(blobRoot, "library/ITEM1/renamed.pdf");
        Assert.Null(await client.StatLocalAsync(blobRoot, "library/ITEM1/renamed.pdf"));
    }

    [Theory]
    [InlineData(@"\/attacker.example/share")]
    [InlineData(@"/\attacker.example\share")]
    [InlineData(@"\/?\C:\Windows\System32")]
    [InlineData(@"/\.\pipe\quillore")]
    [InlineData(@"  \/attacker.example/share  ")]
    [InlineData(@"  /\attacker.example\share  ")]
    public void ValidateLocalRoot_RejectsMixedSlashUncAndDevicePrefixes(string badRoot)
    {
        var ex = Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(badRoot));
        Assert.Equal("localRoot", ex.ParamName);
    }

    [Fact]
    public async Task ValidateLocalRoot_FailsClosedOnUnauthorizedAccessExceptionDuringAncestorInspection()
    {
        var restrictedParent = Path.Combine(_tempDir, "restricted-parent");
        var blobRoot = Path.Combine(restrictedParent, "blobs");
        Directory.CreateDirectory(blobRoot);

        using var _ = FileSystemSafety.UseTestProbe(
            getAttributes: p => PathEquals(p, restrictedParent)
                ? throw new UnauthorizedAccessException("Simulated ancestor access denied")
                : null);

        var ex = Assert.Throws<ArgumentException>(() => S3BlobClient.ValidateLocalRoot(blobRoot));
        Assert.Equal("localRoot", ex.ParamName);
        Assert.IsType<UnauthorizedAccessException>(ex.InnerException);

        var client = new S3BlobClient();
        await Assert.ThrowsAsync<ArgumentException>(() => client.GetFromLocalAsync(blobRoot, "library/ITEM1/paper.pdf"));
    }
}
