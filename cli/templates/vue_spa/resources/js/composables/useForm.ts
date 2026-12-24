import { reactive, ref, type Ref } from "vue";
import type { Outcome, ProblemDetails } from "../generated/api";

function isProblemDetails(value: unknown): value is ProblemDetails {
  return (
    typeof value === "object" &&
    value !== null &&
    "status" in value &&
    typeof (value as { status?: unknown }).status === "number" &&
    "title" in value &&
    typeof (value as { title?: unknown }).title === "string"
  );
}

export interface FormState<T extends Record<string, string>> {
  readonly values: T;
  readonly errors: Record<string, string>;
  readonly generalError: Ref<string | null>;
  readonly submitting: Ref<boolean>;
  clearError: (field: keyof T & string) => void;
  clearErrors: () => void;
  reset: () => void;
  submit: <R extends Outcome>(action: (values: T) => Promise<R>, fallbackError?: string) => Promise<R>;
}

export function useForm<T extends Record<string, string>>(initial: T): FormState<T> {
  const snapshot = { ...initial };
  const values = reactive({ ...initial }) as T;
  const errors = reactive<Record<string, string>>({});
  const generalError = ref<string | null>(null);
  const submitting = ref(false);

  function clearError(field: keyof T & string): void {
    delete errors[field];
  }

  function clearErrors(): void {
    for (const key of Object.keys(errors)) {
      delete errors[key];
    }
    generalError.value = null;
  }

  function reset(): void {
    for (const key of Object.keys(snapshot) as Array<keyof T>) {
      values[key] = snapshot[key];
    }
    clearErrors();
  }

  function applyProblem(problem: ProblemDetails): void {
    if (Array.isArray(problem.errors) && problem.errors.length > 0) {
      for (const issue of problem.errors) {
        if (issue.field) {
          errors[issue.field] = issue.message ?? issue.code;
        } else {
          generalError.value = issue.message ?? problem.detail ?? problem.title;
        }
      }
      return;
    }
    generalError.value = problem.detail ?? problem.title;
  }

  async function submit<R extends Outcome>(
    action: (current: T) => Promise<R>,
    fallbackError = "Request failed.",
  ): Promise<R> {
    clearErrors();
    submitting.value = true;
    try {
      const outcome = await action(values);
      if (!outcome.ok) {
        if (outcome.kind === "error" && isProblemDetails(outcome.data)) {
          applyProblem(outcome.data);
        } else if (outcome.kind !== "cancelled") {
          generalError.value = fallbackError;
        }
      }
      return outcome;
    } finally {
      submitting.value = false;
    }
  }

  return {
    values,
    errors,
    generalError,
    submitting,
    clearError,
    clearErrors,
    reset,
    submit,
  };
}
