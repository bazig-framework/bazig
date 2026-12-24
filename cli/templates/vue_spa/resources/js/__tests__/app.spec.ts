import { describe, expect, it, vi } from "vitest";
import { flushPromises, mount } from "@vue/test-utils";
import { createMemoryHistory } from "vue-router";
import App from "../App.vue";
import { createAppRouter } from "../router";
import { createI18n, directionForLocale, I18N_KEY } from "../composables/useI18n";
import { API_KEY, createApiClient } from "../composables/useApi";
import type { Task } from "../generated/api";

function jsonResponse(body: unknown, status = 200, contentType = "application/json"): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": contentType },
  });
}

function createFakeFetch(initialTasks: Task[] = []) {
  let nextId = initialTasks.length + 1;
  let tasks = [...initialTasks];
  const requests: Array<{ method: string; path: string; acceptLanguage: string | null }> = [];

  const fetcher = async (request: Request): Promise<Response> => {
    const url = new URL(request.url, "http://localhost");
    const lang = request.headers.get("accept-language");
    requests.push({ method: request.method, path: url.pathname, acceptLanguage: lang });

    if (request.method === "GET" && url.pathname === "/api/info") {
      return jsonResponse({ name: "Bazig Vue SPA", version: "0.1.0", locales: ["en", "fr"], default_locale: "en" });
    }
    if (request.method === "GET" && url.pathname === "/api/tasks") {
      return jsonResponse({ items: tasks });
    }
    if (request.method === "POST" && url.pathname === "/api/tasks") {
      const payload = (await request.json()) as { title?: string; details?: string };
      if (!payload.title || payload.title.length < 3) {
        const message = lang?.startsWith("fr")
          ? "Le champ Titre doit contenir au moins 3 octets."
          : "Title must be at least 3 bytes long.";
        return jsonResponse(
          {
            type: "about:blank",
            title: "Unprocessable Entity",
            status: 422,
            errors: [{ in: "body", field: "title", code: "min", params: { min: 3, max: 80 }, message }],
          },
          422,
          "application/problem+json",
        );
      }
      const created: Task = {
        id: nextId++,
        title: payload.title,
        details: payload.details ?? "",
        done: false,
      };
      tasks = [...tasks, created];
      return jsonResponse(created, 201);
    }
    const match = /^\/api\/tasks\/(\d+)$/.exec(url.pathname);
    if (match?.[1]) {
      const id = Number(match[1]);
      if (request.method === "PATCH") {
        const found = tasks.find((item) => item.id === id);
        if (!found) return jsonResponse({ type: "about:blank", title: "Not Found", status: 404 }, 404, "application/problem+json");
        const updated = { ...found, done: !found.done };
        tasks = tasks.map((item) => (item.id === id ? updated : item));
        return jsonResponse(updated, 200);
      }
      if (request.method === "DELETE") {
        const exists = tasks.some((item) => item.id === id);
        if (!exists) return jsonResponse({ type: "about:blank", title: "Not Found", status: 404 }, 404, "application/problem+json");
        tasks = tasks.filter((item) => item.id !== id);
        return new Response(null, { status: 204 });
      }
    }
    return new Response("Not found", { status: 404 });
  };

  return { fetcher, requests };
}

