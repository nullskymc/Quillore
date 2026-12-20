#!/usr/bin/env node
/**
 * Headless Linux WebApp screenshot harness:
 * 1. Seeds a temporary Quillore Vault using the real Rust `quillore` binary.
 * 2. Boots the real `quillore app-server` over a Unix domain socket.
 * 3. Serves `WebApp/dist` over local HTTP with a live UDS-backed bridge shim.
 * 4. Renders the running Linux WebApp in headless Google Chrome and captures
 *    `/workspace/screenshots/quillore-linux.png`.
 */
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { execFileSync, spawn } from "node:child_process";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, "..", "..");
const bin = path.join(repo, "Rust", "target", "debug", "quillore");
const distDir = path.join(repo, "WebApp", "dist");
const outDir = "/workspace/screenshots";
const outPng = path.join(outDir, "quillore-linux.png");

fs.mkdirSync(outDir, { recursive: true });
const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "quillore-linux-shot-"));
const vaultDir = path.join(tmpDir, "vault");
const sockPath = path.join(tmpDir, "app-server.sock");
const token = crypto.randomBytes(32).toString("hex");

// 1. Seed demo vault with realistic English + Chinese papers using real Rust CLI
const cli = (args) => execFileSync(bin, ["--vault", vaultDir, "--json", ...args], { encoding: "utf8" });
cli(["init"]);
const col = JSON.parse(cli(["collections", "create", "Test-Time Adaptation"]));
cli([
  "add",
  "--title", "Tent: Fully Test-Time Adaptation by Entropy Minimization",
  "--item-type", "conferencePaper",
  "--author", "Wang, Dequan",
  "--author", "Shelhamer, Evan",
  "--year", "2021",
  "--venue", "ICLR",
  "--collection", col.key,
  "--tag", "TTA",
  "--note", "Minimizes prediction entropy over BatchNorm affine parameters at test time.",
]);
cli([
  "add",
  "--title", "MEMO: Test Time Robustness via Adaptation and Augmentation",
  "--item-type", "preprint",
  "--author", "Zhang, Marvin",
  "--year", "2022",
  "--venue", "NeurIPS",
  "--collection", col.key,
  "--tag", "Robustness",
]);
cli([
  "add",
  "--title", "测试时自适应方法综述",
  "--item-type", "journalArticle",
  "--author", "李明",
  "--year", "2024",
  "--venue", "软件学报",
  "--collection", col.key,
  "--tag", "综述",
]);

// 2. Start real app-server over UDS
const appServer = spawn(bin, ["--vault", vaultDir, "app-server", "--socket", sockPath, "--token", token], {
  stdio: ["ignore", "pipe", "pipe"],
});

await new Promise((resolve, reject) => {
  let err = "";
  const timer = setTimeout(() => reject(new Error("app-server timeout: " + err)), 10000);
  appServer.stderr.on("data", (d) => {
    err += d.toString("utf8");
    if (err.includes("READY ")) {
      clearTimeout(timer);
      resolve();
    }
  });
});

// Connect UDS client
const uds = await new Promise((resolve, reject) => {
  const s = net.createConnection(sockPath, () => resolve(s));
  s.on("error", reject);
});
let udsBuf = "";
const pending = new Map();
let nextSeq = 1;
let hsResolve;
const hsReady = new Promise((r) => (hsResolve = r));

uds.on("data", (chunk) => {
  udsBuf += chunk.toString("utf8");
  let idx;
  while ((idx = udsBuf.indexOf("\n")) !== -1) {
    const line = udsBuf.slice(0, idx).trim();
    udsBuf = udsBuf.slice(idx + 1);
    if (!line) continue;
    const msg = JSON.parse(line);
    if (msg.method === "handshake") {
      hsResolve(msg);
      continue;
    }
    if (msg.sequence > 0 && pending.has(msg.sequence)) {
      const { resolve } = pending.get(msg.sequence);
      pending.delete(msg.sequence);
      resolve(msg);
    }
  }
});
uds.write(token + "\n");
await hsReady;

function callAppServer(method, params = {}) {
  return new Promise((resolve) => {
    const seq = nextSeq++;
    pending.set(seq, { resolve });
    uds.write(JSON.stringify({ sequence: seq, method, params }) + "\n");
  });
}

// 3. Local HTTP server serving WebApp/dist + /bridge RPC proxy to live UDS app-server
const mime = {
  ".html": "text/html; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".woff2": "font/woff2",
  ".json": "application/json",
};

