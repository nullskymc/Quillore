using System.Collections.Concurrent;
using System.IO.Pipes;
using System.Net;
using System.Net.Http.Headers;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class WindowsCliParityTests : IDisposable
{
    private readonly string _tempRoot;

    public WindowsCliParityTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-parity-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempRoot);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_tempRoot))
                Directory.Delete(_tempRoot, recursive: true);
        }
        catch { }
    }

    [Fact]
    public void QuilloreDeepLink_ParsesOpenWithWindowNewAndNewWindow1()
    {
        Assert.True(QuilloreDeepLink.TryParse(
            "quillore://open?item=ABC12345&page=12&tab=read&annotation=ANN9&window=new",
            out var link1));
        Assert.NotNull(link1);
        Assert.Equal("open", link1!.Action);
        Assert.Equal("ABC12345", link1.ItemKey);
        Assert.Equal(12, link1.Page);
        Assert.Equal("read", link1.Tab);
        Assert.Equal("ANN9", link1.AnnotationKey);
        Assert.True(link1.NewWindow);
        Assert.Equal("standalone=1&item=ABC12345&page=12&tab=read&annotation=ANN9", link1.ToStandaloneReaderQuery());

        var payload = link1.ToBridgePayload();
        Assert.Equal("open", payload["action"]);
        Assert.Equal("ABC12345", payload["itemKey"]);
        Assert.Equal(true, payload["newWindow"]);
        Assert.Equal(12, payload["page"]);
        Assert.Equal("read", payload["tab"]);
        Assert.Equal("ANN9", payload["annotationKey"]);

        // Also accepts new_window=1
        Assert.True(QuilloreDeepLink.TryParse(
            "quillore://open?item=XYZ999&page=3&new_window=1",
            out var link2));
        Assert.NotNull(link2);
        Assert.True(link2!.NewWindow);
        Assert.Equal(3, link2.Page);

        // Command-line argument extraction
        Assert.True(QuilloreDeepLink.TryParseFromCommandLineArgs(
            new[] { "--foo", "\"quillore://open?item=KEY1&note=N1&tab=notes\"" },
            out var fromArgs));
        Assert.NotNull(fromArgs);
        Assert.Equal("KEY1", fromArgs!.ItemKey);
        Assert.Equal("N1", fromArgs.NoteKey);
        Assert.Equal("notes", fromArgs.Tab);
        Assert.False(fromArgs.NewWindow);
    }

    [Fact]
    public void QuilloreDeepLink_RejectsUnsafeIngestAndUnknownSchemes()
    {
        Assert.False(QuilloreDeepLink.TryParse("https://example.com/open?item=ABC", out _));
        Assert.False(QuilloreDeepLink.TryParse("quillore://unknown?item=ABC", out _));
        Assert.False(QuilloreDeepLink.TryParse("quillore://ingest?source=file:///C:/secret.pdf", out _));
        Assert.False(QuilloreDeepLink.TryParse("quillore://ingest?source=C:\\secret.pdf", out _));

        Assert.True(QuilloreDeepLink.TryParse(
            "quillore://ingest?source=https://arxiv.org/abs/1706.03762&col=NLP&tags=transformer,attention",
            out var ingest));
        Assert.NotNull(ingest);
        Assert.Equal("ingest", ingest!.Action);
        Assert.Equal("NLP", ingest.Collection);
        Assert.Equal(new[] { "transformer", "attention" }, ingest.Tags);
    }

    [Fact]
    public void CliPathInstaller_ProtocolRegistration_WritesAndCleansUpHkcuStructure()
    {
        var store = new InMemoryProtocolRegistryStore();
        var appExe = Path.Combine(_tempRoot, "Quillore", "Quillore.exe");

        Assert.False(CliPathInstaller.IsProtocolRegistered(appExe, store));

        CliPathInstaller.RegisterProtocol(appExe, store);

        Assert.True(CliPathInstaller.IsProtocolRegistered(appExe, store));
        Assert.Equal(CliPathInstaller.ProtocolDescription, store.GetValue(CliPathInstaller.ProtocolRegistrySubKey, ""));
        Assert.Equal("", store.GetValue(CliPathInstaller.ProtocolRegistrySubKey, "URL Protocol"));
        Assert.Equal(CliPathInstaller.BuildProtocolIcon(appExe), store.GetValue($@"{CliPathInstaller.ProtocolRegistrySubKey}\DefaultIcon", ""));
        Assert.Equal(CliPathInstaller.BuildProtocolCommand(appExe), store.GetValue($@"{CliPathInstaller.ProtocolRegistrySubKey}\shell\open\command", ""));

        CliPathInstaller.UnregisterProtocol(store);

        Assert.False(CliPathInstaller.IsProtocolRegistered(appExe, store));
        Assert.Empty(store.Entries);
    }

    [Fact]
    public async Task SingleInstanceDeepLinkChannel_ForwardsUriToPrimaryInstance()
    {
        var pipeName = $"quillore-test-deeplink-{Guid.NewGuid():N}";
        using var primary = SingleInstanceDeepLinkChannel.TryAcquirePrimary(pipeName);
        Assert.NotNull(primary);

        // Second acquisition returns null
        using var secondary = SingleInstanceDeepLinkChannel.TryAcquirePrimary(pipeName);
        Assert.Null(secondary);

        var received = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        primary!.StartListening(uri => received.TrySetResult(uri));

        // Wait briefly for listener to start accepting
        await Task.Delay(50);

        const string targetUri = "quillore://open?item=TEST1234&page=12&window=new";
        Assert.True(SingleInstanceDeepLinkChannel.TryForwardUri(targetUri, pipeName, timeoutMs: 2000));

        var got = await received.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(targetUri, got);
    }

    [Fact]
    public async Task SingleInstanceDeepLinkChannel_RecoversAfterStalledClientTimesOut()
    {
        var pipeName = $"quillore-test-deeplink-timeout-{Guid.NewGuid():N}";
        using var primary = SingleInstanceDeepLinkChannel.TryAcquirePrimary(pipeName);
        Assert.NotNull(primary);

        var received = new ConcurrentQueue<string>();
        var validReceived = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        primary!.StartListening(uri =>
        {
            received.Enqueue(uri);
            validReceived.TrySetResult(uri);
        }, readTimeoutMs: 250);

        // Wait briefly for listener to start accepting
        await Task.Delay(50);

        // Connect a stalled client that writes partial data without a newline and never closes
        using (var stalledClient = new NamedPipeClientStream(".", pipeName, PipeDirection.Out, PipeOptions.CurrentUserOnly))
        {
            stalledClient.Connect(2000);
            var partial = Encoding.UTF8.GetBytes("quillore://open?item=STALLED_NO_NEWLINE");
            stalledClient.Write(partial, 0, partial.Length);
            stalledClient.Flush();

            // Wait past the per-connection read timeout so the server drops the stalled client
            await Task.Delay(450);
            Assert.Empty(received);

            // Subsequent valid client should still be accepted and delivered while stalled client is still open
            const string validUri = "quillore://open?item=RECOVERED1&page=4";
            Assert.True(SingleInstanceDeepLinkChannel.TryForwardUri(validUri, pipeName, timeoutMs: 2000));

            var got = await validReceived.Task.WaitAsync(TimeSpan.FromSeconds(5));
            Assert.Equal(validUri, got);
            Assert.Single(received);
        }
    }

    [Fact]
    public async Task SingleInstanceDeepLinkChannel_RejectsOversizedPayloadAndContinuesListening()
    {
        var pipeName = $"quillore-test-deeplink-oversized-{Guid.NewGuid():N}";
        using var primary = SingleInstanceDeepLinkChannel.TryAcquirePrimary(pipeName);
        Assert.NotNull(primary);

        var received = new ConcurrentQueue<string>();
        var validReceived = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        primary!.StartListening(uri =>
        {
            received.Enqueue(uri);
            validReceived.TrySetResult(uri);
        });

        // Wait briefly for listener to start accepting
        await Task.Delay(50);

        // Send a payload exceeding MaxPayloadBytes
        using (var oversizedClient = new NamedPipeClientStream(".", pipeName, PipeDirection.Out, PipeOptions.CurrentUserOnly))
        {
            oversizedClient.Connect(2000);
            var oversizedPayload = Encoding.UTF8.GetBytes(
                "quillore://open?item=" + new string('A', SingleInstanceDeepLinkChannel.MaxPayloadBytes + 512) + "\n");
            try
            {
                oversizedClient.Write(oversizedPayload, 0, oversizedPayload.Length);
                oversizedClient.Flush();
            }
            catch (IOException)
            {
                // Server may disconnect as soon as the size limit is exceeded.
            }
        }

        // Follow up with a normal URI to verify the oversized payload was discarded and listener recovered
        const string validUri = "quillore://open?item=AFTER_OVERSIZED&page=7";
        Assert.True(SingleInstanceDeepLinkChannel.TryForwardUri(validUri, pipeName, timeoutMs: 2000));

        var got = await validReceived.Task.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Equal(validUri, got);
        Assert.Single(received);
    }

    [Fact]
    public void PdfPageRenderer_ParsePageSelection_DeduplicatesAndRejectsInvalidRanges()
    {
        Assert.Equal(new[] { 4 }, PdfPageRenderer.ParsePageSelection("4"));
        Assert.Equal(new[] { 4, 5, 19, 2 }, PdfPageRenderer.ParsePageSelection("4-5, 19, 5, 2"));

        Assert.Throws<CliErrorException>(() => PdfPageRenderer.ParsePageSelection(""));
        Assert.Throws<CliErrorException>(() => PdfPageRenderer.ParsePageSelection("0"));
        Assert.Throws<CliErrorException>(() => PdfPageRenderer.ParsePageSelection("5-3"));
        Assert.Throws<CliErrorException>(() => PdfPageRenderer.ParsePageSelection("abc"));
    }

    [Fact]
    public async Task WindowsPdfPageRasterizer_OnWindows_RendersRealPdfToValidPng()
    {
        if (!OperatingSystem.IsWindows())
        {
            return;
        }

        var pdfPath = Path.Combine(_tempRoot, "real.pdf");
        TestPdfBuilder.CreatePdf(pdfPath, new[] { "Page 1 equation E = mc^2", "Page 2 table" });

        var outDir = Path.Combine(_tempRoot, "out-png");
        var result = await WindowsPdfPageRasterizer.Instance.RenderAsync(pdfPath, new[] { 1, 2 }, 150, outDir);

        Assert.Equal(2, result.pages.Count);
        Assert.Equal(150, result.dpi);
        foreach (var p in result.pages)
        {
            Assert.True(File.Exists(p.image_path));
            Assert.True(p.width > 0 && p.height > 0);
            var header = await File.ReadAllBytesAsync(p.image_path);
            Assert.True(header.Length > 8);
            Assert.Equal(0x89, header[0]);
            Assert.Equal(0x50, header[1]);
            Assert.Equal(0x4E, header[2]);
            Assert.Equal(0x47, header[3]);
        }
    }

    [Fact]
    public async Task RemoteSearchServer_ValidatesJsonRpcAndAuthContracts()
    {
        using (var db = new VaultDatabase(_tempRoot))
        {
            LibraryCliService.CreateItemFull(
                db,
                title: "Attention Is All You Need",
                itemType: "conferencePaper",
                authors: new List<string> { "Ashish Vaswani" },
                year: 2017,
                venue: "NeurIPS",
                doi: null,
                arxiv: "1706.03762",
                url: null,
                abs: "Transformer architecture based solely on attention mechanisms.",
                citeKey: "Vaswani2017",
                cols: new List<string>(),
                tags: new List<string>());
        }

        await using var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: _tempRoot,
            BearerToken: "top-secret-token",
            Host: "127.0.0.1",
            Port: 0));
        int port = server.Start();

        using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };

        // 404 on unknown path
        Assert.Equal(HttpStatusCode.NotFound, (await http.GetAsync("/unknown")).StatusCode);
        // 405 on wrong method
        Assert.Equal(HttpStatusCode.MethodNotAllowed, (await http.GetAsync("/rpc")).StatusCode);
        // 401 on missing auth
        Assert.Equal(HttpStatusCode.Unauthorized, (await http.PostAsync("/rpc", new StringContent("{}", Encoding.UTF8, "application/json"))).StatusCode);

        async Task<JsonDocument> PostRpcAsync(string body)
        {
            using var req = new HttpRequestMessage(HttpMethod.Post, "/rpc")
            {
                Content = new StringContent(body, Encoding.UTF8, "application/json"),
            };
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", "top-secret-token");
            var resp = await http.SendAsync(req);
            Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
            return JsonDocument.Parse(await resp.Content.ReadAsStringAsync());
        }

        // Parse error (-32700)
        using (var doc = await PostRpcAsync("{not-json"))
        {
            Assert.Equal(-32700, doc.RootElement.GetProperty("error").GetProperty("code").GetInt32());
        }

        // Method not found (-32601)
        using (var doc = await PostRpcAsync("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"nope.method\"}"))
        {
            Assert.Equal(7, doc.RootElement.GetProperty("id").GetInt32());
            Assert.Equal(-32601, doc.RootElement.GetProperty("error").GetProperty("code").GetInt32());
        }

        // Invalid params (-32602)
        using (var doc = await PostRpcAsync("{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"search.query\",\"params\":{\"top\":0}}"))
        {
            Assert.Equal(-32602, doc.RootElement.GetProperty("error").GetProperty("code").GetInt32());
        }

        // health.ping
        using (var doc = await PostRpcAsync("{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"health.ping\"}"))
        {
            Assert.Equal("ok", doc.RootElement.GetProperty("result").GetProperty("status").GetString());
        }

        // search.query
        using (var doc = await PostRpcAsync("{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"search.query\",\"params\":{\"query\":\"Transformer attention\",\"mode\":\"lexical\",\"top\":5}}"))
        {
            var res = doc.RootElement.GetProperty("result");
            Assert.Equal("Transformer attention", res.GetProperty("query").GetString());
            var hits = res.GetProperty("results");
            Assert.True(hits.GetArrayLength() >= 1);
            Assert.Equal("Vaswani2017", hits[0].GetProperty("cite_key").GetString());
        }
    }

    [Fact]
    public async Task RemoteSearchServer_RejectsDuplicateBindOnSamePortAndReleasesOnStop()
    {
        static void AssertBindRejected(SocketException ex)
        {
            Assert.True(
                ex.SocketErrorCode is SocketError.AddressAlreadyInUse or SocketError.AccessDenied,
                $"Expected AddressAlreadyInUse or AccessDenied, got {ex.SocketErrorCode}");
        }

        static async Task AssertHealthPingAsync(int port, string token)
        {
            using var http = new HttpClient { BaseAddress = new Uri($"http://127.0.0.1:{port}") };
            using var req = new HttpRequestMessage(HttpMethod.Post, "/rpc")
            {
                Content = new StringContent("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"health.ping\"}", Encoding.UTF8, "application/json"),
            };
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var resp = await http.SendAsync(req);
            Assert.Equal(HttpStatusCode.OK, resp.StatusCode);
            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync());
            Assert.Equal("ok", doc.RootElement.GetProperty("result").GetProperty("status").GetString());
        }

        // 1. Active server must reject both a duplicate RemoteSearchServer and a ReuseAddress hijacker listener,
        //    while remaining healthy and responsive.
        await using (var server = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: _tempRoot,
            BearerToken: "primary-token",
            Host: "127.0.0.1",
            Port: 0)))
        {
            int port = server.Start();
            Assert.True(port > 0);
            Assert.Equal(port, server.BoundPort);

            await using (var duplicate = new RemoteSearchServer(new RemoteSearchServerConfiguration(
                VaultRoot: _tempRoot,
                BearerToken: "duplicate-token",
                Host: "127.0.0.1",
                Port: port)))
            {
                var duplicateEx = Assert.Throws<SocketException>(() => duplicate.Start());
                AssertBindRejected(duplicateEx);
            }

            using (var hijacker = new TcpListener(IPAddress.Loopback, port))
            {
                hijacker.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                var hijackerEx = Assert.Throws<SocketException>(() => hijacker.Start());
                AssertBindRejected(hijackerEx);
            }

            await AssertHealthPingAsync(port, "primary-token");
        }

        // 2. Stopping an active server must release the port cleanly for subsequent binds.
        //    (Kept separate from the HTTP request above so Windows SO_EXCLUSIVEADDRUSE does not
        //    observe a TIME_WAIT socket from the server-closed HTTP connection.)
        int releasedPort;
        await using (var idleServer = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: _tempRoot,
            BearerToken: "release-token",
            Host: "127.0.0.1",
            Port: 0)))
        {
            releasedPort = idleServer.Start();
            Assert.True(releasedPort > 0);

            await using (var duplicateWhileRunning = new RemoteSearchServer(new RemoteSearchServerConfiguration(
                VaultRoot: _tempRoot,
                BearerToken: "duplicate-token",
                Host: "127.0.0.1",
                Port: releasedPort)))
            {
                var ex = Assert.Throws<SocketException>(() => duplicateWhileRunning.Start());
                AssertBindRejected(ex);
            }

            await idleServer.StopAsync();
        }

        await using (var rebound = new RemoteSearchServer(new RemoteSearchServerConfiguration(
            VaultRoot: _tempRoot,
            BearerToken: "rebound-token",
            Host: "127.0.0.1",
            Port: releasedPort)))
        {
            Assert.Equal(releasedPort, rebound.Start());
            await AssertHealthPingAsync(releasedPort, "rebound-token");
        }
    }

    private sealed class InMemoryProtocolRegistryStore : CliPathInstaller.IProtocolRegistryStore
    {
        public Dictionary<(string SubKey, string Name), string> Entries { get; } = new();

        public void SetValue(string subKeyPath, string? valueName, string value)
        {
            Entries[(subKeyPath, valueName ?? "")] = value;
        }

        public string? GetValue(string subKeyPath, string? valueName) =>
            Entries.TryGetValue((subKeyPath, valueName ?? ""), out var v) ? v : null;

        public void DeleteSubKeyTree(string subKeyPath)
        {
            var toRemove = Entries.Keys
                .Where(k => string.Equals(k.SubKey, subKeyPath, StringComparison.OrdinalIgnoreCase)
                    || k.SubKey.StartsWith(subKeyPath + "\\", StringComparison.OrdinalIgnoreCase))
                .ToList();
            foreach (var key in toRemove)
            {
                Entries.Remove(key);
            }
        }
    }
}
