<script setup lang="ts">
import { ref } from "vue";
import { router } from "@inertiajs/vue3";
import type { ProblemDetails } from "../generated/api";
import type { Project, ProjectsProps } from "../generated/pages";
import { useI18n } from "../composables/useI18n";
import { useShared } from "../composables/useShared";
import { useApi } from "../composables/useApi";
import AppLayout from "../layouts/AppLayout.vue";
import UiAlert from "../components/UiAlert.vue";
import UiBadge from "../components/UiBadge.vue";
import UiButton from "../components/UiButton.vue";
import UiCard from "../components/UiCard.vue";
import UiInput from "../components/UiInput.vue";

defineProps<ProjectsProps>();

const { t } = useI18n();
const { user } = useShared();
const api = useApi();

const createTitle = ref("");
const createSummary = ref("");
const createErrors = ref<Record<string, string>>({});
const generalError = ref<string | null>(null);
const notice = ref<string | null>(null);
const creating = ref(false);

const editingId = ref<number | null>(null);
const editTitle = ref("");
const editSummary = ref("");
const editErrors = ref<Record<string, string>>({});
const busyId = ref<number | null>(null);

function statusLabel(status: string): string {
  if (status === "published") return t("common.projects.status.published");
  if (status === "draft") return t("common.projects.status.draft");
  return status;
}

function fallbackMessage(status: number): string {
  if (status === 401) return t("common.projects.error.unauthorized");
  if (status === 403) return t("common.projects.error.forbidden");
  return t("common.projects.error.generic");
}

function problemMessage(problem: ProblemDetails, status: number): string {
  return problem.detail || problem.title || fallbackMessage(status);
}

function collectErrors(
  problem: ProblemDetails,
  status: number,
  fields: readonly string[],
): { fields: Record<string, string>; general: string | null } {
  const next: Record<string, string> = {};
  let general: string | null = null;
  for (const issue of problem.errors ?? []) {
    const field = issue.field ?? "";
    if (fields.includes(field)) {
      next[field] = issue.message || problem.detail || problem.title || fallbackMessage(status);
    } else {
      general = issue.message || general;
    }
  }
  if (Object.keys(next).length === 0 && general === null) {
    general = problemMessage(problem, status);
  }
  return { fields: next, general };
}

function clearCreateFieldError(field: string): void {
  if (createErrors.value[field]) {
    const next = { ...createErrors.value };
    delete next[field];
    createErrors.value = next;
  }
}

function clearEditFieldError(field: string): void {
  if (editErrors.value[field]) {
    const next = { ...editErrors.value };
    delete next[field];
    editErrors.value = next;
  }
}

function reloadProjects(): void {
  router.reload({ only: ["projects"] });
}

async function submitCreate(): Promise<void> {
  if (creating.value) return;
  creating.value = true;
  generalError.value = null;
  createErrors.value = {};
  notice.value = null;
  try {
    const result = await api.createProject({
      body: { title: createTitle.value, summary: createSummary.value },
    });
    if (result.ok) {
      createTitle.value = "";
      createSummary.value = "";
      createErrors.value = {};
      notice.value = t("common.projects.notice.created");
      reloadProjects();
    } else if (result.kind === "error") {
      const mapped = collectErrors(result.data, result.status, ["title", "summary"]);
      createErrors.value = mapped.fields;
      generalError.value = mapped.general;
    } else {
      generalError.value = t("common.projects.error.generic");
    }
  } catch {
    generalError.value = t("common.projects.error.generic");
  } finally {
    creating.value = false;
  }
}

function startEdit(project: Project): void {
  editingId.value = project.id;
  editTitle.value = project.title;
  editSummary.value = project.summary;
  editErrors.value = {};
  generalError.value = null;
  notice.value = null;
}

function cancelEdit(): void {
  editingId.value = null;
  editTitle.value = "";
  editSummary.value = "";
  editErrors.value = {};
}

async function saveEdit(id: number): Promise<void> {
  if (busyId.value !== null) return;
  busyId.value = id;
  generalError.value = null;
  editErrors.value = {};
  notice.value = null;
  try {
    const result = await api.updateProject({
      params: { id },
      body: { title: editTitle.value, summary: editSummary.value },
    });
    if (result.ok) {
      editingId.value = null;
      editTitle.value = "";
      editSummary.value = "";
      notice.value = t("common.projects.notice.updated");
      reloadProjects();
    } else if (result.kind === "error") {
      const mapped = collectErrors(result.data, result.status, ["title", "summary"]);
      editErrors.value = mapped.fields;
      generalError.value = mapped.general;
    } else {
      generalError.value = t("common.projects.error.generic");
    }
  } catch {
    generalError.value = t("common.projects.error.generic");
  } finally {
    busyId.value = null;
  }
}

