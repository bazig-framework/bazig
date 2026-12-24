<script setup lang="ts">
import { useRoute } from "vue-router";
import { useI18n } from "../composables/useI18n";

const route = useRoute();
const { locale, dir, availableLocales, setLocale, t } = useI18n();

function onLocaleChange(event: Event): void {
  const target = event.target as HTMLSelectElement;
  void setLocale(target.value);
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
          <RouterLink to="/" class="font-semibold focus-visible:outline-2 focus-visible:outline-offset-2">
            {{ t("common.app.name") }}
          </RouterLink>

          <nav :aria-label="t('common.app.name')" class="flex flex-wrap items-center gap-3">
            <RouterLink
              to="/"
              :aria-current="route.name === 'home' ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="route.name === 'home' ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ t("common.nav.overview") }}
            </RouterLink>
            <RouterLink
              to="/tasks"
              :aria-current="route.name === 'tasks' ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="route.name === 'tasks' ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ t("common.nav.tasks") }}
            </RouterLink>
            <RouterLink
              to="/settings"
              :aria-current="route.name === 'settings' ? 'page' : undefined"
              class="underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2"
              :class="route.name === 'settings' ? 'font-semibold underline' : 'hover:underline'"
            >
              {{ t("common.nav.settings") }}
            </RouterLink>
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
