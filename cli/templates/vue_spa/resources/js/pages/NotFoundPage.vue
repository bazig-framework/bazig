<script setup lang="ts">
import { useI18n } from "../composables/useI18n";
import UiButton from "../components/UiButton.vue";
import UiCard from "../components/UiCard.vue";

const { t } = useI18n();
</script>

<template>
  <section class="space-y-4" aria-labelledby="not-found-heading">
    <UiCard>
      <div class="space-y-3">
        <h1 id="not-found-heading" class="text-2xl font-semibold">
          {{ t("common.not_found.title") }}
        </h1>
        <p class="text-sm">{{ t("common.not_found.body") }}</p>
        <div>
          <UiButton to="/" variant="primary">
            {{ t("common.not_found.back") }}
          </UiButton>
        </div>
      </div>
    </UiCard>
  </section>
</template>
