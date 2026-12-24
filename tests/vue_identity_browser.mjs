import assert from "node:assert/strict";
import fs from "node:fs";

export async function checkAccount(cdp, id, base, log, mode = "open") {
  const evaluate = expression => cdp.eval(id, expression);
  const ready = selector => cdp.waitFor(id,
    `document.querySelector('${selector}')?.matches(':enabled')`, selector);
  const click = async name => {
    const selector = `[data-testid="account-${name}"]`;
    await ready(selector);
    await evaluate(`document.querySelector('${selector}').click()`);
  };
  const submit = async fields => {
    await ready(`#account-form [name="${Object.keys(fields)[0]}"]`);
    await evaluate(`(() => {
      const form = document.querySelector('#account-form');
      for (const [name, value] of Object.entries(${JSON.stringify(fields)}))
        form.elements.namedItem(name).value = value;
      form.requestSubmit();
    })()`);
  };
  await cdp.send("Page.navigate", { url: base + "/settings" }, id);
  if (mode === "closed") {
    await ready('#account-form [name="email"]');
    const hasRegister = await evaluate(`Boolean(document.querySelector('[data-testid="account-register"]'))`);
    assert.equal(hasRegister, false, "closed registration must not show a register control");
    const status = await evaluate(`(async () => {
      const session = await (await fetch("/api/account/session")).json();
      const response = await fetch("/api/account/register", {
        method: "POST",
        headers: { "X-CSRF-Token": session.csrf },
        body: new URLSearchParams({ username: "reader", email: "reader@example.org", password: "a long passphrase" }),
      });
      return response.status;
    })()`);
    assert.equal(status, 404, "closed registration must not expose the register route");
    const email = "root@example.test";
    const password = "root passphrase 123";
    await submit({ email, password });
    await cdp.waitFor(id, `Boolean(document.querySelector('[data-testid="account-logout"]'))`, "signed in");
    await click("tokens");
    await click("revoke-1");
    await cdp.waitFor(id, `!document.querySelector('[data-testid="account-revoke-1"]')`, "revocation");
    await click("logout");
    await ready('[name="email"]');
    await click("forgot");
    await submit({ email });
    await cdp.waitFor(id,
      `Array.from(document.querySelectorAll('[role="status"]')).some(el => el.textContent.includes("If the account exists"))`,
      "recovery notice");
    return;
  }
  await click("register");
  const email = "reader@example.org";
  const password = "a long passphrase";
  await submit({ username: "reader", email, password });
  await ready('[name="code"]');
  const code = fs.readFileSync(log, "utf8").match(/Development verify_email .*code (\w{64})/)?.[1];
  if (!code) throw new Error("Missing development verification message");
  await submit({ code });
  await submit({ email, password });
  await click("tokens");
  await click("revoke-1");
  await cdp.waitFor(id, `!document.querySelector('[data-testid="account-revoke-1"]')`, "revocation");
  await click("logout");
  await ready('[name="email"]');
}
