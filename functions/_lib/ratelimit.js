// 通用限流：按 key 记「时间窗内次数 + 最小间隔」。
// 表在第一次用到时自动创建，失败时放行（限流是加固，不能因为建表失败把功能打死）。

let ready = false;

async function ensureTable(env) {
  if (ready) return;
  await env.DB.prepare(
    "CREATE TABLE IF NOT EXISTS rate_limits (" +
    "key TEXT PRIMARY KEY, count INTEGER NOT NULL DEFAULT 0, " +
    "window_start INTEGER NOT NULL, last_at INTEGER NOT NULL)"
  ).run();
  ready = true;
}

/**
 * @param {string} key       限流键，例如 "code:foo@bar.com:register"
 * @param {object} opts      { max, windowSec, minIntervalSec }
 * @returns {Promise<{ok:boolean, retryAfter:number}>}
 */
export async function hit(env, key, opts = {}) {
  const max = Number.isFinite(opts.max) ? opts.max : 5;
  const windowSec = Number.isFinite(opts.windowSec) ? opts.windowSec : 3600;
  const minIntervalSec = Number.isFinite(opts.minIntervalSec) ? opts.minIntervalSec : 0;

  try {
    await ensureTable(env);
    const now = Math.floor(Date.now() / 1000);
    const row = await env.DB.prepare(
      "SELECT count, window_start, last_at FROM rate_limits WHERE key = ?"
    ).bind(key).first();

    if (minIntervalSec && row && now - row.last_at < minIntervalSec) {
      return { ok: false, retryAfter: minIntervalSec - (now - row.last_at) };
    }

    if (row && now - row.window_start < windowSec) {
      if (row.count >= max) {
        return { ok: false, retryAfter: windowSec - (now - row.window_start) };
      }
      await env.DB.prepare(
        "UPDATE rate_limits SET count = count + 1, last_at = ? WHERE key = ?"
      ).bind(now, key).run();
      return { ok: true, retryAfter: 0 };
    }

    await env.DB.prepare(
      "INSERT INTO rate_limits (key, count, window_start, last_at) VALUES (?, 1, ?, ?) " +
      "ON CONFLICT(key) DO UPDATE SET count = 1, window_start = excluded.window_start, last_at = excluded.last_at"
    ).bind(key, now, now).run();
    return { ok: true, retryAfter: 0 };
  } catch (e) {
    console.error("rate limit error:", e);
    return { ok: true, retryAfter: 0 };
  }
}

export const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/;
