import { computed } from "vue";
import { router, usePage } from "@inertiajs/vue3";
import type { Flash, SharedProps, User } from "../generated/pages";
import { useI18n } from "./useI18n";

export type InertiaPageProps = SharedProps & {
  errors?: Record<string, string>;
  [key: string]: unknown;
};

export function useShared() {
  const page = usePage<InertiaPageProps>();
  const i18n = useI18n();

  const url = computed(() => page.url);
  const flash = computed<Flash>(() => page.props.flash ?? { success: null, error: null, info: null });
  const errors = computed<Record<string, string>>(() => page.props.errors ?? {});
  const user = computed<User | null>(() => page.props.user ?? null);
  const unread = computed<number>(() => page.props.unread ?? 0);

  async function switchLocale(next: string): Promise<void> {
    await i18n.setLocale(next);
    router.post(
      "/locale",
      { locale: next, redirect: page.url },
      { preserveScroll: true, preserveState: true },
    );
  }

  return {
    page,
    url,
    flash,
    errors,
    user,
    unread,
    switchLocale,
  };
}
