// 元器件的图片 / 技术文档。
//
// 按文件大小自动挑选存放位置（用户不用配置，能放哪放哪）：
//   1) ≤1.8MB                → D1 的 BLOB（私有，必须登录 / 带设备令牌才能读）
//   2) 绑了 R2（变量名 BUCKET） → R2 对象（私有，单文件 ≤50MB）
//   3) 没绑 R2、但配了 GH_TOKEN/GH_OWNER/GH_REPO
//                            → GitHub Release 资产（单文件 ≤60MB）
//                              ⚠ 仓库是公开的，资产链接谁拿到都能下载；只是页面本身仍要登录。
//
// 前端上传图片前会先压缩到 <900KB，所以手机拍的照片基本都进 D1；
// 只有「几十兆的 PDF 手册」才会落到 GitHub Releases（或 R2，如果你绑了）。
//
// 表：
//   component_files(id TEXT PK, component_id INTEGER, name TEXT, mime TEXT,
//                   size INTEGER, kind TEXT, storage TEXT, data BLOB,
//                   url TEXT, asset_id TEXT, variant TEXT, src_id TEXT,
//                   created_at INTEGER)
//
// variant：同一张图可以有三种衍生版本（都存成独立行，便于分别读取）
//   orig    原图（上传时压缩到 ≤1400px / ≤900KB）——点「原图」才用
//   thumb   缩略图（≤420px，约 20~50KB）——列表 / 网格用，加载快
//   preview 预览图（≤1100px，约 100~250KB）——点开大图用，比原图快 3~5 倍
// src_id 指向所属 orig 行的 id；列表只返回 orig 行，并带 thumb_id / preview_id。

import { toInt, nowSec } from "./inventory.js";

export const MAX_D1_BYTES = 1_800_000;              // D1 单行 2MB，留 200KB 余量
export const MAX_R2_BYTES = 50 * 1024 * 1024;       // R2 单文件上限（自己定的）
export const MAX_GITHUB_BYTES = 60 * 1024 * 1024;   // GitHub Release 单资产上限

const GH_TAG = "component-files";
const GH_API = "https://api.github.com";
const GH_UPLOAD = "https://uploads.github.com";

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
          "url TEXT, " +
          "asset_id TEXT, " +
          "variant TEXT NOT NULL DEFAULT 'orig', " +
          "src_id TEXT, " +
          "created_at INTEGER NOT NULL DEFAULT 0)"
        ),
        env.DB.prepare(
          "CREATE INDEX IF NOT EXISTS idx_files_component ON component_files(component_id)"
        )
      ]);
      // 老库补列（已经有就报 duplicate column，忽略即可）
      for (const col of ["url TEXT", "asset_id TEXT", "variant TEXT NOT NULL DEFAULT 'orig'", "src_id TEXT"]) {
        try {
          await env.DB.prepare("ALTER TABLE component_files ADD COLUMN " + col).run();
        } catch (e) { /* 列已存在 */ }
      }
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

/** GitHub 大文件通道有没有配好 */
export function ghReady(env) {
  return !!(env && env.GH_TOKEN && env.GH_OWNER && env.GH_REPO);
}

