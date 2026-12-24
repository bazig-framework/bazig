<script setup lang="ts">
import { onMounted, ref } from "vue";
import { useI18n } from "../composables/useI18n";
import UiAlert from "./UiAlert.vue";
import UiButton from "./UiButton.vue";
import UiCard from "./UiCard.vue";
import { registrationOpen } from "../generated/config";

interface Session {
  csrf: string;
  user_id: number | null;
  verified: boolean;
  tokens: number[];
}

type Form = "login" | "register" | "verify" | "forgot" | "reset";
const forms: readonly Form[] = registrationOpen ? ["login", "register", "verify", "forgot", "reset"] : ["login", "verify", "forgot", "reset"];
type Action = Form | "resend" | "logout" | "tokens" | "tokens/revoke" | "tokens/revoke-all";
const notices = {
  register: "sent", verify: "verified", forgot: "recovery", reset: "changed", resend: "sent",
  "tokens/revoke": "revoked", "tokens/revoke-all": "revoked_all",
} as const;

const { locale, t } = useI18n();
const session = ref<Session>();
const form = ref<Form>("login");
const busy = ref(true);
const error = ref<`invalid.${Form}` | "limited" | "stale" | "error" | "unavailable">();
const notice = ref<typeof notices[keyof typeof notices]>();
const issued = ref("");

function select(next: Form) {
  form.value = next;
  error.value = undefined;
  notice.value = undefined;
  issued.value = "";
}

async function refresh() {
  busy.value = true;
  try {
    const response = await fetch("/api/account/session", {
      headers: { "Accept-Language": locale.value },
      cache: "no-store",
    });
    if (!response.ok) throw new Error();
    const current: Session = await response.json();
    if (session.value?.user_id !== current.user_id) issued.value = "";
    session.value = current;
    if (current.user_id !== null && !current.verified) form.value = "verify";
  } catch {
    session.value = undefined;
    error.value = "unavailable";
    notice.value = undefined;
    issued.value = "";
  } finally {
    busy.value = false;
  }
}

onMounted(refresh);

async function post(action: Action, fields: Record<string, string> = {}) {
  if (!session.value || busy.value) return;
  busy.value = true;
  select(form.value);
  try {
    const response = await fetch(`/api/account/${action}`, {
      method: "POST",
      headers: { "X-CSRF-Token": session.value.csrf, "Accept-Language": locale.value },
      body: new URLSearchParams(fields),
    });
    if (response.status === 403 || response.status === 401) {
      form.value = "login";
      error.value = "stale";
      await refresh();
    } else if (response.status === 429) {
      error.value = "limited";
    } else if (response.status === 422) {
      error.value = action === form.value ? `invalid.${form.value}` : "error";
    } else if (!response.ok) {
      error.value = "error";
    } else {
      if (action === "tokens") issued.value = (await response.json()).token;
      if (action in notices) notice.value = notices[action as keyof typeof notices];
      form.value = action === "register" ? "verify" : action === "forgot" ? "reset" : "login";
      await refresh();
    }
  } catch {
    error.value = "error";
  } finally {
    busy.value = false;
  }
}

function submit(event: Event) {
  const fields: Record<string, string> = {};
  new FormData(event.currentTarget as HTMLFormElement).forEach((value, key) => {
    fields[key] = String(value);
  });
  return post(form.value, fields);
}
</script>

