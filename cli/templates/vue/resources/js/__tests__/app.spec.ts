import { describe, expect, it, vi } from "vitest";
import { flushPromises, mount } from "@vue/test-utils";
import { createI18n, directionForLocale, I18N_KEY } from "../composables/useI18n";
import type { HomeProps, TasksProps } from "../generated/pages";

const { mockPage, routerPost, routerPatch, routerDelete, routerReload } = vi.hoisted(() => ({
  mockPage: {
    component: "Tasks",
    url: "/tasks",
    version: "v1",
    props: {
      app_name: "Bazig Vue",
      locale: "en",
      dir: "ltr",
      locales: ["en", "fr"],
      flash: { success: null as string | null, error: null as string | null, info: null as string | null },
      errors: {} as Record<string, string>,
    },
  },
  routerPost: vi.fn(),
  routerPatch: vi.fn(),
  routerDelete: vi.fn(),
  routerReload: vi.fn(),
}));

vi.mock("@inertiajs/vue3", async () => {
  const { defineComponent: defComp, h: createVNode, reactive: makeReactive } = await import("vue");
  const Link = defComp({
    name: "Link",
    props: { href: { type: String, required: true } },
    setup(props, { slots, attrs }) {
      return () => createVNode("a", { ...attrs, href: props.href }, slots.default?.());
    },
  });
  return {
    Link,
    usePage: () => mockPage,
    router: {
      post: routerPost,
      patch: routerPatch,
      delete: routerDelete,
      reload: routerReload,
    },
    useForm: <T extends Record<string, unknown>>(initial: T) => {
      const state = makeReactive({
        ...initial,
        errors: {} as Record<string, string>,
        processing: false,
        post: (url: string, opts?: { onSuccess?: () => void }) => {
          routerPost(url, { title: (state as Record<string, unknown>).title, details: (state as Record<string, unknown>).details }, opts);
        },
        reset: () => Object.assign(state, initial),
        clearErrors: (field?: string) => {
          if (field) delete state.errors[field];
          else state.errors = {};
        },
      });
      return state;
    },
  };
});

import Home from "../pages/Home.vue";
import Tasks from "../pages/Tasks.vue";
import Settings from "../pages/Settings.vue";

describe("Bazig Vue (Inertia)", () => {
  it("renders typed Home props with shared layout and skip link", () => {
    mockPage.url = "/";
    const i18n = createI18n({ initialLocale: "en", loaders: {}, syncDocument: true });
    const props: HomeProps = { version: "0.1.0", task_count: 2 };
    const wrapper = mount(Home, {
      props,
      global: { provide: { [I18N_KEY as symbol]: i18n } },
    });
    expect(wrapper.find('a[href="#main-content"]').exists()).toBe(true);
    expect(wrapper.get('nav a[aria-current="page"]').attributes("href")).toBe("/");
    expect(wrapper.get('[data-testid="server-meta"]').text()).toContain("0.1.0");
    expect(wrapper.get('[data-testid="server-meta"]').text()).toContain("2 tasks");
  });

  it("surfaces server validation errors, flash messages and partial reload calls on Tasks", async () => {
    mockPage.url = "/tasks";
    mockPage.props.flash = { success: "Task created.", error: null, info: null };
    mockPage.props.errors = { title: "Title must be at least 3 bytes long." };
    routerReload.mockClear();
    routerPatch.mockClear();
    routerDelete.mockClear();

    const i18n = createI18n({ initialLocale: "en", loaders: {}, syncDocument: true });
    const props: TasksProps = {
      tasks: [{ id: 1, title: "Inspect props", details: "Typed", done: false }],
      open_count: 1,
      reload_seq: 3,
    };
    const wrapper = mount(Tasks, {
      props,
      global: { provide: { [I18N_KEY as symbol]: i18n } },
    });

    expect(wrapper.get('[data-testid="flash-success"]').text()).toContain("Task created.");
    expect(wrapper.get("#task-title").attributes("aria-invalid")).toBe("true");
    expect(wrapper.get("#task-title-error").text()).toContain("Title must be at least 3 bytes long.");
    expect(wrapper.get('[data-testid="open-meta"]').text()).toContain("#3");

    await wrapper.get('[data-testid="partial-reload-btn"]').trigger("click");
    expect(routerReload).toHaveBeenCalledWith({ only: ["open_count", "reload_seq"] });

    const buttons = wrapper.get('[data-testid="task-item-1"]').findAll("button");
    await buttons[0]!.trigger("click");
    expect(routerPatch).toHaveBeenCalledWith("/tasks/1", {}, { preserveScroll: true });
    await buttons[1]!.trigger("click");
    expect(routerDelete).toHaveBeenCalledWith("/tasks/1", { preserveScroll: true });
  });

  it("loads lazy catalogs on Settings, updates dir and posts locale cookie update", async () => {
    mockPage.url = "/settings";
    routerPost.mockClear();
    const arLoader = vi.fn(async () => ({ "settings.title": "الإعدادات" }));
    const i18n = createI18n({ initialLocale: "en", loaders: { ar: arLoader }, syncDocument: true });

    const wrapper = mount(Settings, {
      props: { default_locale: "en", asset_version: "abc123" },
      global: { provide: { [I18N_KEY as symbol]: i18n } },
    });

    expect(directionForLocale("ar")).toBe("rtl");
    expect(arLoader).not.toHaveBeenCalled();

    await wrapper.get('[data-testid="locale-btn-ar"]').trigger("click");
    await flushPromises();
    expect(arLoader).toHaveBeenCalledTimes(1);
    expect(document.documentElement.lang).toBe("ar");
    expect(document.documentElement.dir).toBe("rtl");
    expect(routerPost).toHaveBeenCalledWith(
      "/locale",
      { locale: "ar", redirect: "/settings" },
      { preserveScroll: true, preserveState: true },
    );
  });
});
