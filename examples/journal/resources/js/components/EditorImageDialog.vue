<script setup lang="ts">
import { computed, ref, useId } from "vue";

import type { EditorLabels } from "../labels";
import type { ImageInsert, MediaItem } from "../types";

const props = defineProps<{
  labels: EditorLabels;
  csrf: string;
  uploadUrl: string;
  images: MediaItem[];
}>();

const emit = defineEmits<{
  insert: [value: ImageInsert];
  close: [];
}>();

const prefix = useId();
const selectId = `${prefix}-image-select`;
const fileId = `${prefix}-image-file`;
const altId = `${prefix}-image-alt`;
const captionId = `${prefix}-image-caption`;

const uploaded = ref<MediaItem[]>([]);
const images = computed<MediaItem[]>(() => {
  const seen = new Set<string>();
  const combined: MediaItem[] = [];
  for (const item of [...props.images, ...uploaded.value]) {
    if (seen.has(item.src)) continue;
    seen.add(item.src);
    combined.push(item);
  }
  return combined;
});

const selected = ref(props.images[0]?.src ?? "");
const alt = ref("");
const caption = ref("");
const uploading = ref(false);
const error = ref("");

const statusText = computed(() => {
  if (error.value !== "") return error.value;
  if (uploading.value) return props.labels["image-uploading"];
  return "";
});

const statusRole = computed<"alert" | "status">(() => (error.value !== "" ? "alert" : "status"));

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

function insert(): void {
  const src = selected.value;
  if (src === "" || uploading.value) return;
  emit("insert", { src, alt: alt.value.trim(), caption: caption.value.trim() });
}

async function uploadFile(event: Event): Promise<void> {
  const input = event.target as HTMLInputElement;
  const file = input.files?.[0];
  if (!file) return;
  error.value = "";
  uploading.value = true;
  try {
    const body = new FormData();
    body.append("_csrf", props.csrf);
    body.append("image", file);
    const response = await fetch(props.uploadUrl, {
      method: "POST",
      body,
      credentials: "same-origin",
      headers: {
        Accept: "application/json",
        "Accept-Language": document.documentElement.lang || "en",
      },
    });
    if (response.redirected) {
      let pathname = "";
      try {
        pathname = new URL(response.url, window.location.href).pathname;
      } catch {
        pathname = "";
      }
      if (pathname === "/login") {
        window.location.assign(response.url);
        return;
      }
    }
    if (response.ok) {
      let data: unknown = null;
      try {
        data = await response.json();
      } catch {
        data = null;
      }
      const src = isRecord(data) && typeof data.src === "string" ? data.src : "";
      if (src === "") {
        error.value = props.labels["image-failed"];
        return;
      }
      const name =
        isRecord(data) && typeof data.name === "string" && data.name !== "" ? data.name : file.name;
      const item: MediaItem = { src, label: name };
      if (!images.value.some((existing) => existing.src === src)) uploaded.value.push(item);
      selected.value = src;
      return;
    }
    let message = "";
    try {
      const data: unknown = await response.json();
      if (isRecord(data) && typeof data.message === "string") message = data.message;
    } catch {
      message = "";
    }
    error.value = message !== "" ? message : props.labels["image-failed"];
  } catch {
    error.value = props.labels["image-failed"];
  } finally {
    uploading.value = false;
    input.value = "";
  }
}
</script>

<template>
  <div class="editor-dialog" role="dialog" :aria-label="props.labels['image-title']" data-testid="editor-image-dialog">
    <label :for="selectId">{{ props.labels["image-library"] }}</label>
    <select :id="selectId" v-model="selected" data-testid="editor-image-select" :disabled="images.length === 0">
      <option v-if="images.length === 0" value="" disabled>{{ props.labels["image-empty"] }}</option>
      <option v-for="item in images" :key="item.src" :value="item.src">{{ item.label }}</option>
    </select>

    <label :for="fileId">{{ props.labels["image-upload"] }}</label>
    <input
      :id="fileId"
      type="file"
      accept="image/jpeg,image/png,image/webp,image/gif"
      data-testid="editor-image-upload"
      :disabled="uploading"
      @change="uploadFile"
    />

    <label :for="altId">{{ props.labels["image-alt"] }}</label>
    <input :id="altId" v-model="alt" type="text" data-testid="editor-image-alt" />

    <label :for="captionId">{{ props.labels["image-caption"] }}</label>
    <input :id="captionId" v-model="caption" type="text" data-testid="editor-image-caption" />

    <p class="editor-status" data-testid="editor-image-status" :role="statusRole">{{ statusText }}</p>

    <div class="editor-actions">
      <button
        type="button"
        data-testid="editor-image-insert"
        :disabled="uploading || selected === ''"
        @click="insert"
      >
        {{ props.labels["image-insert"] }}
      </button>
      <button type="button" data-testid="editor-image-close" @click="emit('close')">
        {{ props.labels.close }}
      </button>
    </div>
  </div>
</template>
