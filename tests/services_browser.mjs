import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const [baseUrl, token, exe] = process.argv.slice(2);
if (!baseUrl || !token || !exe) {
  console.error("Usage: node tests/services_browser.mjs <baseUrl> <adminToken> <servicesBinary>");
  process.exit(2);
}
const chromium = process.env.CHROME_PATH ?? process.env.BAZIG_CHROMIUM ??
  (process.platform === "win32" ? "C:/Program Files/Google/Chrome/Application/chrome.exe" : "google-chrome");
const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), "bazig-services-chrome-"));
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function launchChromium() {
  const proc = spawn(chromium, [
    "--headless=new",
    "--disable-gpu",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-extensions",
    "--disable-background-networking",
    "--remote-debugging-port=0",
    `--user-data-dir=${profileDir}`,
    "about:blank",
  ], { stdio: ["ignore", "pipe", "pipe"] });
  let stderr = "";
  const wsUrl = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Chromium DevTools timeout. stderr:\n${stderr}`)), 20000);
    proc.stderr.setEncoding("utf8");
    proc.stderr.on("data", (chunk) => {
      stderr += chunk;
      const match = /DevTools listening on (ws:\/\/[^\s]+)/.exec(stderr);
      if (match?.[1]) {
        clearTimeout(timer);
        resolve(match[1]);
      }
    });
    proc.once("exit", (code) => {
      clearTimeout(timer);
      reject(new Error(`Chromium exited early (${code}). stderr:\n${stderr}`));
    });
  });
  return { proc, wsUrl };
}

class CdpClient {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map();
    ws.addEventListener("message", (event) => {
      const msg = JSON.parse(String(event.data));
      if (msg.id) {
        const entry = this.pending.get(msg.id);
        if (!entry) return;
        this.pending.delete(msg.id);
        if (msg.error) entry.reject(new Error(`${msg.error.message} (${msg.error.code})`));
        else entry.resolve(msg.result);
      } else if (msg.method) {
        const set = this.listeners.get(msg.method);
        if (set) for (const fn of set) fn(msg.params);
      }
    });
  }

  on(method, fn) {
    if (!this.listeners.has(method)) this.listeners.set(method, new Set());
    this.listeners.get(method).add(fn);
  }

  send(method, params = {}, sessionId = undefined) {
    const id = this.nextId++;
    const payload = sessionId ? { id, method, params, sessionId } : { id, method, params };
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify(payload));
    });
  }

  async eval(sessionId, expression) {
    const res = await this.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, sessionId);
    if (res.exceptionDetails) {
      throw new Error(`JS exception: ${res.exceptionDetails.text} ${JSON.stringify(res.exceptionDetails.exception)}`);
    }
    return res.result?.value;
  }

  async waitFor(sessionId, expression, label, timeoutMs = 15000) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const value = await this.eval(sessionId, expression);
      if (value) return value;
      await sleep(50);
    }
    throw new Error(`Timed out waiting for: ${label}`);
  }
}

async function api(pathname, method, body) {
  const response = await fetch(baseUrl + pathname, {
    method,
    headers: { Authorization: `Bearer ${token}`, ...(body ? { "Content-Type": "application/json" } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  return { status: response.status, data: await response.json().catch(() => null) };
}

const { proc, wsUrl } = await launchChromium();
try {
  const ws = new WebSocket(wsUrl);
  await new Promise((resolve, reject) => {
    ws.addEventListener("open", resolve, { once: true });
    ws.addEventListener("error", reject, { once: true });
  });
  const cdp = new CdpClient(ws);
  const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
  const consoleErrors = [];
  const pageErrors = [];
  cdp.on("Runtime.exceptionThrown", (params) => pageErrors.push(params.exceptionDetails?.text || JSON.stringify(params)));
  cdp.on("Runtime.consoleAPICalled", (params) => {
    if (params.type === "error") consoleErrors.push(params.args.map((a) => a.value ?? a.description).join(" "));
  });
  await cdp.send("Page.enable", {}, sessionId);
  await cdp.send("Runtime.enable", {}, sessionId);

  await cdp.send("Page.navigate", { url: `${baseUrl}/` }, sessionId);
  await cdp.waitFor(sessionId, `document.body?.dataset.stream === "ready"`, "SSE ready event");
  const initial = await cdp.eval(sessionId, `document.querySelector('[data-testid="notification-badge"]')?.textContent`);
  assert.equal(initial, "0", "badge should start at zero");

  const created = await api("/articles", "POST", { title: "Live badge proof" });
  assert.equal(created.status, 201, JSON.stringify(created));
  const published = await api(`/articles/${created.data.id}/publish`, "POST");
  assert.equal(published.status, 202, JSON.stringify(published));

  const worker = spawnSync(exe, ["queue:work", "--stop-when-empty"], {
    env: process.env,
    encoding: "utf8",
    timeout: 30000,
  });
  assert.equal(worker.status, 0, `worker failed: ${worker.stdout}\n${worker.stderr}`);

  const count = await cdp.waitFor(
    sessionId,
    `document.querySelector('[data-testid="notification-badge"]')?.textContent === "1"`,
    "badge increment over SSE",
  );
  assert.equal(count, true);
  const text = await cdp.eval(sessionId, `document.querySelector('[data-testid="notification-events"]')?.textContent`);
  assert.match(text, /Live badge proof/);
  assert.match(text, /#7/);

  assert.deepEqual(pageErrors, [], `Uncaught page errors: ${pageErrors.join("; ")}`);
  assert.deepEqual(consoleErrors, [], `Console errors: ${consoleErrors.join("; ")}`);
  console.log("Chromium verified: queue worker notification reached the live badge through Redis");
  ws.close();
} finally {
  proc.kill();
  await sleep(200);
  fs.rmSync(profileDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}
