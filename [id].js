import { getSessionUser, json } from "../../_lib/auth.js";
import { ensureInventorySchema, pickComponent, toInt, nowSec } from "../../_lib/inventory.js";
import {
  ensureFileSchema, listFiles, deleteFilesOf, limitFor
} from "../../_lib/files.js";
import { resolveAuth, hasScope } from "../../_lib/deviceauth.js";

async function loadOne(env, id) {
  const row = await env.DB.prepare("SELECT * FROM components WHERE id = ?").bind(id).first();
  if (!row) return null;
  const mv = await env.DB.prepare(
    "SELECT * FROM stock_movements WHERE component_id = ? ORDER BY id DESC LIMIT 50"
  ).bind(id).all();
  row.movements = mv.results || [];
  row.files = await listFiles(env, id);
  return row;
}

// GET /api/components/:id  —— 详情 + 最近 50 条出入库 + 文件列表（session 或 feed:read 令牌）
export async function onRequestGet({ request, env, params }) {
  const auth = await resolveAuth(request, env);
  if (!hasScope(auth, "feed:read")) return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  await ensureFileSchema(env);
  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  const row = await loadOne(env, id);
  if (!row) return json({ error: "不存在" }, { status: 404 });
  return json({ ...row, fileLimit: limitFor(env) },
    { headers: { "Cache-Control": "no-store" } });
}

// PUT /api/components/:id  —— 改资料（数量走 /stock）
export async function onRequestPut({ request, env, params }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  const body = await request.json().catch(() => null);
  if (!body || typeof body !== "object") return json({ error: "请求体不合法" }, { status: 400 });

  const f = pickComponent(body, { partial: true });
  delete f.quantity; // 数量只能通过出入库接口改，保证有流水
  const keys = Object.keys(f);
  if (!keys.length) return json({ error: "没有要更新的字段" }, { status: 400 });
  if ("name" in f && !f.name) return json({ error: "名称不能为空" }, { status: 400 });

  const sets = keys.map(k => `${k} = ?`).join(", ");
  await env.DB.prepare(
    `UPDATE components SET ${sets}, updated_at = ? WHERE id = ?`
  ).bind(...keys.map(k => f[k]), nowSec(), id).run();

  const row = await loadOne(env, id);
  if (!row) return json({ error: "不存在" }, { status: 404 });
  return json({ success: true, component: row });
}

// DELETE /api/components/:id
export async function onRequestDelete({ request, env, params }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  await ensureFileSchema(env);
  const id = toInt(params.id, 0);
  if (!id) return json({ error: "ID 不合法" }, { status: 400 });

  // 先清附件（含 R2 对象），再删流水和主记录
  await deleteFilesOf(env, id);
  await env.DB.batch([
    env.DB.prepare("DELETE FROM stock_movements WHERE component_id = ?").bind(id),
    env.DB.prepare("DELETE FROM components WHERE id = ?").bind(id)
  ]);
  return json({ success: true });
}
