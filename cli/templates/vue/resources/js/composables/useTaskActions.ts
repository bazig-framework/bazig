import { router, useForm } from "@inertiajs/vue3";

export function useTaskActions() {
  const form = useForm({
    title: "",
    details: "",
  });

  function submit(): void {
    form.post("/tasks", {
      preserveScroll: true,
      onSuccess: () => {
        form.reset();
      },
    });
  }

  function toggle(id: number): void {
    router.patch(`/tasks/${id}`, {}, { preserveScroll: true });
  }

  function remove(id: number): void {
    router.delete(`/tasks/${id}`, { preserveScroll: true });
  }

  function reloadOpenCount(): void {
    router.reload({ only: ["open_count", "reload_seq"] });
  }

  return {
    form,
    submit,
    toggle,
    remove,
    reloadOpenCount,
  };
}