async function removeProject(id: number): Promise<void> {
  if (busyId.value !== null) return;
  busyId.value = id;
  generalError.value = null;
  notice.value = null;
  try {
    const result = await api.deleteProject({ params: { id } });
    if (result.ok) {
      if (editingId.value === id) cancelEdit();
      notice.value = t("common.projects.notice.deleted");
      reloadProjects();
    } else if (result.kind === "error") {
      generalError.value = problemMessage(result.data, result.status);
    } else {
      generalError.value = t("common.projects.error.generic");
    }
  } catch {
    generalError.value = t("common.projects.error.generic");
  } finally {
    busyId.value = null;
  }
}

async function publishProject(id: number): Promise<void> {
  if (busyId.value !== null) return;
  busyId.value = id;
  generalError.value = null;
  notice.value = null;
  try {
    const result = await api.publishProject({ params: { id } });
    if (result.ok) {
      notice.value = t("common.projects.notice.published");
      reloadProjects();
    } else if (result.kind === "error") {
      generalError.value = problemMessage(result.data, result.status);
    } else {
      generalError.value = t("common.projects.error.generic");
    }
  } catch {
    generalError.value = t("common.projects.error.generic");
  } finally {
    busyId.value = null;
  }
}

async function unpublishProject(id: number): Promise<void> {
  if (busyId.value !== null) return;
  busyId.value = id;
  generalError.value = null;
  notice.value = null;
  try {
    const result = await api.unpublishProject({ params: { id } });
    if (result.ok) {
      notice.value = t("common.projects.notice.unpublished");
      reloadProjects();
    } else if (result.kind === "error") {
      generalError.value = problemMessage(result.data, result.status);
    } else {
      generalError.value = t("common.projects.error.generic");
    }
  } catch {
    generalError.value = t("common.projects.error.generic");
  } finally {
    busyId.value = null;
  }
}
</script>

