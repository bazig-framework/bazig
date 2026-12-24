<script setup lang="ts">
import type { EditorLabels } from "../labels";
import type { FormatCommand, ToolbarState } from "../types";

const props = defineProps<{
  labels: EditorLabels;
  mode: "rich" | "source";
  active: ToolbarState;
}>();

const emit = defineEmits<{
  command: [command: FormatCommand];
  "toggle-source": [];
}>();

function command(name: FormatCommand): void {
  emit("command", name);
}

function pressed(value: boolean): "true" | "false" {
  return value ? "true" : "false";
}
</script>

<template>
  <div class="editor-toolbar" role="toolbar" :aria-label="props.labels.toolbar" data-testid="editor-toolbar">
    <button
      type="button"
      :aria-label="props.labels.bold"
      :aria-pressed="pressed(props.active.bold)"
      :disabled="props.mode === 'source'"
      data-testid="editor-bold"
      @click="command('bold')"
    >
      {{ props.labels.bold }}
    </button>
    <button
      type="button"
      :aria-label="props.labels.italic"
      :aria-pressed="pressed(props.active.italic)"
      :disabled="props.mode === 'source'"
      data-testid="editor-italic"
      @click="command('italic')"
    >
      {{ props.labels.italic }}
    </button>
    <button
      type="button"
      :aria-label="props.labels.strike"
      :aria-pressed="pressed(props.active.strike)"
      :disabled="props.mode === 'source'"
      data-testid="editor-strike"
      @click="command('strike')"
    >
      {{ props.labels.strike }}
    </button>
    <button
      type="button"
      :aria-label="props.labels.heading2"
      :aria-pressed="pressed(props.active.heading2)"
      :disabled="props.mode === 'source'"
      data-testid="editor-heading2"
      @click="command('heading2')"
    >
      {{ props.labels.heading2 }}
    </button>
    <button
      type="button"
      :aria-label="props.labels['bullet-list']"
      :aria-pressed="pressed(props.active.bulletList)"
      :disabled="props.mode === 'source'"
      data-testid="editor-bullet-list"
      @click="command('bullet-list')"
    >
      {{ props.labels["bullet-list"] }}
    </button>
    <button
      type="button"
      :aria-label="props.labels['ordered-list']"
      :aria-pressed="pressed(props.active.orderedList)"
      :disabled="props.mode === 'source'"
      data-testid="editor-ordered-list"
      @click="command('ordered-list')"
    >
      {{ props.labels["ordered-list"] }}
    </button>
    <button
      type="button"
      :aria-label="props.labels.blockquote"
      :aria-pressed="pressed(props.active.blockquote)"
      :disabled="props.mode === 'source'"
      data-testid="editor-blockquote"
      @click="command('blockquote')"
    >
      {{ props.labels.blockquote }}
    </button>
    <button
      type="button"
      :aria-label="props.labels['code-block']"
      :aria-pressed="pressed(props.active.codeBlock)"
      :disabled="props.mode === 'source'"
      data-testid="editor-code-block"
      @click="command('code-block')"
    >
      {{ props.labels["code-block"] }}
    </button>
    <button
      type="button"
      :aria-label="props.labels.link"
      :aria-pressed="pressed(props.active.link)"
      :disabled="props.mode === 'source'"
      data-testid="editor-link"
      @click="command('link')"
    >
      {{ props.labels.link }}
    </button>
    <button
      type="button"
      :aria-label="props.labels.image"
      :disabled="props.mode === 'source'"
      data-testid="editor-image"
      @click="command('image')"
    >
      {{ props.labels.image }}
    </button>
    <button
      type="button"
      :aria-label="props.mode === 'rich' ? props.labels.source : props.labels.rich"
      :aria-pressed="pressed(props.mode === 'source')"
      data-testid="editor-source"
      @click="emit('toggle-source')"
    >
      {{ props.mode === "rich" ? props.labels.source : props.labels.rich }}
    </button>
  </div>
</template>
