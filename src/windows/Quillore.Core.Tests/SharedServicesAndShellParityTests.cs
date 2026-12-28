using System.Net;
using System.Text;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Quillore.Windows.Core;
using Quillore.Windows.Core.Search;
using Xunit;

namespace Quillore.Core.Tests;

public sealed class SharedServicesAndShellParityTests : IDisposable
{
    private readonly string _tempRoot;
    private readonly string _vaultDir;

    public SharedServicesAndShellParityTests()
    {
        _tempRoot = Path.Combine(Path.GetTempPath(), $"quillore-parity-test-{Guid.NewGuid():N}");
        _vaultDir = Path.Combine(_tempRoot, "vault");
        Directory.CreateDirectory(_vaultDir);
    }

    public void Dispose()
    {
        try { Directory.Delete(_tempRoot, recursive: true); } catch { }
    }

    [Fact]
    public async Task VaultServices_SharedAcrossPrimaryAndTenReaders_DisposesOnlyWhenContainerDisposes()
    {
        var apiHandler = new TrackingHttpHandler();
        var transferHandler = new TrackingHttpHandler();
        using var services = new VaultServices(
            _vaultDir,
            credentials: new MemoryCredentialStore(),
            apiHttpClient: null,
            transferHttpClient: null);

        var primaryHost = new RecordingHostAdapter(_vaultDir);
        using var primarySub = services.EventHub.Register(primaryHost.EmitEvent);
        using var primaryRpc = new RpcDispatcher(
            services.Vault,
            services.Credentials,
            services.Blobs,
            services.Search,
            services.Google,
            primaryHost,
            httpClient: services.ApiHttpClient,
            eventHub: services.EventHub);

        // Open and close 10 detached reader dispatchers sharing the same VaultServices.
        for (int i = 0; i < 10; i++)
        {
            var readerHost = new RecordingHostAdapter(_vaultDir);
            using var readerSub = services.EventHub.Register(readerHost.EmitEvent);
            using var readerRpc = new RpcDispatcher(
                services.Vault,
                services.Credentials,
                services.Blobs,
                services.Search,
                services.Google,
                readerHost,
                httpClient: services.ApiHttpClient,
                eventHub: services.EventHub);

            Assert.Equal(2, services.EventHub.SubscriberCount);
            var ping = await readerRpc.HandleMessageAsync("""{"id":"p","method":"ping"}""");
            Assert.True(ping.response.ok);
        }

        // After all 10 reader windows closed, only primary remains and shared services are still operational.
        Assert.Equal(1, services.EventHub.SubscriberCount);
        Assert.False(services.IsDisposing);

        var createReply = await primaryRpc.HandleMessageAsync(
            """{"id":"c1","method":"items.create","params":{"title":"Still Alive After 10 Readers"}}""");
        Assert.True(createReply.response.ok);

        // Shared HttpClient must still be usable (not disposed by reader RpcDispatcher.Dispose()).
        Assert.Equal(TimeSpan.FromSeconds(30), services.ApiHttpClient.Timeout);
        Assert.Equal(TimeSpan.FromMinutes(2), services.TransferHttpClient.Timeout);

        // Disposing VaultServices via BeginDispose() drains and disposes owned HttpClients.
        await services.BeginDispose();
        Assert.True(services.IsDisposing);
        Assert.Null(services.Vault.TryAcquireLease());
        await Assert.ThrowsAsync<ObjectDisposedException>(() => services.ApiHttpClient.GetAsync("https://example.invalid/"));
        await Assert.ThrowsAsync<ObjectDisposedException>(() => services.TransferHttpClient.GetAsync("https://example.invalid/"));

        apiHandler.Dispose();
        transferHandler.Dispose();
    }

    [Fact]
    public void HttpClients_DisposeOnlyWhenOwned()
    {
        var sharedHandler = new TrackingHttpHandler();
        using var sharedHttp = new HttpClient(sharedHandler);
        var creds = new MemoryCredentialStore();
        using var db = new VaultDatabase(_vaultDir);
        using var vault = new VaultSessionCoordinator(_vaultDir, sharedHttp);
        using var search = new OnnxSearchService();
        var host = new RecordingHostAdapter(_vaultDir);

        var s3Injected = new S3BlobClient(sharedHttp);
        var gdriveInjected = new GoogleDriveClient(creds, sharedHttp);
        var pgInjected = new PostgresSyncClient(db, sharedHttp);
        var rpcInjected = new RpcDispatcher(vault, creds, s3Injected, search, gdriveInjected, host, sharedHttp);

        // Disposing clients with an injected HttpClient must NOT dispose the shared handler.
        rpcInjected.Dispose();
        pgInjected.Dispose();
        gdriveInjected.Dispose();
        s3Injected.Dispose();

        // Idempotent second Dispose() calls must not throw.
        rpcInjected.Dispose();
        pgInjected.Dispose();
        gdriveInjected.Dispose();
        s3Injected.Dispose();

        Assert.False(sharedHandler.IsDisposed);

        // Clients constructed without an injected HttpClient own and dispose their own client cleanly.
        using (var ownedS3 = new S3BlobClient()) { Assert.NotNull(ownedS3); }
        using (var ownedGdrive = new GoogleDriveClient(creds)) { Assert.NotNull(ownedGdrive); }
        using (var ownedPg = new PostgresSyncClient(db)) { Assert.NotNull(ownedPg); }
        using (var ownedRpc = new RpcDispatcher(vault, creds, s3Injected, search, gdriveInjected, host)) { Assert.NotNull(ownedRpc); }
    }