<template>
  <AppLayout>
    <section class="space-y-6" aria-labelledby="projects-heading">
      <div class="space-y-1">
        <h1 id="projects-heading" class="text-2xl font-semibold tracking-tight">
          {{ t("common.projects.title") }}
        </h1>
        <p class="text-sm">{{ t("common.projects.subtitle") }}</p>
      </div>

      <UiAlert v-if="notice" tone="success" data-testid="project-notice">
        {{ notice }}
      </UiAlert>
      <UiAlert v-if="generalError" tone="error" data-testid="project-error">
        {{ generalError }}
      </UiAlert>

      <UiCard v-if="can_create" :title="t('common.projects.form.heading')">
        <form
          class="space-y-4"
          data-testid="project-create-form"
          novalidate
          @submit.prevent="submitCreate"
        >
          <UiInput
            id="project-create-title"
            v-model="createTitle"
            name="title"
            :label="t('common.projects.form.title_label')"
            :placeholder="t('common.projects.form.title_placeholder')"
            :hint="t('common.projects.form.title_hint')"
            :error="createErrors.title"
            error-testid="project-create-title-error"
            data-testid="project-create-title"
            required
            @update:model-value="clearCreateFieldError('title')"
          />
          <UiInput
            id="project-create-summary"
            v-model="createSummary"
            name="summary"
            :label="t('common.projects.form.summary_label')"
            :placeholder="t('common.projects.form.summary_placeholder')"
            :error="createErrors.summary"
            error-testid="project-create-summary-error"
            data-testid="project-create-summary"
            @update:model-value="clearCreateFieldError('summary')"
          />
          <div class="pt-1">
            <UiButton type="submit" variant="primary" data-testid="project-create-submit" :disabled="creating">
              {{ creating ? t("common.projects.form.submitting") : t("common.projects.form.submit") }}
            </UiButton>
          </div>
        </form>
      </UiCard>

      <UiCard v-else-if="!user">
        <UiButton to="/login" variant="secondary" data-testid="project-sign-in">
          {{ t("common.projects.sign_in") }}
        </UiButton>
      </UiCard>

      <UiCard v-else>
        <div class="flex flex-wrap items-center justify-between gap-3">
          <p class="text-sm">{{ t("common.projects.verify") }}</p>
          <UiButton to="/verify" variant="secondary" data-testid="project-verify-link">
            {{ t("common.projects.verify_link") }}
          </UiButton>
        </div>
      </UiCard>

      <ul class="space-y-3" data-testid="project-list">
        <li v-if="projects.length === 0">
          <UiCard>
            <p class="text-sm">{{ t("common.projects.empty") }}</p>
          </UiCard>
        </li>
        <li v-for="project in projects" :key="project.id" :data-testid="`project-item-${project.id}`">
          <UiCard>
            <div class="flex flex-wrap items-start justify-between gap-4">
              <div class="min-w-0 flex-1 space-y-1 text-start">
                <div class="flex flex-wrap items-center gap-2">
                  <span class="font-medium" :data-testid="`project-title-${project.id}`">
                    {{ project.title }}
                  </span>
                  <UiBadge
                    :tone="project.published ? 'success' : 'neutral'"
                    :data-testid="`project-status-${project.id}`"
                  >
                    {{ statusLabel(project.status) }}
                  </UiBadge>
                </div>
                <p class="text-sm opacity-80" :data-testid="`project-summary-${project.id}`">
                  {{ project.summary }}
                </p>
                <p class="text-xs opacity-70">
                  {{ t("common.projects.owner", { name: project.owner }) }}
                </p>
              </div>

              <div v-if="project.can_edit" class="flex flex-wrap gap-2">
                <UiButton
                  type="button"
                  variant="secondary"
                  :data-testid="`project-edit-${project.id}`"
                  :disabled="busyId === project.id"
                  @click="startEdit(project)"
                >
                  {{ t("common.projects.action.edit") }}
                </UiButton>
                <UiButton
                  v-if="project.published"
                  type="button"
                  variant="secondary"
                  :data-testid="`project-unpublish-${project.id}`"
                  :disabled="busyId === project.id"
                  @click="unpublishProject(project.id)"
                >
                  {{ t("common.projects.action.unpublish") }}
                </UiButton>
                <UiButton
                  v-else
                  type="button"
                  variant="secondary"
                  :data-testid="`project-publish-${project.id}`"
                  :disabled="busyId === project.id"
                  @click="publishProject(project.id)"
                >
                  {{ t("common.projects.action.publish") }}
                </UiButton>
                <UiButton
                  type="button"
                  variant="danger"
                  :data-testid="`project-delete-${project.id}`"
                  :disabled="busyId === project.id"
                  @click="removeProject(project.id)"
                >
                  {{ t("common.projects.action.delete") }}
                </UiButton>
              </div>
            </div>

            <form
              v-if="project.can_edit && editingId === project.id"
              class="mt-4 space-y-4 border-t pt-4"
              :data-testid="`project-edit-form-${project.id}`"
              novalidate
              @submit.prevent="saveEdit(project.id)"
            >
              <h3 class="text-base font-semibold">
                {{ t("common.projects.edit.heading") }}
              </h3>
              <UiInput
                :id="`project-edit-title-${project.id}`"
                v-model="editTitle"
                name="title"
                :label="t('common.projects.form.title_label')"
                :placeholder="t('common.projects.form.title_placeholder')"
                :hint="t('common.projects.form.title_hint')"
                :error="editErrors.title"
                :error-testid="`project-edit-title-${project.id}-error`"
                :data-testid="`project-edit-title-${project.id}`"
                required
                @update:model-value="clearEditFieldError('title')"
              />
              <UiInput
                :id="`project-edit-summary-${project.id}`"
                v-model="editSummary"
                name="summary"
                :label="t('common.projects.form.summary_label')"
                :placeholder="t('common.projects.form.summary_placeholder')"
                :error="editErrors.summary"
                :error-testid="`project-edit-summary-${project.id}-error`"
                :data-testid="`project-edit-summary-${project.id}`"
                @update:model-value="clearEditFieldError('summary')"
              />
              <div class="flex flex-wrap gap-2">
                <UiButton
                  type="submit"
                  variant="primary"
                  :data-testid="`project-edit-save-${project.id}`"
                  :disabled="busyId === project.id"
                >
                  {{ busyId === project.id ? t("common.projects.action.working") : t("common.projects.action.save") }}
                </UiButton>
                <UiButton
                  type="button"
                  variant="secondary"
                  :data-testid="`project-edit-cancel-${project.id}`"
                  :disabled="busyId === project.id"
                  @click="cancelEdit"
                >
                  {{ t("common.projects.action.cancel") }}
                </UiButton>
              </div>
            </form>
          </UiCard>
        </li>
      </ul>
    </section>
  </AppLayout>
</template>
