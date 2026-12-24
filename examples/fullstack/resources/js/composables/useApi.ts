import { usePage } from "@inertiajs/vue3";
import { createClient, type Client } from "../generated/api";
import { useI18n } from "./useI18n";
import type { InertiaPageProps } from "./useShared";

export function useApi(): Client {
  const page = usePage<InertiaPageProps>();
  const i18n = useI18n();
  return createClient({
    csrf: { token: () => String(page.props.csrf ?? "") },
    headers: () => ({ "accept-language": i18n.locale.value }),
  });
}
