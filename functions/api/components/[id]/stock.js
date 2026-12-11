import { json } from "../../../_lib/auth.js";
import { ensureInventorySchema, toInt, toStr, nowSec, applyStockDelta, MAX_ABS_DELTA } from "../../../_lib/inventory.js";
import { resolveAuth, hasScope } from "../../../_lib/deviceauth.js";

// POST /api/components/:id/stock  —— 出入库（session 或 stock:write 令牌）
// body: { delta: 整数（买进为正，用掉为负）, reason: 'buy'|'use'|'adjust'|'return', note }
export async function onRequestPost({ request, env, params }) {
  const auth = await resolveAuth(request, env);
  if (!hasScope(auth, "stock:write")) return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  const body = await request.json().catch(() => ({}));
  const delta = toInt(body.delta, 0);
  if (!delta) return json({ error: "数量必须是整数且不为 0" }, { status: 400 });
  if (Math.abs(delta) > MAX_ABS_DELTA) return json({ error: "数量过大" }, { status: 400 });

  const reason = toStr(body.reason, 20) || (delta > 0 ? "buy" : "use");
  const note = toStr(body.note, 300);

  const row = await env.DB.prepare("SELECT quantity FROM components WHERE id = ?").bind(id).first();
  if (!row) return json({ error: "不存在" }, { status: 404 });

  // 不允许扣成负数：按实际能扣的数量记流水，账实一致
  const { before, after, applied, clamped } = applyStockDelta(row.quantity, delta);
  const now = nowSec();

  await env.DB.batch([
    env.DB.prepare(
      "INSERT INTO stock_movements (component_id, delta, reason, note, created_at) VALUES (?, ?, ?, ?, ?)"
    ).bind(id, applied, reason, note, now),
    env.DB.prepare("UPDATE components SET quantity = ?, updated_at = ? WHERE id = ?")
      .bind(after, now, id)
  ]);

  return json({ success: true, quantity: after, applied, clamped });
}
