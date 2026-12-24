import "../css/app.css";
import { createApp } from "vue";
import App from "./App.vue";
import { createAppRouter } from "./router";
import { createI18n, I18N_KEY } from "./composables/useI18n";
import { API_KEY, createApiClient } from "./composables/useApi";

const i18n = createI18n();
const api = createApiClient(i18n);
const router = createAppRouter();

const app = createApp(App);
app.provide(I18N_KEY, i18n);
app.provide(API_KEY, api);
app.use(router);
app.mount("#app");
