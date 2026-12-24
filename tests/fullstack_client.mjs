import { createClient } from "../examples/fullstack/resources/js/generated/api.ts";

const [base, cookie, csrf] = process.argv.slice(2);
if (!base || !cookie || !csrf) {
  console.error("Usage: node tests/fullstack_client.mjs <baseUrl> <cookie> <csrf>");
  process.exit(2);
}

const api = createClient({
  baseUrl: base,
  headers: { cookie, "accept-language": "en" },
  csrf: { token: () => csrf },
});
const out = {};

const invalid = await api.createProject({ body: { title: "x", summary: "" } });
out.invalid = invalid.kind === "error" ? [invalid.status, invalid.data.errors?.[0]?.field, invalid.data.errors?.[0]?.code] : invalid.kind;

const created = await api.createProject({ body: { title: "Generated project", summary: "From typed client" } });
out.created = created.ok ? [created.status, created.data.title, created.data.published, created.data.can_edit] : created.kind;
if (!created.ok) {
  console.log(JSON.stringify(out));
  process.exit(0);
}
const id = created.data.id;

const shown = await api.getProject({ params: { id } });
out.shown = shown.ok ? [shown.status, shown.data.title] : shown.kind;

const updated = await api.updateProject({ params: { id }, body: { title: "Generated project edited", summary: "" } });
out.updated = updated.ok ? [updated.status, updated.data.title] : updated.kind;

const published = await api.publishProject({ params: { id } });
out.published = published.ok ? [published.status, published.data.published] : published.kind;

const listed = await api.listProjects();
out.listed = listed.ok ? listed.data.items.some((item) => item.id === id && item.published) : listed.kind;

const unpublished = await api.unpublishProject({ params: { id } });
out.unpublished = unpublished.ok ? [unpublished.status, unpublished.data.published] : unpublished.kind;

const deleted = await api.deleteProject({ params: { id } });
out.deleted = deleted.ok ? [deleted.status] : deleted.kind;

const missing = await api.getProject({ params: { id } });
out.missing = missing.kind === "error" ? [missing.status, missing.data.detail] : missing.kind;

const anonymous = createClient({ baseUrl: base, headers: { "accept-language": "en" } });
const denied = await anonymous.createProject({ body: { title: "Anonymous", summary: "" } });
out.denied = denied.kind === "error" ? [denied.status, denied.data.detail] : denied.kind;

console.log(JSON.stringify(out));
