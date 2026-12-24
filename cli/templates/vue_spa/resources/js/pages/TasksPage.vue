<script setup lang="ts">
import { onMounted } from "vue";
import { useForm } from "../composables/useForm";
import { useI18n } from "../composables/useI18n";
import { useTasks } from "../composables/useTasks";
import UiAlert from "../components/UiAlert.vue";
import UiBadge from "../components/UiBadge.vue";
import UiButton from "../components/UiButton.vue";
import UiCard from "../components/UiCard.vue";
import UiInput from "../components/UiInput.vue";

const { t } = useI18n();
const { tasks, loading, error, notice, load, create, toggle, remove } = useTasks();
const form = useForm({ title: "", details: "" });

onMounted(() => {
  void load();
});

async function onSubmit(): Promise<void> {
  const outcome = await form.submit(
    (values) => create({ title: values.title, details: values.details }),
    t("common.status.error"),
  );
  if (outcome.ok) {
    form.reset();
  }
}
</script>

<template>
  <section class="space-y-6" aria-labelledby="tasks-heading">
    <div class="flex flex-wrap items-baseline justify-between gap-3">
      <div class="space-y-1">
        <h1 id="tasks-heading" class="text-2xl font-semibold tracking-tight">
          {{ t("common.tasks.title") }}
        </h1>
        <p class="text-sm">{{ t("common.tasks.subtitle") }}</p>
      </div>
      <UiBadge data-testid="task-count">
        {{ t("common.tasks.count", { count: tasks.length }) }}
      </UiBadge>
    </div>

    <UiAlert v-if="notice" tone="success" data-testid="task-notice">
      {{ notice }}
    </UiAlert>
    <UiAlert v-if="error" tone="error" data-testid="task-error">
      {{ error }}
    </UiAlert>

    <UiCard :title="t('common.tasks.form.heading')">
      <form class="space-y-4" novalidate @submit.prevent="onSubmit">
        <UiAlert v-if="form.generalError.value" tone="error">
          {{ form.generalError.value }}
        </UiAlert>
        <UiInput
          id="task-title"
          v-model="form.values.title"
          name="title"
          :label="t('common.tasks.form.title_label')"
          :placeholder="t('common.tasks.form.title_placeholder')"
          :hint="t('common.tasks.form.title_hint')"
          :error="form.errors.title"
          required
          @update:model-value="form.clearError('title')"
        />
        <UiInput
          id="task-details"
          v-model="form.values.details"
          name="details"
          :label="t('common.tasks.form.details_label')"
          :placeholder="t('common.tasks.form.details_placeholder')"
          :error="form.errors.details"
          @update:model-value="form.clearError('details')"
        />
        <div class="pt-1">
          <UiButton type="submit" variant="primary" :disabled="form.submitting.value">
            {{ form.submitting.value ? t("common.tasks.form.submitting") : t("common.tasks.form.submit") }}
          </UiButton>
        </div>
      </form>
    </UiCard>

    <div v-if="loading" role="status" class="text-sm">
      {{ t("common.status.loading") }}
    </div>

    <UiCard v-else-if="tasks.length === 0">
      <p class="text-sm">{{ t("common.tasks.empty") }}</p>
    </UiCard>

    <ul v-else class="space-y-3" data-testid="task-list">
      <li v-for="task in tasks" :key="task.id" :data-testid="`task-item-${task.id}`">
        <UiCard>
          <div class="flex flex-wrap items-start justify-between gap-4">
            <div class="min-w-0 flex-1 space-y-1 text-start">
              <div class="flex flex-wrap items-center gap-2">
                <span class="font-medium" :class="task.done ? 'line-through opacity-70' : ''">
                  {{ task.title }}
                </span>
                <UiBadge :tone="task.done ? 'success' : 'neutral'">
                  {{ task.done ? t("common.tasks.status.done") : t("common.tasks.status.open") }}
                </UiBadge>
              </div>
              <p v-if="task.details" class="text-sm opacity-80">
                {{ task.details }}
              </p>
            </div>
            <div class="flex flex-wrap gap-2">
              <UiButton type="button" variant="secondary" @click="toggle(task.id)">
                {{ task.done ? t("common.tasks.action.reopen") : t("common.tasks.action.complete") }}
              </UiButton>
              <UiButton type="button" variant="danger" @click="remove(task.id)">
                {{ t("common.tasks.action.delete") }}
              </UiButton>
            </div>
          </div>
        </UiCard>
      </li>
    </ul>
  </section>
</template>
