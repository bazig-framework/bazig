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
  <div class="min-h-screen bg-canvas text-ink" :dir="dir" data-ui-preset="default">
    <a
      href="#main-content"
      class="sr-only focus:not-sr-only focus:fixed focus:top-3 focus:start-3 focus:z-50 focus:rounded-md focus:bg-accent focus:px-4 focus:py-2 focus:text-sm focus:font-medium focus:text-white focus:outline-2 focus:outline-offset-2 focus:outline-ink"
    >
      {{ t("common.app.skip") }}
    </a>

    <header class="border-b border-border bg-surface">
      <div class="mx-auto flex max-w-5xl flex-wrap items-center justify-between gap-4 px-4 py-4 sm:px-6">
        <div class="flex flex-wrap items-center gap-6">
          <Link
            href="/"
            class="text-base font-semibold tracking-tight text-ink hover:text-accent focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent"
          >
            {{ t("common.app.name") }}
          </Link>

          <nav :aria-label="t('common.app.name')" class="flex flex-wrap items-center gap-1">
            <Link
              href="/"
              :aria-current="isCurrent('/') ? 'page' : undefined"
              class="rounded-md px-3 py-1.5 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent"
              :class="isCurrent('/') ? 'bg-slate-900 text-white' : 'text-muted hover:bg-slate-100 hover:text-ink'"
            >
              {{ t("common.nav.overview") }}
            </Link>
            <Link
              href="/tasks"
              :aria-current="isCurrent('/tasks') ? 'page' : undefined"
              class="rounded-md px-3 py-1.5 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent"
              :class="isCurrent('/tasks') ? 'bg-slate-900 text-white' : 'text-muted hover:bg-slate-100 hover:text-ink'"
            >
              {{ t("common.nav.tasks") }}
            </Link>
            <Link
              href="/settings"
              :aria-current="isCurrent('/settings') ? 'page' : undefined"
              class="rounded-md px-3 py-1.5 text-sm font-medium transition-colors focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent"
              :class="isCurrent('/settings') ? 'bg-slate-900 text-white' : 'text-muted hover:bg-slate-100 hover:text-ink'"
            >
              {{ t("common.nav.settings") }}
            </Link>
          </nav>
        </div>

        <div class="flex items-center gap-2">
          <label for="header-locale" class="text-xs font-medium text-muted">
            {{ t("common.app.language") }}
          </label>
          <select
            id="header-locale"
            data-testid="locale-select"
            :value="locale"
            class="rounded-md border border-border bg-surface px-2.5 py-1 text-sm text-ink focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-accent"
            @change="onLocaleChange"
          >
            <option v-for="tag in availableLocales" :key="tag" :value="tag">
              {{ tag.toUpperCase() }}
            </option>
          </select>
        </div>
      </div>
    </header>

    <main id="main-content" tabindex="-1" class="mx-auto max-w-5xl px-4 py-8 sm:px-6 focus:outline-none">
      <slot />
    </main>
  </div>
</template>
