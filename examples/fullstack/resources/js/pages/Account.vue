<script setup lang="ts">
import { computed } from "vue";
import { Link } from "@inertiajs/vue3";
import type { AccountProps } from "../generated/pages";
import type { TranslationKey } from "../generated/lang";
import { useI18n } from "../composables/useI18n";
import { useShared } from "../composables/useShared";
import AppLayout from "../layouts/AppLayout.vue";
import UiAlert from "../components/UiAlert.vue";
import UiBadge from "../components/UiBadge.vue";
import UiButton from "../components/UiButton.vue";
import UiCard from "../components/UiCard.vue";

const props = defineProps<AccountProps>();
const { t } = useI18n();
const { page, user } = useShared();
const csrf = computed(() => String(page.props.csrf ?? ""));

const headingKey = computed<TranslationKey>(() => {
  switch (props.mode) {
    case "login":
      return "common.account.login.title";
    case "register":
      return "common.account.register.title";
    case "verify":
      return "common.account.verify.title";
    default:
      return "common.account.heading";
  }
});

const inputClass =
  "block w-full border px-2 py-1.5 text-sm focus-visible:outline-2 focus-visible:outline-offset-1";
const linkClass =
  "underline underline-offset-4 focus-visible:outline-2 focus-visible:outline-offset-2";
</script>

