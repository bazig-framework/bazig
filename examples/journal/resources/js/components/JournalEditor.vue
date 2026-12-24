<script setup lang="ts">
import { onBeforeUnmount, ref } from "vue";
import { EditorContent, useEditor } from "@tiptap/vue-3";
import EditorToolbar from "./EditorToolbar.vue";
import EditorLinkDialog from "./EditorLinkDialog.vue";
import EditorImageDialog from "./EditorImageDialog.vue";
import { createEditorExtensions } from "../extensions";
import type { EditorLabels } from "../labels";
import type { FormatCommand, ImageInsert, LinkValue, MediaItem, ToolbarState } from "../types";

const props = defineProps<{
  initialHtml: string;
  labels: EditorLabels;
  csrf: string;
  uploadUrl: string;
  media: MediaItem[];
}>();

const emit = defineEmits<{
  change: [html: string];
}>();

const mode = ref<"rich" | "source">("rich");
const dialog = ref<"link" | "image" | null>(null);
const html = ref(props.initialHtml);
const sourceText = ref(props.initialHtml);
const linkInitial = ref<LinkValue>({ href: "", title: "" });
const linkEditing = ref(false);

const active = ref<ToolbarState>({
  bold: false,
  italic: false,
  strike: false,
  heading2: false,
  bulletList: false,
  orderedList: false,
  blockquote: false,
  codeBlock: false,
  link: false,
});

function refreshActive(): void {
  const instance = editor.value;
  if (!instance) return;
  active.value = {
    bold: instance.isActive("bold"),
    italic: instance.isActive("italic"),
    strike: instance.isActive("strike"),
    heading2: instance.isActive("heading", { level: 2 }),
    bulletList: instance.isActive("bulletList"),
    orderedList: instance.isActive("orderedList"),
    blockquote: instance.isActive("blockquote"),
    codeBlock: instance.isActive("codeBlock"),
    link: instance.isActive("link"),
  };
}

function emitChange(): void {
  emit("change", html.value);
}

const editor = useEditor({
  content: props.initialHtml,
  extensions: createEditorExtensions(),
  editorProps: {
    attributes: {
      "aria-label": props.labels.area,
      "data-testid": "editor-surface",
      role: "textbox",
      "aria-multiline": "true",
    },
  },
  onUpdate: ({ editor: instance }) => {
    if (mode.value !== "rich") return;
    html.value = instance.getHTML();
    refreshActive();
    emitChange();
  },
  onSelectionUpdate: () => refreshActive(),
  onTransaction: () => refreshActive(),
  onFocus: () => refreshActive(),
});

function handleCommand(name: FormatCommand): void {
  const instance = editor.value;
  if (!instance || mode.value !== "rich") return;
  switch (name) {
    case "bold":
      instance.chain().focus().toggleBold().run();
      break;
    case "italic":
      instance.chain().focus().toggleItalic().run();
      break;
    case "strike":
      instance.chain().focus().toggleStrike().run();
      break;
    case "heading2":
      instance.chain().focus().toggleHeading({ level: 2 }).run();
      break;
    case "bullet-list":
      instance.chain().focus().toggleBulletList().run();
      break;
    case "ordered-list":
      instance.chain().focus().toggleOrderedList().run();
      break;
    case "blockquote":
      instance.chain().focus().toggleBlockquote().run();
      break;
    case "code-block":
      instance.chain().focus().toggleCodeBlock().run();
      break;
    case "link":
      openLinkDialog();
      break;
    case "image":
      openImageDialog();
      break;
  }
  refreshActive();
}

function openLinkDialog(): void {
  const instance = editor.value;
  if (!instance || mode.value !== "rich") return;
  const isLink = instance.isActive("link");
  const attrs = instance.getAttributes("link") as Record<string, unknown>;
  linkInitial.value = {
    href: isLink && typeof attrs.href === "string" ? attrs.href : "",
    title: isLink && typeof attrs.title === "string" ? attrs.title : "",
  };
  linkEditing.value = isLink;
  dialog.value = "link";
}

function openImageDialog(): void {
  if (!editor.value || mode.value !== "rich") return;
  dialog.value = "image";
}

function applyLink(value: LinkValue): void {
  const instance = editor.value;
  if (!instance) return;
  const title = value.title === "" ? null : value.title;
  if (linkEditing.value || !instance.state.selection.empty) {
    instance.chain().focus().extendMarkRange("link").setLink({ href: value.href, title }).run();
  } else {
    instance
      .chain()
      .focus()
      .insertContent({
        type: "text",
        text: value.href,
        marks: [{ type: "link", attrs: { href: value.href, title } }],
      })
      .run();
  }
  dialog.value = null;
  refreshActive();
}

function removeLink(): void {
  const instance = editor.value;
  if (!instance) return;
  instance.chain().focus().extendMarkRange("link").unsetLink().run();
  dialog.value = null;
  refreshActive();
}

function insertImage(value: ImageInsert): void {
  const instance = editor.value;
  if (!instance || mode.value !== "rich") return;
  const attrs = { src: value.src, alt: value.alt, title: null, width: null, height: null };
  if (value.caption !== "") {
    instance
      .chain()
      .focus()
      .insertContent({
        type: "figure",
        content: [
          { type: "image", attrs },
          { type: "figcaption", content: [{ type: "text", text: value.caption }] },
        ],
      })
      .run();
  } else {
    instance
      .chain()
      .focus()
      .insertContent({ type: "image", attrs })
      .run();
  }
  dialog.value = null;
  refreshActive();
}

function toggleSource(): void {
  if (mode.value === "rich") {
    const instance = editor.value;
    if (instance) html.value = instance.getHTML();
    sourceText.value = html.value;
    dialog.value = null;
    mode.value = "source";
    emitChange();
    return;
  }
  const instance = editor.value;
  if (!instance) {
    mode.value = "rich";
    return;
  }
  try {
    instance.commands.setContent(sourceText.value, { emitUpdate: false });
  } catch {
    return;
  }
  html.value = instance.getHTML();
  mode.value = "rich";
  dialog.value = null;
  emitChange();
  refreshActive();
}

function onSourceInput(event: Event): void {
  const target = event.target as HTMLTextAreaElement;
  sourceText.value = target.value;
  html.value = target.value;
  emitChange();
}

onBeforeUnmount(() => {
  dialog.value = null;
});
</script>

<template>
  <div class="journal-editor">
    <EditorToolbar
      :labels="props.labels"
      :mode="mode"
      :active="active"
      @command="handleCommand"
      @toggle-source="toggleSource"
    />

    <div v-show="mode === 'rich'" class="editor-surface">
      <EditorContent v-if="editor" :editor="editor" />
    </div>

    <template v-if="mode === 'source'">
      <textarea
        class="editor-source"
        data-testid="editor-source-input"
        :aria-label="props.labels.source"
        :value="sourceText"
        spellcheck="false"
        @input="onSourceInput"
      ></textarea>
      <p class="editor-status">{{ props.labels["source-hint"] }}</p>
    </template>

    <EditorLinkDialog
      v-if="dialog === 'link'"
      :labels="props.labels"
      :initial-url="linkInitial.href"
      :initial-title="linkInitial.title"
      @apply="applyLink"
      @remove="removeLink"
      @close="dialog = null"
    />

    <EditorImageDialog
      v-if="dialog === 'image'"
      :labels="props.labels"
      :csrf="props.csrf"
      :upload-url="props.uploadUrl"
      :images="props.media"
      @insert="insertImage"
      @close="dialog = null"
    />
  </div>
</template>
