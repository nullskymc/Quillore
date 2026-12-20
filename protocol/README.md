# Quillore protocol contract

`rpc-schema.json` is the Stage 0 contract for the bridge between the WebApp and its host. It records the RPC surface that the macOS shell implements today, so later hosts (a Rust `app-server`, Windows, Linux) can implement the same names.

## Current bridge (macOS)

- Request: `{ id, method, params? }`, posted by the page to `webkit.messageHandlers.quillore`.
- Response: `{ id, ok, result?, error? }`, delivered by evaluating `window.quillore.__reply(response)`. `error` is `{ message, category? }` or a string.
- Events: `window.quillore.__event(name, payload)`, or `__event({ type: "vaultDidChange" })`.
- Unknown methods answer `ok: false` with message `Unknown method: <method>`.
- The WebApp reaches the host through `WebApp/src/lib/transport.ts`.

## Catalog

- 91 RPC methods, grouped by domain in `methods`. Each entry has:
  - `owner`: `app-server` for data, sync, search, and storage work that a cross-platform core can own; `shell` for native UI, PDFKit reader, window, picker, file manager, and clipboard work that stays in the platform shell.
  - `calledByWebApp`: whether `WebApp/src` calls it today. `ping` is handled by the shell but not called by the WebApp.
- 14 host events in `events`. `window.externalDropError` is emitted by the macOS shell but not handled by the WebApp today.
- `errorCategories` lists the categories the shell returns.

The owner split is a planning label for later stages, not a change in behavior.

## Identity fingerprint

`identity.fingerprint` is the SHA-256 of the sorted signature list:

1. One line `method <name>` per RPC, one line `event <name>` per event.
2. Sort lines by Unicode code point, join with LF, end with LF, encode UTF-8.
3. SHA-256, lowercase hex.

`identity.canonicalLines` stores the exact lines. `WebApp/src/lib/protocol.ts` implements the same computation.

## Planned app-server framing (not implemented yet)

JSON-Lines over a Unix domain socket on macOS and Linux, or a named pipe on Windows.

| Sequence | Kind | Examples |
| --- | --- | --- |
| first line | 32-byte hex token auth, 5 s timeout | |
| `== 0` | one-way notification | `shutdown`, `vault.changed`, `cancel` |
| `> 0` | RPC request/response, response echoes the sequence | catalog methods |
| `== -1` | server streaming feed | `sync.status`, `ingest.progress`, `model.progress` |
| `<= -2` | reverse request from app-server to shell | `embed.compute` |

## Checks

`WebApp/tests/protocol-contract.test.ts` checks that:

- every `callBridge("...")` method in `WebApp/src` exists in the schema;
- the schema method list equals the `BridgeMethod` union in `WebApp/src/types.ts`;
- every event the shell emits is listed;
- the stored fingerprint matches a recomputation.
