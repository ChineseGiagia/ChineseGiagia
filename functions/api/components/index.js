import { getSessionUser, json } from "../../_lib/auth.js";
import {
  ensureInventorySchema, pickComponent, nowSec
} from "../../_lib/inventory.js";
import { ensureFileSchema } from "../../_lib/files.js";
import { resolveAuth, hasScope } from "../../_lib/deviceauth.js";

// GET /api/components?q=&category=&low=1&limit=
// 管理员 session 或设备令牌（feed:read）都能读
export async function onRequestGet({ request, env }) {
  const auth = await resolveAuth(request, env);
  if (!hasScope(auth, "feed:read")) return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);
  await ensureFileSchema(env);

  const url = new URL(request.url);
  const q = (url.searchParams.get("q") || "").trim();
  const category = (url.searchParams.get("category") || "").trim();
  const low = url.searchParams.get("low") === "1";
  const limit = Math.min(Math.max(parseInt(url.searchParams.get("limit"), 10) || 500, 1), 1000);

  const where = [];
  const binds = [];
  if (q) {
    const like = "%" + q.replace(/[%_]/g, "") + "%";
    where.push("(name LIKE ? OR value LIKE ? OR package LIKE ? OR location LIKE ? OR notes LIKE ? OR category LIKE ?)");
    binds.push(like, like, like, like, like, like);
  }
  if (category) { where.push("category = ?"); binds.push(category); }
  if (low) where.push("quantity <= min_quantity AND min_quantity > 0");

  const sql =
    "SELECT c.*, " +
    "(SELECT COUNT(*) FROM component_files f WHERE f.component_id = c.id AND f.variant = 'orig') AS file_count, " +
    "(SELECT f.id FROM component_files f WHERE f.component_id = c.id " +
    "  AND f.variant = 'orig' AND f.mime LIKE 'image/%' ORDER BY f.created_at ASC, f.id ASC LIMIT 1) AS cover_id " +
    "FROM components c" +
    (where.length ? " WHERE " + where.join(" AND ") : "") +
    " ORDER BY category ASC, name ASC, id ASC LIMIT ?";
  binds.push(limit);

  const rows = await env.DB.prepare(sql).bind(...binds).all();
  const cats = await env.DB.prepare(
    "SELECT category, COUNT(*) AS n FROM components GROUP BY category ORDER BY category"
  ).all();

  return json({
    components: rows.results || [],
    categories: (cats.results || []).map(r => ({ category: r.category || "", count: r.n })),
    total: rows.results ? rows.results.length : 0
  }, { headers: { "Cache-Control": "no-store" } });
}

// POST /api/components  —— 新增元器件
export async function onRequestPost({ request, env }) {
  const user = await getSessionUser(request, env);
  if (!user || user.role !== "admin") return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);

  const body = await request.json().catch(() => null);
  if (!body || typeof body !== "object") return json({ error: "请求体不合法" }, { status: 400 });

  const f = pickComponent(body);
  if (!f.name) return json({ error: "名称不能为空" }, { status: 400 });

  const now = nowSec();
  const res = await env.DB.prepare(
    "INSERT INTO components (name, category, value, package, quantity, min_quantity, " +
    "location, datasheet_url, notes, image_url, created_at, updated_at) " +
    "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
  ).bind(
    f.name, f.category, f.value, f.package, f.quantity, f.min_quantity,
    f.location, f.datasheet_url, f.notes, f.image_url, now, now
  ).run();

  const id = res.meta && res.meta.last_row_id;
  if (f.quantity > 0) {
    await env.DB.prepare(
      "INSERT INTO stock_movements (component_id, delta, reason, note, created_at) VALUES (?, ?, ?, ?, ?)"
    ).bind(id, f.quantity, "init", "建立库存", now).run();
  }

  return json({ success: true, id });
}
