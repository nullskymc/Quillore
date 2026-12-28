using System.Collections.Concurrent;
using System.Runtime.InteropServices;
using System.Text.Json;
using Quillore.Windows.Bridge;
using Xunit;

namespace Quillore.Core.Tests;

public class WebViewBridgeCoordinatorTests
{
    private sealed class FakeWebViewTarget : IWebViewMessageTarget
    {
        public string? Source { get; set; } = "https://quillore.local/index.html";
        public Exception? PostException { get; set; }
        public List<string> PostedMessages { get; } = new();

        public void PostWebMessageAsJson(string messageJson)
        {
            if (PostException is not null)
            {
                throw PostException;
            }

            PostedMessages.Add(messageJson);
        }
    }

    private sealed class CyclicPayload
    {
        public CyclicPayload? Self { get; set; }
    }

    [Fact]
    public void EmitEvent_FromBackgroundThread_NeverTouchesWebViewAccessorBeforeUiCallbackRuns()
    {
        var queuedCallbacks = new ConcurrentQueue<Action>();
        var target = new FakeWebViewTarget();
        var accessorCalls = 0;
        var uiThreadId = Environment.CurrentManagedThreadId;
        int? callerThreadId = null;
        int? accessorThreadId = null;

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                queuedCallbacks.Enqueue(action);
                return true;
            },
            getMessageTarget: () =>
            {
                Interlocked.Increment(ref accessorCalls);
                accessorThreadId = Environment.CurrentManagedThreadId;
                return target;
            });

        coordinator.MarkReady();

        var enqueued = false;
        var worker = new Thread(() =>
        {
            callerThreadId = Environment.CurrentManagedThreadId;
            enqueued = coordinator.EmitEvent("sync.status", new { ok = true });
        });
        worker.Start();
        worker.Join();

        Assert.True(enqueued);
        Assert.NotEqual(uiThreadId, callerThreadId);
        Assert.Equal(0, Volatile.Read(ref accessorCalls));
        Assert.Empty(target.PostedMessages);
        Assert.Single(queuedCallbacks);

        while (queuedCallbacks.TryDequeue(out var callback))
        {
            callback();
        }

        Assert.Equal(1, Volatile.Read(ref accessorCalls));
        Assert.Equal(uiThreadId, accessorThreadId);
        Assert.Single(target.PostedMessages);

        using var doc = JsonDocument.Parse(target.PostedMessages[0]);
        Assert.Equal("event", doc.RootElement.GetProperty("kind").GetString());
        Assert.Equal("sync.status", doc.RootElement.GetProperty("event").GetString());
        Assert.True(doc.RootElement.GetProperty("payload").GetProperty("ok").GetBoolean());
    }

    [Fact]
    public void EmitEvent_DropsEventWhenNotReadyOrClosingOrEnqueueFails()
    {
        var queuedCallbacks = new Queue<Action>();
        var target = new FakeWebViewTarget();
        var enqueueResult = true;
        var accessorCalls = 0;

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                if (!enqueueResult)
                {
                    return false;
                }

                queuedCallbacks.Enqueue(action);
                return true;
            },
            getMessageTarget: () =>
            {
                accessorCalls++;
                return target;
            });

        // Not ready yet
        Assert.False(coordinator.EmitEvent("index.progress", new { done = 1 }));
        Assert.Empty(queuedCallbacks);
        Assert.Equal(0, accessorCalls);

        // Ready, but dispatcher rejects enqueue during shutdown
        coordinator.MarkReady();
        enqueueResult = false;
        Assert.False(coordinator.EmitEvent("index.progress", new { done = 2 }));
        Assert.Equal(0, accessorCalls);

        // Enqueued before close, then window closes before UI callback runs
        enqueueResult = true;
        Assert.True(coordinator.EmitEvent("index.progress", new { done = 3 }));
        coordinator.MarkClosing();
        while (queuedCallbacks.Count > 0)
        {
            queuedCallbacks.Dequeue()();
        }

        Assert.Equal(0, accessorCalls);
        Assert.Empty(target.PostedMessages);

        // Already closing
        Assert.False(coordinator.EmitEvent("index.progress", new { done = 4 }));
    }

    [Theory]
    [InlineData(null)]
    [InlineData("about:blank")]
    [InlineData("https://evil.invalid/index.html")]
    [InlineData("http://quillore.local/index.html")]
    public void EmitEvent_DropsMessageWhenTargetOriginIsUntrusted(string? untrustedSource)
    {
        var target = new FakeWebViewTarget { Source = untrustedSource };
        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => target);
        coordinator.MarkReady();

        Assert.True(coordinator.EmitEvent("sync.status", new { ok = true }));
        Assert.Empty(target.PostedMessages);
    }

    [Fact]
    public void EmitEvent_DropsMessageWhenTargetIsNullOnUiThread()
    {
        var errors = new List<(string Op, Exception Ex)>();
        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => null,
            onError: (op, ex) => errors.Add((op, ex)));
        coordinator.MarkReady();

        Assert.True(coordinator.EmitEvent("sync.status", new { ok = true }));
        Assert.Empty(errors);
    }

    [Fact]
    public void EmitEvent_ContainsSerializationAndPostExceptions()
    {
        var errors = new List<(string Op, Exception Ex)>();
        var target = new FakeWebViewTarget
        {
            PostException = new COMException("WebView2 closed", unchecked((int)0x80070015)),
        };

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => target,
            onError: (op, ex) => errors.Add((op, ex)));
        coordinator.MarkReady();

        var cyclic = new CyclicPayload();
        cyclic.Self = cyclic;

        Assert.False(coordinator.EmitEvent("bad.payload", cyclic));
        Assert.Single(errors);
        Assert.Equal("EmitEvent.Serialize", errors[0].Op);

        Assert.True(coordinator.EmitEvent("good.payload", new { value = 42 }));
        Assert.Equal(2, errors.Count);
        Assert.Equal("EmitEvent", errors[1].Op);
        Assert.IsType<COMException>(errors[1].Ex);
    }

    [Fact]
    public async Task HandleWebMessageAsync_IgnoresUntrustedOriginAndDispatchesTrustedOrigin()
    {
        var target = new FakeWebViewTarget();
        var handledMessages = new List<string>();
        var errors = new List<(string Op, Exception Ex)>();

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => target,
            onError: (op, ex) => errors.Add((op, ex)));

        await coordinator.HandleWebMessageAsync(
            source: "https://evil.invalid/index.html",
            getMessageJson: () => throw new InvalidOperationException("Should not read untrusted message"),
            handleMessageAsync: _ => throw new InvalidOperationException("Should not dispatch untrusted message"));

        Assert.Empty(handledMessages);
        Assert.Empty(target.PostedMessages);
        Assert.Empty(errors);

        await coordinator.HandleWebMessageAsync(
            source: "https://quillore.local/index.html",
            getMessageJson: () => """{"id":"1","method":"ping"}""",
            handleMessageAsync: raw =>
            {
                handledMessages.Add(raw);
                return Task.FromResult(new RpcReplyEnvelope(
                    "response",
                    new RpcResponsePayload("1", true, new { pong = true }, null)));
            });

        Assert.Single(handledMessages);
        Assert.Single(target.PostedMessages);
        Assert.Empty(errors);

        using var doc = JsonDocument.Parse(target.PostedMessages[0]);
        Assert.Equal("response", doc.RootElement.GetProperty("kind").GetString());
        Assert.Equal("1", doc.RootElement.GetProperty("response").GetProperty("id").GetString());
    }

    [Fact]
    public async Task HandleWebMessageAsync_ContainsAccessorDispatchAndPostExceptions()
    {
        var errors = new List<(string Op, Exception Ex)>();
        var target = new FakeWebViewTarget
        {
            PostException = new InvalidOperationException("Post failed"),
        };

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => target,
            onError: (op, ex) => errors.Add((op, ex)));

        await coordinator.HandleWebMessageAsync(
            source: "https://quillore.local/index.html",
            getMessageJson: () => throw new COMException("WebMessageAsJson failed"),
            handleMessageAsync: _ => Task.FromResult(new RpcReplyEnvelope(
                "response",
                new RpcResponsePayload("1", true, null, null))));

        await coordinator.HandleWebMessageAsync(
            source: "https://quillore.local/index.html",
            getMessageJson: () => """{"id":"2","method":"boom"}""",
            handleMessageAsync: _ => Task.FromException<RpcReplyEnvelope>(new InvalidOperationException("RPC handler crashed")));

        await coordinator.HandleWebMessageAsync(
            source: "https://quillore.local/index.html",
            getMessageJson: () => """{"id":"3","method":"ok"}""",
            handleMessageAsync: _ => Task.FromResult(new RpcReplyEnvelope(
                "response",
                new RpcResponsePayload("3", true, new { ok = true }, null))));

        Assert.Equal(3, errors.Count);
        Assert.Equal("OnWebMessageReceived", errors[0].Op);
        Assert.Equal("OnWebMessageReceived", errors[1].Op);
        Assert.Equal("SendReplyEnvelope", errors[2].Op);
    }

    [Fact]
    public async Task InitializeAsync_InvokesFallbackOnStartupFailureAndAllowsRetry()
    {
        var errors = new List<(string Op, Exception Ex)>();
        var fallbackExceptions = new List<Exception>();
        var attempts = 0;

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => new FakeWebViewTarget(),
            onError: (op, ex) => errors.Add((op, ex)));

        var firstResult = await coordinator.InitializeAsync(
            initializeCoreAsync: () =>
            {
                attempts++;
                throw new COMException("WebView2 Runtime not found", unchecked((int)0x80070002));
            },
            onStartupFailure: ex => fallbackExceptions.Add(ex));

        Assert.False(firstResult);
        Assert.False(coordinator.IsReady);
        Assert.Equal(1, attempts);
        Assert.Single(fallbackExceptions);
        Assert.Single(errors);
        Assert.Equal("InitializeWebViewAsync", errors[0].Op);

        // Retry succeeds
        var secondResult = await coordinator.InitializeAsync(
            initializeCoreAsync: () =>
            {
                attempts++;
                return Task.FromResult(true);
            },
            onStartupFailure: ex => fallbackExceptions.Add(ex));

        Assert.True(secondResult);
        Assert.True(coordinator.IsReady);
        Assert.Equal(2, attempts);
        Assert.Single(fallbackExceptions);
    }

    [Fact]
    public async Task InitializeAsync_SuppressesFallbackWhenWindowClosesBeforeFailure()
    {
        var tcs = new TaskCompletionSource<bool>();
        var fallbackCalled = false;

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => new FakeWebViewTarget());

        var initTask = coordinator.InitializeAsync(
            initializeCoreAsync: () => tcs.Task,
            onStartupFailure: _ => fallbackCalled = true);

        coordinator.MarkClosing();
        tcs.SetException(new InvalidOperationException("Late WebView2 failure during close"));

        var ready = await initTask;

        Assert.False(ready);
        Assert.False(coordinator.IsReady);
        Assert.False(fallbackCalled);
    }

    [Fact]
    public async Task InitializeAsync_PreventsOverlappingRunsAndKeepsNotReadyForMissingBundle()
    {
        var gate = new TaskCompletionSource<bool>();
        var calls = 0;

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => new FakeWebViewTarget());

        var first = coordinator.InitializeAsync(
            initializeCoreAsync: () =>
            {
                Interlocked.Increment(ref calls);
                return gate.Task;
            },
            onStartupFailure: _ => { });

        var overlapping = await coordinator.InitializeAsync(
            initializeCoreAsync: () =>
            {
                Interlocked.Increment(ref calls);
                return Task.FromResult(true);
            },
            onStartupFailure: _ => { });

        Assert.False(overlapping);
        Assert.Equal(1, calls);

        // Returning false represents missing web bundle fallback HTML (ready remains false)
        gate.SetResult(false);
        var firstResult = await first;

        Assert.False(firstResult);
        Assert.False(coordinator.IsReady);
    }

    [Fact]
    public async Task MarkClosing_CancelsClosingTokenAndSuppressesCancellationErrorInHandleWebMessageAsync()
    {
        var errors = new List<(string Op, Exception Ex)>();
        var handlerStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedCancel = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => new FakeWebViewTarget(),
            onError: (op, ex) => errors.Add((op, ex)));

        coordinator.MarkReady();
        Assert.False(coordinator.ClosingToken.IsCancellationRequested);

        var handleTask = coordinator.HandleWebMessageAsync(
            source: "https://quillore.local/index.html",
            getMessageJson: () => """{"id":"1","method":"items.ingest"}""",
            handleMessageAsync: async _ =>
            {
                handlerStarted.TrySetResult();
                try
                {
                    await Task.Delay(TimeSpan.FromSeconds(30), coordinator.ClosingToken);
                }
                catch (OperationCanceledException)
                {
                    observedCancel.TrySetResult();
                    throw;
                }
                return new RpcReplyEnvelope("reply", new RpcResponsePayload("1", true, null, null));
            });

        await handlerStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        coordinator.MarkClosing();

        Assert.True(coordinator.ClosingToken.IsCancellationRequested);
        await observedCancel.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await handleTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Empty(errors);
    }

    [Fact]
    public async Task Dispose_CancelsInFlightWorkAndIsIdempotent()
    {
        var errors = new List<(string Op, Exception Ex)>();
        var handlerStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedCancel = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => new FakeWebViewTarget(),
            onError: (op, ex) => errors.Add((op, ex)));

        coordinator.MarkReady();

        var handleTask = coordinator.HandleWebMessageAsync(
            source: "https://quillore.local/index.html",
            getMessageJson: () => """{"id":"1","method":"items.ingest"}""",
            handleMessageAsync: async _ =>
            {
                handlerStarted.TrySetResult();
                try
                {
                    await Task.Delay(TimeSpan.FromSeconds(30), coordinator.ClosingToken);
                }
                catch (OperationCanceledException)
                {
                    observedCancel.TrySetResult();
                    throw;
                }
                return new RpcReplyEnvelope("reply", new RpcResponsePayload("1", true, null, null));
            });

        await handlerStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        coordinator.Dispose();
        coordinator.Dispose();
        coordinator.MarkClosing();

        Assert.True(coordinator.IsClosing);
        Assert.False(coordinator.IsReady);
        Assert.True(coordinator.ClosingToken.IsCancellationRequested);
        await observedCancel.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await handleTask.WaitAsync(TimeSpan.FromSeconds(5));
        Assert.Empty(errors);
    }

    [Fact]
    public void ClosingToken_AfterDispose_ReturnsCanceledTokenWithoutThrowing()
    {
        var coordinator = new WebViewBridgeCoordinator(
            enqueueOnUiThread: action =>
            {
                action();
                return true;
            },
            getMessageTarget: () => new FakeWebViewTarget());

        var tokenBeforeDispose = coordinator.ClosingToken;
        Assert.False(tokenBeforeDispose.IsCancellationRequested);

        coordinator.Dispose();

        Assert.True(tokenBeforeDispose.IsCancellationRequested);

        var tokenAfterDispose = coordinator.ClosingToken;
        Assert.True(tokenAfterDispose.IsCancellationRequested);

        coordinator.Dispose();
        Assert.True(coordinator.ClosingToken.IsCancellationRequested);
    }
}
