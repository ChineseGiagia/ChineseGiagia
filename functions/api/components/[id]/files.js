import { getSessionUser, json } from "../../../_lib/auth.js";
import { resolveAuth, hasScope } from "../../../_lib/deviceauth.js";
import { ensureInventorySchema, toInt } from "../../../_lib/inventory.js";
import {
  ensureFileSchema, listFiles, saveFile, limitFor,
  pickMime, normalizeFileName, humanSize
} from "../../../_lib/files.js";

// GET /api/components/:id/files  —— 文件列表（只返回名称/大小，不含内容）
export async function onRequestGet({ request, env, params }) {
  const auth = await resolveAuth(request, env);
  if (!hasScope(auth, "feed:read")) return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  await ensureFileSchema(env);

  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  const files = await listFiles(env, id);
  return json({ files, limit: limitFor(env) }, { headers: { "Cache-Control": "no-store" } });
}

// POST /api/components/:id/files?name=xxx&mime=image/jpeg  —— 上传（请求体就是文件本身）
export async function onRequestPost({ request, env, params }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  await ensureFileSchema(env);

  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  const comp = await env.DB.prepare("SELECT id FROM components WHERE id = ?").bind(id).first();
  if (!comp) return json({ error: "元器件不存在" }, { status: 404 });

  const url = new URL(request.url);
  const name = normalizeFileName(url.searchParams.get("name") || "");
  const mime = pickMime(url.searchParams.get("mime") || "", name);
  const limit = limitFor(env);

  // 衍生图（thumb / preview）跟着原图走：必须指明 src=原图 id
  const variant = (url.searchParams.get("variant") || "orig").trim();
  const srcId = (url.searchParams.get("src") || "").trim();
  if (variant !== "orig") {
    if (variant !== "thumb" && variant !== "preview") {
      return json({ error: "variant 只能是 orig / thumb / preview" }, { status: 400 });
    }
    if (!srcId) return json({ error: "缺少 src（原图 id）" }, { status: 400 });
    const src = await env.DB.prepare(
      "SELECT id FROM component_files WHERE id = ? AND component_id = ? AND variant = 'orig'"
    ).bind(srcId, id).first();
    if (!src) return json({ error: "原图不存在" }, { status: 404 });
    if (!String(mime).startsWith("image/")) {
      return json({ error: "缩略图只能是图片" }, { status: 415 });
    }
  }

  if (!mime) {
    return json({
      error: "不支持的文件类型（图片 jpg/png/webp/gif，文档 pdf/txt/csv/md/zip/json）"
    }, { status: 415 });
  }

  // 先看声明的大小，太大就不必把请求体读进内存
  const declared = Number(request.headers.get("Content-Length") || 0);
  if (declared && declared > limit.maxBytes) {
    return json({
      error: `文件太大：${humanSize(declared)}，单个上限 ${limit.maxMB}MB` +
        (limit.mode === "d1" ? "（还没配 GitHub 大文件通道或 R2）" : "")
    }, { status: 413 });
  }

  const buf = await request.arrayBuffer();
  const bytes = buf.byteLength;
  if (!bytes) return json({ error: "文件是空的" }, { status: 400 });

  if (bytes > limit.maxBytes) {
    return json({
      error: `文件太大：${humanSize(bytes)}，单个上限 ${limit.maxMB}MB`
    }, { status: 413 });
  }

  try {
    const file = await saveFile(env, id, buf, name, mime, { variant, srcId });
    return json({ success: true, file, limit });
  } catch (e) {
    return json({ error: e.message || "保存失败" }, { status: e.status || 500 });
  }
}
