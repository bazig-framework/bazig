import { Editor, Node } from "@tiptap/core";
import StarterKit from "@tiptap/starter-kit";
import Image from "@tiptap/extension-image";
import Link from "@tiptap/extension-link";
import { isSafeImageSrc, isSafeLinkUrl } from "./url";

function createLink() {
  return Link.extend({
    addAttributes() {
      return {
        ...this.parent?.(),
        title: {
          default: null,
          parseHTML: (element) => element.getAttribute("title"),
          renderHTML: (attributes) => {
            const title: unknown = attributes.title;
            return typeof title === "string" && title.length > 0 ? { title } : {};
          },
        },
      };
    },
    renderHTML({ HTMLAttributes }) {
      const attrs: Record<string, string> = {};
      const href: unknown = HTMLAttributes.href;
      if (typeof href === "string" && isSafeLinkUrl(href)) attrs.href = href;
      const title: unknown = HTMLAttributes.title;
      if (typeof title === "string" && title.length > 0) attrs.title = title;
      return ["a", attrs, 0];
    },
  }).configure({
    openOnClick: false,
    protocols: ["http", "https", "mailto"],
    isAllowedUri: (url) => isSafeLinkUrl(url ?? ""),
    HTMLAttributes: {},
  });
}

function createImage() {
  return Image.extend({
    parseHTML() {
      return [
        {
          tag: "img[src]",
          getAttrs: (dom) => {
            const src = (dom as HTMLElement).getAttribute("src");
            return src !== null && isSafeImageSrc(src) ? null : false;
          },
        },
      ];
    },
    renderHTML({ HTMLAttributes }) {
      const attrs: Record<string, string> = {};
      for (const name of ["src", "alt", "title", "width", "height"] as const) {
        const value: unknown = HTMLAttributes[name];
        if (value === null || value === undefined) continue;
        attrs[name] = String(value);
      }
      return ["img", attrs];
    },
  }).configure({ inline: false, allowBase64: false, HTMLAttributes: {} });
}

function createFigure() {
  return Node.create({
    name: "figure",
    group: "block",
    content: "image figcaption?",
    parseHTML() {
      return [{ tag: "figure" }];
    },
    renderHTML({ HTMLAttributes }) {
      return ["figure", HTMLAttributes, 0];
    },
  });
}

function createFigcaption() {
  return Node.create({
    name: "figcaption",
    group: "block",
    content: "inline*",
    parseHTML() {
      return [{ tag: "figcaption" }];
    },
    renderHTML({ HTMLAttributes }) {
      return ["figcaption", HTMLAttributes, 0];
    },
  });
}

export function createEditorExtensions() {
  return [
    StarterKit.configure({
      heading: { levels: [2, 3, 4] },
      link: false,
    }),
    createLink(),
    createImage(),
    createFigure(),
    createFigcaption(),
  ];
}

export function roundTripHtml(html: string): string {
  const element = document.createElement("div");
  document.body.appendChild(element);
  const editor = new Editor({
    element,
    extensions: createEditorExtensions(),
    content: html,
  });
  try {
    return editor.getHTML();
  } finally {
    editor.destroy();
    element.remove();
  }
}