<template>
  <AppLayout>
    <section class="space-y-6" aria-labelledby="account-heading">
      <div class="space-y-1">
        <h1 id="account-heading" class="text-2xl font-semibold tracking-tight">
          {{ t(headingKey) }}
        </h1>
        <p v-if="props.mode === 'login'" class="text-sm">
          {{ t("common.account.login.prompt") }}
        </p>
        <p v-else-if="props.mode === 'register'" class="text-sm">
          {{ t("common.account.register.prompt") }}
        </p>
        <p v-else-if="props.mode === 'verify'" class="text-sm">
          {{ t("common.account.verify.prompt") }}
        </p>
      </div>

      <UiAlert v-if="props.error" tone="error" data-testid="account-error">
        {{ props.error }}
      </UiAlert>
      <UiAlert v-if="props.notice" tone="info" data-testid="account-notice">
        {{ props.notice }}
      </UiAlert>

      <UiCard v-if="props.mode === 'login'">
        <form action="/login" method="post" class="space-y-4" data-testid="account-form">
          <input type="hidden" name="_csrf" :value="csrf" />
          <div class="space-y-1 text-start">
            <label for="account-email" class="block text-sm font-medium">
              {{ t("common.account.email") }}
            </label>
            <input
              id="account-email"
              data-testid="account-email"
              name="email"
              type="email"
              :value="props.email"
              autocomplete="email"
              required
              :class="inputClass"
            />
          </div>
          <div class="space-y-1 text-start">
            <label for="account-password" class="block text-sm font-medium">
              {{ t("common.account.password") }}
            </label>
            <input
              id="account-password"
              data-testid="account-password"
              name="password"
              type="password"
              autocomplete="current-password"
              aria-describedby="account-password-hint"
              required
              :class="inputClass"
            />
            <p id="account-password-hint" class="text-xs">
              {{ t("common.account.password.hint") }}
            </p>
          </div>
          <div class="pt-1">
            <UiButton type="submit" variant="primary" data-testid="account-submit">
              {{ t("common.account.login.submit") }}
            </UiButton>
          </div>
        </form>
        <div class="mt-4 flex flex-wrap gap-4 text-sm">
          <Link href="/register" :class="linkClass">
            {{ t("common.account.register.link") }}
          </Link>
          <Link href="/verify" :class="linkClass">
            {{ t("common.account.verify.link") }}
          </Link>
        </div>
      </UiCard>

      <UiCard v-else-if="props.mode === 'register'">
        <form action="/register" method="post" class="space-y-4" data-testid="account-form">
          <input type="hidden" name="_csrf" :value="csrf" />
          <div class="space-y-1 text-start">
            <label for="account-username" class="block text-sm font-medium">
              {{ t("common.account.username") }}
            </label>
            <input
              id="account-username"
              data-testid="account-username"
              name="username"
              type="text"
              :value="props.username"
              autocomplete="username"
              aria-describedby="account-username-hint"
              required
              :class="inputClass"
            />
            <p id="account-username-hint" class="text-xs">
              {{ t("common.account.username.hint") }}
            </p>
          </div>
          <div class="space-y-1 text-start">
            <label for="account-email" class="block text-sm font-medium">
              {{ t("common.account.email") }}
            </label>
            <input
              id="account-email"
              data-testid="account-email"
              name="email"
              type="email"
              :value="props.email"
              autocomplete="email"
              required
              :class="inputClass"
            />
          </div>
          <div class="space-y-1 text-start">
            <label for="account-password" class="block text-sm font-medium">
              {{ t("common.account.password") }}
            </label>
            <input
              id="account-password"
              data-testid="account-password"
              name="password"
              type="password"
              autocomplete="new-password"
              aria-describedby="account-password-hint"
              required
              :class="inputClass"
            />
            <p id="account-password-hint" class="text-xs">
              {{ t("common.account.password.hint") }}
            </p>
          </div>
          <div class="pt-1">
            <UiButton type="submit" variant="primary" data-testid="account-submit">
              {{ t("common.account.register.submit") }}
            </UiButton>
          </div>
        </form>
        <div class="mt-4 flex flex-wrap gap-4 text-sm">
          <Link href="/login" :class="linkClass">
            {{ t("common.account.login.link") }}
          </Link>
          <Link href="/verify" :class="linkClass">
            {{ t("common.account.verify.link") }}
          </Link>
        </div>
      </UiCard>

      <UiCard v-else-if="props.mode === 'verify'">
        <form action="/verify" method="post" class="space-y-4" data-testid="account-form">
          <input type="hidden" name="_csrf" :value="csrf" />
          <div class="space-y-1 text-start">
            <label for="account-code" class="block text-sm font-medium">
              {{ t("common.account.code") }}
            </label>
            <input
              id="account-code"
              data-testid="account-code"
              name="code"
              type="text"
              autocomplete="one-time-code"
              spellcheck="false"
              required
              :class="inputClass"
            />
          </div>
          <div class="pt-1">
            <UiButton type="submit" variant="primary" data-testid="account-submit">
              {{ t("common.account.verify.submit") }}
            </UiButton>
          </div>
        </form>
        <div class="mt-4 flex flex-wrap gap-4 text-sm">
          <Link href="/login" :class="linkClass">
            {{ t("common.account.login.link") }}
          </Link>
          <Link href="/register" :class="linkClass">
            {{ t("common.account.register.link") }}
          </Link>
        </div>
      </UiCard>

      <UiCard v-else>
        <div class="space-y-4">
          <div class="space-y-2" data-testid="account-signed-in">
            <p class="font-medium">
              {{ t("common.account.signed_in", { name: user?.username || props.username }) }}
            </p>
            <p class="text-sm" data-testid="account-user-email">
              {{ user?.email || props.email }}
            </p>
            <UiBadge :tone="user?.verified ? 'success' : 'neutral'" data-testid="account-verified">
              {{ user?.verified ? t("common.account.verified") : t("common.account.unverified") }}
            </UiBadge>
          </div>

          <div class="flex flex-wrap gap-2">
            <UiButton to="/inbox" variant="secondary" data-testid="account-inbox-link">
              {{ t("common.account.inbox") }}
            </UiButton>
            <UiButton
              v-if="user && !user.verified"
              to="/verify"
              variant="secondary"
              data-testid="account-verify-link"
            >
              {{ t("common.account.verify.link") }}
            </UiButton>
          </div>

          <form action="/logout" method="post" data-testid="account-logout-form" class="pt-2">
            <input type="hidden" name="_csrf" :value="csrf" />
            <UiButton type="submit" variant="danger" data-testid="account-logout">
              {{ t("common.account.logout") }}
            </UiButton>
          </form>
        </div>
      </UiCard>
    </section>
  </AppLayout>
</template>
