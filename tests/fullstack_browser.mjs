import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const [baseUrl, chromiumPath, logPath] = process.argv.slice(2);
if (!baseUrl || !chromiumPath || !logPath) {
  console.error("Usage: node tests/fullstack_browser.mjs <baseUrl> <chromiumPath> <serverLogPath>");
  process.exit(2);
}

const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), "bazig-fullstack-chrome-"));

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
    const res = await this.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, sessionId);
    if (res.exceptionDetails) {
      throw new Error(`JS exception: ${res.exceptionDetails.text} ${JSON.stringify(res.exceptionDetails.exception)}`);
    }
    return res.result?.value;
  }

  async waitFor(sessionId, expression, label, timeoutMs = 20000) {
    const deadline = Date.now() + timeoutMs;
    let lastError;
    while (Date.now() < deadline) {
      try {
        const value = await this.eval(sessionId, expression);
        if (value) return value;
      } catch (error) {
        lastError = error;
      }
      await sleep(50);
    }
    throw new Error(`Timed out waiting for: ${label}${lastError ? ` (${lastError.message})` : ""}`);
  }
}

function readCode(email) {
  const text = fs.readFileSync(logPath, "utf8");
  const lines = text.split(/\r?\n/);
  for (const line of lines) {
    if (!line.includes("verify_email") || !line.includes(email)) continue;
    const match = /([0-9a-f]{64})/.exec(line);
    if (match?.[1]) return match[1];
  }
  return null;
}

