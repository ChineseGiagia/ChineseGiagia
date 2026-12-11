import { getSessionUser, json } from "../../../../_lib/auth.js";
import { resolveAuth, hasScope } from "../../../../_lib/deviceauth.js";
import { ensureInventorySchema, toInt } from "../../../../_lib/inventory.js";
import {
  ensureFileSchema, readFile, deleteFile, isImageMime
} from "../../../../_lib/files.js";

function contentDisposition(name, inline) {
  // 中文文件名要用 RFC 5987 的 filename*，否则浏览器存成乱码
  const ascii = String(name || "file").replace(/[^\x20-\x7e]/g, "_").replace(/["\\]/g, "_");
  const enc = encodeURIComponent(String(name || "file"));
  return `${inline ? "inline" : "attachment"}; filename="${ascii}"; filename*=UTF-8''${enc}`;
}

// GET /api/components/:id/files/:fileId  —— 读文件内容
// 管理员 cookie 或设备令牌（feed:read / 备份令牌）都能取
export async function onRequestGet({ request, env, params }) {
  const auth = await resolveAuth(request, env);
  if (!hasScope(auth, "feed:read")) return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  await ensureFileSchema(env);

  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  // ?v=thumb|preview 取衍生图（没有就自动回落到原图）；?raw=1 强制原图
  const url = new URL(request.url);
  const want = (url.searchParams.get("v") || "").trim();
  const variant = (want === "thumb" || want === "preview") ? want : "orig";

  const file = await readFile(env, params.fileId, id, { variant });
  if (!file) return json({ error: "文件不存在" }, { status: 404 });

  const image = isImageMime(file.mime);
  // 实际返回的是哪一档：请求了 thumb 但这张图还没生成缩略图时，会回落到原图，
  // 这种情况不能按缩略图缓存（否则补好缩略图后浏览器还在用旧的原图缓存）
  const served = file.variant || "orig";
  const askedDerivative = variant === "thumb" || variant === "preview";
  const cacheControl = askedDerivative && served === "orig"
    ? "no-store"
    : (served === "thumb" || served === "preview"
      ? "private, max-age=604800"
      : "private, max-age=3600");
  const headers = {
    "Content-Type": file.mime || "application/octet-stream",
    "Content-Length": String(file.size || (file.buf ? file.buf.byteLength : 0) || 0),
    "Content-Disposition": contentDisposition(file.name, image),
    // 缩略图内容不会变（换了原图就是新 id），可以缓存久一点，回看不用重下
    "Cache-Control": cacheControl,
    "X-Content-Type-Options": "nosniff"
  };

  // 存在 GitHub Release 上的大文件：服务端取回来再转发，
  // 这样文件名、内联预览、鉴权和私有文件表现一致（缺点是多一跳带宽）
  if (file.githubUrl) {
    const up = await fetch(file.githubUrl, {
      headers: { "User-Agent": "givera-website" }
    });
    if (!up.ok) return json({ error: "远端文件读取失败" }, { status: 502 });
    return new Response(up.body, { headers });
  }

  return new Response(file.buf, { headers });
}

// DELETE /api/components/:id/files/:fileId
export async function onRequestDelete({ request, env, params }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  await ensureFileSchema(env);

  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  const ok = await deleteFile(env, params.fileId, id);
  if (!ok) return json({ error: "文件不存在" }, { status: 404 });
  return json({ success: true });
}
