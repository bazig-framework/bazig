<script setup lang="ts">
import { useI18n } from "../composables/useI18n";
import UiBadge from "../components/UiBadge.vue";
import UiButton from "../components/UiButton.vue";
import UiCard from "../components/UiCard.vue";

const { locale, dir, availableLocales, loading, setLocale, t } = useI18n();
</script>

<template>
  <section class="space-y-6" aria-labelledby="settings-heading">
    <div class="space-y-1">
      <h1 id="settings-heading" class="text-2xl font-semibold tracking-tight">
        {{ t("common.settings.title") }}
      </h1>
      <p class="text-sm">{{ t("common.settings.subtitle") }}</p>
    </div>

    <UiCard :title="t('common.settings.available')">
      <div class="space-y-4">
        <div class="flex flex-wrap gap-2" role="group" :aria-label="t('common.app.language')">
          <UiButton
            v-for="tag in availableLocales"
            :key="tag"
            type="button"
            :variant="locale === tag ? 'primary' : 'secondary'"
            :aria-pressed="locale === tag"
            :disabled="loading"
            :data-testid="`locale-btn-${tag}`"
            @click="setLocale(tag)"
          >
            {{ tag.toUpperCase() }}
          </UiButton>
        </div>

        <dl class="grid gap-3 text-sm sm:grid-cols-2">
          <div class="space-y-1">
            <dt class="font-medium">{{ t("common.settings.active_locale") }}</dt>
            <dd data-testid="active-locale">
              <UiBadge>{{ locale }}</UiBadge>
            </dd>
          </div>
          <div class="space-y-1">
            <dt class="font-medium">{{ t("common.settings.active_direction") }}</dt>
            <dd data-testid="active-dir">
              <UiBadge>{{ dir }}</UiBadge>
            </dd>
          </div>
        </dl>

        <p class="text-sm opacity-80">
          {{ t("common.settings.hint") }}
        </p>
      </div>
    </UiCard>
  </section>
</template>
