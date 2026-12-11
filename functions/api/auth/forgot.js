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
    "SELECT code, expires_at FROM verification_codes WHERE email = ? AND purpose = 'reset'"
  ).bind(email).first();

  if (!record) return json({ error: "请先获取验证码" }, { status: 400 });
  if (Math.floor(Date.now() / 1000) > record.expires_at) {
    return json({ error: "验证码已过期，请重新获取" }, { status: 400 });
  }
  if (String(record.code) !== String(code).trim()) return json({ error: "验证码错误" }, { status: 400 });

  await env.DB.prepare("DELETE FROM verification_codes WHERE email = ?").bind(email).run();

  const user = await env.DB.prepare(
    "SELECT id FROM users WHERE email = ?"
  ).bind(email).first();
  if (!user) return json({ error: "该邮箱未注册" }, { status: 404 });

  const hash = await hashPassword(password);
  await env.DB.prepare(
    "UPDATE users SET password_hash = ? WHERE id = ?"
  ).bind(hash, user.id).run();

  // 改密码后踢掉该邮箱所有旧登录态（防止别人手里的会话继续有效）
  await env.DB.prepare(
    "DELETE FROM sessions WHERE LOWER(email) = LOWER(?)"
  ).bind(email).run();

  return json({ success: true });
}
