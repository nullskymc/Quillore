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
    [InlineData("http://[::1]:9000", "blobs/paper.pdf")]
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
}
