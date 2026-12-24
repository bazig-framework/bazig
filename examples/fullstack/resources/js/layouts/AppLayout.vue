<script setup lang="ts">
import { computed } from "vue";
import { Link } from "@inertiajs/vue3";
import { useI18n } from "../composables/useI18n";
import { useShared } from "../composables/useShared";
import UiAlert from "../components/UiAlert.vue";

const { locale, dir, availableLocales, t } = useI18n();
const { url, flash, user, unread, switchLocale } = useShared();

const inboxLabel = computed(() =>
  unread.value > 0 ? t("common.nav.inbox_unread", { count: unread.value }) : t("common.nav.inbox"),
);
const accountPath = computed(() => (user.value ? "/account" : "/login"));
const accountLabel = computed(() =>
  user.value ? t("common.nav.account") : t("common.nav.login"),
);

function onLocaleChange(event: Event): void {
  const target = event.target as HTMLSelectElement;
  void switchLocale(target.value);
}

function isCurrent(path: string): boolean {
  const clean = url.value.split("?")[0] ?? "/";
  return clean === path;
}
</script>

<template>
  <div class="min-h-screen" :dir="dir" data-ui-preset="none">
    <a
      href="#main-content"
      class="sr-only focus:not-sr-only focus:fixed focus:top-2 focus:start-2 focus:z-50 focus:border focus:bg-white focus:px-3 focus:py-1 focus:outline-2"
    >
      {{ t("common.app.skip") }}
    </a>

    <header class="border-b">
      <div class="mx-auto flex max-w-4xl flex-wrap items-center justify-between gap-4 p-4">
        <div class="flex flex-wrap items-center gap-4">
          <Link href="/" class="font-semibold focus-visible:outline-2 focus-visible:outline-offset-2">
            {{ t("common.app.name") }}
          </Link>

          <nav :aria-label="t('common.app.name')" class="flex flex-wrap items-center gap-3">
            <Link
              href="/"
              :aria-current="isCurrent('/') ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="isCurrent('/') ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ t("common.nav.projects") }}
            </Link>
            <Link
              href="/inbox"
              :aria-current="isCurrent('/inbox') ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="isCurrent('/inbox') ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ inboxLabel }}
            </Link>
            <Link
              :href="accountPath"
              :aria-current="isCurrent(accountPath) ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="isCurrent(accountPath) ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ accountLabel }}
            </Link>
          </nav>
        </div>

        <div class="flex items-center gap-2">
          <label for="header-locale" class="text-sm">
            {{ t("common.app.language") }}
          </label>
          <select
            id="header-locale"
            data-testid="locale-select"
            :value="locale"
            class="border px-2 py-1 text-sm focus-visible:outline-2 focus-visible:outline-offset-2"
            @change="onLocaleChange"
          >
            <option v-for="tag in availableLocales" :key="tag" :value="tag">
              {{ tag.toUpperCase() }}
            </option>
          </select>
        </div>
      </div>
    </header>

    <main id="main-content" tabindex="-1" class="mx-auto max-w-4xl space-y-4 p-4 focus:outline-none">
      <UiAlert v-if="flash.success" tone="success" data-testid="flash-success">
        {{ flash.success }}
      </UiAlert>
      <UiAlert v-if="flash.error" tone="error" data-testid="flash-error">
        {{ flash.error }}
      </UiAlert>
      <UiAlert v-if="flash.info" tone="info" data-testid="flash-info">
        {{ flash.info }}
      </UiAlert>
      <slot />
    </main>
  </div>
</template>
