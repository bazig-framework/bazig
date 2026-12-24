<script setup lang="ts">
defineProps<{
  title?: string | undefined;
}>();
</script>

<template>
  <div class="rounded-xl border border-border bg-surface p-5 shadow-xs">
    <h2 v-if="title" class="mb-3 text-base font-semibold text-ink text-start">
      {{ title }}
    </h2>
    <slot />
  </div>
</template>
