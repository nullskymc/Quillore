using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class DeepLinkIngestCoordinatorTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _vaultDir;

    public DeepLinkIngestCoordinatorTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-dl-ingest-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(_vaultDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Fact]
    public void ClassifyRoute_RoutesIngestNativelyAndValidatesSources()
    {
        Assert.True(QuilloreDeepLink.TryParse(
            "quillore://ingest?source=https://arxiv.org/abs/2405.00001&col=COL1&tags=ml,llm",
            out var httpsIngest));
        Assert.Equal(DeepLinkRouteKind.NativeIngest, DeepLinkIngestCoordinator.ClassifyRoute(httpsIngest));

        Assert.True(QuilloreDeepLink.TryParse("quillore://ingest?source=2405.00001", out var arxivIngest));
        Assert.Equal(DeepLinkRouteKind.NativeIngest, DeepLinkIngestCoordinator.ClassifyRoute(arxivIngest));

        Assert.True(QuilloreDeepLink.TryParse("quillore://ingest?source=10.1000/xyz123", out var doiIngest));
        Assert.Equal(DeepLinkRouteKind.NativeIngest, DeepLinkIngestCoordinator.ClassifyRoute(doiIngest));

        // Direct construction with disallowed sources must still be ignored by ClassifyRoute.
        var fileIngest = new QuilloreDeepLink { Action = "ingest", Source = "file:///C:/secret.pdf" };
        var localPathIngest = new QuilloreDeepLink { Action = "ingest", Source = @"C:\secret.pdf" };
        var jsIngest = new QuilloreDeepLink { Action = "ingest", Source = "javascript:alert(1)" };
        var emptyIngest = new QuilloreDeepLink { Action = "ingest", Source = "   " };

        Assert.Equal(DeepLinkRouteKind.Ignore, DeepLinkIngestCoordinator.ClassifyRoute(fileIngest));
        Assert.Equal(DeepLinkRouteKind.Ignore, DeepLinkIngestCoordinator.ClassifyRoute(localPathIngest));
        Assert.Equal(DeepLinkRouteKind.Ignore, DeepLinkIngestCoordinator.ClassifyRoute(jsIngest));
        Assert.Equal(DeepLinkRouteKind.Ignore, DeepLinkIngestCoordinator.ClassifyRoute(emptyIngest));

        // Open and search links continue routing to WebView / new reader window.
        Assert.True(QuilloreDeepLink.TryParse("quillore://open?item=ABCD1234", out var openLink));
        Assert.Equal(DeepLinkRouteKind.DeliverToWebView, DeepLinkIngestCoordinator.ClassifyRoute(openLink));

        Assert.True(QuilloreDeepLink.TryParse("quillore://open?item=ABCD1234&window=new", out var openNewWindow));
        Assert.Equal(DeepLinkRouteKind.OpenNewWindow, DeepLinkIngestCoordinator.ClassifyRoute(openNewWindow));

        Assert.True(QuilloreDeepLink.TryParse("quillore://search?q=transformers", out var searchLink));
        Assert.Equal(DeepLinkRouteKind.DeliverToWebView, DeepLinkIngestCoordinator.ClassifyRoute(searchLink));
    }

    [Fact]
    public void BuildConfirmationPrompt_FormatsSourceCollectionAndTags()
    {
        var link = new QuilloreDeepLink
        {
            Action = "ingest",
            Source = "https://arxiv.org/abs/2405.00001",
            Collection = "COL1",
            Tags = new[] { "ml", "systems" },
        };

        var prompt = DeepLinkIngestCoordinator.BuildConfirmationPrompt(link);

        Assert.Equal("Import Paper from External Link?", prompt.Title);
        Assert.Equal("Import", prompt.ConfirmButtonText);
        Assert.Equal("Cancel", prompt.CancelButtonText);
        Assert.Contains("Source: https://arxiv.org/abs/2405.00001", prompt.Message);
        Assert.Contains("Collection: COL1", prompt.Message);
        Assert.Contains("Tags: ml, systems", prompt.Message);
    }

    [Fact]
    public async Task HandleIngestAsync_RejectsDisallowedSourceBeforePrompting()
    {
        var httpCalls = 0;
        using var http = new HttpClient(new CountingStubHandler(_ =>
        {
            Interlocked.Increment(ref httpCalls);
            return new HttpResponseMessage(HttpStatusCode.OK);
        }));
        await using var vault = new VaultSessionCoordinator(_vaultDir, http);
        using var search = new OnnxSearchService();
        using var eventHub = new WindowEventHub(TimeSpan.FromMilliseconds(20));

        var events = new List<(string Name, object? Payload)>();
        using var sub = eventHub.Register((name, payload) => events.Add((name, payload)));

        var coordinator = new DeepLinkIngestCoordinator(vault, search, http, eventHub);
        var promptCalled = false;
        var invalidLink = new QuilloreDeepLink { Action = "ingest", Source = "file:///C:/Users/alice/secret.pdf" };

        var ok = await coordinator.HandleIngestAsync(
            invalidLink,
            (_, _) =>
            {
                promptCalled = true;
                return Task.FromResult(true);
            });

        Assert.False(ok);
        Assert.False(promptCalled);
        Assert.Equal(0, httpCalls);
        Assert.Empty(events);
    }

    [Fact]
    public async Task HandleIngestAsync_CancelledConfirmationPerformsNoNetworkOrVaultWrite()
    {
        var httpCalls = 0;
        using var http = new HttpClient(new CountingStubHandler(_ =>
        {
            Interlocked.Increment(ref httpCalls);
            return new HttpResponseMessage(HttpStatusCode.OK);
        }));
        await using var vault = new VaultSessionCoordinator(_vaultDir, http);
        using var search = new OnnxSearchService();
        using var eventHub = new WindowEventHub(TimeSpan.FromMilliseconds(20));

        var events = new List<(string Name, object? Payload)>();
        using var sub = eventHub.Register((name, payload) => events.Add((name, payload)));

        var coordinator = new DeepLinkIngestCoordinator(vault, search, http, eventHub);
        Assert.True(QuilloreDeepLink.TryParse(
            "quillore://ingest?source=2405.00001&col=COL1&tags=a,b",
            out var link));

        DeepLinkIngestPrompt? seenPrompt = null;
        var ok = await coordinator.HandleIngestAsync(
            link!,
            (prompt, _) =>
            {
                seenPrompt = prompt;
                return Task.FromResult(false);
            });

        Assert.False(ok);
        Assert.NotNull(seenPrompt);
        Assert.Equal("2405.00001", seenPrompt!.Source);
        Assert.Equal(0, httpCalls);
        Assert.Empty(events);

        using var lease = vault.AcquireLease();
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(lease.Db.GetLibrarySnapshot()));
        Assert.Equal(0, doc.RootElement.GetProperty("items").GetArrayLength());
    }

    [Fact]
    public async Task HandleIngestAsync_ConfirmedIngestImportsPaperEmitsProgressRunsAutoExportAndNotifiesVault()
    {
        const string atomXml = """
<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <entry>
    <title>Native Windows Deep Link Ingest Paper</title>
    <summary>Abstract for deep link ingest test.</summary>
    <published>2024-05-01T00:00:00Z</published>
    <author><name>Ada Lovelace</name></author>
  </entry>
</feed>
""";

        using var http = new HttpClient(new CountingStubHandler(req =>
        {
            if (req.RequestUri!.AbsoluteUri.Contains("export.arxiv.org/api/query", StringComparison.OrdinalIgnoreCase))
            {
                return new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(atomXml, Encoding.UTF8, "application/atom+xml"),
                };
            }
            return new HttpResponseMessage(HttpStatusCode.ServiceUnavailable);
        }));

        await using var vault = new VaultSessionCoordinator(_vaultDir, http);
        using var search = new OnnxSearchService();
        using var eventHub = new WindowEventHub(TimeSpan.FromMilliseconds(20));

        // Set up a collection and an auto-export BibTeX rule to verify both collection assignment and auto-export.
        string colKey;
        var userConfigPath = Path.Combine(_tempRoot, "user-config.json");
        var autoExportStore = new AutoExportBibStore(userConfigPath);
        var bibPath = Path.Combine(_tempRoot, "library.bib");
        using (var lease = vault.AcquireLease())
        {
            using var colDoc = JsonDocument.Parse(JsonSerializer.Serialize(lease.Db.CreateCollection("Reading List", null)));
            colKey = colDoc.RootElement.GetProperty("key").GetString()!;
            autoExportStore.SetRule(lease.Db.VaultRoot, colKey, bibPath, enabled: true);
        }

        var eventsGate = new object();
        var events = new List<(string Name, string PayloadJson)>();
        var vaultChangedTcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var sub = eventHub.Register((name, payload) =>
        {
            var json = JsonSerializer.Serialize(payload);
            lock (eventsGate)
            {
                events.Add((name, json));
            }
            if (string.Equals(name, "vaultDidChange", StringComparison.Ordinal))
            {
                vaultChangedTcs.TrySetResult(json);
            }
        });

        var coordinator = new DeepLinkIngestCoordinator(vault, search, http, eventHub, autoExportStore);
        Assert.True(QuilloreDeepLink.TryParse(
            $"quillore://ingest?source=2405.00001&col={colKey}&tags=reading,windows",
            out var link));

        var ok = await coordinator.HandleIngestAsync(link!, (_, _) => Task.FromResult(true));

        Assert.True(ok);
        var vaultChangeJson = await vaultChangedTcs.Task.WaitAsync(TimeSpan.FromSeconds(3));
        Assert.Contains("\"source\":\"external\"", vaultChangeJson);

        List<(string Name, string PayloadJson)> snapshot;
        lock (eventsGate)
        {
            snapshot = events.ToList();
        }

        var progressPayloads = snapshot
            .Where(e => e.Name == "ingest.progress")
            .Select(e => JsonDocument.Parse(e.PayloadJson).RootElement.Clone())
            .ToList();

        Assert.Equal(3, progressPayloads.Count);
        var jobId = progressPayloads[0].GetProperty("jobId").GetString();
        Assert.False(string.IsNullOrWhiteSpace(jobId));
        Assert.Equal("queued", progressPayloads[0].GetProperty("status").GetString());
        Assert.Equal("running", progressPayloads[1].GetProperty("status").GetString());
        Assert.Equal("done", progressPayloads[2].GetProperty("status").GetString());
        Assert.Equal(jobId, progressPayloads[1].GetProperty("jobId").GetString());
        Assert.Equal(jobId, progressPayloads[2].GetProperty("jobId").GetString());
        Assert.Equal("Native Windows Deep Link Ingest Paper", progressPayloads[2].GetProperty("title").GetString());
        var itemKey = progressPayloads[2].GetProperty("itemKey").GetString();
        Assert.False(string.IsNullOrWhiteSpace(itemKey));

        // Verify vault item + collection + tags + auto-exported BibTeX file.
        using (var lease = vault.AcquireLease())
        {
            var detail = LibraryCliService.ShowItem(lease.Db, itemKey!);
            Assert.Equal("Native Windows Deep Link Ingest Paper", detail.title);
            Assert.Contains("Reading List", detail.collections);
            Assert.Contains("reading", detail.tags);
            Assert.Contains("windows", detail.tags);
        }

        Assert.True(File.Exists(bibPath));
        var bibContent = await File.ReadAllTextAsync(bibPath);
        Assert.Contains("Native Windows Deep Link Ingest Paper", bibContent);
    }

    [Fact]
    public async Task HandleIngestAsync_NetworkFailureEmitsFailedProgress()
    {
        using var http = new HttpClient(new CountingStubHandler(_ =>
            new HttpResponseMessage(HttpStatusCode.InternalServerError)));

        await using var vault = new VaultSessionCoordinator(_vaultDir, http);
        using var search = new OnnxSearchService();
        using var eventHub = new WindowEventHub(TimeSpan.FromMilliseconds(20));

        var events = new List<(string Name, string PayloadJson)>();
        using var sub = eventHub.Register((name, payload) =>
            events.Add((name, JsonSerializer.Serialize(payload))));

        var coordinator = new DeepLinkIngestCoordinator(vault, search, http, eventHub);
        Assert.True(QuilloreDeepLink.TryParse("quillore://ingest?source=2405.00001", out var link));

        var ok = await coordinator.HandleIngestAsync(link!, (_, _) => Task.FromResult(true));

        Assert.False(ok);
        var progressStatuses = events
            .Where(e => e.Name == "ingest.progress")
            .Select(e => JsonDocument.Parse(e.PayloadJson).RootElement.Clone())
            .ToList();

        Assert.Equal(3, progressStatuses.Count);
        Assert.Equal("queued", progressStatuses[0].GetProperty("status").GetString());
        Assert.Equal("running", progressStatuses[1].GetProperty("status").GetString());
        Assert.Equal("failed", progressStatuses[2].GetProperty("status").GetString());
        Assert.False(string.IsNullOrWhiteSpace(progressStatuses[2].GetProperty("error").GetString()));
    }

    private sealed class CountingStubHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _responder;

        public CountingStubHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
        {
            _responder = responder;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(_responder(request));
    }
}
