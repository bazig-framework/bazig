import { onUnmounted, ref, type Ref } from "vue";
import type { NewTask, Outcome, Task } from "../generated/api";
import { useApi } from "./useApi";
import { useI18n } from "./useI18n";

export interface TasksState {
  readonly tasks: Ref<Task[]>;
  readonly loading: Ref<boolean>;
  readonly error: Ref<string | null>;
  readonly notice: Ref<string | null>;
  load: () => Promise<void>;
  create: (input: NewTask) => Promise<Outcome>;
  toggle: (id: number) => Promise<boolean>;
  remove: (id: number) => Promise<boolean>;
}

export function useTasks(): TasksState {
  const api = useApi();
  const { t } = useI18n();
  const tasks = ref<Task[]>([]);
  const loading = ref(false);
  const error = ref<string | null>(null);
  const notice = ref<string | null>(null);
  let activeController: AbortController | null = null;

  onUnmounted(() => {
    activeController?.abort();
  });

  async function load(): Promise<void> {
    activeController?.abort();
    activeController = new AbortController();
    loading.value = true;
    error.value = null;
    try {
      const res = await api.listTasks({ signal: activeController.signal });
      if (res.ok) {
        tasks.value = res.data.items;
      } else if (res.kind !== "cancelled") {
        error.value = t("common.status.error");
      }
    } finally {
      loading.value = false;
    }
  }

  async function create(input: NewTask): Promise<Outcome> {
    notice.value = null;
    error.value = null;
    const res = await api.createTask({ body: input });
    if (res.ok) {
      tasks.value = [...tasks.value, res.data];
      notice.value = t("common.tasks.status.created");
    }
    return res;
  }

  async function toggle(id: number): Promise<boolean> {
    notice.value = null;
    error.value = null;
    const res = await api.toggleTask({ params: { id } });
    if (res.ok) {
      tasks.value = tasks.value.map((item) => (item.id === id ? res.data : item));
      notice.value = t("common.tasks.status.updated");
      return true;
    }
    error.value = res.kind === "error" ? (res.data.detail ?? res.data.title) : t("common.status.error");
    return false;
  }

  async function remove(id: number): Promise<boolean> {
    notice.value = null;
    error.value = null;
    const res = await api.deleteTask({ params: { id } });
    if (res.ok) {
      tasks.value = tasks.value.filter((item) => item.id !== id);
      notice.value = t("common.tasks.status.deleted");
      return true;
    }
    error.value = res.kind === "error" ? (res.data.detail ?? res.data.title) : t("common.status.error");
    return false;
  }

  return {
    tasks,
    loading,
    error,
    notice,
    load,
    create,
    toggle,
    remove,
  };
}
