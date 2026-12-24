import "../css/app.css";
import { createApp, h, type DefineComponent } from "vue";
import { createInertiaApp } from "@inertiajs/vue3";
import { createI18n, I18N_KEY } from "./composables/useI18n";

const pages = import.meta.glob<DefineComponent>("./pages/*.vue", { eager: true, import: "default" });

void createInertiaApp({
  resolve: (name) => {
    const page = pages[`./pages/${name}.vue`];
    if (!page) throw new Error(`Unknown Inertia page component: ${name}`);
    return page;
  },
  setup({ el, App, props, plugin }) {
    const initialLocale =
      typeof props.initialPage.props.locale === "string" ? props.initialPage.props.locale : "en";
    const i18n = createI18n({ initialLocale });
    const app = createApp({ render: () => h(App, props) });
    app.provide(I18N_KEY, i18n);
    app.use(plugin);
    app.mount(el);
  },
});
