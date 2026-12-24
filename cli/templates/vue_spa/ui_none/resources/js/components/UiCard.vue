<script setup lang="ts">
defineProps<{
  title?: string | undefined;
}>();
</script>

<template>
  <div class="border p-4">
    <h2 v-if="title" class="mb-2 text-base font-semibold text-start">
      {{ title }}
    </h2>
    <slot />
  </div>
</template>