    [Fact]
    public async Task WindowEventHub_BroadcastsVaultChangesAndSyncToAllOpenWindows()
    {
        var syncHandler = new SyncStubHttpHandler();
        using var syncHttp = new HttpClient(syncHandler);
        var creds = new MemoryCredentialStore();
        PostgresSyncSettings.SetEndpoint(creds, PostgresSyncSettings.DefaultEndpoint);
        PostgresSyncSettings.SetStaticToken(creds, PostgresSyncSettings.DefaultEndpoint, "test-token");

        using var services = new VaultServices(
            _vaultDir,
            credentials: creds,
            apiHttpClient: syncHttp,
            transferHttpClient: syncHttp);

        var mainHost = new RecordingHostAdapter(_vaultDir);
        var readerHost = new RecordingHostAdapter(_vaultDir);
        var brokenWindowEvents = 0;

        using var mainSub = services.EventHub.Register(mainHost.EmitEvent);
        using var readerSub = services.EventHub.Register(readerHost.EmitEvent);
        using var brokenSub = services.EventHub.Register((_, _) =>
        {
            Interlocked.Increment(ref brokenWindowEvents);
            throw new InvalidOperationException("Simulated closing window");
        });

        using var mainRpc = new RpcDispatcher(
            services.Vault,
            services.Credentials,
            services.Blobs,
            services.Search,
            services.Google,
            mainHost,
            httpClient: services.ApiHttpClient,
            eventHub: services.EventHub,
            subscriberId: mainSub.SubscriberId);

        // 1. Item mutation in primary window delivers source="local" + mutationToken to originator
        //    and source="external" to peer windows, while isolating exceptions from closing windows.
        var createRes = await mainRpc.HandleMessageAsync(
            """{"id":"1","method":"items.create","params":{"title":"Shared Paper"}}""");
        Assert.True(createRes.response.ok);

        var mainCreateEvent = await mainHost.WaitForEventAsync("vaultDidChange");
        var readerCreateEvent = await readerHost.WaitForEventAsync("vaultDidChange");
        AssertVaultChangePayload(mainCreateEvent.Payload, expectedSource: "local", expectMutationToken: true);
        AssertVaultChangePayload(readerCreateEvent.Payload, expectedSource: "external", expectMutationToken: false);
        Assert.True(Volatile.Read(ref brokenWindowEvents) >= 1);

        mainHost.ClearEvents();
        readerHost.ClearEvents();

        // 2. Sync in primary window broadcasts sync.status and external vaultDidChange to both windows.
        var syncRes = await mainRpc.HandleMessageAsync("""{"id":"2","method":"sync.runNow"}""");
        Assert.True(syncRes.response.ok);

        Assert.Contains(mainHost.GetEventsSnapshot(), e => e.Name == "sync.status");
        Assert.Contains(readerHost.GetEventsSnapshot(), e => e.Name == "sync.status");
        var mainSyncEvent = await mainHost.WaitForEventAsync("vaultDidChange");
        var readerSyncEvent = await readerHost.WaitForEventAsync("vaultDidChange");
        AssertVaultChangePayload(mainSyncEvent.Payload, expectedSource: "external", expectMutationToken: false);
        AssertVaultChangePayload(readerSyncEvent.Payload, expectedSource: "external", expectMutationToken: false);

        // 3. Vault switch notifies VaultSwitched (so child windows close) and emits external vaultDidChange to caller.
        string? switchedTo = null;
        services.EventHub.VaultSwitched += dir =>
        {
            switchedTo = dir;
            readerSub.Dispose();
        };

        var secondVault = Path.Combine(_tempRoot, "vault-2");
        Directory.CreateDirectory(secondVault);
        mainHost.NextPickedFolder = secondVault;
        mainHost.ClearEvents();
        readerHost.ClearEvents();

        var switchRes = await mainRpc.HandleMessageAsync("""{"id":"3","method":"settings.chooseVault"}""");
        Assert.True(switchRes.response.ok);
        Assert.Equal(secondVault, switchedTo);
        var mainSwitchEvent = await mainHost.WaitForEventAsync("vaultDidChange");
        AssertVaultChangePayload(mainSwitchEvent.Payload, expectedSource: "external", expectMutationToken: false);
        Assert.DoesNotContain(readerHost.GetEventsSnapshot(), e => e.Name == "vaultDidChange");
    }

