<script setup lang="ts">
const props = withDefaults(
  defineProps<{
    tone?: "info" | "success" | "error";
  }>(),
  {
    tone: "info",
  },
);
</script>

<template>
  <div
    :role="props.tone === 'error' ? 'alert' : 'status'"
    :aria-live="props.tone === 'error' ? 'assertive' : 'polite'"
    class="border p-3 text-sm text-start"
  >
    <slot />
  </div>
</template>