<template>
  <UiCard :title="t('common.account.title')">
    <fieldset class="min-w-0 space-y-4" :disabled="busy" :aria-busy="busy">
      <UiAlert v-if="error" tone="error">{{ t(`common.account.${error}`) }}</UiAlert>
      <UiAlert v-if="notice" tone="success">{{ t(`common.account.${notice}`) }}</UiAlert>
      <template v-if="!session">
        <p v-if="busy" role="status">{{ t("common.account.loading") }}</p>
        <UiButton v-else @click="select('login'); refresh()">{{ t("common.account.retry") }}</UiButton>
      </template>
      <template v-else>
        <div v-if="session.user_id !== null" class="flex flex-wrap items-center justify-between gap-2">
          <p>{{ t("common.account.signed_in", { id: session.user_id }) }}</p>
          <UiButton variant="secondary" data-testid="account-logout" @click="post('logout')">
            {{ t("common.account.logout") }}
          </UiButton>
        </div>

        <template v-if="session.user_id !== null && session.verified">
          <p class="text-sm">{{ t("common.account.scope") }}</p>
          <UiButton data-testid="account-tokens" @click="post('tokens')">{{ t("common.account.tokens") }}</UiButton>
          <UiAlert v-if="issued">
            {{ t("common.account.issued") }}
            <code dir="ltr" class="mt-2 block select-all break-all">{{ issued }}</code>
          </UiAlert>
          <div v-if="session.tokens.length" class="flex flex-wrap gap-2">
            <UiButton
              v-for="id in session.tokens" :key="id" variant="secondary" :data-testid="`account-revoke-${id}`"
              @click="post('tokens/revoke', { id: String(id) })"
            >
              {{ t("common.account.revoke", { id }) }}
            </UiButton>
            <UiButton variant="danger" data-testid="account-revoke-all" @click="post('tokens/revoke-all')">
              {{ t("common.account.revoke_all") }}
            </UiButton>
          </div>
        </template>

        <template v-else>
          <p v-if="session.user_id !== null">{{ t("common.account.unverified") }}</p>
          <form
            id="account-form" :key="session.csrf + form" method="post"
            class="max-w-md space-y-3 text-sm" @submit.prevent="submit"
          >
            <label v-if="registrationOpen && form === 'register'" class="block">
              {{ t("common.account.username") }}
              <input name="username" autocomplete="username" pattern="[A-Za-z0-9_\-]{3,40}" required />
              <small>{{ t("common.account.username_hint") }}</small>
            </label>
            <label v-if="form === 'verify' || form === 'reset'" class="block">
              {{ form === "verify" ? t("common.account.verify_code") : t("common.account.reset_code") }}
              <input name="code" autocomplete="one-time-code" minlength="64" maxlength="64" required />
            </label>
            <label v-else class="block">
              {{ t("common.account.email") }}
              <input name="email" type="email" autocomplete="email" maxlength="254" required />
            </label>
            <label v-if="form === 'login'" class="block">
              {{ t("common.account.password") }}
              <input name="password" type="password" autocomplete="current-password" required />
            </label>
            <label v-if="form === 'register' || form === 'reset'" class="block">
              {{ t("common.account.new_password") }}
              <input name="password" type="password" autocomplete="new-password" minlength="12" maxlength="256" required />
              <small>{{ t("common.account.password_hint") }}</small>
            </label>
            <label v-if="form === 'login'" class="flex items-center gap-2">
              <input name="remember" type="checkbox" value="on" />
              {{ t("common.account.remember") }}
            </label>
            <UiButton type="submit">{{ t(`common.account.${form}`) }}</UiButton>
          </form>
          <UiButton v-if="session.user_id !== null" variant="secondary" data-testid="account-resend" @click="post('resend')">
            {{ t("common.account.resend") }}
          </UiButton>
          <div v-else class="flex flex-wrap gap-2">
            <UiButton
              v-for="next in forms.filter(name => name !== form)" :key="next"
              variant="secondary" :data-testid="`account-${next}`" @click="select(next)"
            >
              {{ t(`common.account.${next}`) }}
            </UiButton>
          </div>
        </template>
      </template>
    </fieldset>
  </UiCard>
</template>

<style scoped>
input:not([type="checkbox"]) {
  display: block;
  width: 100%;
  margin-top: 0.375rem;
  border: 1px solid currentColor;
  border-radius: 0.375rem;
  padding: 0.5rem 0.75rem;
}
</style>