    [Fact]
    public async Task WindowEventHub_CoalescesRapidLocalMutationsWithinDebounceWindow()
    {
        using var hub = new WindowEventHub(TimeSpan.FromMilliseconds(300));
        var mainHost = new RecordingHostAdapter(_vaultDir);
        var readerHost = new RecordingHostAdapter(_vaultDir);

        using var mainSub = hub.Register(mainHost.EmitEvent);
        using var readerSub = hub.Register(readerHost.EmitEvent);

        // Rapid burst of 5 local mutations within a single 300ms debounce window.
        for (int i = 0; i < 5; i++)
        {
            hub.NotifyLocalVaultChanged(mainSub.SubscriberId, $"token-{i}");
            await Task.Delay(25);
        }

        // Wait for the single coalesced delivery, then a little extra to confirm no duplicates arrive.
        var mainEvent = await mainHost.WaitForEventAsync("vaultDidChange");
        var readerEvent = await readerHost.WaitForEventAsync("vaultDidChange");
        await Task.Delay(150);

        var mainVaultEvents = mainHost.GetEventsSnapshot().Where(e => e.Name == "vaultDidChange").ToList();
        var readerVaultEvents = readerHost.GetEventsSnapshot().Where(e => e.Name == "vaultDidChange").ToList();

        Assert.Single(mainVaultEvents);
        Assert.Single(readerVaultEvents);
        AssertVaultChangePayload(mainEvent.Payload, expectedSource: "local", expectMutationToken: true, expectedToken: "token-4");
        AssertVaultChangePayload(readerEvent.Payload, expectedSource: "external", expectMutationToken: false);
    }

    [Fact]
    public async Task WindowEventHub_LocalMutationNeverDowngradesPendingExternalNotification()
    {
        using var hub = new WindowEventHub(TimeSpan.FromMilliseconds(150));
        var mainHost = new RecordingHostAdapter(_vaultDir);
        using var mainSub = hub.Register(mainHost.EmitEvent);

        // 1. External notification queued first, followed by a local mutation within the debounce window -> stays external.
        hub.NotifyExternalVaultChanged();
        await Task.Delay(30);
        hub.NotifyLocalVaultChanged(mainSub.SubscriberId);

        var ev1 = await mainHost.WaitForEventAsync("vaultDidChange");
        await Task.Delay(200);
        Assert.Single(mainHost.GetEventsSnapshot(), e => e.Name == "vaultDidChange");
        AssertVaultChangePayload(ev1.Payload, expectedSource: "external", expectMutationToken: false);

        // 2. Local mutation queued first, followed by an external notification within the debounce window -> upgrades to external.
        mainHost.ClearEvents();
        hub.NotifyLocalVaultChanged(mainSub.SubscriberId);
        await Task.Delay(30);
        hub.NotifyExternalVaultChanged();

        var ev2 = await mainHost.WaitForEventAsync("vaultDidChange");
        await Task.Delay(200);
        Assert.Single(mainHost.GetEventsSnapshot(), e => e.Name == "vaultDidChange");
        AssertVaultChangePayload(ev2.Payload, expectedSource: "external", expectMutationToken: false);
    }

    [Fact]
    public async Task WindowEventHub_DisposingSubscriptionOrHubCancelsPendingDebouncedNotification()
    {
        using var hub = new WindowEventHub(TimeSpan.FromMilliseconds(150));
        var closingHost = new RecordingHostAdapter(_vaultDir);
        var openHost = new RecordingHostAdapter(_vaultDir);

        var closingSub = hub.Register(closingHost.EmitEvent);
        using var openSub = hub.Register(openHost.EmitEvent);

        // Schedule a debounced notification, then immediately dispose closingSub before the timer fires.
        hub.NotifyLocalVaultChanged(openSub.SubscriberId);
        closingSub.Dispose();

        // openHost still receives its local notification, while closingHost must never receive a late event.
        var openEvent = await openHost.WaitForEventAsync("vaultDidChange");
        AssertVaultChangePayload(openEvent.Payload, expectedSource: "local", expectMutationToken: true);
        await Task.Delay(200);
        Assert.Empty(closingHost.GetEventsSnapshot());

        // Schedule another notification and dispose the hub before the timer fires -> no late events delivered.
        openHost.ClearEvents();
        hub.NotifyExternalVaultChanged();
        hub.Dispose();

        await Task.Delay(250);
        Assert.Empty(openHost.GetEventsSnapshot());
    }

