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
  const { maxBytes, maxMB, hasR2 } = limitFor(env);

  if (!mime) {
    return json({
      error: "不支持的文件类型（图片 jpg/png/webp/gif，文档 pdf/txt/csv/md/zip/json）"
    }, { status: 415 });
  }

  const buf = await request.arrayBuffer();
  const bytes = buf.byteLength;
  if (!bytes) return json({ error: "文件是空的" }, { status: 400 });

  if (bytes > maxBytes) {
    return json({
      error: hasR2
        ? `文件太大：${humanSize(bytes)}，单个上限 ${maxMB}MB`
        : `文件太大：${humanSize(bytes)}。当前没配 R2 对象存储，单个文件上限 ${maxMB}MB。` +
          `图片上传前会自动压缩；PDF 这类大文件请先开 R2（每个文件最多 50MB）。`
    }, { status: 413 });
  }

  const file = await saveFile(env, id, buf, name, mime);
  return json({ success: true, file, limit: { maxBytes, maxMB, hasR2 } });
}
