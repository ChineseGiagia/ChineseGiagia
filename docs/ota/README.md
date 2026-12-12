# ESP32 只读 OTA 静态文件服务器（S3 + C3）

> 目标：两台设备在能上网时自己去拉 `manifest.json` 和 `.bin`，服务器只读、无鉴权、无推送、无后台。
> 本文给**明确推荐**、**可落地配置**、**可执行脚本**，并逐条回答你的 10 个问题。
>
> **固件端（嵌入式 AI）只需读这份契约**：[handoff-firmware.md](handoff-firmware.md)（CONTRACT-1.2，唯一交接文件，发 raw 链接即可）＋ [manifest.schema.json](manifest.schema.json)。本文偏服务器侧，契约以那份为准。
>
> **2026-12-12 变更**：托管改成**现有的 Cloudflare Pages 站点**（免费、不绑银行卡），基址 `https://givera.qzz.io`，路径仍为 `/clock/...`。R2 方案保留为"以后可选升级"（§4b）。

---

## 0. 结论先行

| 问题 | 答案 |
|---|---|
| 用什么托管 | **Cloudflare Pages 静态文件**（就放在本仓库 `public/clock/`）——免费、**不用绑银行卡**、复用现有域名 `givera.qzz.io`；R2 降级为"以后可选升级" |
| 为什么 | 固件只有 2.4MB / 1.1MB，远低于 Pages 单文件 25MiB 上限；Pages 是 CDN 静态托管，能给 `.bin` 精确 `Content-Length`、`Accept-Ranges: bytes`、Range 206，响应头可用 `_headers` 精确控制；每次发布是**整站原子替换**，新部署就绪前旧版本一直可下载 |
| 域名 | `https://givera.qzz.io/clock/...`（生产）、`https://givera.qzz.io/clock-staging/...`（预发）。**证书不用再申请**，现成站点证书根就是 `GlobalSign ECC Root CA - R4`（本仓库已导出） |
| 必须配的前提 | ① `public/_headers` 控制缓存/类型；② `functions/_middleware.js` 兜底：`/clock*` 下不存在的文件一律返回 **404 JSON**（本站默认会把未知路径回退成 200 的 index.html，设备会把 HTML 当固件）；③ 固件进 git（3 个 build 约 10MB） |
| 固件签名 | 必须做。ECDSA P-256 离线签，设备验签后再刷（`sig` 字段） |
| 发布脚本 | [publish-pages.ps1](publish-pages.ps1)（Pages 版，**当前用它**）；[publish.ps1](publish.ps1)（R2 版，可选）；[nginx/publish-ota.sh](nginx/publish-ota.sh)（VPS 版） |

---

## 1. 架构

```
ESP32-S3 ─┐                    ┌─ GET /clock/s3/manifest.json   (no-store)
ESP32-C3 ─┼── HTTPS GET ──────▶│   GET /clock/s3/firmware/<build>.bin (immutable, Range)
S3→C3 转发┘                    └─ GET /clock/c3/manifest.json / firmware/...
```

- 服务器**只存静态文件**，不判断版本、不下发、不记录设备。
- 设备在能上网时：`GET manifest.json` → 对比 `build` → 需要则 `GET .bin` → 校验 `size`+`sha256`+`sig` → 刷写。
- 设备 URL 写死在固件里，**永不改变**；变的是 manifest 里指向的 build。

### URL（永久不变）

```
# 生产
https://givera.qzz.io/clock/s3/manifest.json
https://givera.qzz.io/clock/s3/firmware/2026121201.bin
https://givera.qzz.io/clock/c3/manifest.json
https://givera.qzz.io/clock/c3/firmware/2026121202.bin

# 预发（同一套规则，路径换成 /clock-staging/，验证通过再发生产）
https://givera.qzz.io/clock-staging/s3/manifest.json
```

---

## 2. 选型对比（问题 1）

