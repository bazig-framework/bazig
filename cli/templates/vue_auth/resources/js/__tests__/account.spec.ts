import { afterEach, describe, expect, it, vi } from "vitest";
import { flushPromises, mount } from "@vue/test-utils";
import Account from "../components/Account.vue";
import { registrationOpen } from "../generated/config";
import { createI18n, I18N_KEY } from "../composables/useI18n";

const guest = { csrf: "guest", user_id: null, verified: false, tokens: [] };
const member = { csrf: "member", user_id: 7, verified: true, tokens: [12] };
const email = "test+member@example.org";
const password = "a long passphrase";
const code = "a".repeat(64);

async function setup(session: typeof guest | typeof member = guest, locale = "en") {
  const request = vi.fn<typeof fetch>().mockResolvedValueOnce(Response.json(session));
  vi.stubGlobal("fetch", request);
  const i18n = createI18n({ initialLocale: "en", syncDocument: false });
  await i18n.setLocale(locale);
  const view = mount(Account, { global: { provide: { [I18N_KEY as symbol]: i18n } } });
  await flushPromises();

  const click = async (button: string) => {
    await view.get(`[data-testid="account-${button}"]`).trigger("click");
    await flushPromises();
  };
  const submit = async (fields: Record<string, string | boolean>) => {
    for (const [name, value] of Object.entries(fields)) {
      await view.get(`[name="${name}"]`).setValue(value);
    }
    await view.get("form").trigger("submit");
    await flushPromises();
  };
  const expectPost = (action: string, csrf: string, fields: Record<string, string> = {}) => {
    const post = request.mock.calls.filter(([, options]) => options?.method === "POST").at(-1);
    expect(post?.[0]).toBe(`/api/account/${action}`);
    const headers = new Headers(post?.[1]?.headers);
    expect(headers.get("Accept-Language")).toBe(locale);
    expect(headers.get("X-CSRF-Token")).toBe(csrf);
    expect(Object.fromEntries(post?.[1]?.body as URLSearchParams)).toEqual(fields);
  };
  return { view, request, click, submit, expectPost };
}

afterEach(() => { vi.unstubAllGlobals(); });

describe("Account", () => {
  it("registers when open, verifies and signs in using the active locale, then rotates session state on logout", async () => {
    const { view, request, click, submit, expectPost } = await setup(guest, "fr");
    expect(request.mock.calls[0]?.[0]).toBe("/api/account/session");
    expect(view.text()).toContain("Se connecter");
    expect(view.find('[data-testid="account-register"]').exists()).toBe(registrationOpen);
    if (registrationOpen) {
      await click("register");
      request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(guest));
      await submit({ username: "test", email, password });
      expectPost("register", guest.csrf, { username: "test", email, password });

      request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(guest));
      await submit({ code });
      expectPost("verify", guest.csrf, { code });
    }

    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(member));
    await submit({ email, password, remember: true });
    expectPost("login", guest.csrf, { email, password, remember: "on" });
    expect(view.find("input[type=password]").exists()).toBe(false);

    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json({ ...guest, csrf: "fresh" }));
    await click("logout");
    expectPost("logout", member.csrf);
    request.mockResolvedValueOnce(Response.json({}, { status: 422 }));
    await submit({ email, password });
    expectPost("login", "fresh", { email, password });
    expect(view.get('[role="alert"]').text()).toContain("Vérifiez");
  });

  it("recovers access with a reset code without revealing whether an address exists", async () => {
    const { view, request, click, submit, expectPost } = await setup();
    await click("forgot");
    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(guest));
    await submit({ email });
    expectPost("forgot", guest.csrf, { email });
    expect(view.text()).toContain("If the account exists");
    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(guest));
    await submit({ code, password });
    expectPost("reset", guest.csrf, { code, password });
    expect(view.get("[name=password]").attributes("autocomplete")).toBe("current-password");
  });

  it("limits token controls to verified members and only shows the newly issued secret", async () => {
    const unverified = { ...member, verified: false, tokens: [] };
    const { view, request, click, submit, expectPost } = await setup(unverified);
    expect(view.find('[data-testid="account-tokens"]').exists()).toBe(false);
    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(unverified));
    await click("resend");
    expectPost("resend", member.csrf);
    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(member));
    await submit({ code });
    expectPost("verify", member.csrf, { code });

    request.mockResolvedValueOnce(Response.json({ token: "show-once" }))
      .mockResolvedValueOnce(Response.json({ ...member, tokens: [13, 12] }));
    await click("tokens");
    expectPost("tokens", member.csrf);
    expect(view.get("code").text()).toBe("show-once");
    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json(member));
    await click("revoke-13");
    expectPost("tokens/revoke", member.csrf, { id: "13" });
    expect(view.text()).not.toContain("show-once");
    request.mockResolvedValueOnce(Response.json({})).mockResolvedValueOnce(Response.json({ ...member, tokens: [] }));
    await click("revoke-all");
    expectPost("tokens/revoke-all", member.csrf);
    expect(view.find('[data-testid="account-revoke-12"]').exists()).toBe(false);
  });

  it("refreshes stale state without replaying the form and handles rate limits", async () => {
    const { view, request, submit, expectPost } = await setup();
    request.mockResolvedValueOnce(new Response(null, { status: 403 }))
      .mockResolvedValueOnce(Response.json({ ...guest, csrf: "fresh" }));
    await submit({ email, password });
    expect(request.mock.calls.map(([url]) => url)).toEqual([
      "/api/account/session", "/api/account/login", "/api/account/session",
    ]);
    expect(view.get('[role="alert"]').text()).toContain("session");
    expect(view.get<HTMLInputElement>("[name=password]").element.value).toBe("");
    request.mockResolvedValueOnce(new Response(null, { status: 429 }));
    await submit({ email, password });
    expectPost("login", "fresh", { email, password });
    expect(view.get('[role="alert"]').text()).toContain("Too many");
  });

  it("clears account state if refresh fails and retries only the session request", async () => {
    const { view, request, click } = await setup(member);
    request.mockResolvedValueOnce(Response.json({})).mockRejectedValueOnce(new Error());
    await click("logout");
    expect(view.find('[data-testid="account-tokens"]').exists()).toBe(false);
    expect(view.get('[role="alert"]').text()).toContain("Could not load");
    request.mockResolvedValueOnce(Response.json(guest));
    await view.get("button").trigger("click");
    await flushPromises();
    expect(request.mock.calls.at(-1)?.[0]).toBe("/api/account/session");
    expect(view.find('[role="alert"]').exists()).toBe(false);
    expect(view.find("form").exists()).toBe(true);
  });
});
