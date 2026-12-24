<script setup lang="ts">
import { Link } from "@inertiajs/vue3";

withDefaults(
  defineProps<{
    to?: string | undefined;
    type?: "button" | "submit" | "reset";
    variant?: "primary" | "secondary" | "danger";
    disabled?: boolean;
  }>(),
  {
    type: "button",
    variant: "primary",
    disabled: false,
  },
);
</script>

<template>
  <Link
    v-if="to"
    :href="to"
    class="inline-flex items-center border px-3 py-1.5 text-sm focus-visible:outline-2 focus-visible:outline-offset-2"
  >
    <slot />
  </Link>
  <button
    v-else
    :type="type"
    :disabled="disabled"
    class="inline-flex items-center border px-3 py-1.5 text-sm focus-visible:outline-2 focus-visible:outline-offset-2 disabled:opacity-50"
  >
    <slot />
  </button>
</template>
