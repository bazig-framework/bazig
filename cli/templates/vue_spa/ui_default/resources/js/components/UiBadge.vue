<script setup lang="ts">
withDefaults(
  defineProps<{
    tone?: "neutral" | "success";
  }>(),
  {
    tone: "neutral",
  },
);
</script>

<template>
  <span
    class="inline-flex items-center rounded-full px-2.5 py-0.5 text-xs font-medium"
    :class="tone === 'success' ? 'bg-success-bg text-success-ink' : 'bg-slate-200 text-ink'"
  >
    <slot />
  </span>
</template>
