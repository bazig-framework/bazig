<script setup lang="ts">
import { Link } from "@inertiajs/vue3";
import { useI18n } from "../composables/useI18n";
import { useShared } from "../composables/useShared";

const { locale, dir, availableLocales, t } = useI18n();
const { url, switchLocale } = useShared();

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
              {{ t("common.nav.overview") }}
            </Link>
            <Link
              href="/tasks"
              :aria-current="isCurrent('/tasks') ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="isCurrent('/tasks') ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ t("common.nav.tasks") }}
            </Link>
            <Link
              href="/settings"
              :aria-current="isCurrent('/settings') ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="isCurrent('/settings') ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ t("common.nav.settings") }}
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

    <main id="main-content" tabindex="-1" class="mx-auto max-w-4xl p-4 focus:outline-none">
      <slot />
    </main>
  </div>
</template>
