// 本地冒烟测试：不连 D1、不联网，只测纯逻辑和防御分支。
// 用法：node scripts/smoke-test.mjs
// 注意：这里验证的是「不依赖数据库」的部分；接口连通性要靠部署后自测清单。

import assert from "node:assert/strict";

import {
  pickComponent, toInt, toStr, applyStockDelta, MAX_ABS_DELTA
} from "../functions/_lib/inventory.js";
import { hit, EMAIL_RE } from "../functions/_lib/ratelimit.js";
import { hasScope, newToken, KNOWN_SCOPES } from "../functions/_lib/deviceauth.js";

let passed = 0;
const cases = [];
function test(name, fn) { cases.push([name, fn]); }

// ---------- inventory ----------
test("toInt 只接受整数", () => {
  assert.equal(toInt("12"), 12);
  assert.equal(toInt("12abc"), 12);
  assert.equal(toInt("abc", 7), 7);
  assert.equal(toInt(null, 0), 0);
  assert.equal(toInt(undefined, -1), -1);
  assert.equal(toInt(3.9), 3);
});

test("toStr 截断且空值安全", () => {
  assert.equal(toStr(null), "");
  assert.equal(toStr(undefined), "");
  assert.equal(toStr(123), "123");
  assert.equal(toStr("abcdef", 3), "abc");
});

test("pickComponent 默认全量、partial 只取传入的键", () => {
  const full = pickComponent({ name: "1k", quantity: "5" });
  for (const k of ["name", "category", "value", "package", "quantity",
    "min_quantity", "location", "datasheet_url", "notes", "image_url"]) {
    assert.ok(k in full, `缺字段 ${k}`);
  }
  assert.equal(full.quantity, 5);
  assert.equal(full.category, "");

  const part = pickComponent({ name: "1k", quantity: 5 }, { partial: true });
  assert.deepEqual(Object.keys(part).sort(), ["name", "quantity"]);
});

test("pickComponent 数量不为负、超长文本被截断、null body 不抛", () => {
  const c = pickComponent({ quantity: -9, min_quantity: -1, name: "x".repeat(400), notes: "y".repeat(9000) });
  assert.equal(c.quantity, 0);
  assert.equal(c.min_quantity, 0);
  assert.equal(c.name.length, 300);
  assert.equal(c.notes.length, 4000);
  assert.doesNotThrow(() => pickComponent(null));
  assert.doesNotThrow(() => pickComponent(null, { partial: true }));
});

test("applyStockDelta 不扣成负数且账实一致", () => {
  assert.deepEqual(applyStockDelta(10, 5), { before: 10, after: 15, applied: 5, clamped: false });
  assert.deepEqual(applyStockDelta(3, -10), { before: 3, after: 0, applied: -3, clamped: true });
  assert.deepEqual(applyStockDelta(0, -1), { before: 0, after: 0, applied: 0, clamped: true });
  assert.deepEqual(applyStockDelta("7", "-2"), { before: 7, after: 5, applied: -2, clamped: false });
  assert.equal(applyStockDelta(1, MAX_ABS_DELTA).after, 1 + MAX_ABS_DELTA);
});

// ---------- ratelimit ----------
test("EMAIL_RE 基本校验", () => {
  for (const ok of ["a@b.cc", "x.y+z@sub.domain.com"]) assert.ok(EMAIL_RE.test(ok), ok);
  for (const bad of ["", "a@b", "a b@c.com", "@b.com", "a@.com"]) assert.ok(!EMAIL_RE.test(bad), bad);
});

test("hit 在数据库异常时放行（fail-open）", async () => {
  const env = { DB: { prepare() { throw new Error("boom"); } } };
  const r = await hit(env, "code:a@b.cc:register", { max: 1 });
  assert.equal(r.ok, true);
});

test("hit 到达上限后拒绝，并给出 retryAfter", async () => {
  const now = Math.floor(Date.now() / 1000);
  const env = {
    DB: {
      prepare() {
        return {
          bind() { return this; },
          async first() { return { count: 5, window_start: now, last_at: now }; },
          async run() { return {}; }
        };
      }
    }
  };
  const r = await hit(env, "code:a@b.cc:register", { max: 5, windowSec: 3600 });
  assert.equal(r.ok, false);
  assert.ok(r.retryAfter > 0 && r.retryAfter <= 3600);
});

test("hit 最小间隔内拒绝", async () => {
  const now = Math.floor(Date.now() / 1000);
  const env = {
    DB: {
      prepare() {
        return {
          bind() { return this; },
          async first() { return { count: 1, window_start: now, last_at: now }; },
          async run() { return {}; }
        };
      }
    }
  };
  const r = await hit(env, "code:a@b.cc:register", { max: 5, minIntervalSec: 60 });
  assert.equal(r.ok, false);
  assert.ok(r.retryAfter > 0 && r.retryAfter <= 60);
});

// ---------- deviceauth ----------
test("hasScope 权限矩阵", () => {
  assert.equal(hasScope(null, "stock:write"), false);
  assert.equal(hasScope({ ok: false, scopes: ["*"] }, "stock:write"), false);
  assert.equal(hasScope({ ok: true, scopes: ["*"] }, "stock:write"), true);
  assert.equal(hasScope({ ok: true, scopes: ["feed:read"] }, "stock:write"), false);
  assert.equal(hasScope({ ok: true, scopes: ["feed:read"] }, "feed:read"), true);
});

test("newToken 格式为 dvt_ + 36 位十六进制且不重复", () => {
  const a = newToken();
  const b = newToken();
  assert.match(a, /^dvt_[0-9a-f]{36}$/);
  assert.notEqual(a, b);
  assert.deepEqual(KNOWN_SCOPES, ["backup:read", "feed:read", "stock:write"]);
  assert.ok(KNOWN_SCOPES.includes("stock:write"));
});

// ---------- run ----------
for (const [name, fn] of cases) {
  try {
    await fn();
    passed++;
    console.log(`  ok  ${name}`);
  } catch (e) {
    console.error(`FAIL  ${name}\n      ${e && e.message}`);
    process.exitCode = 1;
  }
}
console.log(`\n${passed}/${cases.length} passed`);