    [Fact]
    public async Task RpcDispatcher_WithoutEventHub_DirectFallbackTagsLocalAndExternalVaultChanges()
    {
        var syncHandler = new SyncStubHttpHandler();
        using var syncHttp = new HttpClient(syncHandler);
        var creds = new MemoryCredentialStore();
        PostgresSyncSettings.SetEndpoint(creds, PostgresSyncSettings.DefaultEndpoint);
        PostgresSyncSettings.SetStaticToken(creds, PostgresSyncSettings.DefaultEndpoint, "test-token");

        using var vault = new VaultSessionCoordinator(_vaultDir, syncHttp);
        using var search = new OnnxSearchService();
        using var blobs = new S3BlobClient(syncHttp);
        using var google = new GoogleDriveClient(creds, syncHttp);
        var host = new RecordingHostAdapter(_vaultDir);

        // Construct RpcDispatcher WITHOUT a WindowEventHub.
        using var rpc = new RpcDispatcher(vault, creds, blobs, search, google, host, httpClient: syncHttp, eventHub: null);

        // 1. Local mutation emits directly via host with source="local" and non-empty UUID mutationToken.
        var createRes = await rpc.HandleMessageAsync(
            """{"id":"1","method":"items.create","params":{"title":"Direct Fallback Item"}}""");
        Assert.True(createRes.response.ok);

        var localEvents = host.GetEventsSnapshot().Where(e => e.Name == "vaultDidChange").ToList();
        Assert.Single(localEvents);
        AssertVaultChangePayload(localEvents[0].Payload, expectedSource: "local", expectMutationToken: true);

        // 2. sync.runNow emits directly via host with source="external".
        host.ClearEvents();
        var syncRes = await rpc.HandleMessageAsync("""{"id":"2","method":"sync.runNow"}""");
        Assert.True(syncRes.response.ok);

        var syncEvents = host.GetEventsSnapshot().Where(e => e.Name == "vaultDidChange").ToList();
        Assert.Single(syncEvents);
        AssertVaultChangePayload(syncEvents[0].Payload, expectedSource: "external", expectMutationToken: false);

        // 3. SwitchVaultAsync emits directly via host with source="external".
        host.ClearEvents();
        var secondVault = Path.Combine(_tempRoot, "vault-fallback-2");
        Directory.CreateDirectory(secondVault);
        host.NextPickedFolder = secondVault;
        var switchRes = await rpc.HandleMessageAsync("""{"id":"3","method":"settings.chooseVault"}""");
        Assert.True(switchRes.response.ok);

        var switchEvents = host.GetEventsSnapshot().Where(e => e.Name == "vaultDidChange").ToList();
        Assert.Single(switchEvents);
        AssertVaultChangePayload(switchEvents[0].Payload, expectedSource: "external", expectMutationToken: false);
    }

    private static void AssertVaultChangePayload(
        object? payload,
        string expectedSource,
        bool expectMutationToken,
        string? expectedToken = null)
    {
        Assert.NotNull(payload);
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(payload));
        var root = doc.RootElement;
        Assert.Equal("vaultDidChange", root.GetProperty("type").GetString());
        Assert.Equal(expectedSource, root.GetProperty("source").GetString());

