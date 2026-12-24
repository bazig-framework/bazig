import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const [baseUrl, chromiumPath] = process.argv.slice(2);
if (!baseUrl || !chromiumPath) {
  console.error("Usage: node tests/journal_editor_browser.mjs <baseUrl> <chromiumPath>");
  process.exit(2);
}

const PNG_B64 = Buffer.from([
  0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
  ...Array.from({ length: 64 }, (_, index) => index),
]).toString("base64");

const profileDir = fs.mkdtempSync(path.join(os.tmpdir(), "bazig-journal-chrome-"));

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
    if (params.type === "error") {
      consoleErrors.push(params.args.map((a) => a.value ?? a.description).join(" "));
    }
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

  async function typeText(text) {
    await cdp.send("Input.insertText", { text }, sessionId);
  }

  await navigate("/login", `Boolean(document.querySelector("#username"))`);
  await setValue("#username", "checker");
  await setValue("#password", "checker passphrase");
  await evaluate(`document.querySelector('form[action="/login"]').requestSubmit()`);
  await waitFor(`location.pathname === "/admin" && Boolean(document.querySelector("table"))`, "admin after sign-in");

  await cdp.send("Network.setExtraHTTPHeaders", { headers: { "Accept-Language": "fr" } }, sessionId);
  await navigate(
    "/admin/articles/new",
    `Boolean(document.querySelector('[data-testid="editor-bold"]'))`,
    "French editor",
  );
  const french = await evaluate(`({
    lang: document.documentElement.lang,
    dir: document.documentElement.dir,
    heading: document.querySelector("h1")?.textContent?.trim(),
    bold: document.querySelector('[data-testid="editor-bold"]')?.getAttribute("aria-label")
      || document.querySelector('[data-testid="editor-bold"]')?.getAttribute("title"),
    titleLabel: document.querySelector('label[for="title"]')?.textContent?.trim(),
  })`);
  assert.equal(french.lang, "fr");
  assert.equal(french.dir, "ltr");
  assert.equal(french.heading, "Nouvel article");
  assert.equal(french.bold, "Gras");
  assert.equal(french.titleLabel, "Titre");
  await cdp.send("Network.setExtraHTTPHeaders", { headers: {} }, sessionId);

  await navigate(
    "/admin/articles/new",
    `document.querySelector("[data-journal-editor]")?.classList.contains("is-enhanced") && Boolean(document.querySelector(".ProseMirror"))`,
    "editor mounted",
  );
  const mounted = await evaluate(`(() => {
    const textarea = document.querySelector("#body");
    const style = getComputedStyle(textarea);
    return {
      display: style.display,
      value: textarea.value,
      editable: document.querySelector(".ProseMirror")?.getAttribute("contenteditable"),
      toolbarButtons: document.querySelectorAll('[data-testid="editor-toolbar"] button').length,
    };
  })()`);
  assert.equal(mounted.display, "none");
  assert.equal(mounted.value, "");
  assert.equal(mounted.editable, "true");
  assert.ok(mounted.toolbarButtons >= 8, `Expected toolbar buttons, got ${mounted.toolbarButtons}`);

  await setValue("#title", "Browser story");
  await setValue("#summary", "Browser summary");

  await evaluate(`(() => {
    const surface = document.querySelector(".ProseMirror");
    surface.focus();
    const range = document.createRange();
    range.selectNodeContents(surface);
    range.collapse(false);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    return true;
  })()`);
  await typeText("Intro paragraph ");
  await click('[data-testid="editor-bold"]');
  await typeText("strong text");
  await click('[data-testid="editor-bold"]');
  await typeText(" and ");

  await click('[data-testid="editor-link"]');
  await waitFor(`Boolean(document.querySelector('[data-testid="editor-link-dialog"]'))`, "link dialog");
  await setValue('[data-testid="editor-link-url"]', "/articles/other");
  await setValue('[data-testid="editor-link-title"]', "Read more");
  await click('[data-testid="editor-link-apply"]');
  await waitFor(`Boolean(document.querySelector('.ProseMirror a[href="/articles/other"]'))`, "link inserted");
  const insertedLink = await evaluate(`(() => {
    const link = document.querySelector('.ProseMirror a[href="/articles/other"]');
    return { title: link?.getAttribute("title"), text: link?.textContent };
  })()`);
  assert.equal(insertedLink.title, "Read more");
  assert.ok(insertedLink.text?.length > 0);

  await click('[data-testid="editor-image"]');
  await waitFor(`Boolean(document.querySelector('[data-testid="editor-image-dialog"]'))`, "image dialog");
  await evaluate(`(() => {
    const bytes = Uint8Array.from(atob(${JSON.stringify(PNG_B64)}), (c) => c.charCodeAt(0));
    const input = document.querySelector('[data-testid="editor-image-upload"]');
    if (!input) throw new Error("Missing image upload input");
    const transfer = new DataTransfer();
    transfer.items.add(new File([bytes], "browser.png", { type: "image/png" }));
    input.files = transfer.files;
    input.dispatchEvent(new Event("change", { bubbles: true }));
    return input.files.length;
  })()`);
  const optionReady = `(() => {
    const select = document.querySelector('[data-testid="editor-image-select"]');
    return Boolean(select && [...select.options].some((option) => option.value.startsWith("/media/")));
  })()`;
  try {
    await waitFor(optionReady, "uploaded image option", 2500);
  } catch {
    const uploadButton = '[data-testid="editor-image-upload-button"]';
    if (await evaluate(`Boolean(document.querySelector(${JSON.stringify(uploadButton)}))`)) await click(uploadButton);
    await waitFor(optionReady, "uploaded image after upload button");
  }
  const uploaded = await evaluate(`(() => {
    const select = document.querySelector('[data-testid="editor-image-select"]');
    const option = [...select.options].find((item) => item.value.startsWith("/media/"));
    select.value = option.value;
    select.dispatchEvent(new Event("input", { bubbles: true }));
    select.dispatchEvent(new Event("change", { bubbles: true }));
    return { src: option.value, label: option.textContent };
  })()`);
  assert.match(uploaded.src, /^\/media\/[0-9a-f]{32}\.png$/);
  await setValue('[data-testid="editor-image-alt"]', "Uploaded image");
  await setValue('[data-testid="editor-image-caption"]', "A caption");
  await click('[data-testid="editor-image-insert"]');
  await waitFor(
    `Boolean(document.querySelector('.ProseMirror figure img[alt="Uploaded image"]')) && Boolean(document.querySelector('.ProseMirror figcaption'))`,
    "figure inserted",
  );
  const figure = await evaluate(`(() => {
    const node = document.querySelector('.ProseMirror figure');
    return {
      src: node?.querySelector("img")?.getAttribute("src"),
      alt: node?.querySelector("img")?.getAttribute("alt"),
      caption: node?.querySelector("figcaption")?.textContent,
    };
  })()`);
  assert.equal(figure.src, uploaded.src);
  assert.equal(figure.alt, "Uploaded image");
  assert.equal(figure.caption, "A caption");

  await click('[data-testid="editor-source"]');
  await waitFor(`Boolean(document.querySelector('[data-testid="editor-source-input"]'))`, "source mode");
  const sourceBefore = await evaluate(`document.querySelector('[data-testid="editor-source-input"]').value`);
  assert.ok(sourceBefore.includes("<figure>"), sourceBefore);
  assert.ok(sourceBefore.includes("<figcaption>A caption</figcaption>"), sourceBefore);
  assert.ok(sourceBefore.includes('href="/articles/other"'), sourceBefore);
  assert.ok(sourceBefore.includes('title="Read more"'), sourceBefore);
  assert.ok(sourceBefore.includes("strong text"), sourceBefore);
  await evaluate(`(() => {
    const textarea = document.querySelector('[data-testid="editor-source-input"]');
    const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, "value").set;
    setter.call(textarea, textarea.value + '<p>Source paragraph with <em>emphasis</em></p>');
    textarea.dispatchEvent(new Event("input", { bubbles: true }));
    return true;
  })()`);
  await click('[data-testid="editor-source"]');
  await waitFor(
    `Boolean(document.querySelector(".ProseMirror")) && document.querySelector(".ProseMirror").textContent.includes("Source paragraph with")`,
    "source back to visual",
  );
  const visual = await evaluate(`({
    emphasis: document.querySelector(".ProseMirror em")?.textContent,
    strong: document.querySelector(".ProseMirror strong")?.textContent,
  })`);
  assert.equal(visual.emphasis, "emphasis");
  assert.equal(visual.strong, "strong text");

  await click('button[name="intent"][value="save"]');
  await waitFor(
    `location.pathname === "/admin/articles/1/edit" && document.querySelector("[data-journal-editor]")?.classList.contains("is-enhanced")`,
    "saved draft redirect",
  );
  const saved = await evaluate(`({
    title: document.querySelector("#title")?.value,
    body: document.querySelector("#body")?.value,
  })`);
  assert.equal(saved.title, "Browser story");
  assert.ok(saved.body.includes("<figure>"), saved.body);
  assert.ok(saved.body.includes("<figcaption>A caption</figcaption>"), saved.body);
  assert.ok(saved.body.includes('href="/articles/other"'), saved.body);
  assert.ok(saved.body.includes('title="Read more"'), saved.body);
  assert.ok(saved.body.includes("Source paragraph with"), saved.body);

  await navigate("/admin/articles/1/preview", `Boolean(document.querySelector(".body figure"))`, "preview figure");
  const preview = await evaluate(`(() => {
    const body = document.querySelector(".body");
    const node = body.querySelector("figure");
    const link = body.querySelector('a[href="/articles/other"]');
    return {
      src: node?.querySelector("img")?.getAttribute("src"),
      alt: node?.querySelector("img")?.getAttribute("alt"),
      caption: node?.querySelector("figcaption")?.textContent,
      linkTitle: link?.getAttribute("title"),
      strong: body.querySelector("strong")?.textContent,
      text: body.textContent,
    };
  })()`);
  assert.equal(preview.src, uploaded.src);
  assert.equal(preview.alt, "Uploaded image");
  assert.equal(preview.caption, "A caption");
  assert.equal(preview.linkTitle, "Read more");
  assert.equal(preview.strong, "strong text");
  assert.ok(preview.text.includes("Source paragraph with"));

  await navigate("/admin", `Boolean(document.querySelector("table"))`, "admin list");
  await evaluate(`(() => {
    const row = [...document.querySelectorAll("tr")].find((item) => item.textContent.includes("Browser story"));
    if (!row) throw new Error("Missing article row");
    const form = row.querySelector('form[action$="/publish"]');
    if (!form) throw new Error("Missing publish form");
    form.querySelector("button").click();
    return true;
  })()`);
  await waitFor(
    `location.pathname === "/admin/articles/1/edit" && document.querySelector("[data-journal-editor]")?.classList.contains("is-enhanced")`,
    "published redirect",
  );
  await navigate("/articles/browser-story", `Boolean(document.querySelector(".body figure"))`, "public article");
  const publicPage = await evaluate(`(() => {
    const body = document.querySelector(".body");
    return {
      image: body.querySelector("figure img")?.getAttribute("src"),
      caption: body.querySelector("figcaption")?.textContent,
      linkTitle: body.querySelector('a[href="/articles/other"]')?.getAttribute("title"),
      strong: body.querySelector("strong")?.textContent,
      text: body.textContent,
    };
  })()`);
  assert.equal(publicPage.image, uploaded.src);
  assert.equal(publicPage.caption, "A caption");
  assert.equal(publicPage.linkTitle, "Read more");
  assert.equal(publicPage.strong, "strong text");
  assert.ok(publicPage.text.includes("Source paragraph with"));

  await cdp.send("Emulation.setScriptExecutionDisabled", { value: true }, sessionId);
  await cdp.send("Page.navigate", { url: `${baseUrl}/admin/articles/1/edit` }, sessionId);
  await sleep(500);
  const fallback = await evaluate(`(() => {
    const shell = document.querySelector("[data-journal-editor]");
    const textarea = document.querySelector("#body");
    return {
      enhanced: shell?.classList.contains("is-enhanced") ?? null,
      toolbar: Boolean(document.querySelector('[data-testid="editor-toolbar"]')),
      display: textarea ? getComputedStyle(textarea).display : null,
      value: textarea?.value ?? "",
    };
  })()`);
  assert.equal(fallback.enhanced, false);
  assert.equal(fallback.toolbar, false);
  assert.notEqual(fallback.display, "none");
  assert.ok(fallback.value.includes("<figure>"), fallback.value);
  assert.ok(fallback.value.includes("<figcaption>A caption</figcaption>"), fallback.value);
  await cdp.send("Emulation.setScriptExecutionDisabled", { value: false }, sessionId);

  assert.deepEqual(pageErrors, [], `Uncaught page errors: ${pageErrors.join("; ")}`);
  assert.deepEqual(consoleErrors, [], `Console errors: ${consoleErrors.join("; ")}`);

  ws.close();
  console.log("journal editor verified: localized native views, Tiptap, upload, caption, source mode, preview and publication");
} finally {
  proc.kill();
  await sleep(200);
  fs.rmSync(profileDir, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}
