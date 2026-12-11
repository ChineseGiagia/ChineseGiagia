import { json } from "../_lib/auth.js";
import { ensureInventorySchema } from "../_lib/inventory.js";
import { resolveAuth, hasScope } from "../_lib/deviceauth.js";

function csvCell(v) {
  const s = v == null ? "" : String(v);
  return /[",\n\r]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
}

// GET /api/components-export?format=json|csv
// 本地备份用：整表导出（JSON 含出入库流水；CSV 只有库存表，方便 Excel）
export async function onRequestGet({ request, env }) {
  const auth = await resolveAuth(request, env);
  if (!hasScope(auth, "backup:read")) return json({ error: "无权限" }, { status: 401 });

  await ensureInventorySchema(env);

  const url = new URL(request.url);
  const format = (url.searchParams.get("format") || "json").toLowerCase();
  const components = (await env.DB.prepare("SELECT * FROM components ORDER BY id").all()).results || [];
  const movements = (await env.DB.prepare("SELECT * FROM stock_movements ORDER BY id").all()).results || [];
  const stamp = new Date().toISOString().slice(0, 10);

  if (format === "csv") {
    const head = ["id", "name", "category", "value", "package", "quantity", "min_quantity",
      "location", "datasheet_url", "notes", "image_url"];
    const lines = [head.join(",")];
    for (const c of components) lines.push(head.map(k => csvCell(c[k])).join(","));
    // BOM 让 Excel 正确识别 UTF-8 中文
    return new Response("\uFEFF" + lines.join("\r\n"), {
      headers: {
        "Content-Type": "text/csv; charset=utf-8",
        "Content-Disposition": `attachment; filename="components-${stamp}.csv"`,
        "Cache-Control": "no-store"
      }
    });
  }

  const payload = {
    exported_at: new Date().toISOString(),
    counts: { components: components.length, movements: movements.length },
    components,
    movements
  };
  return new Response(JSON.stringify(payload, null, 2), {
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Content-Disposition": `attachment; filename="components-${stamp}.json"`,
      "Cache-Control": "no-store"
    }
  });
}