describe("Bazig Vue SPA", () => {
  it("resolves BCP 47 direction metadata for LTR and RTL scripts", () => {
    expect(directionForLocale("en")).toBe("ltr");
    expect(directionForLocale("fr-CA")).toBe("ltr");
    expect(directionForLocale("ar")).toBe("rtl");
    expect(directionForLocale("he-IL")).toBe("rtl");
    expect(directionForLocale("sr-Arab")).toBe("rtl");
    expect(directionForLocale("ar-Latn")).toBe("ltr");
  });

  it("loads additional catalogs lazily and updates html lang and dir", async () => {
    const frLoader = vi.fn(async () => ({
      "app.name": "Bazig Vue SPA",
      "nav.tasks": "Tâches",
      "settings.title": "Paramètres",
    }));
    const arLoader = vi.fn(async () => ({
      "app.name": "Bazig Vue SPA",
      "nav.tasks": "المهام",
      "settings.title": "الإعدادات",
    }));

    const i18n = createI18n({
      initialLocale: "en",
      loaders: { fr: frLoader, ar: arLoader },
      syncDocument: true,
    });
    const { fetcher } = createFakeFetch();
    const api = createApiClient(i18n, { baseUrl: "http://localhost", fetch: fetcher });
    const router = createAppRouter(createMemoryHistory());
    await router.push("/settings");
    await router.isReady();

    const wrapper = mount(App, {
      global: {
        plugins: [router],
        provide: { [I18N_KEY as symbol]: i18n, [API_KEY as symbol]: api },
      },
    });

    expect(frLoader).not.toHaveBeenCalled();
    expect(document.documentElement.lang).toBe("en");
    expect(document.documentElement.dir).toBe("ltr");

    await wrapper.get('[data-testid="locale-btn-fr"]').trigger("click");
    await flushPromises();
    expect(frLoader).toHaveBeenCalledTimes(1);
    expect(document.documentElement.lang).toBe("fr");
    expect(document.documentElement.dir).toBe("ltr");
    expect(wrapper.text()).toContain("Paramètres");

    await wrapper.get('[data-testid="locale-btn-ar"]').trigger("click");
    await flushPromises();
    expect(arLoader).toHaveBeenCalledTimes(1);
    expect(document.documentElement.lang).toBe("ar");
    expect(document.documentElement.dir).toBe("rtl");
    expect(wrapper.get("[dir]").attributes("dir")).toBe("rtl");
    expect(wrapper.text()).toContain("الإعدادات");
  });

  it("navigates routes, renders localized Problem Details form errors and manages tasks", async () => {
    const i18n = createI18n({
      initialLocale: "en",
      loaders: {
        fr: async () => ({
          "tasks.title": "Tâches",
          "tasks.form.submit": "Ajouter la tâche",
          "tasks.status.created": "Tâche ajoutée.",
        }),
      },
      syncDocument: true,
    });
    const { fetcher, requests } = createFakeFetch([
      { id: 1, title: "Initial task", details: "Seeded", done: false },
    ]);
    const api = createApiClient(i18n, { baseUrl: "http://localhost", fetch: fetcher });
    const router = createAppRouter(createMemoryHistory());
    await router.push("/");
    await router.isReady();

    const wrapper = mount(App, {
      global: {
        plugins: [router],
        provide: { [I18N_KEY as symbol]: i18n, [API_KEY as symbol]: api },
      },
    });
    await flushPromises();

    expect(wrapper.find('a[href="#main-content"]').exists()).toBe(true);
    expect(wrapper.get('a[aria-current="page"]').attributes("href")).toBe("/");
    expect(wrapper.get('[data-testid="server-meta"]').text()).toContain("0.1.0");

    await router.push("/tasks");
    await flushPromises();
    expect(wrapper.get('[data-testid="task-count"]').text()).toContain("1 task");

    await i18n.setLocale("fr");
    await flushPromises();
    await wrapper.get("#task-title").setValue("ab");
    await wrapper.get("form").trigger("submit");
    await flushPromises();

    const titleInput = wrapper.get("#task-title");
    expect(titleInput.attributes("aria-invalid")).toBe("true");
    expect(titleInput.attributes("aria-describedby")).toContain("task-title-error");
    expect(wrapper.get("#task-title-error").text()).toContain("Le champ Titre doit contenir au moins 3 octets.");
    expect(requests.some((r) => r.method === "POST" && r.acceptLanguage === "fr")).toBe(true);

    await titleInput.setValue("Ship Vue SPA");
    await wrapper.get("form").trigger("submit");
    await flushPromises();
    expect(wrapper.find("#task-title-error").exists()).toBe(false);
    expect(wrapper.get('[data-testid="task-count"]').text()).toContain("2");
    expect(wrapper.text()).toContain("Ship Vue SPA");

    const item = wrapper.get('[data-testid="task-item-2"]');
    const buttons = item.findAll("button");
    await buttons[0]!.trigger("click");
    await flushPromises();
    expect(item.text()).toContain("Done");

    await buttons[1]!.trigger("click");
    await flushPromises();
    expect(wrapper.find('[data-testid="task-item-2"]').exists()).toBe(false);
  });
});
