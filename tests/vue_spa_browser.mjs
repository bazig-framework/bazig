import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const [baseUrl, chromiumPath, preset] = process.argv.slice(2);
if (!baseUrl || !chromiumPath || !preset) {
  console.error("Usage: node tests/vue_spa_browser.mjs <baseUrl> <chromiumPath> <preset>");
  process.exit(2);
}

const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), "bazig-chrome-"));

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function launchChromium() {
  const args = [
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
  ];
  const proc = spawn(chromiumPath, args, { stdio: ["ignore", "pipe", "pipe"] });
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

  async waitFor(sessionId, expression, label, timeoutMs = 15000) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      const value = await this.eval(sessionId, expression);
      if (value) return value;
      await sleep(50);
    }
    throw new Error(`Timed out waiting for: ${label}`);
  }

  async pressKey(sessionId, key, code, keyCode) {
    await this.send("Input.dispatchKeyEvent", { type: "rawKeyDown", key, code, windowsVirtualKeyCode: keyCode, nativeVirtualKeyCode: keyCode }, sessionId);
    await this.send("Input.dispatchKeyEvent", { type: "keyUp", key, code, windowsVirtualKeyCode: keyCode, nativeVirtualKeyCode: keyCode }, sessionId);
  }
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
  const requests = [];

  cdp.on("Runtime.exceptionThrown", (params) => {
    pageErrors.push(params.exceptionDetails?.text || JSON.stringify(params));
  });
  cdp.on("Runtime.consoleAPICalled", (params) => {
    if (params.type === "error") {
      consoleErrors.push(params.args.map((a) => a.value ?? a.description).join(" "));
    }
  });
  cdp.on("Network.requestWillBeSent", (params) => {
    requests.push(params.request.url);
  });

  await cdp.send("Page.enable", {}, sessionId);
  await cdp.send("Runtime.enable", {}, sessionId);
  await cdp.send("Network.enable", {}, sessionId);

  if (process.argv[5]) {
    const { checkAccount } = await import("./vue_identity_browser.mjs");
    await checkAccount(cdp, sessionId, baseUrl, process.argv[5], process.argv[6] ?? "open");
  } else {
    await checkSpa(cdp, sessionId, requests);
  }

  assert.deepEqual(pageErrors, [], `Uncaught page errors: ${pageErrors.join("; ")}`);
  assert.deepEqual(consoleErrors, [], `Console errors: ${consoleErrors.join("; ")}`);

  ws.close();
  if (!process.argv[5]) console.log(`Chromium verified (${preset}): navigation, keyboard, lazy fr chunk, localized Problem Details, CRUD, RTL dir=rtl`);
} finally {
  proc.kill();
  await sleep(200);
  fs.rmSync(profileDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}

async function checkSpa(cdp, sessionId, requests) {
  await cdp.send("Page.navigate", { url: `${baseUrl}/` }, sessionId);
  await cdp.waitFor(sessionId, `Boolean(document.querySelector('[data-testid="server-meta"]'))`, "server-meta");

  const initial = await cdp.eval(
    sessionId,
    `({
      lang: document.documentElement.lang,
      dir: document.documentElement.dir,
      computedDir: getComputedStyle(document.documentElement).direction,
      preset: document.querySelector('[data-ui-preset]')?.getAttribute('data-ui-preset'),
      heading: document.querySelector('#home-heading')?.textContent?.trim(),
      meta: document.querySelector('[data-testid="server-meta"]')?.textContent?.trim()
    })`,
  );
  assert.equal(initial.lang, "en");
  assert.equal(initial.dir, "ltr");
  assert.equal(initial.computedDir, "ltr");
  assert.equal(initial.preset, preset);
  assert.ok(initial.heading && initial.heading.includes("Typed APIs"), `Unexpected heading: ${initial.heading}`);
  assert.ok(initial.meta && initial.meta.includes("Backend version"), `Unexpected meta: ${initial.meta}`);

  await cdp.pressKey(sessionId, "Tab", "Tab", 9);
  const firstFocused = await cdp.eval(sessionId, `document.activeElement?.getAttribute('href')`);
  assert.equal(firstFocused, "#main-content", `Expected skip link on first Tab, got ${firstFocused}`);

  let reachedTasksLink = false;
  for (let i = 0; i < 10; i += 1) {
    await cdp.pressKey(sessionId, "Tab", "Tab", 9);
    const href = await cdp.eval(sessionId, `document.activeElement?.getAttribute('href')`);
    if (href === "/tasks") {
      reachedTasksLink = true;
      break;
    }
  }
  assert.ok(reachedTasksLink, "Could not reach /tasks link with Tab key");
  await cdp.pressKey(sessionId, "Enter", "Enter", 13);
  await cdp.waitFor(sessionId, `location.pathname === '/tasks' && Boolean(document.querySelector('[data-testid="task-list"]'))`, "tasks page after keyboard Enter");

  const navCurrent = await cdp.eval(sessionId, `document.querySelector('nav a[href="/tasks"]')?.getAttribute('aria-current')`);
  assert.equal(navCurrent, "page");

  const jsBeforeFr = requests.filter((u) => u.includes("/build/assets/") && u.endsWith(".js")).length;
  await cdp.eval(
    sessionId,
    `(() => {
      const sel = document.querySelector('[data-testid="locale-select"]');
      sel.value = 'fr';
      sel.dispatchEvent(new Event('change', { bubbles: true }));
    })()`,
  );
  await cdp.waitFor(sessionId, `document.documentElement.lang === 'fr' && document.querySelector('#tasks-heading')?.textContent?.includes('Tâches')`, "French UI after switching locale");
  const jsAfterFr = requests.filter((u) => u.includes("/build/assets/") && u.endsWith(".js")).length;
  assert.ok(jsAfterFr > jsBeforeFr, `Expected lazy fr catalog chunk fetch (${jsBeforeFr} -> ${jsAfterFr})`);
  assert.equal(await cdp.eval(sessionId, `document.documentElement.dir`), "ltr");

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
  const validation = await cdp.eval(
    sessionId,
    `({
      invalid: document.querySelector('#task-title')?.getAttribute('aria-invalid'),
      describedBy: document.querySelector('#task-title')?.getAttribute('aria-describedby'),
      message: document.querySelector('#task-title-error')?.textContent?.trim()
    })`,
  );
  assert.equal(validation.invalid, "true");
  assert.ok(validation.describedBy?.includes("task-title-error"));
  assert.ok(validation.message?.includes("Le champ Titre"), `Expected French validation error, got: ${validation.message}`);

  await cdp.eval(
    sessionId,
    `(() => {
      const input = document.querySelector('#task-title');
      input.value = 'Verify Chromium SPA';
      input.dispatchEvent(new Event('input', { bubbles: true }));
      document.querySelector('form button[type="submit"]').click();
    })()`,
  );
  await cdp.waitFor(sessionId, `document.body.textContent.includes('Verify Chromium SPA') && !document.querySelector('#task-title-error')`, "created task");

  await cdp.eval(sessionId, `document.querySelector('[data-testid="task-item-3"] button').click()`);
  await cdp.waitFor(sessionId, `document.querySelector('[data-testid="task-item-3"]')?.textContent?.includes('Terminée')`, "toggled task done");
  await cdp.eval(sessionId, `document.querySelectorAll('[data-testid="task-item-3"] button')[1].click()`);
  await cdp.waitFor(sessionId, `!document.querySelector('[data-testid="task-item-3"]')`, "deleted task");

  await cdp.eval(sessionId, `document.querySelector('nav a[href="/settings"]').click()`);
  await cdp.waitFor(sessionId, `location.pathname === '/settings' && Boolean(document.querySelector('[data-testid="locale-btn-ar"]'))`, "settings page with ar button");
  await cdp.eval(sessionId, `document.querySelector('[data-testid="locale-btn-ar"]').click()`);
  await cdp.waitFor(sessionId, `document.documentElement.lang === 'ar' && document.documentElement.dir === 'rtl'`, "RTL Arabic switch");

  const rtl = await cdp.eval(
    sessionId,
    `({
      lang: document.documentElement.lang,
      dir: document.documentElement.dir,
      computedDir: getComputedStyle(document.documentElement).direction,
      layoutDir: document.querySelector('[data-ui-preset]')?.getAttribute('dir')
    })`,
  );
  assert.equal(rtl.lang, "ar");
  assert.equal(rtl.dir, "rtl");
  assert.equal(rtl.computedDir, "rtl");
  assert.equal(rtl.layoutDir, "rtl");
}
