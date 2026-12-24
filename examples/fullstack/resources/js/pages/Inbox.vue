<script setup lang="ts">
import { computed } from "vue";
import type { InboxProps } from "../generated/pages";
import { useI18n } from "../composables/useI18n";
import { useShared } from "../composables/useShared";
import AppLayout from "../layouts/AppLayout.vue";
import UiBadge from "../components/UiBadge.vue";
import UiButton from "../components/UiButton.vue";
import UiCard from "../components/UiCard.vue";

defineProps<InboxProps>();

const { t } = useI18n();
const { page } = useShared();
const csrf = computed(() => String(page.props.csrf ?? ""));
</script>

<template>
  <AppLayout>
    <section class="space-y-6" aria-labelledby="inbox-heading">
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="space-y-1">
          <h1 id="inbox-heading" class="text-2xl font-semibold tracking-tight">
            {{ t("common.inbox.title") }}
          </h1>
          <p class="text-sm">{{ t("common.inbox.subtitle") }}</p>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <UiBadge data-testid="inbox-unread">
            {{ t("common.inbox.unread", { count: unread }) }}
          </UiBadge>
          <UiButton to="/" variant="secondary" data-testid="inbox-back">
            {{ t("common.nav.projects") }}
          </UiButton>
        </div>
      </div>

      <form v-if="unread > 0" action="/inbox/read" method="post" data-testid="inbox-mark-all-form">
        <input type="hidden" name="_csrf" :value="csrf" />
        <UiButton type="submit" variant="primary" data-testid="inbox-mark-all">
          {{ t("common.inbox.mark_all") }}
        </UiButton>
      </form>

      <div data-testid="inbox-list" class="space-y-3">
        <UiCard v-if="items.length === 0">
          <p class="text-sm">{{ t("common.inbox.empty") }}</p>
        </UiCard>
        <ul v-else class="space-y-3">
          <li v-for="item in items" :key="item.id" :data-testid="`inbox-item-${item.id}`">
            <UiCard>
              <div class="flex flex-wrap items-start justify-between gap-3">
                <div class="min-w-0 flex-1 space-y-1 text-start">
                  <p class="text-sm">
                    <span class="font-medium">{{ t("common.inbox.kind") }}:</span>
                    {{ item.kind }}
                  </p>
                  <p class="text-sm opacity-80" :data-testid="`inbox-data-${item.id}`">
                    {{ item.data }}
                  </p>
                </div>
                <UiBadge :tone="item.read ? 'neutral' : 'success'">
                  {{ item.read ? t("common.inbox.read") : t("common.inbox.unread_badge") }}
                </UiBadge>
              </div>
            </UiCard>
          </li>
        </ul>
      </div>
    </section>
  </AppLayout>
</template>
