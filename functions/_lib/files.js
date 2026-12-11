// 元器件的图片 / 技术文档。
//
// 存储策略（自动选择，用户不用配置）：
//   1) 配了 R2 绑定（环境变量面板里绑定一个桶，变量名 BUCKET）→ 大文件也能存，单个上限 50MB；
//   2) 没配 R2 → 存进 D1 的 BLOB 字段，单个文件上限 1.8MB（D1 单行上限是 2MB）。
// 前端上传前会把图片压缩到 100~300KB，所以「没配 R2」也能正常用图片；
// 只有「几十兆的 PDF 手册」才需要 R2。
//
// 表：
//   component_files(id TEXT PK, component_id INTEGER, name TEXT, mime TEXT,
//                   size INTEGER, kind TEXT, storage TEXT, data BLOB, created_at INTEGER)

import { toInt, nowSec } from "./inventory.js";

export const MAX_D1_BYTES = 1_800_000;        // D1 单行 2MB，留 200KB 余量
export const MAX_R2_BYTES = 50 * 1024 * 1024; // R2 单文件上限（自己定的，别太大）

let readyPromise = null;

export function ensureFileSchema(env) {
  if (!readyPromise) {
    readyPromise = (async () => {
      await env.DB.batch([
        env.DB.prepare(
          "CREATE TABLE IF NOT EXISTS component_files (" +
          "id TEXT PRIMARY KEY, " +
          "component_id INTEGER NOT NULL, " +
          "name TEXT NOT NULL DEFAULT '', " +
          "mime TEXT NOT NULL DEFAULT '', " +
          "size INTEGER NOT NULL DEFAULT 0, " +
          "kind TEXT NOT NULL DEFAULT 'file', " +
          "storage TEXT NOT NULL DEFAULT 'd1', " +
          "data BLOB, " +
          "created_at INTEGER NOT NULL DEFAULT 0)"
        ),
        env.DB.prepare(
          "CREATE INDEX IF NOT EXISTS idx_files_component ON component_files(component_id)"
        )
      ]);
    })().catch((e) => {
      readyPromise = null;
      throw e;
    });
  }
  return readyPromise;
}

/** 有没有 R2 桶可用（绑定名 BUCKET，也兼容 FILES） */
export function r2Bucket(env) {
  const b = env && (env.BUCKET || env.FILES);
  return b && typeof b.put === "function" ? b : null;
}

/** 当前环境允许的单文件上限 */
export function limitFor(env) {
  const bucket = r2Bucket(env);
  return {
    hasR2: !!bucket,
    maxBytes: bucket ? MAX_R2_BYTES : MAX_D1_BYTES,
    maxMB: bucket ? 50 : 1.8
  };
}

const IMAGE_TYPES = ["image/jpeg", "image/png", "image/webp", "image/gif"];
const DOC_TYPES = [
  "application/pdf",
  "text/plain",
  "text/csv",
  "text/markdown",
  "application/zip",
  "application/json"
];

/** 允许上传的类型（不放 svg：同源内联可能带脚本） */
export function isAllowedMime(mime) {
  const m = String(mime || "").toLowerCase().split(";")[0].trim();
  return IMAGE_TYPES.includes(m) || DOC_TYPES.includes(m);
}

const EXT_MIME = {
  jpg: "image/jpeg", jpeg: "image/jpeg", png: "image/png", webp: "image/webp",
  gif: "image/gif", pdf: "application/pdf", txt: "text/plain", csv: "text/csv",
  md: "text/markdown", zip: "application/zip", json: "application/json"
};

/** 按扩展名猜 MIME；猜不出返回空串 */
export function mimeFromName(name) {
  const m = String(name || "").toLowerCase().match(/\.([a-z0-9]{1,8})$/);
  return m ? (EXT_MIME[m[1]] || "") : "";
}

/** 最终 MIME：优先用浏览器给的，不认识就按扩展名猜 */
export function pickMime(mime, name) {
  const m = String(mime || "").toLowerCase().split(";")[0].trim();
  if (isAllowedMime(m)) return m;
  const guess = mimeFromName(name);
  return isAllowedMime(guess) ? guess : "";
}