        if (expectMutationToken)
        {
            Assert.True(root.TryGetProperty("mutationToken", out var tokenEl));
            var token = tokenEl.GetString();
            Assert.False(string.IsNullOrWhiteSpace(token));
            if (expectedToken is not null)
            {
                Assert.Equal(expectedToken, token);
            }
            else
            {
                Assert.True(Guid.TryParse(token, out _), $"Expected UUID mutationToken, got '{token}'.");
            }
        }
        else
        {
            Assert.False(root.TryGetProperty("mutationToken", out _));
        }
    }

    [Fact]
    public void ExternalDropRouter_HitTestsTitleBarOffsetAndDpiScaling()
    {
        var events = new List<(string Name, object? Payload)>();
        var router = new ExternalDropRouter((name, payload) => events.Add((name, payload)));

        // Attachment list is at CSS/DIP rect (100, 50, width 200, height 100) inside WebView2.
        router.SetAttachmentDropTarget("ITEM0001", new RpcDropTargetRect(100, 50, 200, 100));

        // At 1.0 scale with 32 DIP titlebar: WebView Y = rootY - 32.
        // Point inside titlebar (rootY = 20) -> null.
        Assert.Null(router.HitTestAttachmentItemKey(150, 20, titleBarOffsetDip: 32, dpiScale: 1.0));
        // Point at rootY = 81 -> webY = 49 (just above rect Y=50) -> null.
        Assert.Null(router.HitTestAttachmentItemKey(150, 81, titleBarOffsetDip: 32, dpiScale: 1.0));
        // Point at rootY = 82 -> webY = 50 (top edge of rect) -> hit!
        Assert.Equal("ITEM0001", router.HitTestAttachmentItemKey(150, 82, titleBarOffsetDip: 32, dpiScale: 1.0));
        // Point at rootY = 182 -> webY = 150 (bottom edge of rect) -> hit!
        Assert.Equal("ITEM0001", router.HitTestAttachmentItemKey(150, 182, titleBarOffsetDip: 32, dpiScale: 1.0));
        // Point at rootY = 183 -> webY = 151 (below rect) -> null.
        Assert.Null(router.HitTestAttachmentItemKey(150, 183, titleBarOffsetDip: 32, dpiScale: 1.0));

        // At 1.5 DPI scaling (physical pixels): DIP (150, 82) == physical (225, 123).
        Assert.Equal("ITEM0001", router.HitTestAttachmentItemKey(225, 123, titleBarOffsetDip: 32, dpiScale: 1.5));
        Assert.Null(router.HitTestAttachmentItemKey(225, 120, titleBarOffsetDip: 32, dpiScale: 1.5));

        // Clearing drop target disables hit-testing.
        router.SetAttachmentDropTarget(null, null);
        Assert.Null(router.HitTestAttachmentItemKey(150, 100, titleBarOffsetDip: 32, dpiScale: 1.0));
    }

    [Fact]
    public async Task ExternalDropRouter_EmitsDragEventsAndRoutesAttachmentAndLibraryDrops()
    {
        var pdfPath = Path.Combine(_tempRoot, "attention_is_all_you_need.pdf");
        var txtPath = Path.Combine(_tempRoot, "notes.txt");
        await File.WriteAllBytesAsync(pdfPath, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));
        await File.WriteAllTextAsync(txtPath, "supplementary notes");

        using var services = new VaultServices(_vaultDir, credentials: new MemoryCredentialStore());
        var mainEvents = new List<(string Name, object? Payload)>();
        var readerEvents = new List<(string Name, object? Payload)>();
        var mainVaultChanged = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var readerVaultChanged = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var mainSub = services.EventHub.Register((n, p) =>
        {
            mainEvents.Add((n, p));
            if (string.Equals(n, "vaultDidChange", StringComparison.Ordinal))
            {
                mainVaultChanged.TrySetResult(p);
            }
        });
        using var readerSub = services.EventHub.Register((n, p) =>
        {
            readerEvents.Add((n, p));
            if (string.Equals(n, "vaultDidChange", StringComparison.Ordinal))
            {
                readerVaultChanged.TrySetResult(p);
            }
        });

        var localEvents = new List<(string Name, object? Payload)>();
        var router = new ExternalDropRouter((n, p) => localEvents.Add((n, p)));

        // 1. Drag PDF over library (outside attachment target) -> emits library drag active once.
        var libDrag1 = router.HandleDragOver(new[] { pdfPath }, rootX: 20, rootY: 60);
        var libDrag2 = router.HandleDragOver(new[] { pdfPath }, rootX: 25, rootY: 65);
        Assert.True(libDrag1.Accepted);
        Assert.Null(libDrag1.AttachmentItemKey);
        Assert.True(libDrag2.Accepted);
        Assert.Single(localEvents);
        Assert.Equal("window.externalFileDrag", localEvents[0].Name);

        // Drop PDF onto library -> ingests item and notifies all windows via coalesced vaultDidChange.
        var libDrop = router.ResolveDrop(new[] { pdfPath }, rootX: 25, rootY: 65);
        Assert.True(libDrop.Accepted);
        Assert.Equal(2, localEvents.Count); // second event is active: false

        var ingested = await router.ExecuteDropAsync(
            libDrop,
            services.Vault,
            services.Search,
            services.ApiHttpClient,
            services.EventHub);
        Assert.True(ingested);
        var mainLibPayload = await mainVaultChanged.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var readerLibPayload = await readerVaultChanged.Task.WaitAsync(TimeSpan.FromSeconds(5));
        AssertVaultChangePayload(mainLibPayload, expectedSource: "external", expectMutationToken: false);
        AssertVaultChangePayload(readerLibPayload, expectedSource: "external", expectMutationToken: false);

        string itemKey;
        using (var lease = services.Vault.AcquireLease())
        {
            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(lease.Db.GetLibrarySnapshot()));
            var items = doc.RootElement.GetProperty("items");
            Assert.Equal(1, items.GetArrayLength());
            itemKey = items[0].GetProperty("key").GetString()!;
        }

        // 2. Drag non-PDF file over attachment drop target -> accepted and emits target="attachment".
        localEvents.Clear();
        mainEvents.Clear();
        readerEvents.Clear();
        mainVaultChanged = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        readerVaultChanged = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        router.SetAttachmentDropTarget(itemKey, new RpcDropTargetRect(100, 50, 200, 100));

        var attDrag = router.HandleDragOver(new[] { txtPath }, rootX: 150, rootY: 100);
        Assert.True(attDrag.Accepted);
        Assert.Equal(itemKey, attDrag.AttachmentItemKey);
        Assert.Single(localEvents);
        var dragJson = JsonSerializer.Serialize(localEvents[0].Payload);
        Assert.Contains("\"target\":\"attachment\"", dragJson);
        Assert.Contains($"\"itemKey\":\"{itemKey}\"", dragJson);

        var attDrop = router.ResolveDrop(new[] { txtPath }, rootX: 150, rootY: 100);
        var attached = await router.ExecuteDropAsync(
            attDrop,
            services.Vault,
            services.Search,
            services.ApiHttpClient,
            services.EventHub);
        Assert.True(attached);
        var mainAttPayload = await mainVaultChanged.Task.WaitAsync(TimeSpan.FromSeconds(5));
        var readerAttPayload = await readerVaultChanged.Task.WaitAsync(TimeSpan.FromSeconds(5));
        AssertVaultChangePayload(mainAttPayload, expectedSource: "external", expectMutationToken: false);
        AssertVaultChangePayload(readerAttPayload, expectedSource: "external", expectMutationToken: false);

        using (var lease = services.Vault.AcquireLease())
        {
            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(lease.Db.GetLibrarySnapshot()));
            var attachments = doc.RootElement.GetProperty("items")[0].GetProperty("attachments");
            Assert.Equal(2, attachments.GetArrayLength());
        }
    }

    [Fact]
    public async Task ExternalDropRouter_ExecuteDropAsync_CancelsInFlightIngestOnVaultSwitch()
    {
        var requestStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedCancel = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var blockingHttp = new HttpClient(new BlockingCancelHttpHandler(requestStarted, observedCancel));
        var vaultA = Path.Combine(_tempRoot, "drop-cancel-a");
        var vaultB = Path.Combine(_tempRoot, "drop-cancel-b");
        Directory.CreateDirectory(vaultA);
        Directory.CreateDirectory(vaultB);

        await using var vault = new VaultSessionCoordinator(vaultA);
        using var search = new OnnxSearchService();
        var eventHub = new WindowEventHub();
        var localEvents = new List<(string Name, object? Payload)>();
        var router = new ExternalDropRouter((n, p) => localEvents.Add((n, p)));

        var decision = new ExternalDragDecision(Accepted: true, AttachmentItemKey: null, FilePaths: new[] { "2301.00001" });
        var dropTask = router.ExecuteDropAsync(decision, vault, search, blockingHttp, eventHub, CancellationToken.None);

        await requestStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));

        var switchTask = vault.SwitchVaultAsync(vaultB);

        await observedCancel.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await switchTask.WaitAsync(TimeSpan.FromSeconds(5));
        var ok = await dropTask.WaitAsync(TimeSpan.FromSeconds(5));

        Assert.False(ok);
        Assert.DoesNotContain(localEvents, e => e.Name == "window.externalDropError");
    }

    [Fact]
    public async Task ExternalDropRouter_ExecuteDropAsync_CancelsAttachmentImportLoopWhenTokenCancelled()
    {
        var file1 = Path.Combine(_tempRoot, "att1.txt");
        await File.WriteAllTextAsync(file1, "content 1");

        await using var services = new VaultServices(_vaultDir, credentials: new MemoryCredentialStore());
        string itemKey;
        using (var lease = services.Vault.AcquireLease())
        {
            var created = LibraryCliService.CreateItemFull(
                lease.Db, "Drop Target", "journalArticle", new(), null, null, null, null, null, null, null, new(), new());
            itemKey = created.item_key;
        }

        var localEvents = new List<(string Name, object? Payload)>();
        var router = new ExternalDropRouter((n, p) => localEvents.Add((n, p)));

        using var cts = new CancellationTokenSource();
        cts.Cancel();

        var decision = new ExternalDragDecision(Accepted: true, AttachmentItemKey: itemKey, FilePaths: new[] { file1 });
        var ok = await router.ExecuteDropAsync(
            decision,
            services.Vault,
            services.Search,
            services.ApiHttpClient,
            services.EventHub,
            cts.Token);

        Assert.False(ok);
        Assert.DoesNotContain(localEvents, e => e.Name == "window.externalDropError");
    }

    [Fact]
    public async Task ExternalDropRouter_ExecuteDropAsync_RunsAutoExportBibAndCoalescesVaultChange()
    {
        var pdfPath = Path.Combine(_tempRoot, "auto_export_drop.pdf");
        await File.WriteAllBytesAsync(pdfPath, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));

        var userConfigPath = Path.Combine(_tempRoot, "auto-export-drop-config.json");
        var bibPath = Path.Combine(_tempRoot, "dropped-library.bib");
        var autoExportStore = new AutoExportBibStore(userConfigPath);

        await using var vault = new VaultSessionCoordinator(_vaultDir);
        using var search = new OnnxSearchService();
        using var http = new HttpClient();
        using var eventHub = new WindowEventHub(TimeSpan.FromMilliseconds(20));

        using (var lease = vault.AcquireLease())
        {
            autoExportStore.SetRule(lease.Db.VaultRoot, "all", bibPath, enabled: true);
        }

        var vaultChangedTcs = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var sub = eventHub.Register((name, payload) =>
        {
            if (string.Equals(name, "vaultDidChange", StringComparison.Ordinal))
            {
                vaultChangedTcs.TrySetResult(payload);
            }
        });

        var localEvents = new List<(string Name, object? Payload)>();
        var router = new ExternalDropRouter((n, p) => localEvents.Add((n, p)), autoExportStore);

        var decision = new ExternalDragDecision(Accepted: true, AttachmentItemKey: null, FilePaths: new[] { pdfPath });
        var ok = await router.ExecuteDropAsync(decision, vault, search, http, eventHub);

        Assert.True(ok);
        Assert.DoesNotContain(localEvents, e => e.Name == "window.externalDropError");

        var payload = await vaultChangedTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        AssertVaultChangePayload(payload, expectedSource: "external", expectMutationToken: false);

        Assert.True(File.Exists(bibPath));
        var bibContent = await File.ReadAllTextAsync(bibPath);
        Assert.Contains("@", bibContent);
    }

    [Fact]
    public async Task ExternalDropRouter_ExecuteDropAsync_PartialFailureStillAutoExportsRefreshesAndEmitsError()
    {
        var validPdf = Path.Combine(_tempRoot, "valid_first.pdf");
        var missingPdf = Path.Combine(_tempRoot, "missing_second.pdf");
        await File.WriteAllBytesAsync(validPdf, Encoding.ASCII.GetBytes("%PDF-1.4\n%%EOF\n"));

        var validAttachment = Path.Combine(_tempRoot, "valid_note.txt");
        var missingAttachment = Path.Combine(_tempRoot, "missing_note.txt");
        await File.WriteAllTextAsync(validAttachment, "valid attachment content");

        var userConfigPath = Path.Combine(_tempRoot, "partial-failure-config.json");
        var bibPath = Path.Combine(_tempRoot, "partial-failure.bib");
        var autoExportStore = new AutoExportBibStore(userConfigPath);

        await using var vault = new VaultSessionCoordinator(_vaultDir);
        using var search = new OnnxSearchService();
        using var http = new HttpClient();
        using var eventHub = new WindowEventHub(TimeSpan.FromMilliseconds(20));

        using (var lease = vault.AcquireLease())
        {
            autoExportStore.SetRule(lease.Db.VaultRoot, "all", bibPath, enabled: true);
        }

        var vaultChangedTcs = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var sub = eventHub.Register((name, payload) =>
        {
            if (string.Equals(name, "vaultDidChange", StringComparison.Ordinal))
            {
                vaultChangedTcs.TrySetResult(payload);
            }
        });

        var localEvents = new List<(string Name, object? Payload)>();
        var router = new ExternalDropRouter((n, p) => localEvents.Add((n, p)), autoExportStore);

        // 1. Multi-file library drop: first PDF succeeds, second path fails.
        var libDecision = new ExternalDragDecision(
            Accepted: true,
            AttachmentItemKey: null,
            FilePaths: new[] { validPdf, missingPdf });
        var libOk = await router.ExecuteDropAsync(libDecision, vault, search, http, eventHub);

        Assert.False(libOk);
        var libVaultPayload = await vaultChangedTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        AssertVaultChangePayload(libVaultPayload, expectedSource: "external", expectMutationToken: false);

        var libDropError = Assert.Single(localEvents, e => e.Name == "window.externalDropError");
        using (var errDoc = JsonDocument.Parse(JsonSerializer.Serialize(libDropError.Payload)))
        {
            var msg = errDoc.RootElement.GetProperty("message").GetString();
            Assert.False(string.IsNullOrWhiteSpace(msg));
        }

        Assert.True(File.Exists(bibPath));
        var bibAfterLib = await File.ReadAllTextAsync(bibPath);
        Assert.Contains("@", bibAfterLib);

        string itemKey;
        using (var lease = vault.AcquireLease())
        {
            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(lease.Db.GetLibrarySnapshot()));
            var items = doc.RootElement.GetProperty("items");
            Assert.Equal(1, items.GetArrayLength());
            itemKey = items[0].GetProperty("key").GetString()!;
        }

        // 2. Multi-file attachment drop: first attachment succeeds, second path fails.
        localEvents.Clear();
        File.Delete(bibPath);
        vaultChangedTcs = new TaskCompletionSource<object?>(TaskCreationOptions.RunContinuationsAsynchronously);

        var attDecision = new ExternalDragDecision(
            Accepted: true,
            AttachmentItemKey: itemKey,
            FilePaths: new[] { validAttachment, missingAttachment });
        var attOk = await router.ExecuteDropAsync(attDecision, vault, search, http, eventHub);

        Assert.False(attOk);
        var attVaultPayload = await vaultChangedTcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
        AssertVaultChangePayload(attVaultPayload, expectedSource: "external", expectMutationToken: false);

        var attDropError = Assert.Single(localEvents, e => e.Name == "window.externalDropError");
        using (var errDoc = JsonDocument.Parse(JsonSerializer.Serialize(attDropError.Payload)))
        {
            var msg = errDoc.RootElement.GetProperty("message").GetString();
            Assert.False(string.IsNullOrWhiteSpace(msg));
        }

        Assert.True(File.Exists(bibPath));
        using (var lease = vault.AcquireLease())
        {
            using var doc = JsonDocument.Parse(JsonSerializer.Serialize(lease.Db.GetLibrarySnapshot()));
            var attachments = doc.RootElement.GetProperty("items")[0].GetProperty("attachments");
            Assert.Equal(2, attachments.GetArrayLength());
        }
    }

    private sealed class BlockingCancelHttpHandler : HttpMessageHandler
    {
        private readonly TaskCompletionSource _started;
        private readonly TaskCompletionSource _cancelled;

        public BlockingCancelHttpHandler(TaskCompletionSource started, TaskCompletionSource cancelled)
        {
            _started = started;
            _cancelled = cancelled;
        }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            _started.TrySetResult();
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(30), cancellationToken);
            }
            catch (OperationCanceledException)
            {
                _cancelled.TrySetResult();
                throw;
            }
            return new HttpResponseMessage(HttpStatusCode.OK);
        }
    }

    private sealed class TrackingHttpHandler : HttpMessageHandler
    {
        public bool IsDisposed { get; private set; }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("{}", Encoding.UTF8, "application/json"),
            });

        protected override void Dispose(bool disposing)
        {
            IsDisposed = true;
            base.Dispose(disposing);
        }
    }

    private sealed class SyncStubHttpHandler : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var path = request.RequestUri?.AbsolutePath ?? "";
            var body = path.EndsWith("sync_push", StringComparison.Ordinal)
                ? """{"accepted":0,"conflicts":[]}"""
                : """{"nextSeq":0,"hasMore":false,"changes":{"collections":[],"items":[],"attachments":[],"notes":[],"annotations":[],"tags":[],"item_collections":[]}}""";

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(body, Encoding.UTF8, "application/json"),
            });
        }
    }

    private sealed class MemoryCredentialStore : ICredentialStore
    {
        private readonly Dictionary<(string, string), string> _map = new();

        public string? Get(string service, string account) =>
            _map.TryGetValue((service, account), out var value) ? value : null;

        public void Set(string service, string account, string secret) =>
            _map[(service, account)] = secret;

        public void Delete(string service, string account) =>
            _map.Remove((service, account));
    }

    private sealed class RecordingHostAdapter : IRpcHostAdapter
    {
        private readonly string _defaultVaultDir;
        private readonly object _eventsGate = new();
        private readonly List<(string Name, object? Payload)> _events = new();
        public string? NextPickedFolder { get; set; }

        public RecordingHostAdapter(string defaultVaultDir) => _defaultVaultDir = defaultVaultDir;

        public Task<string?> PickFolderAsync(CancellationToken ct = default) => Task.FromResult(NextPickedFolder);
        public Task<string?> PickPdfAsync(CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<IReadOnlyList<string>> PickFilesAsync(CancellationToken ct = default) => Task.FromResult<IReadOnlyList<string>>(Array.Empty<string>());
        public Task<string?> PickSaveBibFileAsync(string suggestedFileName, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public Task<string?> ShowContextMenuAsync(double x, double y, IReadOnlyList<RpcContextMenuItem> items, CancellationToken ct = default) => Task.FromResult<string?>(null);
        public bool OpenExternalUri(Uri uri) => true;
        public bool OpenLocalFile(string fullPath) => true;
        public bool RevealInFileManager(string fullPath) => true;
        public void OpenReaderWindow(string vaultRoot, string query) { }
        public void SetWindowTitle(string title) { }
        public void CloseWindow() { }
        public void SetAttachmentDropTarget(string? itemKey, RpcDropTargetRect? rect) { }

        public void EmitEvent(string eventName, object? payload)
        {
            lock (_eventsGate)
            {
                _events.Add((eventName, payload));
            }
        }

        public List<(string Name, object? Payload)> GetEventsSnapshot()
        {
            lock (_eventsGate)
            {
                return _events.ToList();
            }
        }

        public void ClearEvents()
        {
            lock (_eventsGate)
            {
                _events.Clear();
            }
        }

        public async Task<(string Name, object? Payload)> WaitForEventAsync(string eventName, TimeSpan? timeout = null)
        {
            var deadline = DateTime.UtcNow + (timeout ?? TimeSpan.FromSeconds(3));
            while (DateTime.UtcNow < deadline)
            {
                lock (_eventsGate)
                {
                    var idx = _events.FindIndex(e => string.Equals(e.Name, eventName, StringComparison.Ordinal));
                    if (idx >= 0)
                    {
                        return _events[idx];
                    }
                }
                await Task.Delay(15);
            }
            throw new TimeoutException($"Timed out waiting for event '{eventName}'.");
        }

        public void SaveVaultRootConfig(string vaultDir) { }
        public string GetDefaultVaultDir() => _defaultVaultDir;
    }
}
