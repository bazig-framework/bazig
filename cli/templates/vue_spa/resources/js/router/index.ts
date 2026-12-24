import { createRouter, createWebHistory, type Router, type RouterHistory } from "vue-router";
import HomePage from "../pages/HomePage.vue";
import TasksPage from "../pages/TasksPage.vue";
import SettingsPage from "../pages/SettingsPage.vue";
import NotFoundPage from "../pages/NotFoundPage.vue";

export const routes = [
  { path: "/", name: "home", component: HomePage },
  { path: "/tasks", name: "tasks", component: TasksPage },
  { path: "/settings", name: "settings", component: SettingsPage },
  { path: "/:pathMatch(.*)*", name: "not-found", component: NotFoundPage },
];

export function createAppRouter(history?: RouterHistory): Router {
  return createRouter({
    history: history ?? createWebHistory(),
    routes,
  });
}
