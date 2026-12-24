import { inject, provide, type InjectionKey } from "vue";
import { createClient, type Client, type ClientOptions } from "../generated/api";
import type { I18nInstance } from "./useI18n";

const API_KEY: InjectionKey<Client> = Symbol("bazig-api");

export function createApiClient(i18n: I18nInstance, options: ClientOptions = {}): Client {
  return createClient({
    ...options,
    headers: async () => {
      const base = typeof options.headers === "function" ? await options.headers() : options.headers;
      const merged = new Headers(base);
      if (!merged.has("accept-language")) {
        merged.set("accept-language", i18n.locale.value);
      }
      return merged;
    },
  });
}

export function provideApi(client: Client): void {
  provide(API_KEY, client);
}

export function useApi(): Client {
  const client = inject(API_KEY);
  if (!client) throw new Error("useApi() requires provideApi() or app.provide() during setup.");
  return client;
}

export { API_KEY };
