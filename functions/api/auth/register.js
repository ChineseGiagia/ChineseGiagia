import { hashPassword, json } from "../../_lib/auth.js";
import { hit, EMAIL_RE } from "../../_lib/ratelimit.js";

export async function onRequestPost({ request, env }) {
  const body = await request.json().catch(() => ({}));
  const email = typeof body.email === "string" ? body.email.trim() : "";
  const { password, code } = body;

  if (!email || !password || password.length < 6) {
    return json({ error: "邮箱或密码不合法（密码至少 6 位）" }, { status: 400 });
  }
  if (!EMAIL_RE.test(email)) return json({ error: "邮箱格式不正确" }, { status: 400 });
  if (!code) return json({ error: "请输入验证码" }, { status: 400 });

  // 验证码最多试 10 次 / 10 分钟，防爆破
  const limit = await hit(env, `verify:${email.toLowerCase()}`, { max: 10, windowSec: 600 });
  if (!limit.ok) return json({ error: "尝试次数过多，请稍后再试" }, { status: 429 });

  const record = await env.DB.prepare(
    "SELECT code, expires_at FROM verification_codes WHERE email = ? AND purpose = 'register'"
  ).bind(email).first();

  if (!record) return json({ error: "请先获取验证码" }, { status: 400 });
  if (Math.floor(Date.now() / 1000) > record.expires_at) {
    return json({ error: "验证码已过期，请重新获取" }, { status: 400 });
  }
  if (String(record.code) !== String(code).trim()) return json({ error: "验证码错误" }, { status: 400 });

  await env.DB.prepare("DELETE FROM verification_codes WHERE email = ?").bind(email).run();

  const hash = await hashPassword(password);
  try {
    await env.DB.prepare(
      "INSERT INTO users (email, password_hash) VALUES (?, ?)"
    ).bind(email, hash).run();
    return json({ success: true });
  } catch {
    return json({ error: "该邮箱已注册" }, { status: 409 });
  }
}
