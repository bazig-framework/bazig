import { createApp } from "vue";
import JournalEditor from "./components/JournalEditor.vue";
import { readLabels } from "./labels";
import type { MediaItem } from "./types";

function confirmDestructiveForms(event: Event): void {
  const target = event.target;
  if (!(target instanceof HTMLFormElement)) return;
  const message = target.getAttribute("data-confirm");
  if (message !== null && !window.confirm(message)) event.preventDefault();
}

document.addEventListener("submit", confirmDestructiveForms);

function initEditor(): void {
  const container = document.querySelector<HTMLElement>("[data-journal-editor]");
  if (!container) return;
  const root = container.querySelector<HTMLElement>("#journal-editor-root");
  const form = container.closest("form");
  if (!root) return;
  const fallback =
    form?.querySelector<HTMLTextAreaElement>("#body") ??
    container.querySelector<HTMLTextAreaElement>("#body");
  if (!fallback) return;

  let currentHtml = fallback.value;
  const sync = (html: string): void => {
    currentHtml = html;
    fallback.value = html;
  };
  if (form) {
    form.addEventListener("submit", () => {
      fallback.value = currentHtml;
    });
  }

  const library = container.querySelector<HTMLSelectElement>("#journal-media-library");
  const media: MediaItem[] = library
    ? Array.from(library.options)
        .filter((option) => option.value !== "")
        .map((option) => ({ src: option.value, label: option.textContent ?? option.value }))
    : [];

  const app = createApp(JournalEditor, {
    initialHtml: fallback.value,
    labels: readLabels(container),
    csrf: container.getAttribute("data-csrf") ?? "",
    uploadUrl: container.getAttribute("data-upload-url") ?? "/admin/media",
    media,
    onChange: sync,
  });

  let mountFailed = false;
  app.config.errorHandler = (error) => {
    mountFailed = true;
    console.error(error);
  };
  try {
    app.mount(root);
    if (mountFailed) {
      app.unmount();
      return;
    }
    container.classList.add("is-enhanced");
  } catch (error) {
    app.unmount();
    root.replaceChildren();
    console.error(error);
  }
}

if (document.readyState === "loading") {
  document.addEventListener("DOMContentLoaded", initEditor, { once: true });
} else {
  initEditor();
}
