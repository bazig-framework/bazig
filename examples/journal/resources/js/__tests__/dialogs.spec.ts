import { afterEach, describe, expect, it, vi } from "vitest";
import { flushPromises, mount, type VueWrapper } from "@vue/test-utils";
import EditorLinkDialog from "../components/EditorLinkDialog.vue";
import EditorImageDialog from "../components/EditorImageDialog.vue";
import { fallbackLabels, type EditorLabels } from "../labels";
import type { MediaItem } from "../types";

const labels: EditorLabels = {
  ...fallbackLabels,
  "link-invalid": "Enter a relative or http(s) link.",
  "image-uploading": "Uploading…",
  "image-failed": "The image could not be uploaded.",
};

const media: MediaItem[] = [
  { src: "/media/a.png", label: "first.png" },
  { src: "/media/b.png", label: "second.png" },
];

function mockResponse(body: unknown, status: number, extra: Partial<Response> = {}): Response {
  return {
    ok: status >= 200 && status < 300,
    status,
    redirected: false,
    url: "",
    json: async () => body,
    ...extra,
  } as unknown as Response;
}

function chooseFile(wrapper: VueWrapper, file: File): Promise<void> {
  const input = wrapper.get('[data-testid="editor-image-upload"]').element as HTMLInputElement;
  Object.defineProperty(input, "files", { value: [file], configurable: true });
  return wrapper.get('[data-testid="editor-image-upload"]').trigger("change");
}

describe("EditorLinkDialog", () => {
  it("rejects unsafe links and applies valid ones", async () => {
    const wrapper = mount(EditorLinkDialog, { props: { labels } });
    await wrapper.get('[data-testid="editor-link-url"]').setValue("javascript:alert(1)");
    await wrapper.get('[data-testid="editor-link-url"]').trigger("input");
    await wrapper.get('[data-testid="editor-link-dialog"] form').trigger("submit");
    expect(wrapper.emitted("apply")).toBeUndefined();
    expect(wrapper.get('[role="alert"]').text()).toBe("Enter a relative or http(s) link.");

    await wrapper.get('[data-testid="editor-link-url"]').setValue(" /articles/other ");
    await wrapper.get('[data-testid="editor-link-title"]').setValue("Lire");
    await wrapper.get('[data-testid="editor-link-dialog"] form').trigger("submit");
    expect(wrapper.emitted("apply")).toEqual([[{ href: "/articles/other", title: "Lire" }]]);
    await wrapper.get('[data-testid="editor-link-remove"]').trigger("click");
    expect(wrapper.emitted("remove")).toHaveLength(1);
    await wrapper.get('[data-testid="editor-link-close"]').trigger("click");
    expect(wrapper.emitted("close")).toHaveLength(1);
  });
});

describe("EditorImageDialog", () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    document.documentElement.lang = "en";
  });

  it("lists media options and emits the selected image", async () => {
    const wrapper = mount(EditorImageDialog, {
      props: { labels, csrf: "csrf-token", uploadUrl: "/admin/media", images: media },
    });
    expect(wrapper.get('[data-testid="editor-image-dialog"]').attributes("role")).toBe("dialog");
    const select = wrapper.get('[data-testid="editor-image-select"]');
    const options = select.findAll("option");
    expect(options.map((option) => option.attributes("value"))).toEqual(["/media/a.png", "/media/b.png"]);
    expect(options.map((option) => option.text())).toEqual(["first.png", "second.png"]);
    await select.setValue("/media/b.png");
    await wrapper.get('[data-testid="editor-image-alt"]').setValue("A photo");
    await wrapper.get('[data-testid="editor-image-caption"]').setValue("Caption");
    await wrapper.get('[data-testid="editor-image-insert"]').trigger("click");
    expect(wrapper.emitted("insert")).toEqual([
      [{ src: "/media/b.png", alt: "A photo", caption: "Caption" }],
    ]);
  });

  it("shows the empty library label when no media exists", () => {
    const wrapper = mount(EditorImageDialog, {
      props: { labels, csrf: "csrf-token", uploadUrl: "/admin/media", images: [] },
    });
    expect(wrapper.get('[data-testid="editor-image-select"]').text()).toContain("No images yet.");
    expect(wrapper.get('[data-testid="editor-image-insert"]').attributes("disabled")).toBeDefined();
  });

  it("uploads an image, adds it to the chooser and selects it", async () => {
    let resolveFetch: ((value: Response) => void) | undefined;
    const fetchMock = vi.fn(
      (_input: RequestInfo | URL, _init?: RequestInit) =>
        new Promise<Response>((resolve) => {
          resolveFetch = resolve;
        }),
    );
    vi.stubGlobal("fetch", fetchMock);
    document.documentElement.lang = "fr";
    const wrapper = mount(EditorImageDialog, {
      props: { labels, csrf: "csrf-token", uploadUrl: "/admin/media", images: media },
    });
    const file = new File(["png"], "photo.png", { type: "image/png" });
    await chooseFile(wrapper, file);
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(wrapper.get('[data-testid="editor-image-status"]').text()).toBe("Uploading…");

    const call = fetchMock.mock.calls[0];
    expect(call?.[0]).toBe("/admin/media");
    const init = call?.[1];
    expect(init?.method).toBe("POST");
    const headers = init?.headers as Record<string, string>;
    expect(headers.Accept).toBe("application/json");
    expect(headers["Accept-Language"]).toBe("fr");
    const body = init?.body as FormData;
    expect(body.get("_csrf")).toBe("csrf-token");
    expect((body.get("image") as File).name).toBe("photo.png");

    resolveFetch?.(mockResponse({ src: "/media/new.png", name: "photo.png" }, 201));
    await flushPromises();
    expect(wrapper.get('[data-testid="editor-image-status"]').text()).toBe("");
    const select = wrapper.get('[data-testid="editor-image-select"]').element as HTMLSelectElement;
    expect(select.value).toBe("/media/new.png");
    expect(Array.from(select.options).map((option) => option.value)).toContain("/media/new.png");
    expect(Array.from(select.options).map((option) => option.text)).toContain("photo.png");
  });

  it("shows the server validation message and falls back on network errors", async () => {
    const fetchMock = vi.fn().mockResolvedValue(
      mockResponse({ message: "Images are limited to 5 MiB." }, 422),
    );
    vi.stubGlobal("fetch", fetchMock);
    const wrapper = mount(EditorImageDialog, {
      props: { labels, csrf: "csrf-token", uploadUrl: "/admin/media", images: media },
    });
    await chooseFile(wrapper, new File(["x"], "big.png", { type: "image/png" }));
    await flushPromises();
    const status = wrapper.get('[data-testid="editor-image-status"]');
    expect(status.attributes("role")).toBe("alert");
    expect(status.text()).toBe("Images are limited to 5 MiB.");

    fetchMock.mockRejectedValueOnce(new Error("offline"));
    await chooseFile(wrapper, new File(["x"], "again.png", { type: "image/png" }));
    await flushPromises();
    expect(wrapper.get('[data-testid="editor-image-status"]').text()).toBe(
      "The image could not be uploaded.",
    );
  });
});
