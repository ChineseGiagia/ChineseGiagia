// 设备令牌鉴权：给「备份脚本 / 开发板 / 其它程序」用，不用 cookie。
// 管理员 session 视为拥有全部权限（scopes = ["*"]）。

import { getSessionUser } from "./auth.js";

let readyPromise = null;

export function ensureTokenSchema(env) {
  if (!readyPromise) {
    readyPromise = env.DB.prepare(
      "CREATE TABLE IF NOT EXISTS device_tokens (" +
      "id INTEGER PRIMARY KEY AUTOINCREMENT, " +
      "token TEXT NOT NULL UNIQUE, " +
      "name TEXT NOT NULL DEFAULT '', " +
      "scopes TEXT NOT NULL DEFAULT '', " +
      "created_at INTEGER NOT NULL DEFAULT 0, " +
      "last_used_at INTEGER NOT NULL DEFAULT 0, " +
      "revoked INTEGER NOT NULL DEFAULT 0)"
    ).run().catch((e) => { readyPromise = null; throw e; });
  }
  return readyPromise;
}

/**
 * 返回统一身份：{ ok, kind: 'admin'|'device', scopes: string[], name }
 * 令牌来源：请求头 `X-Device-Token`，或查询参数 `?token=`（开发板用后者更方便）。
 */
export async function resolveAuth(request, env) {
  const user = await getSessionUser(request, env);
  if (user && user.role === "admin") {
    return { ok: true, kind: "admin", scopes: ["*"], name: user.email || "admin" };
  }

  const url = new URL(request.url);
  const token = request.headers.get("X-Device-Token") || url.searchParams.get("token") || "";
  if (!token) return { ok: false };

  try {
    await ensureTokenSchema(env);
    const row = await env.DB.prepare(
      "SELECT id, name, scopes, revoked FROM device_tokens WHERE token = ?"
    ).bind(token).first();
    if (!row || row.revoked) return { ok: false };

    // 记录最近使用时间，失败不影响主流程
    env.DB.prepare("UPDATE device_tokens SET last_used_at = unixepoch() WHERE id = ?")
      .bind(row.id).run().catch(() => {});

    return {
      ok: true,
      kind: "device",
      scopes: String(row.scopes || "").split(",").map(s => s.trim()).filter(Boolean),
      name: row.name || "device",
      id: row.id
    };
  } catch (e) {
    console.error("resolveAuth error:", e);
    return { ok: false };
  }
}

export function hasScope(auth, scope) {
  if (!auth || !auth.ok) return false;
  return auth.scopes.includes("*") || auth.scopes.includes(scope);
}

export const KNOWN_SCOPES = ["backup:read", "feed:read", "stock:write"];

export function newToken() {
  const bytes = new Uint8Array(18);
  crypto.getRandomValues(bytes);
  const hex = Array.from(bytes).map(b => b.toString(16).padStart(2, "0")).join("");
  return "dvt_" + hex;
}