async function waitCode(email, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const code = readCode(email);
    if (code) return code;
    await sleep(50);
  }
  throw new Error(`Timed out waiting for verification code for ${email}`);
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
  cdp.on("Runtime.exceptionThrown", (params) => {
    pageErrors.push(params.exceptionDetails?.text || JSON.stringify(params));
  });
  cdp.on("Runtime.consoleAPICalled", (params) => {
    if (params.type === "error") consoleErrors.push(params.args.map((a) => a.value ?? a.description).join(" "));
  });
  await cdp.send("Page.enable", {}, sessionId);
  await cdp.send("Runtime.enable", {}, sessionId);
  await cdp.send("Network.enable", {}, sessionId);

  const evaluate = (expression) => cdp.eval(sessionId, expression);
  const waitFor = (expression, label, timeoutMs) => cdp.waitFor(sessionId, expression, label, timeoutMs);

  async function navigate(pathname, readyExpression, label) {
    await cdp.send("Page.navigate", { url: baseUrl + pathname }, sessionId);
    await waitFor(
      `location.pathname === ${JSON.stringify(pathname)} && document.readyState === "complete"`,
      `load ${pathname}`,
    );
    if (readyExpression) await waitFor(readyExpression, label || pathname);
  }

  async function click(selector) {
    await waitFor(`Boolean(document.querySelector(${JSON.stringify(selector)}))`, selector);
    return evaluate(`(() => {
      const element = document.querySelector(${JSON.stringify(selector)});
      if (element.disabled) throw new Error(${JSON.stringify(`Disabled element: ${selector}`)});
      element.click();
      return true;
    })()`);
  }

  async function setValue(selector, value) {
    await evaluate(`(() => {
      const element = document.querySelector(${JSON.stringify(selector)});
      if (!element) throw new Error(${JSON.stringify(`Missing element: ${selector}`)});
      const proto = element instanceof HTMLTextAreaElement
        ? HTMLTextAreaElement.prototype
        : element instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(proto, "value").set;
      setter.call(element, ${JSON.stringify(value)});
      element.dispatchEvent(new Event("input", { bubbles: true }));
      element.dispatchEvent(new Event("change", { bubbles: true }));
      return element.value;
    })()`);
  }

  async function registerAndLogin(name, email, expectEmptyProjects) {
    await navigate("/register", `Boolean(document.querySelector('[data-testid="account-username"]'))`, "register form");
    const form = await evaluate(`({
      action: document.querySelector("form").getAttribute("action"),
      csrf: document.querySelector('input[name="_csrf"]')?.value ?? "",
      lang: document.documentElement.lang,
    })`);
    assert.equal(form.action, "/register");
    assert.match(form.csrf, /^[0-9a-f]{64}$/);
    await setValue('[data-testid="account-username"]', name);
    await setValue('[data-testid="account-email"]', email);
    await setValue('[data-testid="account-password"]', "a long browser passphrase");
    await click('[data-testid="account-submit"]');
    await waitFor(`location.pathname === "/verify" && Boolean(document.querySelector('[data-testid="account-code"]'))`, "verify form");
    const code = await waitCode(email);
    await setValue('[data-testid="account-code"]', code);
    await click('[data-testid="account-submit"]');
    await waitFor(`location.pathname === "/login" && Boolean(document.querySelector('[data-testid="account-email"]'))`, "login form after verify");
    await setValue('[data-testid="account-email"]', email);
    await setValue('[data-testid="account-password"]', "a long browser passphrase");
    await click('[data-testid="account-submit"]');
    await waitFor(`location.pathname === "/" && Boolean(document.querySelector('[data-testid="project-list"]'))`, "projects after login");
    if (expectEmptyProjects) {
      await waitFor(`document.querySelectorAll('[data-testid^="project-item-"]').length === 0`, "no visible projects");
    }
  }

  async function login(email) {
    await navigate("/login", `Boolean(document.querySelector('[data-testid="account-email"]'))`, "login form");
    await setValue('[data-testid="account-email"]', email);
    await setValue('[data-testid="account-password"]', "a long browser passphrase");
    await click('[data-testid="account-submit"]');
    await waitFor(`location.pathname === "/" && Boolean(document.querySelector('[data-testid="project-list"]'))`, "projects after login");
  }

  async function logout() {
    await navigate("/account", `Boolean(document.querySelector('[data-testid="account-logout"]'))`, "account page");
    await click('[data-testid="account-logout"]');
    await waitFor(`location.pathname === "/login" && Boolean(document.querySelector('[data-testid="account-email"]'))`, "login after logout");
  }

  // Alice registers and verifies through native forms with CSRF.
  await registerAndLogin("alice", "alice@example.test", true);
  assert.equal(await evaluate(`document.querySelector('a[href="#main-content"]') !== null`), true);

  await setValue('[data-testid="locale-select"]', "fr");
  await waitFor(`document.documentElement.lang === "fr" && document.querySelector("h1")?.textContent?.includes("Projets")`, "French projects page");
  await waitFor(`Boolean(document.querySelector('[data-testid="project-create-form"]'))`, "French create form");
  const frenchCreate = await evaluate(`({
    title: document.querySelector('label[for="project-create-title"]')?.textContent?.trim(),
    submit: document.querySelector('[data-testid="project-create-submit"]')?.textContent?.trim(),
    heading: document.querySelector("h1")?.textContent?.trim(),
  })`);
  assert.equal(frenchCreate.title, "Titre");
  assert.equal(frenchCreate.submit, "Créer le projet");
  assert.equal(frenchCreate.heading, "Projets");

  await setValue('[data-testid="project-create-title"]', "ab");
  await click('[data-testid="project-create-submit"]');
  await waitFor(`document.querySelector('[data-testid="project-create-title-error"]')?.textContent?.includes("Le champ Titre doit contenir au moins 3 octets.")`, "French validation error");
  const invalidField = await evaluate(`({
    invalid: document.querySelector('[data-testid="project-create-title"]')?.getAttribute("aria-invalid"),
    describedBy: document.querySelector('[data-testid="project-create-title"]')?.getAttribute("aria-describedby"),
  })`);
  assert.equal(invalidField.invalid, "true");
  assert.ok(invalidField.describedBy?.includes("project-create-title-error"));

  await setValue('[data-testid="project-create-title"]', "Browser project");
  await setValue('[data-testid="project-create-summary"]', "Created from Chromium");
  await click('[data-testid="project-create-submit"]');
  await waitFor(`Boolean(document.querySelector('[data-testid="project-item-1"]')) && document.querySelector('[data-testid="project-title-1"]')?.textContent?.includes("Browser project")`, "created project row");
  await waitFor(`document.querySelector('[data-testid="project-status-1"]')?.textContent?.includes("Brouillon")`, "draft status in French");
  await waitFor(`document.querySelector('[data-testid="project-notice"]')?.textContent?.includes("Projet créé")`, "creation notice");

  await setValue('[data-testid="locale-select"]', "en");
  await waitFor(`document.documentElement.lang === "en" && document.querySelector("h1")?.textContent?.includes("Projects")`, "English projects page");
  await click('[data-testid="project-edit-1"]');
  await waitFor(`Boolean(document.querySelector('[data-testid="project-edit-form-1"]'))`, "edit form");
  await setValue('[data-testid="project-edit-title-1"]', "Edited browser project");
  await click('[data-testid="project-edit-save-1"]');
  await waitFor(`document.querySelector('[data-testid="project-title-1"]')?.textContent?.includes("Edited browser project")`, "edited title");

  await logout();
  await registerAndLogin("bob", "bob@example.test", true);
  await logout();

  await login("alice@example.test");
  await click('[data-testid="project-publish-1"]');
  await waitFor(`document.querySelector('[data-testid="project-status-1"]')?.textContent?.includes("Published")`, "published status");
  await logout();

  await login("bob@example.test");
  await waitFor(`Boolean(document.querySelector('[data-testid="project-item-1"]'))`, "published project visible to Bob");
  const bobControls = await evaluate(`({
    edit: document.querySelector('[data-testid="project-edit-1"]'),
    publish: document.querySelector('[data-testid="project-publish-1"]'),
    delete: document.querySelector('[data-testid="project-delete-1"]'),
  })`);
  assert.equal(bobControls.edit, null);
  assert.equal(bobControls.publish, null);
  assert.equal(bobControls.delete, null);
  await navigate("/inbox", `Boolean(document.querySelector('[data-testid="inbox-list"]'))`, "Bob inbox");
  const inbox = await evaluate(`({
    data: document.querySelector('[data-testid="inbox-data-1"]')?.textContent ?? document.body.textContent,
    unread: document.querySelector('[data-testid="inbox-unread"]')?.textContent?.trim(),
  })`);
  assert.ok(inbox.data.includes("Edited browser project"), inbox.data);
  assert.ok(inbox.unread?.includes("1 unread notification"), inbox.unread);
  await click('[data-testid="inbox-mark-all"]');
  await waitFor(`document.querySelector('[data-testid="inbox-unread"]')?.textContent?.includes("No unread notifications")`, "inbox marked read");
  await logout();

  await login("alice@example.test");
  await click('[data-testid="project-unpublish-1"]');
  await waitFor(`document.querySelector('[data-testid="project-status-1"]')?.textContent?.includes("Draft")`, "unpublished status");
  await click('[data-testid="project-delete-1"]');
  await waitFor(`!document.querySelector('[data-testid="project-item-1"]')`, "deleted project removed");
  await navigate("/", `Boolean(document.querySelector('[data-testid="project-list"]'))`, "reload projects");
  assert.equal(await evaluate(`Boolean(document.querySelector('[data-testid="project-item-1"]'))`), false);

  assert.deepEqual(pageErrors, [], `Uncaught page errors: ${pageErrors.join("; ")}`);
  assert.deepEqual(consoleErrors, [], `Console errors: ${consoleErrors.join("; ")}`);
  ws.close();
  console.log("fullstack browser verified: auth, fr/en, validation, generated client CRUD, policy, notification delivery, inbox and logout");
} finally {
  proc.kill();
  await sleep(200);
  fs.rmSync(profileDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}
