import { getSessionUser } from "./_lib/auth.js";

// 归一化路径：解码、统一分隔符、消掉 . 与 .. 段，防止 /ad%6din/、//admin、/./admin 之类的写法绕过
function normalizePath(pathname) {
  let p = pathname || "/";
  try { p = decodeURIComponent(p); } catch {}
  p = p.replace(/\\/g, "/").replace(/\/{2,}/g, "/");
  if (!p.startsWith("/")) p = "/" + p;
  try { p = new URL(p, "https://placeholder.invalid").pathname; } catch {}
  return p.toLowerCase();
}

function redirectToLogin(request) {
  return new Response(null, {
    status: 302,
    headers: {
      Location: new URL("/login", request.url).toString(),
      "Cache-Control": "no-store"
    }
  });
}

export async function onRequest(context) {
  const { request, env, next } = context;
  const path = normalizePath(new URL(request.url).pathname);

  // OTA 只读文件（生产 /clock/*，预发 /clock-staging/*）：本站对不存在的路径会回退成 200 的
  // index.html，设备会把 HTML 当固件。这里兜底：命中真实文件原样放行，没命中就明确返回 404 JSON。
  const isOta = path === "/clock" || path.startsWith("/clock/") ||
                path === "/clock-staging" || path.startsWith("/clock-staging/");
  if (isOta) {
    const otaRes = await next();
    if (otaRes.status === 200 && otaRes.body) {
      // 注意（都是实测踩出来的）：
      //   1) public/_headers 会把 content-type 强行改成 application/json 或 octet-stream，不能当判据；
      //   2) 在 middleware 里拿到的响应没有 content-length（实测恒为 -1），也不能当判据。
      // 所以只能直接读响应流的前 64 字节，判断是不是回退的 index.html。
      const ct = (otaRes.headers.get("content-type") || "").toLowerCase();
      let isHtml = ct.startsWith("text/html");
      if (!isHtml) {
        try {
          const reader = otaRes.clone().body.getReader();
          const first = await reader.read();
          try { await reader.cancel(); } catch {}
          if (first && first.value && first.value.length) {
            const head = new TextDecoder("utf-8").decode(first.value.subarray(0, 64));
            isHtml = /^\s*<(?:!doctype|html|head|body|!--)/i.test(head);
          }
        } catch {}
      }
      if (isHtml) {
        return new Response(JSON.stringify({ ok: false, error: "not_found" }), {
          status: 404,
          headers: {
            "Content-Type": "application/json; charset=utf-8",
            "Cache-Control": "no-store"
          }
        });
      }
    }
    return otaRes;
  }

  const needsAdmin = path === "/admin" || path.startsWith("/admin/");
  const needsLogin = path === "/user" || path.startsWith("/user/");
  if (!needsAdmin && !needsLogin) return next();

  const user = await getSessionUser(request, env);
  if (!user) return redirectToLogin(request);
  if (needsAdmin && user.role !== "admin") return redirectToLogin(request);

  // 后台页面一律不缓存：否则改了页面，手机/电脑浏览器可能还显示旧版本
  const res = await next();
  const headers = new Headers(res.headers);
  if ((headers.get("content-type") || "").includes("text/html")) {
    headers.set("Cache-Control", "no-store, must-revalidate");
  }
  return new Response(res.body, {
    status: res.status,
    statusText: res.statusText,
    headers
  });
}
