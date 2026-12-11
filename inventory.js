// 元器件库存：表结构 + 公共工具
// 表在第一次用到时自动创建，不需要手动执行 SQL（和 items.i18n 的处理方式一致）。

let readyPromise = null;

export const COMPONENT_FIELDS = [
  "name", "category", "value", "package", "quantity",
  "min_quantity", "location", "datasheet_url", "notes", "image_url"
];

export function ensureInventorySchema(env) {
  if (!readyPromise) {
    readyPromise = (async () => {
      await env.DB.batch([
        env.DB.prepare(
          "CREATE TABLE IF NOT EXISTS components (" +
          "id INTEGER PRIMARY KEY AUTOINCREMENT, " +
          "name TEXT NOT NULL, " +
          "category TEXT NOT NULL DEFAULT '', " +
          "value TEXT NOT NULL DEFAULT '', " +
          "package TEXT NOT NULL DEFAULT '', " +
          "quantity INTEGER NOT NULL DEFAULT 0, " +
          "min_quantity INTEGER NOT NULL DEFAULT 0, " +
          "location TEXT NOT NULL DEFAULT '', " +
          "datasheet_url TEXT NOT NULL DEFAULT '', " +
          "notes TEXT NOT NULL DEFAULT '', " +
          "image_url TEXT NOT NULL DEFAULT '', " +
          "created_at INTEGER NOT NULL DEFAULT 0, " +
          "updated_at INTEGER NOT NULL DEFAULT 0)"
        ),
        env.DB.prepare(
          "CREATE TABLE IF NOT EXISTS stock_movements (" +
          "id INTEGER PRIMARY KEY AUTOINCREMENT, " +
          "component_id INTEGER NOT NULL, " +
          "delta INTEGER NOT NULL, " +
          "reason TEXT NOT NULL DEFAULT '', " +
          "note TEXT NOT NULL DEFAULT '', " +
          "created_at INTEGER NOT NULL DEFAULT 0)"
        ),
        env.DB.prepare("CREATE INDEX IF NOT EXISTS idx_components_category ON components(category)"),
        env.DB.prepare("CREATE INDEX IF NOT EXISTS idx_movements_component ON stock_movements(component_id)")
      ]);
    })().catch((e) => {
      // 建表失败就重置，下次请求重试
      readyPromise = null;
      throw e;
    });
  }
  return readyPromise;
}

export function toInt(v, fallback = 0) {
  const n = parseInt(v, 10);
  return Number.isFinite(n) ? n : fallback;
}

export function toStr(v, max = 2000) {
  if (v == null) return "";
  return String(v).slice(0, max);
}

/** 从请求体里挑出合法的元器件字段，返回 { fields, values } */
export function pickComponent(body, { partial = false } = {}) {
  const out = {};
  const src = body && typeof body === "object" ? body : {};
  for (const key of COMPONENT_FIELDS) {
    if (partial && !(key in src)) continue;
    switch (key) {
      case "quantity":
      case "min_quantity":
        out[key] = Math.max(0, toInt(src[key], 0));
        break;
      default:
        out[key] = toStr(src[key], key === "notes" ? 4000 : 300);
    }
  }
  return out;
}

export const MAX_ABS_DELTA = 100000;

/**
 * 出入库核心算法（纯函数，便于单测）：
 * 不允许扣成负数，流水记「实际生效的数量」，保证账实一致。
 */
export function applyStockDelta(before, delta) {
  const b = Math.max(0, toInt(before, 0));
  const d = toInt(delta, 0);
  const after = Math.max(0, b + d);
  const applied = after - b;
  return { before: b, after, applied, clamped: applied !== d };
}

export function nowSec() {
  return Math.floor(Date.now() / 1000);
}
