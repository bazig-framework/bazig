import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const [exePath, serverCwd, portStr, chromiumPath, preset] = process.argv.slice(2);
if (!exePath || !serverCwd || !portStr || !chromiumPath || !preset) {
  console.error("Usage: node tests/inertia_browser.mjs <exePath> <cwd> <port> <chromiumPath> <preset>");
  process.exit(2);
}

const baseUrl = `http://127.0.0.1:${portStr}`;
const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), "bazig-inertia-chrome-"));

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function startServer(assetVersion) {
  const proc = spawn(exePath, [], {
    cwd: serverCwd,
    env: {
      ...process.env,
      APP_HOST: "127.0.0.1",
      APP_PORT: portStr,
      APP_ENV: "production",
      // Allow the same-origin restart before the first server's connections age out on Linux.
      BAZIG_DEV_RELOAD: "1",
      BAZIG_ASSET_VERSION: assetVersion,
    },
    // Empty input, as under systemd: the app must keep serving.
    stdio: ["ignore", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`Server start timeout. stdout=${stdout} stderr=${stderr}`)), 15000);
    proc.stdout.setEncoding("utf8");
    proc.stderr.setEncoding("utf8");
    proc.stderr.on("data", (c) => { stderr += c; });
    proc.stdout.on("data", (c) => {
      stdout += c;
      if (stdout.includes(baseUrl)) {
        clearTimeout(timer);
        resolve();
      }
    });
    proc.once("exit", (code) => {
      clearTimeout(timer);
      reject(new Error(`Server exited early (${code}). stdout=${stdout} stderr=${stderr}`));
    });
  });
  return proc;
}

async function stopServer(proc) {
  if (!proc || proc.exitCode !== null) return;
  const exited = new Promise((resolve) => proc.once("exit", resolve));
  proc.kill();
  const winner = await Promise.race([exited.then(() => "exited"), sleep(5000).then(() => "timeout")]);
  if (winner === "timeout") {
    proc.kill("SIGKILL");
    await exited;
  }
}

async function launchChromium() {
  const proc = spawn(
    chromiumPath,
    [
      "--headless=new",
      "--lang=en-US",
      "--disable-gpu",
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-extensions",
      "--disable-background-networking",
      "--remote-debugging-port=0",
      `--user-data-dir=${profileDir}`,
      "about:blank",
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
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
    const res = await this.send(
      "Runtime.evaluate",
      { expression, awaitPromise: true, returnByValue: true },
      sessionId,
    );
    if (res.exceptionDetails) {
      throw new Error(`JS exception: ${res.exceptionDetails.text} ${JSON.stringify(res.exceptionDetails.exception)}`);
    }
    return res.result?.value;
  }

  async waitFor(sessionId, expression, label, timeoutMs = 15000, onTimeout = undefined) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const value = await this.eval(sessionId, expression);
      if (value) return value;
      await sleep(50);
    }
    const extra = onTimeout ? `\n${await onTimeout()}` : "";
    throw new Error(`Timed out waiting for: ${label}${extra}`);
  }

  async pressKey(sessionId, key, code, keyCode) {
    await this.send("Input.dispatchKeyEvent", { type: "rawKeyDown", key, code, windowsVirtualKeyCode: keyCode, nativeVirtualKeyCode: keyCode }, sessionId);
    await this.send("Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode: keyCode, nativeVirtualKeyCode: keyCode }, sessionId);
  }
}

