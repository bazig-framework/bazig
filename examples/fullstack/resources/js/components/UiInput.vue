<script setup lang="ts">
import { computed } from "vue";

defineOptions({ inheritAttrs: false });

const props = withDefaults(
  defineProps<{
    id: string;
    name: string;
    label: string;
    modelValue: string;
    type?: "text" | "email" | "password";
    placeholder?: string | undefined;
    hint?: string | undefined;
    error?: string | undefined;
    errorTestid?: string | undefined;
    required?: boolean;
  }>(),
  {
    type: "text",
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
  <div class="space-y-1 text-start">
    <label :for="id" class="block text-sm font-medium">
      {{ label }}
    </label>
    <input
      v-bind="$attrs"
      :id="id"
      :name="name"
      :type="type"
      :value="modelValue"
      :placeholder="placeholder"
      :required="required"
      :aria-invalid="error ? 'true' : undefined"
      :aria-describedby="describedBy"
      class="block w-full border px-2 py-1.5 text-sm focus-visible:outline-2 focus-visible:outline-offset-1"
      @input="onInput"
    />
    <p v-if="hint" :id="`${id}-hint`" class="text-xs">
      {{ hint }}
    </p>
    <p
      v-if="error"
      :id="`${id}-error`"
      :data-testid="errorTestid"
      role="alert"
      class="text-sm font-medium"
    >
      {{ error }}
    </p>
  </div>
</template>
