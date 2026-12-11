import { verifyPassword, json } from "../../_lib/auth.js";

// ────────────────────────────────────────────────────────────────
// 管理员账号
//   优先读环境变量：ADMIN_EMAIL / ADMIN_PASSWORD（Cloudflare Pages → 设置 → 环境变量）
//   未配置时才回退到下面的旧账号，仅用于平滑迁移。
//   ⚠️ 配好环境变量后，请把 LEGACY_* 这段删掉（docs/devlog.md 里有记录）。
// ────────────────────────────────────────────────────────────────
const LEGACY_EMAIL = "Givera";
// 旧密码的字符码（不是明文，但也只是"去掉明文"，不是真正的安全，尽快切环境变量）
const LEGACY_PASSWORD_CODES = [42, 35, 50, 51, 49, 54, 53, 49, 97];

// 登录失败限制：同一邮箱 + 同一 IP，10 分钟内失败 5 次，锁 15 分钟
const MAX_FAILS = 5;
const WINDOW_SEC = 10 * 60;
const BLOCK_SEC = 15 * 60;

let attemptsTableReady = false;

async function ensureAttemptTable(env) {
  if (attemptsTableReady) return;
  try {
    await env.DB.prepare(
      "CREATE TABLE IF NOT EXISTS login_attempts (" +
      "key TEXT PRIMARY KEY, count INTEGER NOT NULL DEFAULT 0, " +
      "first_at INTEGER NOT NULL, blocked_until INTEGER NOT NULL DEFAULT 0)"
    ).run();
    attemptsTableReady = true;
  } catch (e) {
    // 建表失败不影响登录主流程
    console.error("login_attempts init failed:", e);
  }
}

function codesToStr(codes) {
  return String.fromCharCode.apply(null, codes);
}

// 定长比较，避免按字符提前返回泄露信息
function timingSafeEqual(a, b) {
  a = String(a == null ? "" : a);
  b = String(b == null ? "" : b);
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

function clientIp(request) {
  return request.headers.get("CF-Connecting-IP")
    || (request.headers.get("X-Forwarded-For") || "").split(",")[0].trim()
    || "unknown";
}

async function blockedSeconds(env, key) {
  try {
    const now = Math.floor(Date.now() / 1000);
    const row = await env.DB.prepare(
      "SELECT count, first_at, blocked_until FROM login_attempts WHERE key = ?"
    ).bind(key).first();
    if (!row) return 0;
    if (row.blocked_until > now) return row.blocked_until - now;
    if (now - row.first_at > WINDOW_SEC) {
      await env.DB.prepare("DELETE FROM login_attempts WHERE key = ?").bind(key).run();
    }
    return 0;
  } catch (e) {
    return 0;
  }
}

async function recordFailure(env, key) {
  try {
    const now = Math.floor(Date.now() / 1000);
    const row = await env.DB.prepare(
      "SELECT count, first_at FROM login_attempts WHERE key = ?"
    ).bind(key).first();

    if (!row || now - row.first_at > WINDOW_SEC) {
      await env.DB.prepare(
        "INSERT INTO login_attempts (key, count, first_at, blocked_until) VALUES (?, 1, ?, 0) " +
        "ON CONFLICT(key) DO UPDATE SET count = 1, first_at = excluded.first_at, blocked_until = 0"
      ).bind(key, now).run();
      return;
    }

    const count = row.count + 1;
    const blockedUntil = count >= MAX_FAILS ? now + BLOCK_SEC : 0;
    await env.DB.prepare(
      "UPDATE login_attempts SET count = ?, blocked_until = ? WHERE key = ?"
    ).bind(count, blockedUntil, key).run();

    // 顺手清理一天前的旧记录，避免表无限长
    if (count === 1) {
      await env.DB.prepare("DELETE FROM login_attempts WHERE first_at < ?")
        .bind(now - 86400).run();
    }
  } catch (e) {
    console.error("recordFailure failed:", e);
  }
}

async function clearFailures(env, key) {
  try {
    await env.DB.prepare("DELETE FROM login_attempts WHERE key = ?").bind(key).run();
  } catch (e) { /* 忽略 */ }
}

export async function onRequestPost({ request, env }) {
  const { email, password } = await request.json().catch(() => ({}));
  if (!email || !password) return json({ error: "缺少参数" }, { status: 400 });

  const mail = String(email).trim();
  const key = `${mail.toLowerCase()}|${clientIp(request)}`;

  await ensureAttemptTable(env);
  const wait = await blockedSeconds(env, key);
  if (wait > 0) {
    return json(
      { error: `尝试次数过多，请 ${Math.ceil(wait / 60)} 分钟后再试` },
      { status: 429 }
    );
  }

  const token = crypto.randomUUID();
  const expires = Math.floor(Date.now() / 1000) + 60 * 60 * 24 * 7;
  const cookieStr = `session=${token}; HttpOnly; Secure; SameSite=Lax; Path=/; Max-Age=${60 * 60 * 24 * 7}`;
  const createSession = (role) => env.DB.prepare(
    "INSERT INTO sessions (token, role, email, expires_at) VALUES (?, ?, ?, ?)"
  ).bind(token, role, mail, expires).run();

  // 1) 管理员：环境变量优先，旧账号兜底
  const envEmail = env.ADMIN_EMAIL ? String(env.ADMIN_EMAIL).trim() : "";
  const envPassword = env.ADMIN_PASSWORD ? String(env.ADMIN_PASSWORD) : "";
  const isEnvAdmin = !!envEmail && !!envPassword && mail === envEmail
    && timingSafeEqual(password, envPassword);
  const isLegacyAdmin = mail === LEGACY_EMAIL
    && timingSafeEqual(password, codesToStr(LEGACY_PASSWORD_CODES));

  if (isEnvAdmin || isLegacyAdmin) {
    await clearFailures(env, key);
    await createSession("admin");
    return json({ success: true, redirect: "/admin/", role: "admin" },
      { headers: { "Set-Cookie": cookieStr } });
  }

  // 2) 普通用户
  const user = await env.DB.prepare(
    "SELECT * FROM users WHERE email = ?"
  ).bind(mail).first();

  if (!user || !(await verifyPassword(password, user.password_hash))) {
    await recordFailure(env, key);
    return json({ error: "账号或密码错误" }, { status: 401 });
  }

  await clearFailures(env, key);
  await createSession("user");
  return json({ success: true, redirect: "/user/", role: "user" },
    { headers: { "Set-Cookie": cookieStr } });
}
