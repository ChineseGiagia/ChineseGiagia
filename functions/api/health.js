// 临时自检端点（排查「缩略图补不上 / 图片打不开」用）：
//   部署后打开 https://givera.qzz.io/api/health?k=gv7x2p
// 只返回计数、类型和长度，不返回文件名 / 文件内容。修好后可以删掉这个文件。
import { json } from "../_lib/auth.js";
import { nowSec } from "../_lib/inventory.js";
import { ensureInventorySchema } from "../_lib/inventory.js";
import { ensureFileSchema, readFile, listFiles, FILE_VARIANTS } from "../_lib/files.js";

const DIAG_KEY = "gv7x2p";

export async function onRequestGet({ request, env }) {
  const url = new URL(request.url);
  if ((url.searchParams.get("k") || "") !== DIAG_KEY) {
    return json({ error: "无权限" }, { status: 403 });
  }

  const out = { build: "diag-2" };
  const errors = [];
  const safe = async (label, fn) => {
    try { return await fn(); }
    catch (e) { errors.push(label + ": " + ((e && e.message) || e)); return null; }
  };

  await safe("ensureInventorySchema", () => ensureInventorySchema(env));
  await safe("ensureFileSchema", () => ensureFileSchema(env));

  // 有哪些表、各多少行
  out.tables = await safe("tables", async () => {
    const t = await env.DB.prepare("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name").all();
    const res = {};
    for (const r of t.results || []) {
      const c = await env.DB.prepare(`SELECT COUNT(*) AS n FROM "${r.name}"`).first().catch(() => null);
      res[r.name] = c ? c.n : null;
    }
    return res;
  });

  // components 表里老式 base64 图片的规模
  out.legacy = await safe("legacy", async () => {
    const a = await env.DB.prepare("SELECT COUNT(*) AS n FROM components").first();
    const b = await env.DB.prepare("SELECT COUNT(*) AS n FROM components WHERE image_url IS NOT NULL AND image_url <> ''").first();
    const c = await env.DB.prepare("SELECT COALESCE(SUM(LENGTH(image_url)), 0) AS n FROM components").first();
    const d = await env.DB.prepare(
      "SELECT id, LENGTH(image_url) AS len, SUBSTR(image_url, 1, 40) AS head FROM components WHERE image_url <> '' LIMIT 1"
    ).first();
    return {
      components: a ? a.n : null,
      withImageUrl: b ? b.n : null,
      imageUrlChars: c ? c.n : null,
      sample: d || null
    };
  });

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

  const sample = await safe("sample", () => env.DB.prepare(
    "SELECT id, component_id, storage, mime, size, data, created_at, typeof(data) AS dataSqlType, " +
    "hex(substr(data,1,4)) AS head FROM component_files WHERE variant = 'orig' ORDER BY created_at DESC LIMIT 1"
  ).first());

  if (sample) {
    out.sample = {
      storage: sample.storage, mime: sample.mime, size: sample.size,
      created_at: sample.created_at, dataSqlType: sample.dataSqlType, head: sample.head,
      dataType: sample.data
        ? Object.prototype.toString.call(sample.data) + " ctor=" + ((sample.data.constructor && sample.data.constructor.name) || "?")
        : "null",
      dataLen: sample.data && typeof sample.data === "object"
        ? (sample.data.byteLength !== undefined ? sample.data.byteLength : (sample.data.length !== undefined ? sample.data.length : -1))
        : -1
    };
    out.readTest = await safe("readTest", async () => {
      const got = await readFile(env, sample.id, sample.component_id);
      if (!got) return null;
      const b = got.buf;
      return {
        bufType: b ? Object.prototype.toString.call(b) : "null",
        bufLen: b && typeof b === "object"
          ? (b.byteLength !== undefined ? b.byteLength : (b.length !== undefined ? b.length : -1))
          : -1
      };
    });
    out.listTest = await safe("listTest", async () => {
      const rows = await listFiles(env, sample.component_id);
      return { rows: rows.length, withThumb: rows.filter((r) => r.thumb_id).length };
    });
  }

  // 站点内容表里图片字段的规模（判断用户看到的图到底存在哪）
  out.content = await safe("content", async () => {
    const s = await env.DB.prepare("SELECT key, LENGTH(value) AS len FROM site_data").all();
    const i = await env.DB.prepare(
      "SELECT id, LENGTH(COALESCE(image_url,'')) AS img, LENGTH(COALESCE(gallery,'')) AS gal FROM items"
    ).all();
    const n = await env.DB.prepare(
      "SELECT id, LENGTH(COALESCE(image_url,'')) AS img, LENGTH(COALESCE(gallery,'')) AS gal FROM notes"
    ).all();
    return { site_data: s.results || [], items: i.results || [], notes: n.results || [] };
  });

  out.errors = errors;
  return json(out);
}
