import { computed, inject, provide, reactive, ref, type ComputedRef, type InjectionKey, type Ref } from "vue";
import enCommon from "../../lang/en/common.json";
import type { Locale, TranslationKey, Translations } from "../generated/lang";
import type { CatalogEntry, CatalogLoader, CatalogModule, Direction, RawCatalog } from "../types/i18n";

const RTL_SCRIPTS = new Set(["Adlm", "Arab", "Hebr", "Mand", "Mend", "Nkoo", "Rohg", "Samr", "Syrc", "Thaa"]);
const RTL_LANGUAGES = new Set(["ar", "ckb", "dv", "fa", "he", "ks", "nqo", "ps", "sd", "syr", "ug", "ur", "yi"]);

// Server-only domains like `validation.json` and `server.json` are never bundled into the frontend.
const discoveredLoaders = import.meta.glob<CatalogModule>("../../lang/*/common.json");

export function directionForLocale(tag: string): Direction {
  const parts = tag.replace(/_/g, "-").split("-");
  const lang = (parts[0] ?? "").toLowerCase();
  for (let i = 1; i < parts.length; i += 1) {
    const part = parts[i] ?? "";
    if (part.length === 4 && /^[A-Z][a-z]{3}$/.test(part)) {
      return RTL_SCRIPTS.has(part) ? "rtl" : "ltr";
    }
  }
  return RTL_LANGUAGES.has(lang) ? "rtl" : "ltr";
}

function prefixDomain(domain: string, raw: RawCatalog): Record<string, CatalogEntry> {
  const out: Record<string, CatalogEntry> = {};
  for (const [key, value] of Object.entries(raw)) {
    out[`${domain}.${key}`] = value;
  }
  return out;
}

function defaultLoaders(): Record<string, CatalogLoader> {
  const map: Record<string, CatalogLoader> = {};
  for (const [path, loader] of Object.entries(discoveredLoaders)) {
    const match = /\/lang\/([^/]+)\/common\.json$/.exec(path);
    if (match?.[1]) map[match[1]] = loader;
  }
  return map;
}

function formatMessage(template: string, params: Record<string, string | number>): string {
  let result = "";
  let i = 0;
  while (i < template.length) {
    const ch = template[i];
    if (ch === "{" || ch === "}") {
      if (template[i + 1] === ch) {
        result += ch;
        i += 2;
        continue;
      }
      if (ch === "{") {
        const end = template.indexOf("}", i + 1);
        if (end !== -1) {
          const name = template.slice(i + 1, end);
          const value = params[name];
          result += value !== undefined ? String(value) : template.slice(i, end + 1);
          i = end + 1;
          continue;
        }
      }
    }
    result += ch ?? "";
    i += 1;
  }
  return result;
}

function selectForm(locale: string, entry: CatalogEntry, count: number | undefined): string {
  if (typeof entry === "string") return entry;
  if (count !== undefined) {
    const exact = entry[`=${count}`];
    if (exact !== undefined) return exact;
    try {
      const category = new Intl.PluralRules(locale).select(count);
      const matched = entry[category];
      if (matched !== undefined) return matched;
    } catch {
    }
  }
  return entry.other;
}

type ParamsArg<K extends TranslationKey> = Record<string, never> extends Translations[K]
  ? [params?: Record<string, never>]
  : [params: Translations[K]];

export interface I18nInstance {
  readonly locale: Ref<string>;
  readonly dir: ComputedRef<Direction>;
  readonly loading: Ref<boolean>;
  readonly availableLocales: ComputedRef<string[]>;
  setLocale: (next: string) => Promise<void>;
  t: <K extends TranslationKey>(key: K, ...args: ParamsArg<K>) => string;
  tr: (key: string, params?: Record<string, string | number>) => string;
}

export interface CreateI18nOptions {
  initialLocale?: string;
  loaders?: Record<string, CatalogLoader>;
  syncDocument?: boolean;
}

const I18N_KEY: InjectionKey<I18nInstance> = Symbol("bazig-i18n");

function readLocaleCookie(): string | null {
  if (typeof document === "undefined") return null;
  for (const part of document.cookie.split(";")) {
    const trimmed = part.trim();
    if (trimmed.startsWith("locale=")) {
      return decodeURIComponent(trimmed.slice("locale=".length));
    }
  }
  return null;
}

function applyDocumentLocale(tag: string, dir: Direction): void {
  if (typeof document === "undefined") return;
  document.documentElement.lang = tag;
  document.documentElement.dir = dir;
  document.cookie = `locale=${encodeURIComponent(tag)}; path=/; SameSite=Lax`;
}

export function createI18n(options: CreateI18nOptions = {}): I18nInstance {
  const loaders = options.loaders ?? defaultLoaders();
  const syncDocument = options.syncDocument ?? true;
  const fallbackCatalog = prefixDomain("common", enCommon as RawCatalog);
  const catalogs = reactive<Record<string, Record<string, CatalogEntry>>>({
    en: fallbackCatalog,
  });

  const availableLocales = computed(() => {
    const names = new Set<string>(["en", ...Object.keys(loaders), ...Object.keys(catalogs)]);
    return ["en", ...Array.from(names).filter((l) => l !== "en").sort()];
  });

  const requested = options.initialLocale ?? readLocaleCookie() ?? "en";
  const locale = ref<string>(availableLocales.value.includes(requested) ? requested : "en");
  const loading = ref(false);
  const dir = computed<Direction>(() => directionForLocale(locale.value));

  if (syncDocument) {
    applyDocumentLocale(locale.value, dir.value);
  }

  async function ensureLoaded(tag: string): Promise<void> {
    if (catalogs[tag]) return;
    const loader = loaders[tag];
    if (!loader) return;
    loading.value = true;
    try {
      const loaded = await loader();
      const raw = "default" in loaded && typeof loaded.default === "object" && loaded.default !== null
        ? (loaded as CatalogModule).default
        : (loaded as RawCatalog);
      catalogs[tag] = prefixDomain("common", raw);
    } finally {
      loading.value = false;
    }
  }

  async function setLocale(next: string): Promise<void> {
    if (!availableLocales.value.includes(next)) return;
    await ensureLoaded(next);
    locale.value = next;
    if (syncDocument) {
      applyDocumentLocale(next, directionForLocale(next));
    }
  }

  function tr(key: string, params: Record<string, string | number> = {}): string {
    const active = catalogs[locale.value];
    const entry = active?.[key] ?? fallbackCatalog[key];
    if (!entry) return key;
    const rawCount = params.count;
    const count = typeof rawCount === "number" ? rawCount : typeof rawCount === "string" ? Number(rawCount) : undefined;
    const text = selectForm(locale.value, entry, Number.isFinite(count) ? count : undefined);
    return formatMessage(text, params);
  }

  function t<K extends TranslationKey>(key: K, ...args: ParamsArg<K>): string {
    const params = (args[0] ?? {}) as Record<string, string | number>;
    return tr(key, params);
  }

  if (locale.value !== "en") {
    void ensureLoaded(locale.value);
  }

  return {
    locale,
    dir,
    loading,
    availableLocales,
    setLocale,
    t,
    tr,
  };
}

export function provideI18n(instance: I18nInstance): void {
  provide(I18N_KEY, instance);
}

export function useI18n(): I18nInstance {
  const instance = inject(I18N_KEY);
  if (!instance) throw new Error("useI18n() requires provideI18n() or app.provide() during setup.");
  return instance;
}

export type SupportedLocale = Locale;
export { I18N_KEY };
