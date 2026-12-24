export type FormatCommand =
  | "bold"
  | "italic"
  | "strike"
  | "heading2"
  | "bullet-list"
  | "ordered-list"
  | "blockquote"
  | "code-block"
  | "link"
  | "image";

export interface ToolbarState {
  bold: boolean;
  italic: boolean;
  strike: boolean;
  heading2: boolean;
  bulletList: boolean;
  orderedList: boolean;
  blockquote: boolean;
  codeBlock: boolean;
  link: boolean;
}

export interface MediaItem {
  src: string;
  label: string;
}

export interface ImageInsert {
  src: string;
  alt: string;
  caption: string;
}

export interface LinkValue {
  href: string;
  title: string;
}
