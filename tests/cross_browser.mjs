import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import path from "node:path";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const { chromium, firefox, webkit } = createRequire(path.join(root, ".zig-cache/playwright/"))("playwright");
const [journal, sse, user, password] = process.argv.slice(2);
if (!password) {
  console.error("Usage: node tests/cross_browser.mjs <journalUrl> <sseUrl> <user> <password>");
  process.exit(2);
}

let failed = 0;
for (const [name, type] of Object.entries({ chromium, firefox, webkit })) {
  const browser = await type.launch();
  try {
    const page = await browser.newPage();
    const errors = [];
    page.on("console", (m) => m.type() === "error" && errors.push(m.text()));
    page.on("pageerror", (e) => errors.push(String(e)));

    const home = await page.goto(journal + "/");
    if (home.status() !== 200) throw new Error(`home ${home.status()}`);
    const lang = await page.locator("html").getAttribute("lang");
    if (!lang) throw new Error("html has no lang");
    if (!(await page.locator("h1").first().innerText()).trim()) throw new Error("empty h1");

    await page.goto(journal + "/login");
    await page.fill('input[name="username"]', user);
    await page.fill('input[name="password"]', password);
    await Promise.all([page.waitForURL(/\/admin$/), page.locator('form[action="/login"]').evaluate((f) => f.requestSubmit())]);
    if (!(await page.locator("h1").first().innerText()).trim()) throw new Error("empty admin h1");

    if (errors.length) throw new Error("console errors: " + errors.join(" | "));
    await page.goto(sse + "/missing");
    const got = await page.evaluate(
      () =>
        new Promise((resolve, reject) => {
          const source = new EventSource("/events");
          source.addEventListener("ready", (e) => (source.close(), resolve(e.data)));
          source.onerror = () => reject(new Error("EventSource error"));
          setTimeout(() => reject(new Error("no event in 5 s")), 5000);
        }),
    );
    if (got !== "ok") throw new Error(`event data ${got}`);
    console.log(`${name} ${browser.version()}: ok`);
  } catch (e) {
    failed++;
    console.log(`${name}: FAIL ${e.message}`);
  } finally {
    await browser.close();
  }
}
process.exit(failed ? 1 : 0);
