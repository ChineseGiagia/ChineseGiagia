export async function hashPassword(password) {
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(password),
    "PBKDF2", false, ["deriveBits"]
  );
  const bits = await crypto.subtle.deriveBits(
    { name: "PBKDF2", salt, iterations: 100000, hash: "SHA-256" },
    key, 256
  );
  return b64(salt) + ":" + b64(new Uint8Array(bits));
}

export async function verifyPassword(password, stored) {
  // 格式不对（历史数据 / 空值）时直接判失败，不让异常冒到接口层
  if (typeof stored !== "string" || stored.indexOf(":") < 0) return false;
  const [saltB64, hashB64] = stored.split(":");
  let salt;
  try { salt = unb64(saltB64); } catch { return false; }
  const key = await crypto.subtle.importKey(
    "raw", new TextEncoder().encode(password),
    "PBKDF2", false, ["deriveBits"]
  );
  const bits = await crypto.subtle.deriveBits(
    { name: "PBKDF2", salt, iterations: 100000, hash: "SHA-256" },
    key, 256
  );
  const actual = b64(new Uint8Array(bits));
  // 定长比较，避免按字符提前返回
  if (actual.length !== hashB64.length) return false;
  let diff = 0;
  for (let i = 0; i < actual.length; i++) diff |= actual.charCodeAt(i) ^ hashB64.charCodeAt(i);
  return diff === 0;
}

function b64(buf) { return btoa(String.fromCharCode(...buf)); }
function unb64(str) { return Uint8Array.from(atob(str), c => c.charCodeAt(0)); }

export function parseCookies(request) {
  const cookie = request.headers.get("Cookie") || "";
  const map = {};
  cookie.split(";").forEach(p => {
    const [k, ...v] = p.trim().split("=");
    if (k) map[k] = v.join("=");
  });
  return map;
}

export async function getSessionUser(request, env) {
  const cookies = parseCookies(request);
  const token = cookies.session;
  if (!token) return null;
  const now = Math.floor(Date.now() / 1000);
  const row = await env.DB.prepare(
    "SELECT role, email FROM sessions WHERE token = ? AND expires_at > ?"
  ).bind(token, now).first();
  return row || null;
}

export function json(data, init = {}) {
  return new Response(JSON.stringify(data), {
    ...init,
    headers: { "Content-Type": "application/json", ...(init.headers || {}) }
  });
}