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
}
