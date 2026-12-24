import { afterEach, describe, expect, it } from "vitest";
import { flushPromises, mount, type VueWrapper } from "@vue/test-utils";
import { nextTick } from "vue";
import JournalEditor from "../components/JournalEditor.vue";
import { fallbackLabels, type EditorLabels } from "../labels";

const labels: EditorLabels = {
  ...fallbackLabels,
  area: "Corps de l'article",
};

const wrappers: VueWrapper[] = [];

async function settle(): Promise<void> {
  await flushPromises();
  await nextTick();
  await flushPromises();
}

function mountEditor(initialHtml: string, overrides: Partial<EditorLabels> = {}): VueWrapper {
  const wrapper = mount(JournalEditor, {
    attachTo: document.body,
    props: {
      initialHtml,
      labels: { ...labels, ...overrides },
      csrf: "csrf-token",
      uploadUrl: "/admin/media",
      media: [{ src: "/media/a.png", label: "a.png" }],
    },
  });
  wrappers.push(wrapper);
  return wrapper;
}

afterEach(() => {
  for (const wrapper of wrappers.splice(0)) wrapper.unmount();
  document.body.innerHTML = "";
});

describe("JournalEditor", () => {
  it("mounts with initial HTML, an accessible editable area and toolbar", async () => {
    const initial =
      '<figure><img src="/media/a.png" alt="A"><figcaption>Cap</figcaption></figure><p>Hello</p>';
    const wrapper = mountEditor(initial);
    await settle();

    const surface = wrapper.get('[data-testid="editor-surface"]');
    expect(surface.classes()).toContain("ProseMirror");
    expect(surface.attributes("aria-label")).toBe("Corps de l'article");
    expect(surface.attributes("contenteditable")).toBe("true");
    expect(surface.element.innerHTML).toContain("<figure>");
    expect(surface.element.innerHTML).toContain("<figcaption>Cap</figcaption>");
    expect(wrapper.get('[data-testid="editor-toolbar"]').attributes("aria-label")).toBe(
      "Formatting toolbar",
    );
    expect(wrapper.find('[data-testid="editor-source-input"]').exists()).toBe(false);
  });

  it("toggles source mode, preserves raw HTML and syncs changes", async () => {
    const initial = '<figure><img src="/media/a.png" alt="A"><figcaption>Cap</figcaption></figure>';
    const wrapper = mountEditor(initial);
    await settle();

    await wrapper.get('[data-testid="editor-source"]').trigger("click");
    const source = wrapper.get<HTMLTextAreaElement>('[data-testid="editor-source-input"]');
    expect(source.classes()).toContain("editor-source");
    expect(source.element.value).toBe(initial);
    expect(wrapper.text()).toContain("Use Source to edit HTML the visual editor does not support.");
    expect(wrapper.get('[data-testid="editor-bold"]').attributes("disabled")).toBeDefined();

    const raw =
      '<figure><img src="/media/a.png" alt="A"><figcaption>New</figcaption></figure>' +
      '<section data-custom="1"><p>Raw HTML</p></section>';
    await source.setValue(raw);
    expect(wrapper.emitted("change")?.at(-1)).toEqual([raw]);
    expect(wrapper.find('[data-testid="editor-source-input"]').exists()).toBe(true);
    expect(wrapper.get<HTMLTextAreaElement>('[data-testid="editor-source-input"]').element.value).toBe(raw);

    await wrapper.get('[data-testid="editor-source"]').trigger("click");
    await settle();
    expect(wrapper.find('[data-testid="editor-source-input"]').exists()).toBe(false);
    const surface = wrapper.get('[data-testid="editor-surface"]');
    expect(surface.element.innerHTML).toContain("<figure>");
    expect(surface.element.innerHTML).toContain("<figcaption>New</figcaption>");
    const changed = wrapper.emitted("change")?.at(-1)?.[0] as string;
    expect(changed).toContain("<figure>");
    expect(changed).toContain("<figcaption>New</figcaption>");
  });

  it("inserts a linked figure through the image and link dialogs", async () => {
    const wrapper = mountEditor("<p>Start</p>");
    await settle();

    await wrapper.get('[data-testid="editor-image"]').trigger("click");
    expect(wrapper.find('[data-testid="editor-image-dialog"]').exists()).toBe(true);
    await wrapper.get('[data-testid="editor-image-alt"]').setValue("Photo");
    await wrapper.get('[data-testid="editor-image-caption"]').setValue("A caption");
    await wrapper.get('[data-testid="editor-image-insert"]').trigger("click");
    await settle();
    expect(wrapper.find('[data-testid="editor-image-dialog"]').exists()).toBe(false);
    const surface = wrapper.get('[data-testid="editor-surface"]');
    expect(surface.element.innerHTML).toContain('src="/media/a.png"');
    expect(surface.element.innerHTML).toContain('alt="Photo"');
    expect(surface.element.innerHTML).toContain("<figcaption>A caption</figcaption>");

    await wrapper.get('[data-testid="editor-link"]').trigger("click");
    await wrapper.get('[data-testid="editor-link-url"]').setValue("javascript:alert(1)");
    await wrapper.get('[data-testid="editor-link-dialog"] form').trigger("submit");
    expect(wrapper.find('[data-testid="editor-link-dialog"] [role="alert"]').exists()).toBe(true);
    await wrapper.get('[data-testid="editor-link-url"]').setValue("https://example.com");
    await wrapper.get('[data-testid="editor-link-title"]').setValue("Example");
    await wrapper.get('[data-testid="editor-link-dialog"] form').trigger("submit");
    await settle();
    expect(wrapper.find('[data-testid="editor-link-dialog"]').exists()).toBe(false);
    expect(surface.element.innerHTML).toContain(
      '<a href="https://example.com" title="Example">https://example.com</a>',
    );
  });
});