const bridgeBootstrap = `<script>
document.documentElement.dataset.platform = "linux";
document.documentElement.dataset.nativeVibrancy = "false";
window.webkit = {
  messageHandlers: {
    quillore: {
      postMessage(req) {
        fetch("/__bridge", {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify(req),
        })
          .then((r) => r.json())
          .then((reply) => window.quillore && window.quillore.__reply && window.quillore.__reply(reply))
          .catch((e) => window.quillore && window.quillore.__reply && window.quillore.__reply({ id: req.id, ok: false, error: { message: String(e) } }));
      }
    }
  }
};
</script>`;

const httpServer = http.createServer(async (req, res) => {
  if (req.method === "POST" && req.url === "/__bridge") {
    let body = "";
    for await (const chunk of req) body += chunk;
    const msg = JSON.parse(body);
    try {
      if (msg.method === "library.snapshot") {
        const [itemsRes, colsRes] = await Promise.all([
          callAppServer("items.list", {}),
          callAppServer("collections.list", {}),
        ]);
        const items = (itemsRes.result || []).map((it) => ({
          key: it.key,
          itemType: it.itemType,
          title: it.title,
          creators: it.creators || [],
          year: it.year ?? null,
          venue: it.venue ?? null,
          doi: it.doi ?? null,
          arxivID: it.arxivId ?? null,
          url: it.url ?? null,
          abstract: it.abstractText ?? null,
          citeKey: it.citeKey ?? null,
          folderRelPath: it.folderRelPath,
          collections: it.collections || [],
          tags: it.tags || [],
          attachments: [],
          notes: [],
          starred: Boolean(it.starred),
          readStatus: it.readStatus ?? null,
          trashedAt: it.trashedAt ?? null,
          createdAt: it.createdAt,
          updatedAt: it.updatedAt,
        }));
        const collections = (colsRes.result || []).map((c) => ({
          key: c.key,
          parentKey: c.parentKey ?? null,
          name: c.name,
        }));
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: msg.id, ok: true, result: { vaultPath: vaultDir, items, collections, tags: [], recentItems: items.slice(0, 5), trashedCount: 0 } }));
        return;
      }
      if (msg.method === "settings.get" || msg.method === "sync.status" || msg.method === "library.status") {
        const r = await callAppServer(msg.method, msg.params || {});
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ id: msg.id, ok: r.ok !== false, result: r.result ?? {} }));
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ id: msg.id, ok: true, result: {} }));
    } catch (e) {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ id: msg.id, ok: false, error: { message: String(e) } }));
    }
    return;
  }

  let reqPath = (req.url || "/").split("?")[0];
  if (reqPath === "/") reqPath = "/index.html";
  const filePath = path.join(distDir, reqPath);
  if (!fs.existsSync(filePath) || !fs.statSync(filePath).isFile()) {
    res.writeHead(404);
    res.end("Not found");
    return;
  }
  const ext = path.extname(filePath);
  res.writeHead(200, { "content-type": mime[ext] || "application/octet-stream" });
  if (reqPath === "/index.html") {
    const html = fs.readFileSync(filePath, "utf8").replace("<head>", "<head>" + bridgeBootstrap);
    res.end(html);
  } else {
    fs.createReadStream(filePath).pipe(res);
  }
});

await new Promise((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
const port = httpServer.address().port;

try {
  await new Promise((resolve, reject) => {
    const chrome = spawn(
      "/usr/bin/google-chrome",
      [
        "--headless=new",
        "--no-sandbox",
        "--disable-gpu",
        "--window-size=1440,900",
        "--disable-dev-shm-usage",
        "--disable-background-networking",
        "--hide-scrollbars",
        "--virtual-time-budget=3000",
        "--screenshot=" + outPng,
        "http://127.0.0.1:" + port + "/",
      ],
      { stdio: "pipe" },
    );
    const timer = setTimeout(() => {
      chrome.kill("SIGKILL");
      reject(new Error("google-chrome screenshot timed out"));
    }, 30000);
    chrome.on("exit", (code) => {
      clearTimeout(timer);
      if (code === 0) resolve();
      else reject(new Error("google-chrome exited with code " + code));
    });
  });
  const stat = fs.statSync(outPng);
  console.log("Captured Linux screenshot:", outPng, "(" + stat.size + " bytes)");
} finally {
  httpServer.close();
  uds.write(JSON.stringify({ sequence: 0, method: "shutdown", params: {} }) + "\n");
  uds.end();
  if (!appServer.killed) appServer.kill("SIGTERM");
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
