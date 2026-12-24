import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { flushPromises, mount } from "@vue/test-utils";
import { createI18n, I18N_KEY } from "../composables/useI18n";
import type { InboxItem, Project, User } from "../generated/pages";

const { mockPage, routerPost, routerReload, resetMockPage } = vi.hoisted(() => {
  function newProps() {
    return {
      app_name: "Bazig Fullstack",
      locale: "en",
      dir: "ltr",
      locales: ["en", "fr"],
      flash: {
        success: null as string | null,
        error: null as string | null,
        info: null as string | null,
      },
      csrf: "a".repeat(64),
      user: null as { id: number; username: string; email: string; verified: boolean } | null,
      unread: 0,
      errors: {} as Record<string, string>,
      projects: [] as Array<{
        id: number;
        owner_id: number;
        owner: string;
        title: string;
        summary: string;
        status: string;
        published: boolean;
        can_edit: boolean;
        created_at: number;
        updated_at: number;
      }>,
      can_create: false,
      mode: "login",
      error: null as string | null,
      notice: null as string | null,
      username: "",
      email: "",
      items: [] as Array<{
        id: number;
        kind: string;
        data: string;
        read: boolean;
        created_ms: number;
      }>,
    };
  }

  const mockPage = {
    component: "Projects",
    url: "/",
    version: "v1",
    props: newProps(),
  };

  function resetMockPage(): void {
    mockPage.component = "Projects";
    mockPage.url = "/";
    mockPage.version = "v1";
    mockPage.props = newProps();
  }

  return {
    mockPage,
    routerPost: vi.fn(),
    routerReload: vi.fn(),
    resetMockPage,
  };
});

vi.mock("@inertiajs/vue3", async () => {
  const { defineComponent, h } = await import("vue");
  const Link = defineComponent({
    name: "Link",
    props: { href: { type: String, required: true } },
    setup(props, { slots, attrs }) {
      return () => h("a", { ...attrs, href: props.href }, slots.default?.());
    },
  });
  return {
    Link,
    usePage: () => mockPage,
    router: {
      post: routerPost,
      reload: routerReload,
    },
  };
});

import Projects from "../pages/Projects.vue";
import Account from "../pages/Account.vue";
import Inbox from "../pages/Inbox.vue";

const fetchMock = vi.fn<(request: Request) => Promise<Response>>();

function makeUser(overrides: Partial<User> = {}): User {
  return {
    id: 1,
    username: "alice",
    email: "alice@example.test",
    verified: true,
    ...overrides,
  };
}

function makeProject(overrides: Partial<Project> = {}): Project {
  return {
    id: 1,
    owner_id: 1,
    owner: "alice",
    title: "Welcome project",
    summary: "A short summary",
    status: "draft",
    published: false,
    can_edit: true,
    created_at: 1000,
    updated_at: 1000,
    ...overrides,
  };
}

function makeInboxItem(overrides: Partial<InboxItem> = {}): InboxItem {
  return {
    id: 1,
    kind: "project.published",
    data: "Project published",
    read: false,
    created_ms: 1000,
    ...overrides,
  };
}

function jsonResponse(body: unknown, status = 200, contentType = "application/json"): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": contentType },
  });
}

function provideI18n(i18n: ReturnType<typeof createI18n>) {
  return { provide: { [I18N_KEY as symbol]: i18n } };
}

async function readBody(request: Request): Promise<unknown> {
  if (request.method === "GET" || request.method === "DELETE") return null;
  try {
    const text = await request.text();
    return text ? JSON.parse(text) : null;
  } catch {
    return null;
  }
}

function mockFetch(
  handler: (request: {
    method: string;
    path: string;
    body: unknown;
    headers: Headers;
  }) => Response | Promise<Response>,
) {
  const requests: Array<{
    method: string;
    path: string;
    csrf: string | null;
    language: string | null;
    body: unknown;
  }> = [];
  fetchMock.mockImplementation(async (request: Request) => {
    const url = new URL(request.url, "http://localhost");
    const body = await readBody(request);
    const entry = {
      method: request.method,
      path: url.pathname,
      csrf: request.headers.get("x-csrf-token"),
      language: request.headers.get("accept-language"),
      body,
    };
    requests.push(entry);
    return handler({
      method: entry.method,
      path: entry.path,
      body,
      headers: request.headers,
    });
  });
  return requests;
}

