// 临时自检端点（排查「缩略图补不上 / 图片打不开」用）：
//   部署后打开 https://givera.qzz.io/api/health?k=gv7x2p
// 只返回计数和布尔结果，不返回文件名 / 文件内容。修好后可以删掉这个文件。
import { json } from "../_lib/auth.js";
import { nowSec } from "../_lib/inventory.js";
import { ensureFileSchema, readFile, listFiles, FILE_VARIANTS } from "../_lib/files.js";

const DIAG_KEY = "gv7x2p";

export async function onRequestGet({ request, env }) {
  const url = new URL(request.url);
  if ((url.searchParams.get("k") || "") !== DIAG_KEY) {
    return json({ error: "无权限" }, { status: 403 });
  }

  const out = { build: "diag-1" };
  const errors = [];
  const safe = async (label, fn) => {
    try { return await fn(); }
    catch (e) { errors.push(label + ": " + ((e && e.message) || e)); return null; }
  };

  await safe("ensureFileSchema", () => ensureFileSchema(env));

  out.columns = await safe("columns", async () => {
    const r = await env.DB.prepare("PRAGMA table_info(component_files)").all();
    return (r.results || []).map((c) => c.name);
  });

  out.counts = {};
  for (const v of FILE_VARIANTS) {
    const r = await safe("count-" + v, () => env.DB
      .prepare("SELECT COUNT(*) AS n FROM component_files WHERE variant = ?").bind(v).first());
    out.counts[v] = r ? r.n : null;
  }

  // 写一行临时 thumb 再删掉：验证 variant / src_id 两列真的能写入
  out.writeTest = await safe("writeTest", async () => {
    const id = "diag_" + Date.now().toString(36);
    await env.DB.prepare(
      "INSERT INTO component_files (id, component_id, name, mime, size, kind, storage, data, variant, src_id, created_at) " +
      "VALUES (?, 0, 'diag', 'image/jpeg', 4, 'image', 'd1', ?, 'thumb', NULL, ?)"
    ).bind(id, new Uint8Array([0, 0, 0, 0]), nowSec()).run();
    await env.DB.prepare("DELETE FROM component_files WHERE id = ?").bind(id).run();
    return "ok";
  });

  out.limits = await safe("limits", async () => {
    const { limitFor } = await import("../_lib/files.js");
    return limitFor(env);
  });

  const sample = await safe("sample", () => env.DB.prepare(
    "SELECT id, component_id, storage, mime, size FROM component_files " +
    "WHERE variant = 'orig' AND kind = 'image' ORDER BY created_at DESC LIMIT 1"
  ).first());

  if (sample) {
    out.sample = { storage: sample.storage, mime: sample.mime, size: sample.size };
    out.readTest = await safe("readTest", async () => {
      const got = await readFile(env, sample.id, sample.component_id);
      return got ? { bytes: got.buf ? got.buf.byteLength : 0, mime: got.mime } : null;
    });
    out.thumbTest = await safe("thumbTest", async () => {
      const got = await readFile(env, sample.id, sample.component_id, { variant: "thumb" });
      return got ? { bytes: got.buf ? got.buf.byteLength : 0 } : null;
    });
    out.listTest = await safe("listTest", async () => {
      const rows = await listFiles(env, sample.component_id);
      const imgs = rows.filter((r) => String(r.mime || "").startsWith("image/"));
      return { rows: rows.length, images: imgs.length, withThumb: imgs.filter((r) => r.thumb_id).length };
    });
  }

  out.errors = errors;
  return json(out);
}
