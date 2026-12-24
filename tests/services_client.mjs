import { createClient, unwrap } from "../examples/services/client.ts";

const [base, token] = process.argv.slice(2);
if (!base || !token) {
  console.error("Usage: node tests/services_client.mjs <baseUrl> <adminToken>");
  process.exit(2);
}

const api = createClient({
  baseUrl: base,
  headers: { authorization: `Bearer ${token}` },
});
const anonymous = createClient({ baseUrl: base });
const out = {};

const invalid = await api.createArticle({ body: { title: "x" } });
out.invalid =
  invalid.kind === "error"
    ? [invalid.status, invalid.data.errors?.[0]?.field, invalid.data.errors?.[0]?.code]
    : invalid.kind;

const denied = await anonymous.publishArticle({ params: { id: 1 } });
out.denied = denied.kind === "error" ? [denied.status, denied.data.detail] : denied.kind;

const created = await unwrap(api.createArticle({ body: { title: "Generated client article" } }));
out.created = [created.id, created.title, created.published, created.assets, created.processed];

const shown = await unwrap(api.getArticle({ params: { id: created.id } }));
out.shown = shown.title;

const missing = await api.getArticle({ params: { id: 9999 } });
out.missing = missing.kind === "error" ? [missing.status, missing.data.detail] : missing.kind;

const blob = new Blob(["hello generated client"], { type: "text/plain" });
const uploaded = await api.uploadAsset({
  params: { id: created.id },
  body: { fields: { caption: "Cover" }, file: { field: "asset", blob, filename: "cover.txt" } },
});
out.upload = uploaded.ok ? [uploaded.status, uploaded.data.asset] : uploaded.kind;

const published = await api.publishArticle({ params: { id: created.id } });
out.published = published.ok ? [published.status, published.data.published] : published.kind;

const missingPublish = await api.publishArticle({ params: { id: 9999 } });
out.missingPublish =
  missingPublish.kind === "error" ? [missingPublish.status, missingPublish.data.detail] : missingPublish.kind;

const uploadedMissing = await api.uploadAsset({
  params: { id: 9999 },
  body: { fields: {}, file: { field: "asset", blob, filename: "cover.txt" } },
});
out.uploadMissing =
  uploadedMissing.kind === "error" ? [uploadedMissing.status, uploadedMissing.data.detail] : uploadedMissing.kind;

console.log(JSON.stringify(out));
