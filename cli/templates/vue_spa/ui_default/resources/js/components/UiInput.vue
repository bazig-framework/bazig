<script setup lang="ts">
import { computed } from "vue";

const props = withDefaults(
  defineProps<{
    id: string;
    name: string;
    label: string;
    modelValue: string;
    placeholder?: string | undefined;
    hint?: string | undefined;
    error?: string | undefined;
    required?: boolean;
  }>(),
  {
    required: false,
  },
);

const emit = defineEmits<{
  "update:modelValue": [value: string];
}>();

const describedBy = computed(() => {
  const ids: string[] = [];
  if (props.hint) ids.push(`${props.id}-hint`);
  if (props.error) ids.push(`${props.id}-error`);
  return ids.length > 0 ? ids.join(" ") : undefined;
});

function onInput(event: Event): void {
  emit("update:modelValue", (event.target as HTMLInputElement).value);
}
</script>

<template>
  <div class="space-y-1.5 text-start">
    <label :for="id" class="block text-sm font-medium text-ink">
      {{ label }}
    </label>
    <input
      :id="id"
      :name="name"
      type="text"
      :value="modelValue"
      :placeholder="placeholder"
      :required="required"
      :aria-invalid="error ? 'true' : undefined"
      :aria-describedby="describedBy"
      class="block w-full rounded-md border bg-surface px-3 py-2 text-sm text-ink placeholder:text-slate-400 focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-accent"
      :class="error ? 'border-danger' : 'border-border'"
      @input="onInput"
    />
    <p v-if="hint" :id="`${id}-hint`" class="text-xs text-muted">
      {{ hint }}
    </p>
    <p v-if="error" :id="`${id}-error`" role="alert" class="text-sm font-medium text-error-ink">
      {{ error }}
    </p>
  </div>
</template>