/** 文件名清洗：去掉路径和控制字符，限制长度，空的话给个默认名 */
export function normalizeFileName(name, fallback = "file") {
  let s = String(name || "");
  s = s.replace(/[\\/:*?"<>|\u0000-\u001f]/g, "_").replace(/\s+/g, " ").trim();
  s = s.replace(/^\.+/, "");
  if (!s) s = fallback;
  if (s.length > 120) {
    const dot = s.lastIndexOf(".");
    const ext = dot > 0 && s.length - dot <= 12 ? s.slice(dot) : "";
    s = s.slice(0, 120 - ext.length) + ext;
  }
  return s;
}

export function isImageMime(mime) {
  return String(mime || "").toLowerCase().startsWith("image/");
}

export function fileId() {
  const bytes = new Uint8Array(12);
  crypto.getRandomValues(bytes);
  return "cf_" + Array.from(bytes).map(b => b.toString(16).padStart(2, "0")).join("");
}

/** 人类可读的大小 */
export function humanSize(n) {
  const b = Math.max(0, toInt(n, 0));
  if (b < 1024) return b + " B";
  if (b < 1024 * 1024) return (b / 1024).toFixed(1) + " KB";
  return (b / 1024 / 1024).toFixed(1) + " MB";
}

/** 存一个文件，返回写入数据库的那行数据（不含二进制） */
export async function saveFile(env, componentId, buf, name, mime) {
  const id = fileId();
  const bytes = buf.byteLength;
  const kind = isImageMime(mime) ? "image" : "file";
  const bucket = r2Bucket(env);

  if (bucket) {
    await bucket.put(id, buf, { httpMetadata: { contentType: mime } });
    await env.DB.prepare(
      "INSERT INTO component_files (id, component_id, name, mime, size, kind, storage, data, created_at) " +
      "VALUES (?, ?, ?, ?, ?, ?, 'r2', NULL, ?)"
    ).bind(id, componentId, name, mime, bytes, kind, nowSec()).run();
  } else {
    await env.DB.prepare(
      "INSERT INTO component_files (id, component_id, name, mime, size, kind, storage, data, created_at) " +
      "VALUES (?, ?, ?, ?, ?, ?, 'd1', ?, ?)"
    ).bind(id, componentId, name, mime, bytes, kind, buf, nowSec()).run();
  }

  return { id, name, mime, size: bytes, kind, storage: bucket ? "r2" : "d1" };
}

/** 读文件内容：返回 { buf, mime, name, size } 或 null */
export async function readFile(env, fileIdValue, componentId) {
  const row = await env.DB.prepare(
    "SELECT id, component_id, name, mime, size, storage, data FROM component_files " +
    "WHERE id = ? AND component_id = ?"
  ).bind(String(fileIdValue || ""), toInt(componentId, 0)).first();
  if (!row) return null;

  if (row.storage === "r2") {
    const bucket = r2Bucket(env);
    if (!bucket) return null;
    const obj = await bucket.get(row.id);
    if (!obj) return null;
    const buf = await obj.arrayBuffer();
    return { buf, mime: row.mime, name: row.name, size: row.size || buf.byteLength };
  }

  if (!row.data) return null;
  return { buf: row.data, mime: row.mime, name: row.name, size: row.size };
}

/** 删一个文件（数据库 + R2 对象） */
export async function deleteFile(env, fileIdValue, componentId) {
  const row = await env.DB.prepare(
    "SELECT id, storage FROM component_files WHERE id = ? AND component_id = ?"
  ).bind(String(fileIdValue || ""), toInt(componentId, 0)).first();
  if (!row) return false;

  if (row.storage === "r2") {
    const bucket = r2Bucket(env);
    if (bucket) await bucket.delete(row.id).catch(() => {});
  }
  await env.DB.prepare("DELETE FROM component_files WHERE id = ?").bind(row.id).run();
  return true;
}

/** 删除某个元器件的全部文件（删元器件时一起清） */
export async function deleteFilesOf(env, componentId) {
  const rows = await env.DB.prepare(
    "SELECT id, storage FROM component_files WHERE component_id = ?"
  ).bind(toInt(componentId, 0)).all();
  const bucket = r2Bucket(env);
  for (const row of rows.results || []) {
    if (row.storage === "r2" && bucket) await bucket.delete(row.id).catch(() => {});
  }
  await env.DB.prepare("DELETE FROM component_files WHERE component_id = ?")
    .bind(toInt(componentId, 0)).run();
}

/** 列表用的元数据（不含二进制） */
export async function listFiles(env, componentId) {
  const rows = await env.DB.prepare(
    "SELECT id, name, mime, size, kind, storage, created_at FROM component_files " +
    "WHERE component_id = ? ORDER BY created_at ASC, id ASC"
  ).bind(toInt(componentId, 0)).all();
  return rows.results || [];
}
