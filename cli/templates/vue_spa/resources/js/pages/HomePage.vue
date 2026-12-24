<script setup lang="ts">
import { onMounted, ref } from "vue";
import { useApi } from "../composables/useApi";
import { useI18n } from "../composables/useI18n";
import type { AppInfo } from "../generated/api";
import UiBadge from "../components/UiBadge.vue";
import UiButton from "../components/UiButton.vue";
import UiCard from "../components/UiCard.vue";

const api = useApi();
const { t } = useI18n();
const info = ref<AppInfo | null>(null);

onMounted(async () => {
  const res = await api.getInfo();
  if (res.ok) info.value = res.data;
});
</script>

<template>
  <section class="space-y-8" aria-labelledby="home-heading">
    <div class="space-y-4">
      <UiBadge>{{ t("common.home.eyebrow") }}</UiBadge>
      <h1 id="home-heading" class="text-3xl font-semibold tracking-tight sm:text-4xl">
        {{ t("common.home.title") }}
      </h1>
      <p class="max-w-2xl text-base leading-relaxed">
        {{ t("common.home.lead") }}
      </p>
      <div class="flex flex-wrap gap-3 pt-1">
        <UiButton to="/tasks" variant="primary">
          {{ t("common.home.cta.tasks") }}
        </UiButton>
        <UiButton to="/settings" variant="secondary">
          {{ t("common.home.cta.settings") }}
        </UiButton>
      </div>
    </div>

    <div class="grid gap-4 md:grid-cols-3">
      <UiCard :title="t('common.home.card.contracts.title')">
        <p class="text-sm leading-relaxed">{{ t("common.home.card.contracts.body") }}</p>
      </UiCard>
      <UiCard :title="t('common.home.card.i18n.title')">
        <p class="text-sm leading-relaxed">{{ t("common.home.card.i18n.body") }}</p>
      </UiCard>
      <UiCard :title="t('common.home.card.ui.title')">
        <p class="text-sm leading-relaxed">{{ t("common.home.card.ui.body") }}</p>
      </UiCard>
    </div>

    <div v-if="info" class="flex flex-wrap gap-3 text-sm" data-testid="server-meta">
      <UiBadge>{{ t("common.home.meta.version", { version: info.version }) }}</UiBadge>
      <UiBadge>{{ t("common.home.meta.locales", { locales: info.locales.join(", ") }) }}</UiBadge>
    </div>
  </section>
</template>