| 方案 | 结论 | 坑 |
|---|---|---|
| **Cloudflare Pages（本仓库静态文件）** | ✅ **当前采用** | ① 免费、**不绑银行卡**，复用现有域名和证书；② 必须补两样东西才安全：`public/_headers`（控制缓存/类型）和 `functions/_middleware.js` 里的 `/clock*` 404 兜底——否则本站会把不存在的路径回退成 **200 的 index.html**（已实测）；③ 单文件 25MiB、单站 2 万文件上限（2.4MB 固件完全够）；④ 固件进 git，仓库会变大（保留 3 个 build 约 10MB）；⑤ 每次发布 = 一次整站构建，约 1~2 分钟。 |
| **Cloudflare R2 + 自定义域名** | 🟡 可选升级 | ① 免费额度够用，但**开通要绑银行卡**（用户明确排除）；② 自定义域名默认不给 `.bin` 走缓存，要加 Cache Rule；③ 对象元数据（Content-Type / Cache-Control）必须在**上传时**设置，事后改要重传；④ `r2.dev` 子域名仅开发用，生产必须绑自定义域名。**等以后愿意绑卡再切，脚本已备好。** |
| 自己的 Nginx VPS | 🟡 次选 | ① 要自己管证书续期（certbot）；② 带宽/流量自己扛（两台设备、2.5MB/次、频率低 → 完全够，1 核 1G 机器绰绰有余）；③ 必须确认 `gzip off`、`Accept-Ranges`、404 不回 HTML。 |
| 普通虚拟主机 / 对象存储（S3、OSS） | 🟡 可用但麻烦 | 虚拟主机常有"防盗链/压缩/错误页 200"默认行为；对象存储的 URL 带签名或地域，设备端证书链不统一。 |

**最终推荐**：就用现有的 Cloudflare Pages（`givera.qzz.io/clock/`），零成本、零新账号、证书和 IPv4 都是现成的；R2 只在"不想把固件放进 git"或需要大文件时再开。

---

## 3. 目录结构 & manifest

### Pages 站点里的路径（当前方案）

```
public/clock/s3/manifest.json
public/clock/s3/firmware/2026121201.bin
public/clock/c3/manifest.json
public/clock/c3/firmware/2026121202.bin
public/clock-staging/...            ← 预发，结构和 clock/ 一模一样
public/_headers                     ← 响应头规则（进仓库）
```

本地备份：`docs/ota/backups/<env>/<device>/manifest-<build>-<时间>.json`；旧的 `.bin` 超出 3 个后只留在 git 历史里。

### R2 桶内对象（可选方案，绑卡后才用）

```
clock/s3/manifest.json
clock/s3/firmware/2026121201.bin
clock/s3/history/2026121201.json      ← manifest 历史快照（脚本写）
clock/c3/manifest.json
clock/c3/firmware/2026121202.bin
clock/c3/history/2026121202.json
```

本地仓库对应的备份目录：`.ota/backups/<env>/`、`.ota/history/<env>-<device>.json`、`.ota/logs/`。

### manifest（严格 11 字段，顺序/类型不要改）

见 [manifest.template.json](manifest.template.json)：

```json
{
  "schema": 1,
  "device": "s3",
  "build": 2026121201,
  "version": "1.1.1",
  "url": "https://givera.qzz.io/clock/s3/firmware/2026121201.bin",
  "size": 2439305,
  "sha256": "64位小写十六进制",
  "sig": "base64(ECDSA P-256 / SHA-256 / DER)",
  "min_build": 0,
  "mandatory": false,
  "notes": "修复录像停止问题"
}
```

约束（脚本会校验）：
- `device` ∈ `s3|c3`；`build` 单调递增；`size` = 实际字节数；`sha256` = 原始字节 SHA-256；
- `url` 必须等于线上真实地址；`mandatory` 是布尔；`min_build` ≤ `build`。

---

## 4. 部署 A：Cloudflare Pages（免费、不绑卡，当前采用）

同一个站点仓库、同一个域名，**什么都不用新开**。仓库里需要这三样：

