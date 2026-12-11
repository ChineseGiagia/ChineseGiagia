import { getSessionUser, json } from "../../_lib/auth.js";
import { ensureTokenSchema, newToken, KNOWN_SCOPES } from "../../_lib/deviceauth.js";

// GET /api/device-tokens —— 列表（不返回 token 明文）
export async function onRequestGet({ request, env }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureTokenSchema(env);
  const rows = await env.DB.prepare(
    "SELECT id, name, scopes, created_at, last_used_at, revoked FROM device_tokens ORDER BY id DESC"
  ).all();
  return json({ tokens: rows.results || [] }, { headers: { "Cache-Control": "no-store" } });
}

// POST /api/device-tokens —— 新建（token 只在这一刻返回一次）
export async function onRequestPost({ request, env }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureTokenSchema(env);
  const body = await request.json().catch(() => ({}));
  const name = String(body.name || "未命名设备").slice(0, 60);
  const scopes = (Array.isArray(body.scopes) ? body.scopes : [])
    .filter(s => KNOWN_SCOPES.includes(s));
  if (!scopes.length) return json({ error: "至少选择一个权限" }, { status: 400 });

  const token = newToken();
  await env.DB.prepare(
    "INSERT INTO device_tokens (token, name, scopes, created_at) VALUES (?, ?, ?, unixepoch())"
  ).bind(token, name, scopes.join(",")).run();

  return json({ success: true, token, name, scopes });
}
