import { describe, expect, it } from "vitest";
import { mount } from "@vue/test-utils";
import EditorToolbar from "../components/EditorToolbar.vue";
import { fallbackLabels, readLabels, type EditorLabels } from "../labels";
import type { ToolbarState } from "../types";

const idle: ToolbarState = {
  bold: false,
  italic: false,
  strike: false,
  heading2: false,
  bulletList: false,
  orderedList: false,
  blockquote: false,
  codeBlock: false,
  link: false,
};

const labels: EditorLabels = {
  ...fallbackLabels,
  bold: "Gras",
  italic: "Italique",
  source: "Source",
  rich: "Éditeur visuel",
  toolbar: "Barre de mise en forme",
};

describe("EditorToolbar", () => {
  it("renders localized accessible buttons and emits commands", async () => {
    const wrapper = mount(EditorToolbar, {
      props: { labels, mode: "rich", active: { ...idle, bold: true } },
    });
    expect(wrapper.get('[data-testid="editor-toolbar"]').attributes("role")).toBe("toolbar");
    expect(wrapper.get('[data-testid="editor-toolbar"]').attributes("aria-label")).toBe(
      "Barre de mise en forme",
    );
    const bold = wrapper.get('[data-testid="editor-bold"]');
    expect(bold.attributes("type")).toBe("button");
    expect(bold.attributes("aria-label")).toBe("Gras");
    expect(bold.attributes("aria-pressed")).toBe("true");
    expect(bold.text()).toBe("Gras");
    expect(wrapper.get('[data-testid="editor-italic"]').attributes("aria-pressed")).toBe("false");
    await bold.trigger("click");
    expect(wrapper.emitted("command")).toEqual([["bold"]]);
    await wrapper.get('[data-testid="editor-heading2"]').trigger("click");
    expect(wrapper.emitted("command")?.[1]).toEqual(["heading2"]);
  });

  it("toggles source mode and swaps the toggle label", async () => {
    const wrapper = mount(EditorToolbar, {
      props: { labels, mode: "rich", active: idle },
    });
    const toggle = wrapper.get('[data-testid="editor-source"]');
    expect(toggle.text()).toBe("Source");
    expect(toggle.attributes("aria-pressed")).toBe("false");
    await toggle.trigger("click");
    expect(wrapper.emitted("toggle-source")).toHaveLength(1);

    await wrapper.setProps({ mode: "source" });
    expect(toggle.text()).toBe("Éditeur visuel");
    expect(toggle.attributes("aria-label")).toBe("Éditeur visuel");
    expect(toggle.attributes("aria-pressed")).toBe("true");
    expect(wrapper.get('[data-testid="editor-bold"]').attributes("disabled")).toBeDefined();
  });

  it("reads data-label attributes and falls back to English", () => {
    const container = document.createElement("div");
    container.setAttribute("data-label-bold", "Gras");
    container.setAttribute("data-label-image-failed", "");
    const read = readLabels(container);
    expect(read.bold).toBe("Gras");
    expect(read["image-failed"]).toBe(fallbackLabels["image-failed"]);
    expect(read["link-url"]).toBe("Link URL");
  });
});