| 文件 | 作用 |
|---|---|
| `public/_headers` | manifest → `no-store`、`application/json; charset=utf-8`；固件 → `immutable`、`application/octet-stream` |
| `functions/_middleware.js` 的 `/clock*` 分支 | 不存在的路径返回 **404 JSON**（本站默认会回退成 200 的 index.html，实测 `/deep/random/nope.bin` 也是 200 HTML） |
| `public/clock/`、`public/clock-staging/` | 固件和 manifest 的实际存放目录 |

发布三步：

```powershell
cd docs\ota

# 1) 先发预发（固件、build、版本、备注、签名由固件 AI 提供）
.\publish-pages.ps1 -Env staging -Device s3 -FirmwarePath E:\fw\s3.bin `
    -Build 2026121201 -Version 1.1.1 -Signature "<base64>" -Notes "修复录像停止问题"

# 2) 等 1~2 分钟 Pages 自动构建完，再跑验证（7 项全绿才继续）
.\verify.ps1 -Env staging -Device s3

# 3) 同样命令把 -Env 换成 prod
```

`publish-pages.ps1` 做的事：校验固件（空文件/超 25MiB 直接拒绝）→ 算 SHA-256 → 按契约字段顺序生成 manifest 并自检 → 备份旧 manifest → 拷进 `public/` → 只保留最近 `keepBuilds`（默认 3）个 build → `git commit` + `git push`。

**原子性与回滚**：Pages 新部署就绪前的请求全部由旧部署应答，不会出现"manifest 已指向新固件、固件还没传上去"的中间态。回滚 = `git revert <发布提交>` 再 push，或把 `backups/` 里的旧 manifest 拷回 `public/` 重发。

**已知局限**：单文件 25MiB（固件 2.4MB，没问题）；固件进 git（3 个 build 约 10MB）；每次发布整站构建 1~2 分钟。要绕开这些再升级到 R2（§4b）。

---

## 4b. 部署 A2（可选升级）：Cloudflare R2

### 4.1 建桶 + 绑域名

```powershell
# 一次性：登录 + 建两个桶（staging / prod 隔离）
npx --yes wrangler@latest login
npx --yes wrangler@latest r2 bucket create ota-staging
npx --yes wrangler@latest r2 bucket create ota-prod
```

Cloudflare 控制台 → R2 → 选桶 → **Settings → Custom Domains**：
- `ota-staging` 绑 `staging-ota.qzz.io`
- `ota-prod` 绑 `ota.qzz.io`

### 4.2 让 `.bin` 走 CDN 缓存（重要）

R2 自定义域名默认**只缓存部分扩展名**，`.bin` 不在其中。到 **Rules → Cache Rules** 加一条：

| 字段 | 值 |
|---|---|
| 匹配 | `hostname eq "ota.qzz.io" and starts_with(http.request.uri.path, "/clock/")` |
| Cache eligibility | **Eligible for cache** |
| Edge TTL | **Ignore cache-control header and use this TTL** = 1 年（固件不可变） |
| 缓存键 | 默认即可 |

manifest 不需要进缓存（响应头 `no-store` 会让它不缓存）。

### 4.3 WAF / Bot Fight Mode 例外（问题 4）

- 到 **Security → WAF → Custom rules**，加最高优先级的 **Skip** 规则：
  `http.host eq "ota.qzz.io" and starts_with(http.request.uri.path, "/clock/")`
  → 勾选 Skip：`All managed rules`、`Super Bot Fight Mode`、`Browser Integrity Check`、`Rate limiting`。
- ⚠️ Cloudflare 官方文档明确：**经典 Bot Fight Mode 无法被 Skip（WAF 规则/Page Rules 都跳不过）**。设备若被 403/挑战页挡住，只有两条路：整个 zone 关掉 Bot Fight Mode，或升级到 **Super Bot Fight Mode**（付费，可被 Skip 规则跳过）。
- 别开 "Under Attack Mode"；别对 `/clock/` 开 "Always Use HTTPS" 以外的东西（HTTPS 必须有）。

### 4.4 对象元数据（必须在上传时设置）

| 对象 | Content-Type | Cache-Control |
|---|---|---|
| `.../manifest.json` | `application/json; charset=utf-8` | `no-store, no-cache, must-revalidate` |
| `.../firmware/*.bin` | `application/octet-stream` | `public, max-age=31536000, immutable` |

`publish.ps1` 已经通过 `wrangler r2 object put --content-type ... --cache-control ...` 帮你设好，不需要手动。

### 4.5 发布（问题 6）

```powershell
# 1) 先 staging 验证
.\publish.ps1 -Env staging -Device s3 -Build 2026121201 -Version 1.1.1 `
              -Firmware .\build\firmware.bin -Notes "修复录像停止问题" -Sig "<base64>"

# 2) staging 全项检查
.\verify.ps1 -Env staging -Device s3 -Firmware .\build\firmware.bin

# 3) 切生产
.\publish.ps1 -Env prod -Device s3 -Build 2026121201 -Version 1.1.1 `
              -Firmware .\build\firmware.bin -Notes "修复录像停止问题" -Sig "<base64>"
.\verify.ps1 -Env prod -Device s3 -Firmware .\build\firmware.bin
```

脚本做的事（顺序即安全边界）：
1. 校验 `build` 是整数、`version` 格式、文件存在；`sha256` 本地现算（你给了 `-Sha256` 就核对）。
2. 读线上旧 manifest → 备份到 `.ota/backups/<env>/` → 要求新 `build` **大于**旧的（`-Force` 可覆盖）。
3. 检查 `firmware/<build>.bin` **是否已存在**（已存在默认拒绝，防止覆盖已发布版本）。
4. 上传固件 → `HEAD` 校验 `Content-Length`、`Content-Type`、**无 `Content-Encoding`**、`Accept-Ranges: bytes`。
5. `Range: bytes=0-255` 必须 206 且 `Content-Range` 正确。
6. **整包下载重算 SHA-256**，与本地比对（这一步保证"文件完整"）。
7. 生成（或用 `-Manifest` 原样上传）manifest → `PUT manifest.json`。
8. 回读 manifest：必须 200、`application/json`、`cache-control: no-store`、`build/url/size/sha256` 一致。
9. 把新 manifest 归档到 `clock/<dev>/history/<build>.json`；按 `.ota/history/<env>-<dev>.json` **保留最近 3 个** build（当前版本不删）。
10. 任一步失败：若 manifest 已替换 → 自动用备份回滚；固件保留（无害）。
11. 全程写 `.ota/logs/publish-<时间>.json`。

回滚：`.\publish.ps1 -Env prod -Device s3 -Rollback`（默认回上一个备份，或 `-RestoreFrom <文件>`）。

---

## 5. 部署 B：Nginx VPS（次选）

配置见 [nginx/ota.conf](nginx/ota.conf)，脚本见 [nginx/publish-ota.sh](nginx/publish-ota.sh)。

```bash
# 服务器
sudo mkdir -p /srv/ota/www/clock/{s3,c3}/firmware /srv/ota/www/clock/{s3,c3}/history /srv/ota/history
sudo cp ota.conf /etc/nginx/conf.d/ota.conf
sudo certbot --nginx -d ota.qzz.io          # 自动补 TLS 配置 + 续期 cron
sudo nginx -t && sudo systemctl reload nginx
# 续期验证
sudo certbot renew --dry-run

# 本机发布（scp 到服务器也可以，或直接 ssh 上去跑）
./publish-ota.sh --device s3 --build 2026121201 --version 1.1.1 \
                 --file ./firmware.bin --notes "修复录像停止问题" --sig "<base64>"
./publish-ota.sh --device s3 --rollback    # 回滚
```

关键点（已在 conf 里写好）：
- `gzip off; brotli off;` 对 `/clock/` 禁用压缩；
- 固件 `Cache-Control: public, max-age=31536000, immutable`；
- manifest `no-store, no-cache, must-revalidate`，且正则 location 优先于前缀 location；
- `error_page 404 = @ota404` + `return 404 '{"error":"not_found"}'` → 错误码正确且**不是 HTML**；
- 访问日志 `ua=` + `range=`，能看出是 s3 还是 c3、有没有下完；
- 证书：Let's Encrypt，ESP32 内置根 **ISRG Root X1**（若 certbot 走 R3 中间证书，设备需要链里带 `ISRG Root X1`；服务器默认 `fullchain.pem` 已含中间证书）。

---

## 6. 证书（问题 3）

### 6.1 先实测，再决定内置哪个根

```bash
# Linux / macOS / WSL / Git Bash
openssl s_client -connect givera.qzz.io:443 -servername givera.qzz.io -showcerts </dev/null 2>/dev/null |
  sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' > chain.pem
openssl crl2pkcs7 -nocrl -certfile chain.pem | openssl pkcs7 -print_certs -noout
# 看最后一张（自签根）的 subject/issuer，那就是 ESP32 要内置的根
```

```powershell
# Windows 无 openssl 时，用本仓库脚本（.NET SslStream 实测）
.\verify.ps1 -Env prod -Device s3 -CertOnly
```

**本机实测结果**（2026-12-12，`givera.qzz.io`，也就是 OTA 实际用的域名）：`CN=givera.qzz.io` ← `CN=WE1/O=Google Trust Services` ← **`GlobalSign ECC Root CA - R4`**（自签，NotAfter 2027-02-15）。2026-12-12 用 `verify.ps1 -CertOnly` 复核：TLS 1.3，剩余 64 天，根 = `GlobalSign ECC Root CA - R4`。
OTA 直接用这个站点的证书，**不需要再申请新证书**；但 Cloudflare 的链是"按客户端能力下发"的，换域名/换策略后务必用 §6.1 再实测一次。

根证书已导出：[certs/globalsign-ecc-root-r4.pem](certs/globalsign-ecc-root-r4.pem)（直接内置到固件）。

### 6.2 设备端（Arduino，ESP32-S3 / C3）

```cpp
#include <WiFiClientSecure.h>
extern const char OTA_ROOT_CA[] PROGMEM;   // 内容 = certs/globalsign-ecc-root-r4.pem 全文

WiFiClientSecure client;
client.setCACert(OTA_ROOT_CA);             // 只使用内置根，不做 setInsecure()
client.setTimeout(15000);
HTTPClient http;
http.begin(client, "https://givera.qzz.io/clock/s3/manifest.json");
// 必须校验：http.GET()==200 && Content-Type 含 json && 设备侧 JSON 字段合法
```

ESP-IDF 用 `esp_http_client_config_t.crt_bundle_attach = esp_crt_bundle_attach`（内置 bundle，最省事），
或 `cert_pem = GLOBALSIGN_ECC_ROOT_R4_PEM`。**永远不要 `esp_tls_conn` 跳过校验**，否则 OTA 可被劫持。

### 6.3 证书过期监控（问题 8 的一半）

- 任何一端过期 = 全部设备无法 OTA。监控三层：
  1. **服务器侧**：`certbot renew --dry-run` 加 cron/定时；R2/Cloudflare 无需管证书（自动续）。
  2. **设备侧**：设备每次拉取前记录"连续失败 N 次"，连续失败就在屏幕提示"OTA 服务器不可达"——不要静默重试到天荒地老。
  3. **你这侧（兜底）**：`verify.ps1` 每小时/每天跑一次，检查**证书剩余天数 < 30** 就告警（脚本已实现），并且每天整包校验一次 manifest+SHA，异常发通知。
- 备用通道（问题 8）：
  - 备用域名 `ota2.qzz.io`（同桶再绑一个域名，设备端写"主域名失败→备用域名"两跳）；
  - 备用 HTTP+签名通道：HTTP 传输 + 强制校验 `sha256` + `sig`（签名保护完整性，HTTP 只损失机密性；固件本身不是秘密）。只有在 HTTPS 彻底不可用时才用。

---

## 7. Content-Length 还是 chunked / Range（问题 5）

- **必须走 `Content-Length`，禁止 chunked**：设备要按原始字节算 SHA-256、按 manifest 的 `size` 校验。R2/nginx 对磁盘对象都会给精确 Length；Cloudflare 边缘对 `.bin` 若开启压缩就会破坏长度 —— 所以 **对 `.bin` 必须关闭压缩**：
  - R2：对象默认不压缩（Cloudflare 只对特定类型做 Brotli，`.bin` 在默认压缩白名单之外；加了 Cache Rule 也不压缩）。
  - nginx：`gzip off; brotli off;`（本仓库 conf 已配）。
- **Range**：
  - R2 + 自定义域名：Cloudflare 支持 Range 请求，命中缓存时返回 206；`verify.ps1` 会实测 `bytes=0-255` 必须 206。
  - nginx：静态模块默认支持 Range，`Accept-Ranges: bytes` 自动加；`max_ranges` 不用改。
  - 设备端：`HTTPClient.addHeader("Range", "bytes=<已收字节>-")`，判断 `206` 后把响应 **append 到本地缓存文件**；`200` 则从头写。断点重试只在同一次升级、同一版本内做（换 build 必须从头）。
- 注意：部分 CDN 对 `Range` 会返回 200 全量，设备端要能识别并容错（收到 200 就丢弃已有进度从头写，不要拼接错位）。

---

## 8. 鉴权（问题 7）

**不加鉴权**，理由：
1. 只读静态文件，无数据写入口；设备 URL 会从固件里被提取，任何 token 都是伪安全。
2. 真正的安全边界是**签名**：设备刷写前验证 `sha256` + `sig`，攻击者即使拿到文件也换不掉内容。
3. 加 token 只会让"换设备/重刷固件"时全部失效，运维成本高。
4. 防滥用靠：R2 免费额度 + CF 缓存（不看源站）+ 必要时对 `/clock/` 做限速（但别影响设备）。若哪天被人刷流量，加一条 Rate Limiting 规则即可（设备请求频率极低，几乎不可能误伤）。

签名约定（本仓库 `sign-firmware.ps1`，**与固件端已确认，不再改动**）：
- 算法 **ECDSA P-256 + SHA-256**；签名对象是**固件 SHA-256 小写 hex 的 64 个 ASCII 字符**（不是固件原始字节）；签名编码 **DER**；base64 后放 `manifest.sig`。不使用 P1363 裸签名。
- 设备端固定流程（等价于 `mbedtls_pk_verify` 的一次签名验证，但注意是**两次 SHA-256**）：

```c
// 1) 固件字节 -> sha_hex（64 个小写 hex 字符）
esp_sha256(fw_bytes, fw_len, fw_digest);
bytes_to_hex_lower(fw_digest, sha_hex);            // 64 chars
// 2) 与 manifest.sha256 逐字符比较，必须完全一致
if (strcmp(sha_hex, manifest.sha256) != 0) reject();
// 3) 对 ASCII(sha_hex) 再做一次 SHA-256，得到 32 字节 digest
esp_sha256((const uint8_t*)sha_hex, 64, digest);   // 注意输入是 64 个 ASCII 字符
// 4) base64_decode(manifest.sig) -> DER 签名
// 5) 用内置公钥验签（公钥 = ota-public.pem 的 SPKI 内容）
mbedtls_pk_verify(pk, MBEDTLS_MD_SHA256, digest, 32, der, der_len);
// 6) 通过后才允许 Update.end() / 切换启动分区
```

- 公钥：把 `docs/ota/keys/ota-public.pem` 的 SPKI 内容嵌进 S3/C3 固件；`ota-public.raw.txt` 是 **65 字节**（`0x04 || X || Y`，未压缩 EC 点，给 `mbedtls_ecp_point_read_binary` 用的备用格式），不是 64 字节。
- 发布时 `sha256`/`sig` 必须基于**最终要上线的那份 firmware.bin**，脚本会自己算，不要手抄旧值。

---

## 9. 发布流程（你给什么 → 脚本做什么 → 返回什么）

| 你提供 | 脚本处理 | 返回给你 |
|---|---|---|
| `firmware.bin`、`build`、`version`、`notes`、`sig`（可选 `min_build`/`mandatory`） | 算 SHA-256、上传、设元数据、HEAD 校验长度/类型/无压缩、Range 校验、整包 SHA 复核、原子替换 manifest、保留旧版 | URL 清单 + 每项检查的 PASS/FAIL + 日志路径；失败自动回滚 |

---

## 10. 测试命令（问题 9）

```bash
B=https://givera.qzz.io/clock-staging     # 生产换成 .../clock

# 固件 HEAD
curl -sSI $B/s3/firmware/2026121201.bin
# 期望：HTTP/2 200 / content-length: <与 manifest.size 一致> / content-type: application/octet-stream /
#       cache-control: public, max-age=31536000, immutable / accept-ranges: bytes / 没有 content-encoding

# manifest：必须 no-store，且不是 HIT
curl -sSI $B/s3/manifest.json | grep -Ei 'HTTP/|cache-control|cf-cache-status|content-type'
curl -sS  $B/s3/manifest.json | python3 -m json.tool

# 整包下载 + SHA-256（与 manifest.sha256、本地源文件三方一致）
curl -sS -o fw.bin $B/s3/firmware/2026121201.bin
sha256sum fw.bin          # Windows: certutil -hashfile fw.bin SHA256

# Range
curl -sS -r 0-255 -o /dev/null -w '%{http_code} %{size_download}\n' \
  $B/s3/firmware/2026121201.bin    # 期望 206 256

# 不存在路径必须是 404 且不是 HTML（本站默认会回退 200 index.html，靠 middleware 兜底）
curl -sS -o /dev/null -w '%{http_code} %{content_type}\n' \
  $B/s3/firmware/0000000000.bin    # 期望 404 application/json

# 证书链
openssl s_client -connect givera.qzz.io:443 -servername givera.qzz.io -showcerts </dev/null 2>/dev/null | openssl x509 -noout -issuer -subject -dates
```

Windows 一条命令全测：`.\verify.ps1 -Env staging -Device s3`
（prod 换 `-Env prod`；只查域名 + 证书链 + 根 CA 用 `-CertOnly`）。

---

## 11. 规格（问题 10）

两台设备、每个固件 1–2.5MB、升级频率以"天/周"计：
- **Pages（当前）**：免费、不绑卡；单文件 25MiB、单站 2 万文件、每月 500 次构建，全部用不完；带宽不限（CDN 出）。
- **R2（可选升级）**：免费额度 10GB 存储 + 每月 100 万次 Class A + 1000 万次 Class B 操作，完全用不完。带宽不收费（对 CDN 输出）。
- **VPS**：1 核 1GB、1Mbps 都够；主要开销是首月装环境。带宽峰值 = 一次下载 2.5MB，几乎瞬发。
- **并发**：最多 2–3 个同时下载，不需要任何调优。真担心被刷，就加限速/限并发，设备侧本来就有超时重试。
- **保留**：最近 3 个 build ≈ 7.5MB（Pages 方案下仓库会多这 7.5MB，可以常年不清）。

---

## 12. 落地上线检查清单

- [ ] `givera.qzz.io` 有 IPv4 A 记录（现有网站已经有）；`verify.ps1` 的 DNS 检查通过
- [ ] 证书链完整、设备内置根与之匹配（§6，当前实测根 = `GlobalSign ECC Root CA - R4`）
- [ ] `.bin` 的 `Content-Length` 精确、无 `Content-Encoding`、`Accept-Ranges: bytes`
- [ ] manifest `cache-control: no-store`，`cf-cache-status` 不是 `HIT`
- [ ] `bytes=0-255` 返回 206
- [ ] 任意不存在路径返回真 404 且非 HTML（靠 `functions/_middleware.js` 的 `/clock*` 分支）
- [ ] 若以后改用独立域名：WAF/BFM Skip 规则命中 `/clock/*`（当前站未开 BFM，设备 UA 不被挑战）
- [ ] 固件 `sha256` 三方一致（本地/线上/manifest）
- [ ] `sig` 非空，设备端验签通过
- [ ] 发布脚本 dry-run + staging 通过后再 prod
- [ ] 旧 build 仍可下载（抽查倒数第 2 个）
- [ ] 证书监控/OTA 成功率监控已挂

---

## 13. 常见坑

1. **403 + 五秒盾/挑战页**：BFM 经典版跳不过，只能关或升级（§4.3）。设备收到 HTML 403 会当成"HTTP 协议错误"。
2. **manifest 被 CDN 缓存住**：设备永远看到旧 build。必须 `no-store`，且确认 `cf-cache-status` 不是 HIT。
3. **`.bin` 被 gzip**：SHA 对不上、Length 不对。必须关压缩，且看 `content-encoding` 头。
4. **错误页返回 200 HTML**：设备把网页当固件刷 → 变砖风险。必须 404 + JSON。**Pages 方案默认就会这样**（本站对任意未知路径返回 200 index.html），所以 `functions/_middleware.js` 里那段 `/clock*` 兜底不能删。
5. **证书只给了站点的叶证书**：设备报 `x509 verify failed`。要内置**根**，服务器下发中间证书；ESP32 的 `setCACert` 只放根即可。
6. **用 r2.dev 域名上线**：限速且非生产；一定绑自定义域名。
7. **固件 URL 复用**：设备/CDN 缓存旧字节 → 永远升不上去。build 号进路径，永不覆盖。
8. **s3/c3 manifest 共用路径**：S3 替 C3 转发固件时也要能 GET C3 的文件——路径按设备分目录即可，**不要**做"只有 C3 能下"的限制（你的需求里已写明）。
9. **Pages 单文件 25MiB**：固件超过 25MiB（比如带文件系统的合并镜像）会被静默截断/构建失败，发布脚本会直接拒绝；需要更大文件时改用 R2。
10. **`_headers` 里路径中间的 `*` 不可靠**（2026-12-12 实测 `/clock/*/firmware/*` 不生效）：写成 `/clock/s3/firmware/*` 这种「确定前缀 + 末尾通配」的明确规则，别指望一个 `*` 同时吃掉设备和文件名两段。
11. **middleware 里拿不到 `content-length`**（实测恒为 `-1`）：判断"是不是回退的 index.html"不能看长度、也不能看 `content-type`（`_headers` 会强行改写），只能读响应流前 64 字节嗅探。见 `functions/_middleware.js` 的 `/clock*` 分支。
12. **404 探针用固定文件名会被 CDN 缓存污染**：一旦某个 URL 被缓存成 200 HTML（哪怕后来代码修好了），同一个 URL 永远返回 200。`verify.ps1` 已改用随机文件名；线上清理旧缓存只能靠换 URL 或 CF 后台 Purge。
13. **编辑 `.ps1` 会丢 UTF-8 BOM 导致脚本直接语法报错**（2026-12-12 实测）：这些脚本必须带 BOM 存盘，否则 Windows PowerShell 5.1 按 ANSI 读中文 → 乱码 + `Unexpected token`。用编辑器/工具改完务必确认 `Get-ChildItem docs\ota\*.ps1` 全部 `BOM=True`，或跑一遍 `powershell -File` 自检。
14. **`param()` 默认值里 `$PSScriptRoot` 可能是空串**（PS 5.1 用 `-File` 调用时实测）：`[string]$KeyDir = (Join-Path $PSScriptRoot 'keys')` 会直接抛 `Cannot bind argument to parameter 'Path'`。`sign-firmware.ps1` 已改成 param 之后再算目录。
15. **已经上过线的固件 URL 删不掉**（2026-12-12 实测）：`.bin` 带 `immutable` 一年缓存，你 `git rm` + 部署成功后，边缘节点照样 `cf-cache-status: HIT` 返回旧字节（`Age` 还在涨）。所以**生产路径上不要放探测文件**；真要清理只能 Cloudflare 后台 Purge。这也说明「旧 build 永远可下载」是天然成立的，下线坏版本要改 manifest。
