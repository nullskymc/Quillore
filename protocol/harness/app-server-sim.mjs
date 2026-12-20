#!/usr/bin/env node
import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, "..", "..");
const bin = path.join(repo, "Rust", "target", "debug", "quillore");
const schema = JSON.parse(fs.readFileSync(path.join(repo, "protocol", "rpc-schema.json"), "utf8"));
const expectedIdentity = schema.identity.fingerprint;

assert.ok(fs.existsSync(bin), "Missing compiled quillore binary at " + bin);

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "quillore-sim-"));
const vaultDir = path.join(tmpDir, "vault");
const sockPath = path.join(tmpDir, "app-server.sock");
const token = crypto.randomBytes(32).toString("hex");

function waitForReady(proc) {
  return new Promise((resolve, reject) => {
    let stderr = "";
    const timer = setTimeout(() => reject(new Error("app-server startup timeout: " + stderr)), 10000);
    proc.stderr.on("data", (chunk) => {
      stderr += chunk.toString("utf8");
      if (stderr.includes("READY ")) {
        clearTimeout(timer);
        resolve();
      }
    });
    proc.on("exit", (code) => {
      clearTimeout(timer);
      reject(new Error("app-server exited early with code " + code + ": " + stderr));
    });
  });
}

function connectSocket(p) {
  return new Promise((resolve, reject) => {
    const s = net.createConnection(p, () => resolve(s));
    s.on("error", reject);
  });
}

class LineReader {
  constructor(socket) {
    this.socket = socket;
    this.buf = "";
    this.queue = [];
    this.waiters = [];
    this.closed = false;
    socket.on("data", (chunk) => {
      this.buf += chunk.toString("utf8");
      let idx;
      while ((idx = this.buf.indexOf("\n")) !== -1) {
        const line = this.buf.slice(0, idx).trim();
        this.buf = this.buf.slice(idx + 1);
        if (!line) continue;
        const msg = JSON.parse(line);
        if (this.waiters.length > 0) this.waiters.shift().resolve(msg);
        else this.queue.push(msg);
      }
    });
    socket.on("close", () => {
      this.closed = true;
      while (this.waiters.length > 0) this.waiters.shift().resolve(null);
    });
  }
  next() {
    if (this.queue.length > 0) return Promise.resolve(this.queue.shift());
    if (this.closed) return Promise.resolve(null);
    return new Promise((resolve) => this.waiters.push({ resolve }));
  }
}

const server = spawn(bin, ["--vault", vaultDir, "app-server", "--socket", sockPath, "--token", token], {
  stdio: ["ignore", "pipe", "pipe"],
});

try {
  await waitForReady(server);
  console.log("[1/5] app-server ready on", sockPath);

  // 1. Bad token must be rejected (connection closed without handshake)
  const badSock = await connectSocket(sockPath);
  const badReader = new LineReader(badSock);
  badSock.write("0".repeat(64) + "\n");
  const badMsg = await badReader.next();
  assert.equal(badMsg, null, "bad token should close connection with no reply");
  console.log("[2/5] bad-token rejection verified");

  // 2. Valid token handshake + identity fingerprint match
  const sock = await connectSocket(sockPath);
  const reader = new LineReader(sock);
  sock.write(token + "\n");
  const hs = await reader.next();
  assert.ok(hs && hs.ok === true && hs.method === "handshake", "expected handshake");
  assert.equal(hs.result.identity, expectedIdentity, "identity fingerprint mismatch");
  console.log("[3/5] handshake & identity fingerprint verified:", hs.result.identity);

  const send = (obj) => sock.write(JSON.stringify(obj) + "\n");

  // 3. RPC calls: library.status, items.create, items.list, search.query, sync.status (with sequence -1 feed!)
  send({ sequence: 1, method: "library.status", params: {} });
  const r1 = await reader.next();
  assert.equal(r1.sequence, 1);
  assert.equal(r1.ok, true);
  assert.equal(r1.result.items, 0);

  send({
    sequence: 2,
    method: "items.create",
    params: {
      title: "Tent: Fully Test-Time Adaptation by Entropy Minimization",
      itemType: "conferencePaper",
      year: 2021,
      venue: "ICLR",
    },
  });
  const r2 = await reader.next();
  assert.equal(r2.sequence, 2);
  assert.equal(r2.ok, true);
  const createdKey = r2.result.key;

  send({ sequence: 3, method: "items.list", params: {} });
  const r3 = await reader.next();
  assert.equal(r3.sequence, 3);
  assert.equal(r3.ok, true);
  assert.equal(r3.result.length, 1);

  send({ sequence: 4, method: "search.query", params: { query: "entropy", limit: 10 } });
  const r4 = await reader.next();
  assert.equal(r4.sequence, 4);
  assert.equal(r4.ok, true);
  assert.equal(r4.result.hits.length, 1);
  assert.equal(r4.result.hits[0].itemKey, createdKey);

  send({ sequence: 5, method: "sync.status", params: {} });
  const feedMsg = await reader.next();
  assert.equal(feedMsg.sequence, -1, "expected streaming feed frame (sequence == -1)");
  assert.equal(feedMsg.method, "sync.status");
  const r5 = await reader.next();
  assert.equal(r5.sequence, 5);
  assert.equal(r5.ok, true);
  assert.equal(r5.result.state, "idle");
  console.log("[4/5] RPC calls & streaming feed (seq -1) verified");

  // 4. Bidirectional reverse request (sequence <= -2 embed.compute answered by simulator!)
  send({ sequence: 6, method: "embed.request", params: { texts: ["hello", "quillore"] } });
  const revReq = await reader.next();
  assert.ok(revReq.sequence <= -2, "expected reverse request with sequence <= -2");
  assert.equal(revReq.method, "embed.compute");
  assert.deepEqual(revReq.params.texts, ["hello", "quillore"]);

  // Simulator answers the reverse request (simulating macOS shell CoreML ANE)
  send({
    sequence: revReq.sequence,
    ok: true,
    result: {
      embeddings: [
        [0.6, 0.8],
        [0.8, 0.6],
      ],
    },
  });
  const r6 = await reader.next();
  assert.equal(r6.sequence, 6);
  assert.equal(r6.ok, true);
  assert.equal(r6.result.embeddings.length, 2);
  console.log("[5/5] reverse request (seq " + revReq.sequence + " embed.compute) verified");

  // 5. Graceful shutdown (sequence == 0)
  send({ sequence: 0, method: "shutdown", params: {} });
  const exitCode = await new Promise((resolve) => server.on("exit", resolve));
  assert.equal(exitCode, 0, "expected graceful shutdown exit code 0");
  console.log("ALL SIMULATOR ASSERTIONS PASSED (exit 0)");
} finally {
  if (!server.killed) server.kill("SIGTERM");
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
