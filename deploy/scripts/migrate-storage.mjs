// One-time copy of every Storage object from the Supabase cloud project into
// the local stack. Run after migrate-from-cloud.sh: the bucket and object
// rows are already in the DB, and this copies the bytes (upsert, so re-runs
// are safe).
//
// Usage (from deploy/, with the repo's node_modules installed: `npm ci` in repo root):
//   CLOUD_URL=https://<ref>.supabase.co CLOUD_SERVICE_KEY=<cloud service_role key> \
//     node scripts/migrate-storage.mjs
//
// The local URL and service key are read from deploy/.env.

import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const require = createRequire(path.join(here, "../../package.json"));
const { createClient } = require("@supabase/supabase-js");

const env = Object.fromEntries(
  readFileSync(path.join(here, "../.env"), "utf8")
    .split("\n")
    .filter((l) => /^[A-Z_]+=/.test(l))
    .map((l) => [l.slice(0, l.indexOf("=")), l.slice(l.indexOf("=") + 1)])
);

const { CLOUD_URL, CLOUD_SERVICE_KEY } = process.env;
const LOCAL_URL = process.env.LOCAL_URL || env.PUBLIC_URL;
if (!CLOUD_URL || !CLOUD_SERVICE_KEY) {
  console.error("Set CLOUD_URL and CLOUD_SERVICE_KEY");
  process.exit(1);
}

const opts = { auth: { persistSession: false, autoRefreshToken: false } };
const cloud = createClient(CLOUD_URL, CLOUD_SERVICE_KEY, opts);
const local = createClient(LOCAL_URL, env.SERVICE_ROLE_KEY, opts);

// Recursively list every object key under `prefix` (folders have id === null)
async function* walk(bucket, prefix = "") {
  for (let offset = 0; ; offset += 1000) {
    const { data, error } = await cloud.storage
      .from(bucket)
      .list(prefix, { limit: 1000, offset, sortBy: { column: "name", order: "asc" } });
    if (error) throw new Error(`list ${bucket}/${prefix}: ${error.message}`);
    for (const item of data) {
      const key = prefix ? `${prefix}/${item.name}` : item.name;
      if (item.id === null) yield* walk(bucket, key);
      else yield { key, mimetype: item.metadata?.mimetype };
    }
    if (data.length < 1000) break;
  }
}

const { data: buckets, error: bErr } = await cloud.storage.listBuckets();
if (bErr) throw bErr;

let copied = 0, failed = 0;
for (const b of buckets) {
  // Bucket rows normally come over with data.sql; create the bucket if it didn't
  const { error: gErr } = await local.storage.getBucket(b.id);
  if (gErr) {
    const { error } = await local.storage.createBucket(b.id, {
      public: b.public,
      fileSizeLimit: b.file_size_limit ?? undefined,
      allowedMimeTypes: b.allowed_mime_types ?? undefined,
    });
    if (error) throw new Error(`create bucket ${b.id}: ${error.message}`);
  }

  for await (const { key, mimetype } of walk(b.id)) {
    const { data: blob, error: dErr } = await cloud.storage.from(b.id).download(key);
    if (dErr) { console.error(`✗ download ${b.id}/${key}: ${dErr.message}`); failed++; continue; }
    const { error: uErr } = await local.storage
      .from(b.id)
      .upload(key, blob, { upsert: true, contentType: mimetype || blob.type });
    if (uErr) { console.error(`✗ upload ${b.id}/${key}: ${uErr.message}`); failed++; continue; }
    copied++;
    if (copied % 50 === 0) console.log(`  ${copied} objects copied…`);
  }
  console.log(`✓ bucket ${b.id}`);
}

console.log(`Done: ${copied} copied, ${failed} failed`);
process.exit(failed ? 1 : 0);