let server = await startServer("v1");
const { proc: chrome, wsUrl } = await launchChromium();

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
  const sentHeaders = [];
  const responseStatuses = [];

  cdp.on("Runtime.exceptionThrown", (params) => {
    pageErrors.push(params.exceptionDetails?.exception?.description || params.exceptionDetails?.text || JSON.stringify(params));
  });
  cdp.on("Runtime.consoleAPICalled", (params) => {
    if (params.type === "error") {
      consoleErrors.push(params.args.map((a) => a.value ?? a.description).join(" "));
    }
  });
  cdp.on("Network.requestWillBeSent", (params) => {
    sentHeaders.push({ url: params.request.url, headers: params.request.headers });
  });
  cdp.on("Network.responseReceived", (params) => {
    responseStatuses.push({ url: params.response.url, status: params.response.status });
  });

  await cdp.send("Page.enable", {}, sessionId);
  await cdp.send("Runtime.enable", {}, sessionId);
  await cdp.send("Network.enable", {}, sessionId);

  const diag = async () => {
    const html = await cdp.eval(sessionId, `document.documentElement.outerHTML.slice(0, 1200)`).catch(() => "");
    return `pageErrors=${JSON.stringify(pageErrors)}\nconsoleErrors=${JSON.stringify(consoleErrors)}\nstatuses=${JSON.stringify(responseStatuses.slice(-10))}\nhtml=${html}`;
  };

  await cdp.send("Page.navigate", { url: `${baseUrl}/` }, sessionId);
  await cdp.waitFor(sessionId, `Boolean(document.querySelector('#home-heading'))`, "home-heading", 15000, diag);
  await cdp.eval(sessionId, `window.__bazigMarker = "initial"`);

  const initial = await cdp.eval(
    sessionId,
    `({
      lang: document.documentElement.lang,
      dir: document.documentElement.dir,
      preset: document.querySelector('[data-ui-preset]')?.getAttribute('data-ui-preset'),
      meta: document.querySelector('[data-testid="server-meta"]')?.textContent?.trim()
    })`,
  );
  assert.equal(initial.lang, "en");
  assert.equal(initial.dir, "ltr");
  assert.equal(initial.preset, preset);
  assert.ok(initial.meta?.includes("Backend version"));

  await cdp.pressKey(sessionId, "Tab", "Tab", 9);
  assert.equal(await cdp.eval(sessionId, `document.activeElement?.getAttribute('href')`), "#main-content");
  let reachedTasks = false;
  for (let i = 0; i < 10; i += 1) {
    await cdp.pressKey(sessionId, "Tab", "Tab", 9);
    if ((await cdp.eval(sessionId, `document.activeElement?.getAttribute('href')`)) === "/tasks") {
      reachedTasks = true;
      break;
    }
  }
  assert.ok(reachedTasks, "Could not reach /tasks with Tab");
  await cdp.pressKey(sessionId, "Enter", "Enter", 13);
  await cdp.waitFor(sessionId, `location.pathname === '/tasks' && Boolean(document.querySelector('[data-testid="task-list"]'))`, "tasks page");
  assert.equal(await cdp.eval(sessionId, `window.__bazigMarker`), "initial", "Expected client-side Inertia visit without full reload");

  const beforeReload = await cdp.eval(sessionId, `document.querySelector('[data-testid="open-meta"]')?.textContent?.trim()`);
  assert.ok(beforeReload?.includes("#1"), `Expected reload #1, got ${beforeReload}`);
  await cdp.eval(sessionId, `document.querySelector('[data-testid="partial-reload-btn"]').click()`);
  await cdp.waitFor(sessionId, `document.querySelector('[data-testid="open-meta"]')?.textContent?.includes('#2')`, "partial reload #2");
  assert.equal(await cdp.eval(sessionId, `window.__bazigMarker`), "initial");
  const partialReq = sentHeaders.find((r) => {
    const h = Object.fromEntries(Object.entries(r.headers).map(([k, v]) => [k.toLowerCase(), String(v)]));
    return h["x-inertia-partial-component"] === "Tasks" && h["x-inertia-partial-data"]?.includes("reload_seq");
  });
  assert.ok(partialReq, "Expected X-Inertia-Partial-Data request");

  await cdp.eval(sessionId, `history.back()`);
  await cdp.waitFor(sessionId, `location.pathname === '/' && Boolean(document.querySelector('#home-heading'))`, "history back to /");
  assert.equal(await cdp.eval(sessionId, `window.__bazigMarker`), "initial");
  await cdp.eval(sessionId, `history.forward()`);
  await cdp.waitFor(sessionId, `location.pathname === '/tasks' && Boolean(document.querySelector('#tasks-heading'))`, "history forward to /tasks");
  assert.equal(await cdp.eval(sessionId, `window.__bazigMarker`), "initial");

  const jsBeforeFr = sentHeaders.filter((r) => r.url.includes("/build/assets/") && r.url.endsWith(".js")).length;
  await cdp.eval(
    sessionId,
    `(() => {
      const sel = document.querySelector('[data-testid="locale-select"]');
      sel.value = 'fr';
      sel.dispatchEvent(new Event('change', { bubbles: true }));
    })()`,
  );
  await cdp.waitFor(sessionId, `document.documentElement.lang === 'fr' && document.querySelector('#tasks-heading')?.textContent?.includes('Tâches')`, "French UI");
  const jsAfterFr = sentHeaders.filter((r) => r.url.includes("/build/assets/") && r.url.endsWith(".js")).length;
  assert.ok(jsAfterFr > jsBeforeFr, `Expected lazy fr catalog chunk (${jsBeforeFr} -> ${jsAfterFr})`);
  await sleep(200);

  await cdp.eval(
    sessionId,
    `(() => {
      const input = document.querySelector('#task-title');
      input.value = 'ab';
      input.dispatchEvent(new Event('input', { bubbles: true }));
      document.querySelector('form button[type="submit"]').click();
    })()`,
  );
  await cdp.waitFor(sessionId, `Boolean(document.querySelector('#task-title-error'))`, "French validation error");
  const errMsg = await cdp.eval(sessionId, `document.querySelector('#task-title-error')?.textContent?.trim()`);
  assert.ok(errMsg?.includes("Le champ Titre"), `Expected localized French validation error, got ${errMsg}`);
  assert.equal(await cdp.eval(sessionId, `document.querySelector('#task-title')?.getAttribute('aria-invalid')`), "true");

  await cdp.eval(
    sessionId,
    `(() => {
      const input = document.querySelector('#task-title');
      input.value = 'Ship Inertia Vue';
      input.dispatchEvent(new Event('input', { bubbles: true }));
      document.querySelector('form button[type="submit"]').click();
    })()`,
  );
  await cdp.waitFor(sessionId, `document.body.textContent.includes('Ship Inertia Vue') && Boolean(document.querySelector('[data-testid="flash-success"]'))`, "created task + flash");
  const flashText = await cdp.eval(sessionId, `document.querySelector('[data-testid="flash-success"]')?.textContent?.trim()`);
  assert.ok(flashText?.includes("Tâche ajoutée"), `Unexpected flash: ${flashText}`);

  await cdp.eval(sessionId, `document.querySelector('[data-testid="task-item-3"] button').click()`);
  await cdp.waitFor(sessionId, `document.querySelector('[data-testid="task-item-3"]')?.textContent?.includes('Terminée')`, "toggled done");
  await cdp.eval(sessionId, `document.querySelectorAll('[data-testid="task-item-3"] button')[1].click()`);
  await cdp.waitFor(sessionId, `!document.querySelector('[data-testid="task-item-3"]')`, "deleted task");

  await cdp.eval(sessionId, `document.querySelector('nav a[href="/settings"]').click()`);
  await cdp.waitFor(sessionId, `location.pathname === '/settings' && document.querySelector('[data-testid="asset-version"]')?.textContent?.includes('v1')`, "settings v1");
  await cdp.eval(sessionId, `document.querySelector('[data-testid="locale-btn-ar"]').click()`);
  await cdp.waitFor(sessionId, `document.documentElement.lang === 'ar' && document.documentElement.dir === 'rtl'`, "RTL Arabic switch");
  assert.equal(await cdp.eval(sessionId, `getComputedStyle(document.documentElement).direction`), "rtl");
  await sleep(200);

  await stopServer(server);
  server = await startServer("v2");
  const markerBefore = await cdp.eval(sessionId, `window.__bazigMarker`);
  assert.equal(markerBefore, "initial");

  await cdp.eval(sessionId, `document.querySelector('nav a[href="/tasks"]').click()`);
  await cdp.waitFor(sessionId, `location.pathname === '/tasks' && window.__bazigMarker === undefined && Boolean(document.querySelector('#tasks-heading'))`, "hard reload after 409 version change");
  assert.ok(responseStatuses.some((r) => r.status === 409), "Expected 409 Conflict response on asset version change");

  await cdp.eval(sessionId, `document.querySelector('nav a[href="/settings"]').click()`);
  await cdp.waitFor(sessionId, `location.pathname === '/settings' && document.querySelector('[data-testid="asset-version"]')?.textContent?.includes('v2')`, "settings v2 after reload");

  assert.deepEqual(pageErrors, [], `Uncaught page errors: ${pageErrors.join("; ")}`);
  assert.deepEqual(consoleErrors, [], `Console errors: ${consoleErrors.join("; ")}`);

  ws.close();
  console.log(`Chromium Inertia verified (${preset}): first load, XHR visit, partial reload, history, lazy fr, localized validation, 303 flash, CRUD, RTL dir=rtl, 409 reload`);
} finally {
  chrome.kill();
  await stopServer(server);
  await sleep(200);
  fs.rmSync(profileDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}
