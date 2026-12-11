import { getSessionUser, json } from "../../_lib/auth.js";
import { ensureTokenSchema } from "../../_lib/deviceauth.js";
import { toInt } from "../../_lib/inventory.js";

// DELETE /api/device-tokens/:id —— 吊销（不物理删除，留记录）
export async function onRequestDelete({ request, env, params }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureTokenSchema(env);
  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  await env.DB.prepare("UPDATE device_tokens SET revoked = 1 WHERE id = ?").bind(id).run();
  return json({ success: true });
}