beforeEach(() => {
  resetMockPage();
  routerPost.mockReset();
  routerReload.mockReset();
  fetchMock.mockReset();
  vi.stubGlobal("fetch", fetchMock);
});

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("Bazig fullstack frontend", () => {
  it("renders Projects props, nav, owner-only actions and lazy French labels", async () => {
    mockPage.url = "/";
    mockPage.props.user = makeUser();
    mockPage.props.unread = 2;
    mockPage.props.can_create = true;
    const projects = [
      makeProject({
        id: 1,
        owner: "alice",
        title: "Owned draft",
        summary: "Mine",
        status: "draft",
        published: false,
        can_edit: true,
      }),
      makeProject({
        id: 2,
        owner: "bob",
        title: "Public project",
        summary: "Theirs",
        status: "published",
        published: true,
        can_edit: false,
      }),
    ];
    mockPage.props.projects = projects;
    const i18n = createI18n({ initialLocale: "en", syncDocument: true });
    const wrapper = mount(Projects, {
      props: { projects, can_create: true },
      global: provideI18n(i18n),
    });

    expect(wrapper.find('a[href="#main-content"]').exists()).toBe(true);
    expect(wrapper.get('nav a[aria-current="page"]').attributes("href")).toBe("/");
    expect(wrapper.get('nav a[href="/inbox"]').text()).toContain("Inbox (2)");
    expect(wrapper.get('nav a[href="/account"]').text()).toContain("Account");
    expect(wrapper.find('[data-testid="project-list"]').exists()).toBe(true);
    expect(wrapper.get('[data-testid="project-title-1"]').text()).toContain("Owned draft");
    expect(wrapper.get('[data-testid="project-summary-1"]').text()).toContain("Mine");
    expect(wrapper.get('[data-testid="project-status-1"]').text()).toContain("Draft");
    expect(wrapper.get('[data-testid="project-item-1"]').text()).toContain("by alice");
    expect(wrapper.find('[data-testid="project-edit-1"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="project-publish-1"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="project-delete-1"]').exists()).toBe(true);
    expect(wrapper.find('[data-testid="project-edit-2"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="project-publish-2"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="project-delete-2"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="project-create-form"]').exists()).toBe(true);

    expect(wrapper.text()).toContain("Create a project");
    expect(i18n.availableLocales.value).toContain("fr");
    await wrapper.get('[data-testid="locale-select"]').setValue("fr");
    await vi.waitFor(() =>
      expect(routerPost).toHaveBeenCalledWith(
        "/locale",
        { locale: "fr", redirect: "/" },
        { preserveScroll: true, preserveState: true },
      ),
    );
    expect(document.documentElement.lang).toBe("fr");
    expect(wrapper.get("h1").text()).toBe("Projets");
    expect(wrapper.get('label[for="project-create-title"]').text().trim()).toBe("Titre");
    expect(wrapper.get('[data-testid="project-create-submit"]').text().trim()).toBe("Créer le projet");
    expect(wrapper.get('[data-testid="project-item-1"]').text()).toContain("par alice");
    expect(wrapper.get('[data-testid="project-status-1"]').text()).toBe("Brouillon");
  });

  it("shows sign-in and verification prompts when the viewer cannot create projects", () => {
    const i18n = createI18n({ initialLocale: "en", syncDocument: true });

    mockPage.props.user = null;
    mockPage.props.can_create = false;
    const signedOut = mount(Projects, {
      props: { projects: [], can_create: false },
      global: provideI18n(i18n),
    });
    expect(signedOut.find('[data-testid="project-create-form"]').exists()).toBe(false);
    expect(signedOut.get('nav a[href="/login"]').text()).toContain("Sign in");
    const signInLink = signedOut.get('[data-testid="project-sign-in"]');
    expect(signInLink.attributes("href")).toBe("/login");
    expect(signInLink.text()).toContain("Sign in to create projects.");

    mockPage.props.user = makeUser({ verified: false });
    const unverified = mount(Projects, {
      props: { projects: [], can_create: false },
      global: provideI18n(i18n),
    });
    expect(unverified.find('[data-testid="project-create-form"]').exists()).toBe(false);
    expect(unverified.text()).toContain("Verify your email before creating projects.");
    const verifyLink = unverified.get('[data-testid="project-verify-link"]');
    expect(verifyLink.attributes("href")).toBe("/verify");
    expect(verifyLink.text()).toContain("Enter verification code");
  });

  it("maps create ProblemDetails field errors and reloads projects after success", async () => {
    mockPage.url = "/";
    mockPage.props.csrf = "b".repeat(64);
    mockPage.props.user = makeUser();
    mockPage.props.can_create = true;
    const requests = mockFetch(({ method, path, body }) => {
      if (method === "POST" && path === "/api/projects") {
        const payload = body as { title?: string; summary?: string };
        if (payload.title === "ab") {
          return jsonResponse(
            {
              type: "about:blank",
              title: "Unprocessable Entity",
              status: 422,
              errors: [
                {
                  in: "body",
                  field: "title",
                  code: "min",
                  message: "Le champ Titre doit contenir au moins 3 octets.",
                },
              ],
            },
            422,
            "application/problem+json",
          );
        }
        return jsonResponse(
          makeProject({
            id: 7,
            title: payload.title ?? "",
            summary: payload.summary ?? "",
          }),
          201,
        );
      }
      return new Response("Not found", { status: 404 });
    });

    const i18n = createI18n({ initialLocale: "en", syncDocument: true });
    const wrapper = mount(Projects, {
      props: { projects: [], can_create: true },
      global: provideI18n(i18n),
    });

    await wrapper.get('[data-testid="project-create-title"]').setValue("ab");
    await wrapper.get('[data-testid="project-create-summary"]').setValue("Short summary");
    await wrapper.get('[data-testid="project-create-form"]').trigger("submit");
    await flushPromises();

    expect(requests).toHaveLength(1);
    expect(requests[0]).toMatchObject({
      method: "POST",
      path: "/api/projects",
      csrf: "b".repeat(64),
      language: "en",
      body: { title: "ab", summary: "Short summary" },
    });
    const titleInput = wrapper.get('[data-testid="project-create-title"]');
    expect(titleInput.attributes("aria-invalid")).toBe("true");
    expect(titleInput.attributes("aria-describedby")).toContain("project-create-title-error");
    expect(wrapper.get('[data-testid="project-create-title-error"]').text()).toContain(
      "Le champ Titre doit contenir au moins 3 octets.",
    );
    expect(wrapper.find('[data-testid="project-error"]').exists()).toBe(false);
    expect(routerReload).not.toHaveBeenCalled();

    await titleInput.setValue("Browser project");
    await wrapper.get('[data-testid="project-create-summary"]').setValue("Created from Chromium");
    await wrapper.get('[data-testid="project-create-form"]').trigger("submit");
    await flushPromises();

    expect(requests).toHaveLength(2);
    expect(requests[1]).toMatchObject({
      method: "POST",
      path: "/api/projects",
      csrf: "b".repeat(64),
      body: { title: "Browser project", summary: "Created from Chromium" },
    });
    expect((wrapper.get('[data-testid="project-create-title"]').element as HTMLInputElement).value).toBe("");
    expect((wrapper.get('[data-testid="project-create-summary"]').element as HTMLInputElement).value).toBe("");
    expect(wrapper.find('[data-testid="project-create-title-error"]').exists()).toBe(false);
    expect(wrapper.find('[data-testid="project-create-title"]').attributes("aria-invalid")).toBeUndefined();
    expect(wrapper.get('[data-testid="project-notice"]').text()).toContain("Project created.");
    expect(routerReload).toHaveBeenCalledWith({ only: ["projects"] });
  });

  it("shows general ProblemDetails errors in a role=alert element", async () => {
    mockPage.props.user = makeUser();
    mockPage.props.can_create = true;
    mockFetch(() =>
      jsonResponse(
        {
          type: "about:blank",
          title: "Forbidden",
          status: 403,
          detail: "You are not allowed to change this project.",
        },
        403,
        "application/problem+json",
      ),
    );
    const i18n = createI18n({ initialLocale: "en", syncDocument: true });
    const wrapper = mount(Projects, {
      props: { projects: [], can_create: true },
      global: provideI18n(i18n),
    });

    await wrapper.get('[data-testid="project-create-title"]').setValue("Denied project");
    await wrapper.get('[data-testid="project-create-form"]').trigger("submit");
    await flushPromises();

    const alert = wrapper.get('[data-testid="project-error"]');
    expect(alert.attributes("role")).toBe("alert");
    expect(alert.text()).toContain("You are not allowed to change this project.");
    expect(routerReload).not.toHaveBeenCalled();
  });

  it("edits, publishes, unpublishes and deletes projects with CSRF headers and reloads", async () => {
    mockPage.url = "/";
    mockPage.props.csrf = "c".repeat(64);
    mockPage.props.user = makeUser();
    mockPage.props.can_create = true;
    const initialProjects = [
      makeProject({
        id: 5,
        title: "Original",
        summary: "Old summary",
        status: "draft",
        published: false,
        can_edit: true,
      }),
    ];
    mockPage.props.projects = initialProjects;
    const requests = mockFetch(({ method, path, body }) => {
      if (method === "PUT" && path === "/api/projects/5") {
        const payload = body as { title?: string; summary?: string };
        return jsonResponse(
          makeProject({
            id: 5,
            title: payload.title ?? "",
            summary: payload.summary ?? "",
          }),
        );
      }
      if (method === "POST" && path === "/api/projects/5/publish") {
        return jsonResponse(makeProject({ id: 5, status: "published", published: true }));
      }
      if (method === "POST" && path === "/api/projects/5/unpublish") {
        return jsonResponse(makeProject({ id: 5, status: "draft", published: false }));
      }
      if (method === "DELETE" && path === "/api/projects/5") {
        return new Response(null, { status: 204 });
      }
      return new Response("Not found", { status: 404 });
    });

    const i18n = createI18n({ initialLocale: "en", syncDocument: true });
    const wrapper = mount(Projects, {
      props: { projects: initialProjects, can_create: true },
      global: provideI18n(i18n),
    });

    await wrapper.get('[data-testid="project-edit-5"]').trigger("click");
    expect(wrapper.find('[data-testid="project-edit-form-5"]').exists()).toBe(true);
    const editTitle = wrapper.get('[data-testid="project-edit-title-5"]');
    expect((editTitle.element as HTMLInputElement).value).toBe("Original");
    await editTitle.setValue("Edited title");
    await wrapper.get('[data-testid="project-edit-summary-5"]').setValue("Edited summary");
    await wrapper.get('[data-testid="project-edit-form-5"]').trigger("submit");
    await flushPromises();

    expect(requests.at(-1)).toMatchObject({
      method: "PUT",
      path: "/api/projects/5",
      csrf: "c".repeat(64),
      language: "en",
      body: { title: "Edited title", summary: "Edited summary" },
    });
    expect(wrapper.find('[data-testid="project-edit-form-5"]').exists()).toBe(false);
    expect(wrapper.get('[data-testid="project-notice"]').text()).toContain("Project updated.");
    expect(routerReload).toHaveBeenLastCalledWith({ only: ["projects"] });

    await wrapper.get('[data-testid="project-publish-5"]').trigger("click");
    await flushPromises();
    expect(requests.at(-1)).toMatchObject({
      method: "POST",
      path: "/api/projects/5/publish",
      csrf: "c".repeat(64),
      language: "en",
    });
    expect(wrapper.get('[data-testid="project-notice"]').text()).toContain(
      "Project published and notifications delivered.",
    );

    await wrapper.setProps({
      projects: [
        makeProject({
          id: 5,
          title: "Edited title",
          summary: "Edited summary",
          status: "published",
          published: true,
          can_edit: true,
        }),
      ],
    });
    await wrapper.get('[data-testid="project-unpublish-5"]').trigger("click");
    await flushPromises();
    expect(requests.at(-1)).toMatchObject({
      method: "POST",
      path: "/api/projects/5/unpublish",
      csrf: "c".repeat(64),
      language: "en",
    });
    expect(wrapper.get('[data-testid="project-notice"]').text()).toContain("Project returned to draft.");

    await wrapper.get('[data-testid="project-delete-5"]').trigger("click");
    await flushPromises();
    expect(requests.at(-1)).toMatchObject({
      method: "DELETE",
      path: "/api/projects/5",
      csrf: "c".repeat(64),
      language: "en",
    });
    expect(wrapper.get('[data-testid="project-notice"]').text()).toContain("Project deleted.");
    expect(requests).toHaveLength(4);
    expect(requests.every((entry) => entry.csrf === "c".repeat(64))).toBe(true);
    expect(routerReload).toHaveBeenCalledTimes(4);
    expect(routerReload).toHaveBeenCalledWith({ only: ["projects"] });
  });

  it("renders Account native login, register and verify forms with CSRF and localized headings", async () => {
    const i18n = createI18n({ initialLocale: "en", syncDocument: true });
    await i18n.setLocale("fr");
    mockPage.props.csrf = "d".repeat(64);
    mockPage.props.user = null;

    const login = mount(Account, {
      props: {
        mode: "login",
        error: "Invalid email or passphrase.",
        notice: null,
        username: "",
        email: "alice@example.test",
      },
      global: provideI18n(i18n),
    });
    expect(login.get("h1").text()).toBe("Connexion");
    expect(login.get('[data-testid="account-error"]').attributes("role")).toBe("alert");
    expect(login.get('[data-testid="account-error"]').text()).toContain("Invalid email or passphrase.");
    const loginForm = login.get('form[action="/login"]');
    expect(loginForm.attributes("method")).toBe("post");
    expect(loginForm.get('input[name="_csrf"]').attributes("value")).toBe("d".repeat(64));
    expect((login.get('[data-testid="account-email"]').element as HTMLInputElement).value).toBe(
      "alice@example.test",
    );
    expect(login.find('[data-testid="account-password"]').exists()).toBe(true);
    expect(login.find('[data-testid="account-submit"]').exists()).toBe(true);
    expect(login.get('a[href="/register"]').text()).toContain("Créer un compte");
    expect(login.get('a[href="/verify"]').text()).toContain("Saisir un code de vérification");

    const register = mount(Account, {
      props: {
        mode: "register",
        error: null,
        notice: null,
        username: "alice",
        email: "alice@example.test",
      },
      global: provideI18n(i18n),
    });
    expect(register.get("h1").text()).toBe("Créer un compte");
    const registerForm = register.get('form[action="/register"]');
    expect(registerForm.attributes("method")).toBe("post");
    expect(registerForm.get('input[name="_csrf"]').attributes("value")).toBe("d".repeat(64));
    expect((register.get('[data-testid="account-username"]').element as HTMLInputElement).value).toBe("alice");
    expect((register.get('[data-testid="account-email"]').element as HTMLInputElement).value).toBe(
      "alice@example.test",
    );
    expect(register.find('[data-testid="account-password"]').exists()).toBe(true);
    expect(register.find('[data-testid="account-submit"]').exists()).toBe(true);
    expect(register.find('a[href="/login"]').exists()).toBe(true);
    expect(register.find('a[href="/verify"]').exists()).toBe(true);

    const verify = mount(Account, {
      props: {
        mode: "verify",
        error: null,
        notice: "Check the verification code sent to your address.",
        username: "",
        email: "",
      },
      global: provideI18n(i18n),
    });
    expect(verify.get("h1").text()).toContain("Vérifier l’adresse e-mail");
    const verifyForm = verify.get('form[action="/verify"]');
    expect(verifyForm.attributes("method")).toBe("post");
    expect(verifyForm.get('input[name="_csrf"]').attributes("value")).toBe("d".repeat(64));
    expect(verify.find('[data-testid="account-code"]').exists()).toBe(true);
    expect(verify.find('[data-testid="account-submit"]').exists()).toBe(true);
    expect(verify.get('[data-testid="account-notice"]').text()).toContain(
      "Check the verification code sent to your address.",
    );
    expect(verify.find('a[href="/login"]').exists()).toBe(true);
    expect(verify.find('a[href="/register"]').exists()).toBe(true);
  });

  it("renders Account signed-in state, verification badge and logout form", () => {
    const i18n = createI18n({ initialLocale: "en", syncDocument: true });
    mockPage.url = "/account";
    mockPage.props.csrf = "e".repeat(64);
    mockPage.props.user = makeUser();
    const props = {
      mode: "account",
      error: null,
      notice: null,
      username: "",
      email: "",
    };

    const wrapper = mount(Account, { props, global: provideI18n(i18n) });
    expect(wrapper.get("h1").text()).toBe("Your account");
    const signedIn = wrapper.get('[data-testid="account-signed-in"]');
    expect(signedIn.text()).toContain("Signed in as alice");
    expect(signedIn.text()).toContain("alice@example.test");
    expect(wrapper.get('[data-testid="account-verified"]').text()).toBe("Verified");
    const inboxLink = wrapper.get('[data-testid="account-inbox-link"]');
    expect(inboxLink.attributes("href")).toBe("/inbox");
    expect(inboxLink.text()).toContain("Open inbox");
    expect(wrapper.find('[data-testid="account-verify-link"]').exists()).toBe(false);
    const logoutForm = wrapper.get('form[action="/logout"]');
    expect(logoutForm.attributes("method")).toBe("post");
    expect(logoutForm.get('input[name="_csrf"]').attributes("value")).toBe("e".repeat(64));
    const logout = wrapper.get('[data-testid="account-logout"]');
    expect(logout.attributes("type")).toBe("submit");
    expect(logout.text()).toBe("Sign out");

    mockPage.props.user = makeUser({ username: "bob", email: "bob@example.test", verified: false });
    const unverified = mount(Account, { props, global: provideI18n(i18n) });
    expect(unverified.get('[data-testid="account-verified"]').text()).toBe("Email not verified");
    const verifyLink = unverified.get('[data-testid="account-verify-link"]');
    expect(verifyLink.attributes("href")).toBe("/verify");
    expect(verifyLink.text()).toContain("Enter a verification code");
  });

  it("renders Inbox notifications, unread count, mark-all form and empty state", () => {
    const i18n = createI18n({ initialLocale: "en", syncDocument: true });
    mockPage.url = "/inbox";
    mockPage.props.csrf = "f".repeat(64);
    mockPage.props.user = makeUser({ username: "bob", email: "bob@example.test" });
    mockPage.props.unread = 1;
    const items = [
      makeInboxItem({
        id: 1,
        kind: "project.published",
        data: '{"title":"Edited browser project"}',
        read: false,
      }),
      makeInboxItem({ id: 2, kind: "project.published", data: "Older notice", read: true }),
    ];

    const wrapper = mount(Inbox, {
      props: { items, unread: 1 },
      global: provideI18n(i18n),
    });
    expect(wrapper.get("h1").text()).toBe("Inbox");
    expect(wrapper.get('[data-testid="inbox-unread"]').text()).toBe("1 unread notification");
    expect(wrapper.find('[data-testid="inbox-list"]').exists()).toBe(true);
    const first = wrapper.get('[data-testid="inbox-item-1"]');
    expect(first.text()).toContain("project.published");
    expect(first.text()).toContain("Unread");
    expect(wrapper.get('[data-testid="inbox-data-1"]').text()).toContain("Edited browser project");
    expect(wrapper.get('[data-testid="inbox-item-2"]').text()).toContain("Read");
    const form = wrapper.get('form[action="/inbox/read"]');
    expect(form.attributes("method")).toBe("post");
    expect(form.get('input[name="_csrf"]').attributes("value")).toBe("f".repeat(64));
    const markAll = wrapper.get('[data-testid="inbox-mark-all"]');
    expect(markAll.attributes("type")).toBe("submit");
    expect(markAll.text()).toBe("Mark all read");
    const back = wrapper.get('[data-testid="inbox-back"]');
    expect(back.attributes("href")).toBe("/");
    expect(back.text()).toContain("Projects");

    const empty = mount(Inbox, {
      props: { items: [], unread: 0 },
      global: provideI18n(i18n),
    });
    expect(empty.get('[data-testid="inbox-unread"]').text()).toBe("No unread notifications");
    expect(empty.find('form[action="/inbox/read"]').exists()).toBe(false);
    expect(empty.text()).toContain("No notifications yet.");
  });
});
