export const labelKeys = [
  "toolbar",
  "area",
  "bold",
  "italic",
  "strike",
  "heading2",
  "bullet-list",
  "ordered-list",
  "blockquote",
  "code-block",
  "link",
  "image",
  "source",
  "rich",
  "source-hint",
  "link-url",
  "link-title",
  "link-apply",
  "link-remove",
  "link-invalid",
  "image-title",
  "image-library",
  "image-upload",
  "image-alt",
  "image-caption",
  "image-insert",
  "image-uploading",
  "image-empty",
  "image-failed",
  "close",
] as const;

export type LabelKey = (typeof labelKeys)[number];
export type EditorLabels = Record<LabelKey, string>;

export const fallbackLabels: EditorLabels = {
  toolbar: "Formatting toolbar",
  area: "Article body",
  bold: "Bold",
  italic: "Italic",
  strike: "Strikethrough",
  heading2: "Heading 2",
  "bullet-list": "Bulleted list",
  "ordered-list": "Numbered list",
  blockquote: "Quote",
  "code-block": "Code block",
  link: "Link",
  image: "Image",
  source: "Source",
  rich: "Visual editor",
  "source-hint": "Use Source to edit HTML the visual editor does not support.",
  "link-url": "Link URL",
  "link-title": "Title (optional)",
  "link-apply": "Apply link",
  "link-remove": "Remove link",
  "link-invalid": "Enter a relative or http(s) link.",
  "image-title": "Insert image",
  "image-library": "Image",
  "image-upload": "Upload image",
  "image-alt": "Alternative text",
  "image-caption": "Caption (optional)",
  "image-insert": "Insert",
  "image-uploading": "Uploading…",
  "image-empty": "No images yet.",
  "image-failed": "The image could not be uploaded.",
  close: "Close",
};

export function readLabels(container: Element): EditorLabels {
  const labels = { ...fallbackLabels };
  for (const key of labelKeys) {
    const value = container.getAttribute(`data-label-${key}`);
    if (value !== null && value !== "") labels[key] = value;
  }
  return labels;
}
