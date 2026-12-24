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
    class="rounded-lg border px-4 py-3 text-sm font-medium text-start"
    :class="
      props.tone === 'error'
        ? 'border-red-300 bg-error-bg text-error-ink'
        : props.tone === 'success'
          ? 'border-emerald-300 bg-success-bg text-success-ink'
          : 'border-border bg-surface text-ink'
    "
  >
    <slot />
  </div>
</template>
