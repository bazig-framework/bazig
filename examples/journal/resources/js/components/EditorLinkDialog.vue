<script setup lang="ts">
import { ref, useId } from "vue";
import type { EditorLabels } from "../labels";
import type { LinkValue } from "../types";
import { isSafeLinkUrl } from "../url";

const props = withDefaults(
  defineProps<{
    labels: EditorLabels;
    initialUrl?: string;
    initialTitle?: string;
  }>(),
  { initialUrl: "", initialTitle: "" },
);

const emit = defineEmits<{
  apply: [value: LinkValue];
  remove: [];
  close: [];
}>();

const prefix = useId();
const urlId = `${prefix}-link-url`;
const titleId = `${prefix}-link-title`;
const url = ref(props.initialUrl);
const title = ref(props.initialTitle);
const error = ref("");

function apply(): void {
  const href = url.value.trim();
  if (!isSafeLinkUrl(href)) {
    error.value = props.labels["link-invalid"];
    return;
  }
  error.value = "";
  emit("apply", { href, title: title.value.trim() });
}

function clearError(): void {
  if (error.value !== "") error.value = "";
}
</script>

<template>
  <div class="editor-dialog" role="dialog" :aria-label="props.labels.link" data-testid="editor-link-dialog">
    <form @submit.prevent="apply">
      <label :for="urlId">{{ props.labels["link-url"] }}</label>
      <input
        :id="urlId"
        v-model="url"
        type="text"
        inputmode="url"
        data-testid="editor-link-url"
        :aria-invalid="error ? 'true' : undefined"
        :aria-describedby="error ? `${prefix}-link-error` : undefined"
        @input="clearError"
      />
      <label :for="titleId">{{ props.labels["link-title"] }}</label>
      <input :id="titleId" v-model="title" type="text" data-testid="editor-link-title" />
      <p v-if="error" :id="`${prefix}-link-error`" class="editor-status" role="alert">{{ error }}</p>
      <div class="editor-actions">
        <button type="submit" data-testid="editor-link-apply">{{ props.labels["link-apply"] }}</button>
        <button type="button" data-testid="editor-link-remove" @click="emit('remove')">
          {{ props.labels["link-remove"] }}
        </button>
        <button type="button" data-testid="editor-link-close" @click="emit('close')">
          {{ props.labels.close }}
        </button>
      </div>
    </form>
  </div>
</template>
