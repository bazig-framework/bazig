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
  <span class="inline-block border px-2 py-0.5 text-xs">
    <slot />
  </span>
</template>
