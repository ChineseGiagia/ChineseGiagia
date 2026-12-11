// 临时检查脚本：HTML 里 $("id") 引用的元素是否都定义了 id
import fs from "node:fs";

for (const f of ["public/admin/inventory.html", "public/admin/devices.html", "public/admin/index.html", "public/admin/personal.html"]) {
  const s = fs.readFileSync(f, "utf8");
  const used = new Set([...s.matchAll(/\$\("([^"]+)"\)|getElementById\("([^"]+)"\)/g)].map(m => m[1] || m[2]));
  const defined = new Set([...s.matchAll(/id="([^"]+)"/g)].map(m => m[1]));
  const missing = [...used].filter(x => !defined.has(x));
  const unused = [...defined].filter(x => !used.has(x));
  console.log(`${f}  refs=${used.size} ids=${defined.size}`);
  if (missing.length) console.log(`  MISSING id: ${missing.join(", ")}`);
  if (unused.length) console.log(`  (unused id: ${unused.join(", ")})`);
  const apis = [...s.matchAll(/api\(\s*[`'"]([^`'"]+)/g)].map(m => m[1]);
  console.log(`  api: ${[...new Set(apis)].join(" | ")}`);
  const ticks = (s.match(/`/g) || []).length;
  if (ticks % 2) console.log("  ODD backticks — 模板字符串可能没闭合");
}
