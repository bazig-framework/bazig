import { afterEach, describe, expect, it, vi } from "vitest";
import { flushPromises } from "@vue/test-utils";
import { nextTick } from "vue";

async function settle(): Promise<void> {
  await flushPromises();
  await nextTick();
  await flushPromises();
}

afterEach(() => {
  vi.restoreAllMocks();
  document.body.innerHTML = "";
});

describe("editor entry", () => {
  it("enhances the container, syncs the native textarea and confirms data-confirm forms", async () => {
    document.body.innerHTML = `
      <form id="article-form" method="post" action="/admin/articles">
        <input type="hidden" name="_csrf" value="csrf-token">
        <div class="editor-shell" data-journal-editor
          data-csrf="csrf-token" data-upload-url="/admin/media"
          data-label-bold="Gras" data-label-area="Corps">
          <div id="journal-editor-root"></div>
          <textarea id="body" name="body">&lt;p&gt;Hello&lt;/p&gt;</textarea>
          <select id="journal-media-library" hidden>
            <option value="/media/a.png">a.png</option>
          </select>
        </div>
        <button name="intent" value="save">Save</button>
      </form>
      <form id="delete-form" method="post" action="/admin/articles/1/delete" data-confirm="Delete this article?">
        <button>Delete</button>
      </form>`;

    await import("../editor");
    await settle();

    const container = document.querySelector<HTMLElement>("[data-journal-editor]");
    const native = document.querySelector<HTMLTextAreaElement>("#body");
    const form = document.querySelector<HTMLFormElement>("#article-form");
    if (!container || !native || !form) throw new Error("fixture missing");

    expect(container.classList.contains("is-enhanced")).toBe(true);
    expect(document.querySelector('[data-testid="editor-toolbar"]')).not.toBeNull();
    expect(document.querySelector('[data-testid="editor-bold"]')?.getAttribute("aria-label")).toBe("Gras");
    expect(document.querySelector('[data-testid="editor-italic"]')?.getAttribute("aria-label")).toBe("Italic");
    expect(native.value).toBe("<p>Hello</p>");

    const sourceToggle = document.querySelector<HTMLButtonElement>('[data-testid="editor-source"]');
    sourceToggle?.click();
    await settle();
    const source = document.querySelector<HTMLTextAreaElement>('[data-testid="editor-source-input"]');
    if (!source) throw new Error("source textarea missing");
    source.value = '<figure><img src="/media/a.png" alt="A"><figcaption>Cap</figcaption></figure>';
    source.dispatchEvent(new Event("input", { bubbles: true }));
    expect(native.value).toBe(
      '<figure><img src="/media/a.png" alt="A"><figcaption>Cap</figcaption></figure>',
    );
    const submit = new Event("submit", { bubbles: true, cancelable: true });
    form.dispatchEvent(submit);
    expect(native.value).toBe(
      '<figure><img src="/media/a.png" alt="A"><figcaption>Cap</figcaption></figure>',
    );

    const confirmSpy = vi.fn(() => false);
    Object.defineProperty(window, "confirm", {
      value: confirmSpy,
      configurable: true,
      writable: true,
    });
    const deleteForm = document.querySelector<HTMLFormElement>("#delete-form");
    if (!deleteForm) throw new Error("delete form missing");
    const blocked = new Event("submit", { bubbles: true, cancelable: true });
    deleteForm.dispatchEvent(blocked);
    expect(confirmSpy).toHaveBeenCalledWith("Delete this article?");
    expect(blocked.defaultPrevented).toBe(true);

    confirmSpy.mockReturnValue(true);
    const allowed = new Event("submit", { bubbles: true, cancelable: true });
    deleteForm.dispatchEvent(allowed);
    expect(allowed.defaultPrevented).toBe(false);
  });
});
