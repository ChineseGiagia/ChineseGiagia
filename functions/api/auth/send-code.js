import { json } from "../../_lib/auth.js";
import { sendVerificationEmail } from "../../_lib/email.js";
import { hit, EMAIL_RE } from "../../_lib/ratelimit.js";

const PURPOSES = ["register", "reset"];

export async function onRequestPost({ request, env }) {
  const body = await request.json().catch(() => ({}));
  const email = typeof body.email === "string" ? body.email.trim() : "";
  const purpose = body.purpose;

  if (!email || !purpose) return json({ error: "缺少参数" }, { status: 400 });
  if (!EMAIL_RE.test(email)) return json({ error: "邮箱格式不正确" }, { status: 400 });
  if (!PURPOSES.includes(purpose)) return json({ error: "参数不正确" }, { status: 400 });

  if (purpose === "register") {
    const exists = await env.DB.prepare(
      "SELECT id FROM users WHERE email = ?"
    ).bind(email).first();
    if (exists) return json({ error: "该邮箱已注册" }, { status: 409 });
  }

  if (purpose === "reset") {
    const user = await env.DB.prepare(
      "SELECT id FROM users WHERE email = ?"
    ).bind(email).first();
    if (!user) return json({ error: "该邮箱未注册" }, { status: 404 });
  }

  // 同一邮箱同一用途：60 秒内只能发一次，1 小时内最多 5 次
  const limit = await hit(env, `code:${email.toLowerCase()}:${purpose}`, {
    max: 5, windowSec: 3600, minIntervalSec: 60
  });
  if (!limit.ok) {
    const wait = Math.max(1, Math.ceil(limit.retryAfter));
    return json({ error: `发送太频繁，请 ${wait} 秒后再试` }, { status: 429 });
  }

  const code = String(Math.floor(100000 + Math.random() * 900000));
  const expires = Math.floor(Date.now() / 1000) + 600;

  await env.DB.prepare(
    "INSERT INTO verification_codes (email, code, purpose, expires_at) VALUES (?, ?, ?, ?) " +
    "ON CONFLICT(email) DO UPDATE SET code = excluded.code, purpose = excluded.purpose, expires_at = excluded.expires_at"
  ).bind(email, code, purpose, expires).run();

  const ok = await sendVerificationEmail(env, email, code, purpose);
  if (!ok) return json({ error: "验证码发送失败，请稍后再试" }, { status: 500 });

  return json({ success: true });
}