/** 当前环境能接受的单文件上限 + 各通道说明（给前端显示） */
export function limitFor(env) {
  const bucket = r2Bucket(env);
  const gh = ghReady(env);
  let maxBytes = MAX_D1_BYTES;
  let mode = "d1";
  if (bucket) { maxBytes = MAX_R2_BYTES; mode = "r2"; }
  else if (gh) { maxBytes = MAX_GITHUB_BYTES; mode = "github"; }
  return {
    mode,
    hasR2: !!bucket,
    hasGitHub: gh,
    maxBytes,
    maxMB: Math.round((maxBytes / 1024 / 1024) * 10) / 10,
    privateMB: Math.round((Math.min(maxBytes, MAX_D1_BYTES) / 1024 / 1024) * 10) / 10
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

/* ─────────────── GitHub Releases 通道 ─────────────── */

function ghHeaders(env, extra) {
  return Object.assign({
    Authorization: "Bearer " + env.GH_TOKEN,
    "User-Agent": "givera-website",
    Accept: "application/vnd.github+json"
  }, extra || {});
}

/** 取（没有就建）专门放附件的 release，返回 release id */
async function ghEnsureRelease(env) {
  const base = `${GH_API}/repos/${env.GH_OWNER}/${env.GH_REPO}`;
  const found = await fetch(`${base}/releases/tags/${GH_TAG}`, { headers: ghHeaders(env) });
  if (found.ok) return (await found.json()).id;
  if (found.status !== 404) throw new Error(`GitHub 读取发布失败（HTTP ${found.status}）`);

  const created = await fetch(`${base}/releases`, {
    method: "POST",
    headers: ghHeaders(env, { "Content-Type": "application/json" }),
    body: JSON.stringify({
      tag_name: GH_TAG,
      name: "元器件附件（自动）",
      body: "库存里超过 1.8MB 的图片 / 技术文档自动存到这里。不要手动删这个发布。",
      prerelease: true
    })
  });
  if (!created.ok) throw new Error(`GitHub 创建发布失败（HTTP ${created.status}）`);
  return (await created.json()).id;
}

/** 上传到 GitHub Release，返回 { url, assetId } */
async function ghUploadAsset(env, componentId, fid, ext, buf, mime) {
  const releaseId = await ghEnsureRelease(env);
  // 资产名用 ASCII，避免中文/空格在 URL 里的坑；显示名存在数据库里
  const assetName = `c${componentId}-${fid}${ext}`;
  const res = await fetch(
    `${GH_UPLOAD}/repos/${env.GH_OWNER}/${env.GH_REPO}/releases/${releaseId}/assets` +
    `?name=${encodeURIComponent(assetName)}`,
    {
      method: "POST",
      headers: ghHeaders(env, {
        "Content-Type": "application/octet-stream",
        "Content-Length": String(buf.byteLength)
      }),
      body: buf
    }
  );
  if (!res.ok) {
    const t = await res.text().catch(() => "");
    throw new Error(`GitHub 上传失败（HTTP ${res.status}）${t ? "：" + t.slice(0, 120) : ""}`);
  }
  const data = await res.json();
  return { url: data.browser_download_url, assetId: String(data.id) };
}

async function ghDeleteAsset(env, assetId) {
  if (!ghReady(env) || !assetId) return;
  const res = await fetch(
    `${GH_API}/repos/${env.GH_OWNER}/${env.GH_REPO}/releases/assets/${assetId}`,
    { method: "DELETE", headers: ghHeaders(env) }
  );
  if (!res.ok && res.status !== 404) {
    throw new Error(`GitHub 删除附件失败（HTTP ${res.status}）`);
  }
}

/* ─────────────── 增删查 ─────────────── */

export const FILE_VARIANTS = ["orig", "thumb", "preview"];

/**
 * 存一个文件，返回写入数据库的那行数据（不含二进制）
 * opts.variant：orig（默认）/ thumb / preview
 * opts.srcId：衍生版本指向的 orig 行 id
 */
export async function saveFile(env, componentId, buf, name, mime, opts = {}) {
  buf = toBytes(buf);
  const variant = FILE_VARIANTS.includes(opts.variant) ? opts.variant : "orig";
  const srcId = variant === "orig" ? null : (String(opts.srcId || "") || null);
  const id = fileId();
  const bytes = buf.byteLength;
  const kind = isImageMime(mime) ? "image" : "file";
  const bucket = r2Bucket(env);
  const ext = (name.match(/\.[a-z0-9]{1,8}$/i) || [""])[0].toLowerCase();

  // 小文件优先放私有 D1；放不下再看 R2，最后才落到公开的 GitHub
  if (!bucket && bytes > MAX_D1_BYTES) {
    if (!ghReady(env)) {
      const err = new Error(
        `这个文件 ${humanSize(bytes)}，超过私有存储上限 1.8MB，` +
        `而且没有配置 GitHub 大文件通道（GH_TOKEN）。`
      );
      err.status = 413;
      throw err;
    }
    const up = await ghUploadAsset(env, componentId, id, ext, buf, mime);
    await env.DB.prepare(
      "INSERT INTO component_files (id, component_id, name, mime, size, kind, storage, data, url, asset_id, variant, src_id, created_at) " +
      "VALUES (?, ?, ?, ?, ?, ?, 'github', NULL, ?, ?, ?, ?, ?)"
    ).bind(id, componentId, name, mime, bytes, kind, up.url, up.assetId, variant, srcId, nowSec()).run();
    return { id, name, mime, size: bytes, kind, storage: "github", url: up.url, variant };
  }

  if (bucket) {
    await bucket.put(id, buf, { httpMetadata: { contentType: mime } });
    await env.DB.prepare(
      "INSERT INTO component_files (id, component_id, name, mime, size, kind, storage, data, variant, src_id, created_at) " +
      "VALUES (?, ?, ?, ?, ?, ?, 'r2', NULL, ?, ?, ?)"
    ).bind(id, componentId, name, mime, bytes, kind, variant, srcId, nowSec()).run();
    return { id, name, mime, size: bytes, kind, storage: "r2", variant };
  }

  await env.DB.prepare(
    "INSERT INTO component_files (id, component_id, name, mime, size, kind, storage, data, variant, src_id, created_at) " +
    "VALUES (?, ?, ?, ?, ?, ?, 'd1', ?, ?, ?, ?)"
  ).bind(id, componentId, name, mime, bytes, kind, buf, variant, srcId, nowSec()).run();
  return { id, name, mime, size: bytes, kind, storage: "d1", variant };
}

const READ_COLS =
  "id, component_id, name, mime, size, storage, data, url, variant, src_id";

async function readRow(env, idValue, componentId) {
  return await env.DB.prepare(
    "SELECT " + READ_COLS + " FROM component_files WHERE id = ? AND component_id = ?"
  ).bind(String(idValue || ""), toInt(componentId, 0)).first() || null;
}

/** 把一行记录变成可直接返回的内容 */
async function materialize(env, row) {
  if (row.storage === "github") {
    if (!row.url) return null;
    return { githubUrl: row.url, mime: row.mime, name: row.name, size: row.size, variant: row.variant };
  }
  if (row.storage === "r2") {
    const bucket = r2Bucket(env);
    if (!bucket) return null;
    const obj = await bucket.get(row.id);
    if (!obj) return null;
    const buf = await obj.arrayBuffer();
    return { buf, mime: row.mime, name: row.name, size: row.size || buf.byteLength, variant: row.variant };
  }
  if (!row.data) return null;
  return { buf: toBytes(row.data), mime: row.mime, name: row.name, size: row.size, variant: row.variant };
}

/**
 * D1 读出来的 BLOB 不保证是 ArrayBuffer：有时是「数字数组」（[137,80,78,71,…]）。
 * 直接塞进 new Response() 会被当成字符串，图片就全坏了。这里统一转成 Uint8Array。
 */
function toBytes(v) {
  if (!v) return v;
  if (v instanceof ArrayBuffer) return new Uint8Array(v);
  if (ArrayBuffer.isView(v)) return v;
  if (Array.isArray(v)) return new Uint8Array(v);
  return v;
}

/**
 * 读文件：
 *   - d1 / r2  → { buf, mime, name, size }（二进制直接给）
 *   - github   → { githubUrl, mime, name, size }（由路由去取 / 流式转发）
 * 找不到返回 null
 *
 * opts.variant：想要哪种版本（thumb / preview / orig）。传了但衍生图不存在时，
 * 自动回落到请求的这一行，保证老文件也能正常显示。
 */
export async function readFile(env, fileIdValue, componentId, opts = {}) {
  const cid = toInt(componentId, 0);
  let row = await readRow(env, fileIdValue, cid);
  if (!row) return null;

  const want = String(opts.variant || "").trim();
  if (want && want !== "orig" && want !== row.variant) {
    const rootId = row.variant === "orig" ? row.id : (row.src_id || row.id);
    const alt = await env.DB.prepare(
      "SELECT " + READ_COLS + " FROM component_files " +
      "WHERE component_id = ? AND src_id = ? AND variant = ? LIMIT 1"
    ).bind(cid, rootId, want).first();
    if (alt) row = alt;
  }
  return await materialize(env, row);
}

/** 删一个文件（数据库 + R2 对象 / GitHub 资产）；删原图时连它的缩略图/预览图一起删 */
export async function deleteFile(env, fileIdValue, componentId) {
  const cid = toInt(componentId, 0);
  const row = await env.DB.prepare(
    "SELECT id, storage, asset_id FROM component_files WHERE id = ? AND component_id = ?"
  ).bind(String(fileIdValue || ""), cid).first();
  if (!row) return false;

  const kids = await env.DB.prepare(
    "SELECT id, storage, asset_id FROM component_files WHERE component_id = ? AND src_id = ?"
  ).bind(cid, row.id).all();
  const bucket = r2Bucket(env);
  for (const t of [row].concat(kids.results || [])) {
    if (t.storage === "r2" && bucket) await bucket.delete(t.id).catch(() => {});
    else if (t.storage === "github") await ghDeleteAsset(env, t.asset_id).catch(() => {});
  }
  await env.DB.prepare(
    "DELETE FROM component_files WHERE component_id = ? AND (id = ? OR src_id = ?)"
  ).bind(cid, row.id, row.id).run();
  return true;
}

/** 删除某个元器件的全部文件（删元器件时一起清） */
export async function deleteFilesOf(env, componentId) {
  const rows = await env.DB.prepare(
    "SELECT id, storage, asset_id FROM component_files WHERE component_id = ?"
  ).bind(toInt(componentId, 0)).all();
  const bucket = r2Bucket(env);
  for (const row of rows.results || []) {
    if (row.storage === "r2" && bucket) await bucket.delete(row.id).catch(() => {});
    if (row.storage === "github") await ghDeleteAsset(env, row.asset_id).catch(() => {});
  }
  await env.DB.prepare("DELETE FROM component_files WHERE component_id = ?")
    .bind(toInt(componentId, 0)).run();
}

/** 列表用的元数据（不含二进制）；只列原图，并带上缩略图 / 预览图的 id */
export async function listFiles(env, componentId) {
  const cid = toInt(componentId, 0);
  const rows = await env.DB.prepare(
    "SELECT f.id, f.name, f.mime, f.size, f.kind, f.storage, f.created_at, " +
    "(SELECT g.id FROM component_files g " +
    "  WHERE g.component_id = f.component_id AND g.src_id = f.id AND g.variant = 'thumb' LIMIT 1) AS thumb_id, " +
    "(SELECT g.id FROM component_files g " +
    "  WHERE g.component_id = f.component_id AND g.src_id = f.id AND g.variant = 'preview' LIMIT 1) AS preview_id " +
    "FROM component_files f " +
    "WHERE f.component_id = ? AND f.variant = 'orig' " +
    "ORDER BY f.created_at ASC, f.id ASC"
  ).bind(cid).all();
  return rows.results || [];
}
