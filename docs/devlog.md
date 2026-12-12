# 开发日志 / Devlog

> 规则：**每次动手都往最上面加一条**（新的在最前），写清「时间 · 做了什么 · 为什么 · 结果 · 下一步」。
> 以后要回头找「当时为什么这么改」，看这里。

---

---

## 2026-12-12 20:5x · 第二十一轮：服务器侧验收嵌入式发布的 S3/C3 正式固件（只验不发）

**背景**：嵌入式侧已通过 `publish-pages.ps1` 自行发布并推送到 `ChineseGiagia` 仓库（s3 build `2026121203` / c3 build `2026121202`，prod + staging 都有），要求我 **git pull 后只做服务器侧确认**，禁止重复发布/覆盖同名 build。

**做了什么**
1. `git pull`：拉到 `f142c8f…0c57eb0` 共 6 个发布提交（staging→prod 顺序正确），确认没有同名 build 被覆盖。
2. **本地四份 manifest 全量校验**（prod/staging × s3/c3）：`device`、`schema=1`、`size` 与 `.bin` 实际字节数一致、`sha256` 实算一致、`url` 指向本环境本设备本 build；用 `docs/ota/keys/ota-public.pem` 按 Mode A 对 `ASCII(lowercase_hex(sha256))` 逐份 `openssl dgst -verify` → 4/4 `Verified OK`。manifest 均为 UTF-8 无 BOM、以 `{` 开头、LF 结尾（固件解析安全）。
3. **构建状态**：HEAD `0c57eb0` 的 GitHub check-run `completed / success`（Pages 已部署完）。
4. **线上验收**：`verify.ps1 -Env prod` 两台各 **8/8** 通过——IPv4 A 记录、TLS 链（GlobalSign ECC Root CA - R4，剩 64 天）、manifest `200 + application/json + no-store`、字段、固件 HEAD、`Range → 206`、整包 SHA、未知 build `404`。
5. **手工核对关键头**：prod 固件 `Content-Length` = 2456752 / 1326592（与 manifest 完全相等）、`application/octet-stream`、`Accept-Ranges: bytes`、`immutable`、**无 `Content-Encoding`**；`Range: bytes=0-255` → `206` + `Content-Range: bytes 0-255/2456752` + 实际收到 256 字节；线上 manifest 字节与小写 sha 均与仓库一致；staging 两设备 manifest/固件均 `200`。
6. 除验证外**未做任何发布动作**（没跑 publish、没改 build、没删文件）。

**结论**：服务器侧交付合格，可交给真机刷写验证。

**下一步**：等真机 OTA 结果（含 A/B 回滚、Range 断点续传、ESP-NOW 转发 C3）。

---

## 2026-12-12 18:2x · 第二十轮：给固件 AI 的交接物固定成「唯一一个文件」

**背景**：用户要求「发给固件 AI 的东西固定在一个文件里、固定位置固定名字」，并且每次改动后要能直接给出地址；不想每轮到处找文件。

**做了什么**
1. 把 `docs/ota/handoff-firmware.md` 升级为 **CONTRACT-1.2 唯一交接文件**：顶部加「固定入口」横幅（本地路径 / GitHub 网页 / raw 直链三选一），全文自包含（不再依赖 `certs/` 等旁文件）。
2. 新增 §11 变更记录表（v1.0→v1.2）、§12 固件 AI 回执模板；§7 内嵌根证书 PEM（`GlobalSign ECC Root CA - R4`，与 `certs/` 副本一致）。
3. `manifest.schema.json` 的 `title` 改成 CONTRACT-1.2；`docs/ota/README.md` 交接行改为「1.2 + 发 raw 链接即可」。
4. 提交推送；用 `curl` 验证 raw 链接返回的确实是 v1.2 内容（200 + 标题命中）。

**为什么**：其它 AI 只需要一个**永远不变**的 URL；版本号在文件内部演进，链接和文件名都不变，用户不必每次重新找/发文件。

**下一步**：把 `https://raw.githubusercontent.com/ChineseGiagia/ChineseGiagia/main/docs/ota/handoff-firmware.md` 直接发给固件 AI。

---

## 2026-12-12 18:1x · 第十九轮：签名契约定稿 Mode A + 真签名测试向量 + 生产 .bin 探测

**背景**：固件 AI 回报说「CONTRACT-1.1 的 sig 定义和 `sign-firmware.ps1` 冲突」，要求 A（签 64 字符 ASCII hex）或 B（签 manifest payload），在确认前他不动手。查仓库 git 历史：`handoff-firmware.md` §3 **从加进来到现在一直是 A**（`git log -p` 里没有任何 payload 文本），所以是他的旧信息/误传，不是我们的文档漂移。

**做了什么**
1. **契约钉死**：`handoff §3` 开头加「定稿声明：只有 Mode A，Mode B 不存在」，避免再被误读；`manifest.schema.json` 的 `sig` 字段补 description（`base64(DER(ECDSA-P256-SHA256 over ASCII(lowercase_hex(SHA256(firmware)))))`），`$id` 顺手从 `ota.qzz.io` 改成 `givera.qzz.io`。
2. **真签名测试向量**：用真私钥给 staging 假固件签了真名，发成 build `2026120102`（`0.0.1-vectortest`，notes 写明 do not flash）。契约新增 §3.1，给出 URL / size / sha256 / sig / openssl 复核命令，固件 AI 可直接对验签器。
3. **端到端自查**：从线上 `clock-staging` 下载 `.bin` → 算 sha256 → 与 manifest 比对 → 用 `openssl dgst -verify` 验 sig → `Verified OK`；篡改 hex 首字符 → `Verification failure`。`verify.ps1 -Env staging -Device s3` 8/8 通过。
4. **TLS 1.2 确认**（固件 AI 要求）：`openssl s_client -tls1_2` 握手成功（`ECDHE-ECDSA-CHACHA20-POLY1305`，verify 0），curl `--tlsv1.2 --tls-max 1.2` 也通 → Cloudflare 同时接受 1.2/1.3，没强制 1.3。
5. **生产路径 .bin 探测**：临时把 `public/clock/s3/firmware/2026120102.bin` 推上去（**不写 prod manifest**，设备看不到就不会升级），实测：`200` / `Content-Length: 65536` / `octet-stream` / **无 `Content-Encoding`** / `Accept-Ranges: bytes`；`Range: bytes=0-255` → `206` + `Content-Range: bytes 0-255/65536` + `Content-Length: 256`；不存在的 build → `404` + `{"ok":false,"error":"not_found"}`。测完已 `git rm` 删除。
6. **删文件 ≠ 下线**：git 删除并部署成功后，该 URL 仍然 `200`（`cf-cache-status: HIT`、`Age` 79→80 增长）——`immutable` 一年缓存把字节留在边缘。所以生产路径不能放探测文件；要清只能后台 Purge。顺带确认了「旧 build 永远可下载」这一点是天然成立的，下线坏版本应该改 manifest 而不是删文件（已写进 README §13.15 / handoff §4）。

**这一轮又踩到两个 PowerShell 坑（已写进 README §13 第 13/14 条）**
1. **编辑 `.ps1` 会丢 UTF-8 BOM**：PS 5.1 按 ANSI 读中文 → 乱码 + `Unexpected token '}'`。`sign-firmware.ps1` 改完必须补回 BOM（其余三个脚本原本都带 BOM）。
2. **`param()` 默认值里的 `$PSScriptRoot` 为空**（PS 5.1 `-File` 调用实测）→ `Join-Path $PSScriptRoot 'keys'` 直接抛错。已改成 param 之后再解析脚本目录。

**提交**：`b0ba629`（staging 真签名向量）→ `949a9e9`（生产 .bin 探测，随后删除）→ 本轮文档（README §13 / handoff §3.1 / schema / sign-firmware 修复）。

**下一步**：把这些发回固件 AI（A 已定稿 + 测试向量 + TLS/HTTP 实测），他写验签代码；真固件到手后 `publish-pages.ps1 -Env prod` 发生产并跑 `verify.ps1 -Env prod`。



**做了什么**：生成两个假固件（s3 64KiB / build 2026120100、c3 40KiB / build 2026120101，签名填 `TEST-ONLY-NOT-A-REAL-SIGNATURE`，notes 写明"禁止上线"），用 `publish-pages.ps1 -Env staging` 各发一次，然后跑 `verify.ps1 -Env staging` 八项。

**结果**：c3 8/8 全过 ✅（DNS/TLS/manifest json+no-store/字段/HEAD 长度/Range 206/整包 SHA/404 JSON）。s3 7/8——最后一项 404 探针因为这**个固定 URL 之前被缓存成 200**（见下），换成随机文件名后通过。

**这一轮暴露并修掉的 4 个真问题（都写进 README §13 了）**
1. **manifest 缺失时返回 200 HTML**：`_headers` 把 `content-type` 改成了 `application/json`，中间件的 `text/html` 判断失效。→ 改成**直接读响应流前 64 字节嗅探** `<html>`；实测 middleware 里 `content-length` 恒为 `-1`，长度判断也不可用。
2. **`_headers` 路径中间的 `*` 不生效**：`/clock/*/firmware/*` 实测没套上（固件响应头没变），改成 `/clock/s3/firmware/*`、`/clock/c3/firmware/*`、staging 同理共 8 条明确规则，固件响应立刻变成 `octet-stream + immutable + 正确 Content-Length`。
3. **`verify.ps1` 的 `Curl` 函数名撞了 PowerShell 内置别名**（`curl` = `Invoke-WebRequest`，别名优先级高于函数）→ 报"Object[] 转 Uri 失败"。函数改名为 `DoCurl`。
4. **`publish-pages.ps1` 成功也 exit 1**：`git push` 把进度写 stderr，在 `$ErrorActionPreference='Stop'` 下被当致命错误。→ git 调用加 `2>&1` 并临时 `EAP='Continue'`；顺带修了 `-NoPush` 分支和 `.tmp/` 忽略。

**其他事实**：GitHub 的 `github.com` 域名一度被解析到假 IP（`20.247.166.64`）导致 `git push` 全部超时，等解析恢复正常（`20.205.243.166`）后重推成功；这期间 `api.github.com` 一直正常。

**提交**：`1e47751`（Pages 基础设施）→ `a1c7687`（嗅探+_headers 明确规则+脚本 exit 修复）→ `82fc332`（诊断头）→ `fdc6f8a`（去诊断头）→ 本轮再加假固件与验证修复。

**下一步**：把 staging 结果发给用户；等他给真固件（`s3/firmware.bin`、`c3/firmware.bin` + build/version/notes + `sign-firmware.ps1` 的签名）就能发 prod。

## 2026-12-12 17:3x · 第十七轮：OTA 换免费方案 —— 改用现有 Cloudflare Pages（不绑卡、不建桶）

**背景**：用户明确说 R2 要绑银行卡做不到，要免费且简单的方案；固件只有 2.4MB / 1.1MB，不需要对象存储。

**先查清楚的事实（都是实测）**
1. 本站在 Cloudflare Pages 上，真实静态资源响应头没问题：`/logo.jpg` → `Content-Length: 27590` + `Accept-Ranges: bytes` + `Cache-Control`，所以 Pages 能给设备需要的精确长度和 Range。
2. **但是**：本站对任意不存在的路径（连 `/deep/random/nope.bin` 都）返回 **200 + index.html**，这就是 `_redirects` 之外的回退行为 —— 设备若拿 HTML 当固件会 SHA 失败，且分不清"丢包/不存在"。必须由代码兜底成 404。
3. `givera.qzz.io` 证书链实测（`verify.ps1 -CertOnly`）：TLS 1.3，剩 64 天，根 = `GlobalSign ECC Root CA - R4` —— 与仓库里已导出的根证书一致，**不用再申请证书**。
4. 仓库里原本没有 `public/_redirects`、`public/_headers`、`public/404.html`，也没有 `functions/[[path]].js`；Pages 的 `_redirects` 对 404 状态码支持不确定，所以兜底选择写 middleware 而不是 redirects。

**做了什么（改动）**
| 文件 | 改动 |
| --- | --- |
| `public/_headers`（新增） | manifest → `no-store` + `application/json; charset=utf-8`；固件 → `max-age=31536000, immutable` + `application/octet-stream`；覆盖 `/clock/*` 与 `/clock-staging/*` 两套路径 |
| `functions/_middleware.js` | 新增 `/clock*` 分支：`next()` 拿到 200 且 `content-type` 是 `text/html` 时改返回 **404 JSON**；真实文件原样放行（不包 `new Response`，避免影响 Content-Length/Range） |
| `docs/ota/publish-pages.ps1`（新增） | 校验固件（空文件/超 25MiB 拒绝）→ SHA-256 → 严格按契约字段顺序手写 manifest 并自检 → 备份旧 manifest 到 `docs/ota/backups/<env>/<device>/` → 拷进 `public/` → 只留最近 `keepBuilds` 个 build → `git commit` + `git push`；支持 `-DryRun` / `-NoPush` |
| `docs/ota/ota.config.json` | 改 `backend: "pages"`；`environments.staging/prod` 换成 `givera.qzz.io` + `basePath`（`/clock-staging`、`/clock`）；R2 配置降级为 `r2` 可选块 |
| `docs/ota/verify.ps1` | 支持 `basePath`（从 config 读），不再把 `/clock/` 写死；打印的地址也带上 basePath |
| `docs/ota/README.md` | §0 结论表改成 Pages 免费方案；§1 URL 换成 `givera.qzz.io/clock/...`；§2 选型表重写（Pages ✅ 采用 / R2 🟡 可选升级）；新增 §4「部署 A：Pages 三步发布」；原 R2 章节降为 §4b；§6 证书实测结果更新；§10 测试命令改成 `$B` 变量 + `/clock-staging`；§12 清单、§13 常见坑补 Pages 专属两条 |
| `docs/ota/handoff-firmware.md` | 升 **CONTRACT-1.1**：基址改 `https://givera.qzz.io`，预发 `/clock-staging/`；角色表改为"人不用再动 Cloudflare"；证书/验签/字段**完全不变**（设备只改一个常量） |

**验证**（本机，已通过）
- `publish-pages.ps1` 语法解析 OK；`-DryRun` 用 64KB 假固件跑通，生成的 manifest 字段顺序/格式与契约模板逐字节一致（2 空格缩进、11 字段、`mandatory` 布尔）。
- `_middleware.js` 过 `node --check`。
- `verify.ps1 -Env staging -CertOnly`：DNS PASS（104.21.46.130 / 172.67.139.8）+ TLS 链 PASS（根 R4，剩 64 天）。

**下一步**：推送后用假固件（build 2026120100，小于现固件 build，设备不会误升）发一次 staging，跑 `verify.ps1 -Env staging` 7 项，确认 Pages 下 404/Content-Length/Range/no-store 全部符合预期。

**给固件 AI 的变更**：基址 `https://ota.qzz.io` → `https://givera.qzz.io`（路径 `/clock/...` 不变），其余契约不动。

## 2026-12-12 17:2x · 第十六轮：明确「双 AI 分工」，把固件端契约抽成 handoff 文档

**背景**：用户说明这个项目由两个 AI 协作——**我负责网页/服务器侧**，另一个 AI 负责 **S3/C3 嵌入式固件**；他要求我以后每条消息都分清「对人说的」和「对固件 AI 说的」。

**做了什么**
1. 新增 [docs/ota/handoff-firmware.md](ota/handoff-firmware.md)（**CONTRACT-1**，固件端唯一契约）：角色边界、URL 永久性、11 字段 manifest 表格、**两次 SHA-256 的验签权威定义**、公钥 PEM + 指纹（`5f22adb0…6a11`）、服务器 HTTP 行为保证、固件必须容忍的 7 种异常、S3/C3 分工建议、证书与根 CA、固件端 6 项验收清单、改契约流程。
2. 新增 [docs/ota/manifest.schema.json](ota/manifest.schema.json)：draft-07，`additionalProperties:false`，固件端/CI 都能拿它校验 manifest。
3. `docs/ota/README.md` 顶部加"固件端只需读那份契约"的指引。

**规则（以后照此执行）**
- 回复固定三段：`【给你（人）】`需要你操作/拍板的事；`【给固件 AI】`可整段粘贴的技术契约/变更；`【我这边】`我改了什么文件。
- 契约改动必须升版本号（CONTRACT-2…）并在两边同时公告；服务器保证旧 build 至少可下载 3 个。
- **我不写固件代码**（那是另一个 AI 的活），只维护服务器侧与契约；固件要改服务器行为，走用户转达。

**下一步**：等 R2 桶 + 域名就绪，发布 staging 并跑 `verify.ps1`。

---

## 2026-12-12 16:5x · 第十五轮：只读 OTA 静态文件服务器（方案 + 脚本 + 实测）

**用户需求**：S3（16MB Flash，当前固件 2,439,305 字节）与 C3（4MB，1,147,938 字节）两台 ESP32 设备，自己用 HTTPS GET 来拉 `manifest.json` 和固件；服务器**只读、不鉴权、不主动下发**；URL 永久、manifest 原子替换、至少留 3 个旧 build；要 Range、准确 Content-Length、可被 ESP32 验证的证书链、WAF 例外；要能直接跑的发布脚本。C3 的固件路径**必须允许 S3 也 GET**（S3 可能通过 ESP-NOW 转发给 C3）。

**产出（新增 `docs/ota/`，全部是新增文件，没动现有站点代码）**
| 文件 | 作用 |
| --- | --- |
| `README.md` | 13 节完整方案：选型对比、对象布局、manifest 字段、R2 建桶/域名/Cache Rule/WAF Skip、发布与回滚、nginx 备选、证书与根 CA、Content-Length/Range、鉴权边界、staging/prod 验收命令、规格估算、上线清单、常见坑 |
| `nginx/ota.conf` + `nginx/publish-ota.sh` | VPS 备选：gzip/brotli 关闭、`.bin` immutable、manifest no-store、404 不返回 HTML、Range、按设备分日志；发布脚本 cp→mv 原子 + sha256 + 保留旧版 + `--rollback` / `--dry-run` |
| `sign-firmware.ps1` | ECDSA P-256 离线签名：私钥只在本机 `docs/ota/keys/ota-private.json`（已 gitignore），导出 SPKI 公钥给设备做验签；输出 DER 或 P1363 两种 base64 |
| `publish.ps1` | Windows 侧发布：先传固件并核对 size/sha256、再原子换 manifest、备份到 `.ota/backup/`、`-DryRun`、失败自动回滚 |
| `verify.ps1` | 验收：A 记录、TLS 链 + 根 CA、manifest 字段/缓存头、Content-Length、Range、HEAD/GET、「404 不能是 200/HTML」；`-CertOnly` 只查域名 + 证书 |
| `certs/globalsign-ecc-root-r4.pem` | 从本机实测证书链末端导出的根证书（713 字节），不是网上抄的 |

**选型结论**：用 **Cloudflare R2 + 自定义域名 `ota.qzz.io`**。Pages 不适合（Free 计划 `_headers` 只对静态资源生效、Pages Functions 受 Worker CPU/BLOB 上限 25MB 约束、无法细控 Range/404）；VPS 最稳但要自己扛证书和防打；虚拟主机没有原子替换和响应头控制。R2 免费额度（10GB 存储 / 100 万 ClassA / 1000 万 ClassB）对两台设备绰绰有余。

**踩坑记录（Windows PowerShell 5.1，下次直接抄）**
1. **UTF-8 无 BOM 的 `.ps1` 会被 5.1 按 GBK 读**，中文串被拆坏，报「字符串缺少终止符」等假语法错。本机 `pwsh` 工具跑的其实就是 5.1。规则：**写完/改完 .ps1 必须补 BOM**；`edit` 工具会重写文件并丢掉 BOM，每次编辑后都要补。
2. .NET Framework 没有 `ExportPkcs8PrivateKey` / `ExportSubjectPublicKeyInfo` / `DSASignatureFormat`，签名脚本得手写 ASN.1（长度字段、SPKI 手动拼 OID 1.2.840.10045.2.1 / 1.2.840.10045.3.1.7 + BITSTRING）。
3. `ECPoint` 是 **struct**：`$p.Q.X = ...` 改的是副本，必须建局部 `$pt` 再 `$p.Q = $pt`，否则 `ImportParameters` 报 Q.X/Q.Y 缺失。
4. DER 长度算错过一次（多 1 字节），导致签名尾部多余字节；解析 DER 时用 `[ref]` 传索引会触发 `Byte[] → Int32` 转换错误，改成完全内联解析。
5. 5.1 下 `& curl.exe 2>$null` 在 `$ErrorActionPreference=Stop` 时会把 native stderr 变成终止错误；curl 封装必须临时设 `Continue` 并在 finally 还原，再按 `$LASTEXITCODE` 判断。
6. 域名不存在时 `curl` 退出码是 6，脚本要给人话（「域名解析 / TLS / 网络问题」），不要裸崩溃。

**实测**：用 2,439,305 字节的假固件跑签名矩阵——DER 正常验签 / 改签名 / 改固件 / P1363 四种情况全部符合预期；`verify.ps1 -CertOnly` 在 `ota.qzz.io` 未解析时 2 个 FAIL + exit 1，`publish.ps1 -DryRun` 同样优雅失败 exit 1；三个脚本 `Parser::ParseFile` 全过。

**下一步**：等用户配好 R2 桶、自定义域名、WAF Skip 规则和 GitHub Secrets（`R2_*` / `OTA_SIGN_*`），按 README §8 先发 staging 再用 `verify.ps1 -Env prod` 验收。

**补记（17:1x，固件端确认签名约定，已按此定稿）**
- 签名对象**固定**为「固件 SHA-256 小写 hex 的 64 个 ASCII 字符」，DER 编码后 base64；不使用 P1363。设备端注意是**两次 SHA-256**：固件字节 → `sha_hex`；再对 `sha_hex` 的 64 个 ASCII 字符做 SHA-256 得到 32 字节 digest，才交给 `mbedtls_pk_verify(pk, MBEDTLS_MD_SHA256, digest, 32, der, len)`。README §8 已补 C 伪代码 6 步。
- 已生成**正式签名密钥**（`docs/ota/keys/`，私钥 gitignore、必须离线备份）：公钥 SPKI DER **91 字节**，公钥指纹（SPKI 的 SHA-256）`5f22adb0b46558be7a233e34ce98666b15a33d4359c5571c0adb275a31536a11`；用 2,439,305 字节样本做过 sign→verify 自测（通过）。固件端嵌入 `ota-public.pem` 全文即可。
- 修正 `sign-firmware.ps1` 注释错误：`ota-public.raw.txt` 实际是 **65 字节**（`0x04 || X || Y`，未压缩 EC 点），不是 64 字节。
- 新增 `-OverwriteKeys` 覆盖保护：`keys/ota-private.json` 已存在时 `-NewKey` 会拒绝，避免手滑换密钥导致所有设备验签失败（换密钥 = 必须给两台设备都重刷公钥）。

---

## 2026-12-12 00:5x · 第十四轮：图全打不开的真正原因——D1 的 BLOB 读出来是「数字数组」

**用户反馈**（原话要点）
1. 点了「为旧图补缩略图」，关掉刷新后按钮还在，**完全没变化**。
2. 「原图」按钮**找不到**。
3. 任何照片都**下载不了**；点图片进空白界面，右键也没反应。

**排查过程（按顺序，记下来避免以后重走）**
1. 先通读服务端：`files.js` 的 variant/src 校验、`listFiles` 的 thumb_id/preview_id 子查询、删除级联、`readFile` 回落逻辑——用本地 sqlite3 建表跑了一遍，**都对**。所以不是 SQL 的问题。
2. 怀疑「衍生图 POST 静默失败」：`makeDerivatives()` 里 `try { await fetch(...) } catch {}`，而 fetch 对 4xx/5xx **不抛错**，失败被完全吞掉。先给 UI 加上失败原因回显（v13）。
3. 加 `/api/health?k=gv7x2p` 自检端点，直接把服务端状态暴露出来。
4. **探针结果**：`counts {orig:1, thumb:0, preview:0}`；抽样文件 `dataSqlType:"blob"`、`head:"FFD8FFE0"`（真 JPEG）、但 `dataType:"[object Array] ctor=Array"`。

**根因**：Cloudflare D1 读 BLOB 列时，返回的**不是 ArrayBuffer，而是一个数字数组**（`[137,80,78,71,…]`）。`new Response(数字数组)` 不会报错，它会把数组 `String()` 成 `"137,80,78,71,…"` 当文本返回。于是：
- 图片响应体是文本 → 浏览器解不出图 → **空白页 / 右键无图可存 / 下载不了**；
- `backfillThumbs()` 拿到的 blob（文本）`createImageBitmap` 失败 → `makeSmall` 返回 null → 静默跳过 → **按钮永远还在**；
- 「原图」按钮是老图才显示的逻辑，因为老图从没成功变成缩略图，用户看到的其实都是坏图。

**修复**
- `functions/_lib/files.js`：新增 `toBytes(v)`，把 `ArrayBuffer / TypedArray / 数字数组` 统一转成 `Uint8Array`；`materialize()` 的 d1 分支 `buf: toBytes(row.data)`，`saveFile()` 入参也先归一。
- `functions/api/components/[id]/files/[fileId].js`：**缓存按实际返回的那一档算**——请求 `?v=thumb` 但还没生成缩略图、回落到原图时返回 `no-store`，否则补好缩略图后浏览器会一直用旧缓存。（另外前端 URL 加 `&c=2` 一次性破掉已经缓存的坏图。）
- `functions/api/health.js`：保留为长期自检端点，新增图片 BLOB 类型/文件头探测。

**结果**：部署后 health 的 `readTest.bufType` 从 `[object Array]` 变成 `[object Uint8Array]`；`head` 仍是合法 JPEG 头。用户侧需**强制刷新一次**（Ctrl+F5 / 手机无痕）再点「为旧图补缩略图」。

**这里有个待确认**：线上库里 `components=1`、`component_files=1`、`items=1`，但用户说「40~50 张图」。可能是他在别的页面/别的环境看，或者数据在另一个部署。已经问用户。

**下一步**：让用户确认后，再跑一次补缩略图；考虑加「上传时若衍生图失败就整体判失败」的兜底。

---

## 2026-12-12 00:5x · 第十三轮：图片三档（原图/预览/缩略图）+ 附件面板改正方形网格

**用户反馈**（原话要点）
1. 图片点开很慢，**甚至加载不出来**（40~50 张图，开了加速器也一样）。
2. 缩略图**再放大一倍**。
3. 附件面板是一列横条，想要**正方形/近正方形的网格**，图大又省空间。

**根因**：列表和「点开」以前都直接拉原图（每张最多 900KB）。附件多时等于几十个 900KB 请求同时排队；手机网络下会长时间转圈。真正要治的是「字节数」，不是尺寸。

**改法：一张图存三份（DB 里三行，`variant` 区分）**

| variant | 尺寸 | 大小目标 | 用在哪 |
|---|---|---|---|
| `orig` | ≤1400px | ≤900KB | 「原图」按钮，要看细节时 |
| `preview` | ≤1100px | ≤320KB | **点开大图默认走这个**（快 3~5 倍） |
| `thumb` | ≤420px | ≤60KB | 列表 / 网格（40 张合计 ~2MB，还能懒加载） |

- `functions/_lib/files.js`
  - 表新增 `variant TEXT DEFAULT 'orig'`、`src_id TEXT`（老库自动 ALTER 补列，列名进同一个循环）。
  - `saveFile(env, cid, buf, name, mime, { variant, srcId })`：三档都写同一张表，衍生图跟着原图（`src_id` 指向 orig 行）。
  - `listFiles()`：只列 `variant='orig'`，用子查询带出 `thumb_id` / `preview_id`。
  - `readFile(..., { variant })`：要 thumb/preview 时找对应的衍生行；**不存在就回落到请求的这一行**（老图不报错）。
  - `deleteFile()`：删原图时连它的 thumb/preview 一起删（DB 行 + R2 对象 / GitHub 资产）。
- `api/components/:id/files/[fileId].js`：支持 `?v=thumb|preview`；衍生图 `Cache-Control: private, max-age=604800`（内容不变，回看不重下），原图仍 3600。
- `api/components/:id/files.js`：POST 接受 `variant` + `src`，校验 src 必须是同一元器件的 orig 行、衍生图只能是图片。
- `api/components/index.js`：`file_count`、`cover_id` 只算 orig（不然数量翻三倍、封面可能取到缩略图）。
- `api/components-export.js`：备份只导 orig，避免恢复时重复。

**前端（`public/admin/inventory.html`，v12）**
- 附件面板改成 **2 列正方形网格**（`aspect-ratio:1`，图 `object-fit:cover`）。手机上每格约 160px、桌面约 240px，比原来的 112 横条大一倍多，且更省纵向空间。
- 每格：图本身 = 打开预览图；左上「原图」小胶囊 = 打开未缩放原图；右下角文件名+大小；右上「✕」删除。
- 上传图片时，用同一份压缩结果在浏览器里再生成 thumb / preview 并自动补传（失败不影响原图，列表会回落显示原图）。
- **旧图补缩略图**：面板底部出现「⚡ 为 N 张旧图补缩略图」，一键把已有的图下载 → 缩 → 补传（一次性）。
- 卡片封面 96 → 112（手机 92），并用 `?v=thumb` 加载。

**兼容性**：老图片没有衍生图时，`?v=thumb` / `?v=preview` 自动回落到原图——功能不坏，只是那几张还是慢，点一次「补缩略图」即可。

**验证**：5 个服务端文件 + 内联脚本 `node --check` 全部通过；提交 `bc196b8` 推送后，Cloudflare Pages check-run **completed / success**（`2026-12-11T16:22:35Z`）。页面 v12。

---


**用户反馈**：附件功能能用（大文件也能传），但**卡片上的封面缩略图和附件面板里的图都太小**，看不清、像加载不出来；要求放大到原来的几倍。

**改了什么**（只动 `public/admin/inventory.html`）

1. 卡片封面 `.thumb`：**58×58 → 96×96**（手机 ≤420px 断点 78×78），圆角 12，`cursor:zoom-in`。
2. 附件面板 `.file-thumb`：**46×46 → 112×112**（手机 92×92），图标字号 20→40；`.file-row` 允许换行（`flex-wrap`），`.file-meta` 改成 `flex:1 1 130px`，窄屏时「打开/删除」自动换到下一行，不会挤爆。
3. **点图看原图**：卡片封面加 `data-src`，点击 `window.open` 新标签打开原图；附件面板里的图片同样可点开原图（PDF 仍用「打开」）。
4. 图片加 `loading="lazy"` + `decoding="async"`，附件多的面板先渲染布局、图片进入视口才加载。
5. 弹窗里「已选附件」的小图标 38 → 56。
6. 版本号 → **v11 · 2026-12-12**。

**为什么只改 CSS/交互**：缩略图现在直接加载原图（上传时已压缩到 <900KB），放大显示不会增加请求量；真正拖慢大列表的是「一次性加载所有原图」，先加 lazy 缓解，若以后还慢再加「上传时另存一张小图」的方案。

**验证**：页面内联脚本 `node --check` 通过；提交 `e6ad7c1` 构建成功（v11 上线）。

---

## 2026-12-12 00:2x · 第十一轮：添加弹窗可直接选图片/文件 + 附件上限提到 60MB（GitHub 大文件档）

**用户要求**（原话要点）
1. 「添加元器件」弹窗里也要能选图片/技术文件，别只能建完再点卡片；**两处都要**。
2. 1.8MB 太小；按文档里那条「GitHub 能到 60MB」的方案放大。

**存储分档（新增第三档）**

| 大小 | 存放 | 上限 | 隐私 |
|---|---|---|---|
| ≤1.8MB | D1 BLOB | 1.8MB | 私有 |
| 配了 R2 `BUCKET` | R2 | 50MB | 私有 |
| 没 R2、配了 `GH_TOKEN` | GitHub Release 资产（自动建 `component-files` 发布） | **60MB** | ⚠ 仓库公开，原始资产链接外人可下 |

判断顺序写在 `functions/_lib/files.js` 的 `saveFile()`：小文件永远先试私有 D1，超过 1.8MB 且没 R2 才落到 GitHub。

**改了什么**

1. `functions/_lib/files.js`（重写）
   - 新增 `MAX_GITHUB_BYTES = 60MB`、`ghReady(env)`、`ghHeaders()`、`ghEnsureRelease()`（先 GET `releases/tags/component-files`，404 就 POST 建发布）、`ghUploadAsset()`（POST `uploads.github.com/.../releases/:id/assets?name=c<compId>-<fileId><ext>`，资产名用 ASCII 避免中文 URL 坑）、`ghDeleteAsset()`。
   - `limitFor()` 返回 `{ mode: d1|r2|github, hasR2, hasGitHub, maxBytes, maxMB, privateMB }`，前端据此显示提示。
   - `ensureFileSchema()` 建表补 `url` / `asset_id` 两列，老库用 `ALTER TABLE ... ADD COLUMN` 逐个 try/catch 补齐。
   - `saveFile()` 分档落库；`readFile()` 对 github 档返回 `{ githubUrl }`；`deleteFile()` / `deleteFilesOf()` 会顺带删 GitHub 资产。
2. `functions/api/components/[id]/files.js`：先看 `Content-Length` 超限就直接 413（不读内存），`saveFile` 抛错按 `e.status` 返回。
3. `functions/api/components/[id]/files/[fileId].js`：github 档由服务端 `fetch` 回源再流式转发（`new Response(up.body)`），保持「文件名 / 内联预览 / 鉴权」与私有文件一致，不直接 302 到 GitHub。
4. `public/admin/inventory.html`
   - 弹窗最下面新增「图片 / 技术文件（可选，可多选）」，选中后显示列表（可单个「移除」）。
   - `saveBtn`：保存元器件 → 拿 `d.id` → 逐个上传，`modalMsg` 显示「上传附件 2/3：xxx.pdf …」；某个失败时提示「元器件已保存，但…上传失败，可在卡片上补传」并保留弹窗。
   - `uploadOne(file, cid)` 支持指定目标 id（弹窗用），卡片面板仍用 `fileCid`。
   - 页面启动时用 `/api/components/1/files` 拉一次 `limit`（不存在的 id 也会返回 limit），据此显示上限；标题版本号 → **v10 · 2026-12-12**。
   - 提示文案区分三档，github 档明确写「⚠ 链接可被外人下载」。

**验证**：8 个 functions 文件 + 页面内联脚本 `node --check` 全过。

**已知取舍**
- GitHub 档的文件是公开的（仓库 public）→ 想要全私有就把 R2 绑上（`BUCKET`），代码会自动优先 R2。
- 走 GitHub 的文件下载要经过本站中转（Worker 带宽），大文件首次打开会慢一点。

---

## 2026-12-11 23:4x · 第十轮：用户手机上仍是旧页面 —— 排查 + 后台 HTML 禁用缓存

**现象**：第九轮部署完成后，用户等了 5 分钟刷新 `/admin/inventory`，仍然**看不到**「图片/文件」按钮和「确定/取消」。

**排查（服务端确认是新的）**

| 请求 | 结果 | 说明 |
|---|---|---|
| `GET /api/components/1/files`（无令牌，线上） | **401 `{"error":"无权限"}`** | 新路由存在；旧构建这里会 404 → 部署确实生效 |
| `GET /` | 200 | 站点正常 |
| `GET /admin/inventory`（未登录） | 302 → /login | 鉴权正常 |
| 静态 HTML 响应头 | `Cache-Control: public, max-age=0, must-revalidate` | 理论上刷新会重新校验 |
| `functions/**/[[path]].js` | 只有 `admin/[[path]].js` 转发中间件，**没有 /api 通配** | 所以 401 不可能来自兜底路由，结论成立 |

**结论**：服务端已是新版本，用户手机上是**旧 HTML 缓存**（微信/QQ 内置浏览器、或页面没真正重载）。

**做了什么**

1. `functions/_middleware.js`：`/admin*`、`/user*` 放行后，对响应再加 `Cache-Control: no-store, must-revalidate`（只对 `text/html`），以后后台页面不会再被浏览器缓存。
2. `public/admin/inventory.html` 标题旁加静态版本号 **`v9 · 2026-12-11`** —— 打开页面看有没有这行小字，就能立刻分辨新旧版本。
3. 推送 `011b555`，实测 `/` 200、`/admin/inventory` 302、新附件路由 401，均正常。

**下一步**：让用户用「无痕窗口 / 私密浏览」打开 `https://givera.qzz.io/admin/inventory?v=9`，确认标题旁有 `v9`；再测「确定/取消」和上传照片。

---

## 2026-12-11 23:3x · 第九轮：数量改动加「确定/取消」+ 图片/技术文件附件 + 延迟归因

**做了什么**

1. **数量改动防误触**（`public/admin/inventory.html`）：
   - 新增 `pending{}`（id → 待确认 delta）与 `confirmDel`；点 `+` / `−` 只改本地，卡片显示 `12 → 11` 并出现「确定 / 取消」；**确定**才 `POST /api/components/:id/stock`，取消还原。
   - 删除改两步：「删除」→「确认删除 / 取消」。
   - 局部刷新（`patchCard` 只重建一张卡片），不再整表 `load()`。
2. **图片 / 技术文件附件**：
   - 新表 `component_files`（`functions/_lib/files.js` 惰性建表），存元数据 + 二进制。
   - 存储两档自动选：没配 R2 → D1 BLOB，单文件 ≤1.8MB（D1 单行上限 2MB）；配 R2 绑定（`BUCKET`，兼容 `FILES`）→ ≤50MB。
   - 新接口：`GET/POST /api/components/:id/files`（列表 / 上传，请求体=文件二进制，名称与 MIME 走 query）、`GET/DELETE /api/components/:id/files/:fileId`（读 / 删；中文名用 RFC 5987 `filename*`，图片 inline、其它 attachment，`nosniff`）。
   - 前端上传前压缩图片：长边 1400、JPEG 质量 0.85→0.45、必要时缩尺寸，目标 <900KB → **不配 R2 也能存几百张图**。
   - 列表卡片加封面缩略图 + 「图片/文件（n）」；面板内可上传/打开/删除；删元器件连带删附件（D1 行 + R2 对象）。
   - 备份导出 JSON 加 `files` 元数据 + 下载地址（二进制不进备份）。
3. **延迟归因**（写进 `docs/02` 第 8 节）：以前点一下 = 写库请求 + 整表刷新两次往返；现在 +/− 本地即时、只有「确定」一次请求。另有冷 isolate 首次建表 + 国内到 Cloudflare 的 100~300ms RTT。

**为什么**：手动加减最容易点错，改了没确认就落库不好救；零件多数要配照片、少数要放手册 PDF，先做「小文件直接存 D1」，避免强依赖 R2 配置。

**结果**

- 语法检查通过：`functions/_lib/files.js`、`components/index.js`、`components/[id].js`、`components/[id]/files.js`、`components/[id]/files/[fileId].js`、`components-export.js`、`_lib/inventory.js`、`[id]/stock.js` 共 8 个文件 + 页面内联脚本 `node --check` 全部 OK。
- 文档同步：`docs/00`（页面/接口/表/注意事项）、`docs/02`（第 1 节操作表 + 第 7 节附件 + 第 8 节延迟）、`docs/README`。
- 推送 `78ca1bb` 后等构建（约 2 分钟）实测：

| 请求 | 实测 |
|---|---|
| `GET /` | 200 ✅ |
| `GET /api/components`（无令牌） | 401 ✅ |
| `GET /api/components/1/files`（新路由，无令牌） | 401 `{"error":"无权限"}` ✅ 路由已上线（404 才是没部署） |
| `GET /admin/inventory.html`（未登录） | 302 ✅ |

（页面交互要管理员登录后自测：`+`/`−` 的「确定/取消」、上传照片后列表缩略图。）

**下一步**

1. 推送后管理员登录 `/admin/inventory`：点 +/− 看「确定/取消」→ 上传一张手机照片 → 检查列表缩略图与「图片/文件」面板。
2. 若要放几十兆 PDF：Cloudflare → R2 建桶 → `givera-pages` 设置 → 绑定 → 变量名 `BUCKET` → 重新部署。

---

## 2026-12-11 23:0x · 第八轮：管理员旧后门已彻底删除（环境变量确认生效）

**做了什么**

1. 用户用「新登录名 + 新密码」在无痕窗口登录成功 → **`ADMIN_EMAIL` / `ADMIN_PASSWORD` 确认已生效**（第七轮那次新部署 5f2e376 已把变量注入）。
2. 删除 `functions/api/auth/login.js` 里的旧账号兜底：
   - 删 `LEGACY_EMAIL`、`LEGACY_PASSWORD_CODES`、`codesToStr()`、`isLegacyAdmin` 分支；
   - 管理员判定收敛为单一条件 `isAdmin = envEmail && envPassword && mail === envEmail && timingSafeEqual(...)`；
   - 文件头注释改写为「只从环境变量读 + 忘密码就去控制台改值再重新部署」。
3. `node --check functions\api\auth\login.js` → **syntax OK**；`grep LEGACY|codesToStr` → 无残留。
4. `docs/02-使用-库存与备份.md` 第 6 节补充「旧账号已作废 + 唯一补救路径」。

**订正上一轮的判断**

第七轮写的根因「环境变量没生效」**是错的**。真实原因是：`login.js` 当时是 `if (isEnvAdmin || isLegacyAdmin)`，只要兜底还在，旧密码**永远能登**，所以用旧密码测试根本无法区分变量有没有注入 —— 是验证方法错了，不是变量没配上。以后验证环境变量类改动，必须用「只有新配置才能走通」的那条路径去测。

**为什么**

旧密码 `*#231651a` 写在公开仓库里，留着兜底等于后台随时可被登入；环境变量已验证可用，兜底必须删。

**结果**

- 管理员登录只剩环境变量一条路；旧密码作废。
- 代价：忘密码只能改控制台变量 —— 已写进使用手册。
- 推送 `cdb3e67` 后等构建完成（约 2 分钟）实测，**全部符合预期**：

| 请求 | 实测 |
|---|---|
| `POST /api/auth/login`（旧密码 `*#231651a`） | **401 `{"error":"账号或密码错误"}`** ✅ 旧后门已死 |
| `GET /` | 200 ✅ |
| `GET /api/components`（无令牌） | 401 ✅ |
| `GET /admin/inventory.html`（未登录） | 302 → /login ✅ |

**下一步**

1. 管理员用新密码登录，进 `/admin/inventory` 加一条元器件（触发三张表自动建表），再改数量/删除。
2. 打开 `/admin/devices` 建一个 `backup:read` 令牌 → 电脑上跑 `scripts/backup.ps1` → 确认本地生成 json/csv。

---

## 2026-12-11 22:5x · 第七轮：查「环境变量没生效」的原因，并修正项目名

**做了什么**

1. 用旧弱密码实测线上登录接口（提权 curl POST `https://givera.qzz.io/api/auth/login`，body `{"email":"Givera","password":"*#231651a"}`）→ **HTTP 200 `{"success":true,"role":"admin"}`**，说明环境变量**没生效**。
2. 让用户发了两张控制台截图，据此定位：
   - 「设置 → 变量和密钥」里 `ADMIN_EMAIL`、`ADMIN_PASSWORD` 确实都在（类型都是「密钥」，值显示「值已加密」）→ **变量本身没问题**。
   - 「部署」页显示项目名是 **`givera-pages`**（域 `givera.qzz.io` + `givera-pages.pages.dev`），最新部署是 `main 5a4acc7`（我上一次文档提交，7 分钟前，✅ 成功）。
3. **根因**：`5a4acc7` 那次构建在我推送时就开始跑了，用户是在**构建开始之后**才加的变量 —— Pages 的函数绑定是**部署时固化**的，加变量不会热更新，所以那次部署里没有 `ADMIN_EMAIL`/`ADMIN_PASSWORD`，登录只能落到代码里的旧账号。
4. 顺手修正文档里写错的项目名：`docs/00-现状-网站结构.md`、`docs/02-使用-库存与备份.md` 里的「项目 `home`」→ **`givera-pages`**（`home` 是早前 `.wrangler/cache/pages.json` 里的旧记录，`home.pages.dev` 也确认不是本站）。

**为什么**

「变量加好了但旧密码还能登」只有三种可能：名字错、加到预览环境、加完没重新部署。截图排除了前两种，锁定第三种。

**结果**

- 变量内容/类型正确，只差一次**在加变量之后**发生的新部署。
- 项目名订正为 `givera-pages`。

**下一步**

1. 本次提交会触发一次新构建（等价于点「重新部署」），构建完成后环境变量才真正注入。
2. 构建完成后再测旧密码 → 期望 **401**；然后用新密码登录 → 期望进 `/admin/`。
3. 两者都确认后，删 `functions/api/auth/login.js` 的 `LEGACY_EMAIL` / `LEGACY_PASSWORD_CODES` 和 `isLegacyAdmin` 分支。

---

## 2026-12-11 22:3x · 第六轮：线上验证（域名 `givera.qzz.io`，安全项全部通过）

**做了什么**

用户给出真实域名 `https://givera.qzz.io`（不是 `home.pages.dev`）。用外部抓取（绕开本机 TLS 问题）实测：

| 请求 | 期望 | 实测 |
|---|---|---|
| `GET /` | 200，首页正常 | **200**，标题「Givera嘉雅科技 - 官方网站」✅ |
| `GET /api/data`（未登录） | 401 | **401 `{"error":"无权限"}`** ✅ 安全修复生效 |
| `GET /admin/inventory.html`（未登录） | 302 → /login | **302 → `/login` 200 登录页** ✅ 中间件生效 |
| `GET /api/components`（无令牌） | 401（404 说明新代码没上） | **401** ✅ 新路由已上线 |
| `GET /api/components-export?format=json` | 401 | **401** ✅ |
| `GET /api/device-tokens` | 401 | **401** ✅ |

**为什么**

推送只是「代码到了 GitHub」，要证明 Cloudflare 构建成功、Functions 真的生效、老页面没被安全改动打坏 —— 特别是 `/api/data` 加鉴权有把前台打挂的风险（实测站内没有任何页面调用它，所以安全）。

**结果**

- 四个新接口（components / components-export / device-tokens）+ 中间件 + 鉴权全部在线生效。
- 首页、登录页正常，无回归。
- **仍未验证**（需要管理员登录态）：`components`/`stock_movements`/`device_tokens` 三张表的自动建表、增删改、导出、令牌流程。

**下一步**

1. 用户用管理员账号登录，打开 `/admin/inventory` 加一条元器件（这一步会触发自动建表）。
2. 打开 `/admin/devices` 建一个带 `backup:read` 的令牌，电脑上跑一次 `scripts/backup.ps1`。
3. 配 Cloudflare 环境变量后重新部署，再删 `login.js` 的 `LEGACY_*`。

---

## 2026-12-11 22:4x · 第五轮：提交并推送上线（Cloudflare 构建中，待人工确认域名与自测）

**做了什么**

1. 本地提交 `ff99d1b`：安全加固 7 个文件 + 库存 9 个新文件 + 2 个新页面 + `docs/` 四份 + `scripts/` 三个脚本。
2. 推送成功：`ac0a1a3..ff99d1b  main -> main`（GitHub `ChineseGiagia/ChineseGiagia`），Cloudflare Pages 项目 `home` 会自动构建。
3. 过程中撞到三个本机环境问题，记下来省得下次踩：
   - **git 写 `.git` 被拒**：`.git` 目录没有低完整性可写标记（`icacls .git` 里没有 `Mandatory Label\Low:(NW)`），沙箱进程写不了索引。改 `.git` 的标记需要 `SeSecurityPrivilege`（管理员），本机做不了 → 目前用「提权执行 git」绕过。
   - **TLS 握手失败**：沙箱内任何 HTTPS 都报 `schannel: AcquireCredentialsHandle failed: SEC_E_NO_CREDENTIALS`（curl 和 git 一样），所以推送/抓网页都得在更宽权限下跑。
   - **GitHub 加速器**：`hosts` 把 `github.com` 指到 `127.0.0.1`，加速器没启动时 push 直接连不上。用户开好之后立刻通了。

**为什么**

用户在「现在部署」和「先看改动」之间选了直接上线，所以这轮只做提交推送，不再动代码。

**结果**

- 代码已上 GitHub，Cloudflare 端构建是否成功要看仓库 Actions/Pages 面板（本机没有 Cloudflare API Token，查不到构建状态）。
- `https://home.pages.dev` 访问根路径 200，但 `/api/data`、`/admin/inventory.html` 都是 404 —— 说明它**不是**本站真实域名（或那不是装载 Functions 的部署），真实域名待用户确认。

**下一步**

1. 问用户拿线上域名，验证：`/api/data` 未登录 = 401、`/admin/inventory` 能打开、令牌页能建令牌。
2. 用户配 Cloudflare 环境变量 `ADMIN_EMAIL` / `ADMIN_PASSWORD` / `RESEND_API_KEY`，加完重新部署一次。
3. 登录验证通过后删 `login.js` 的 `LEGACY_*` 回退分支。

---

## 2026-12-11 22:2x · 第四轮：修好本机 shell + 代码静态验证（仍未部署）

**做了什么**

1. 修本机 `pwsh`（这条卡住了前三轮的所有验证）：
   - 症状：`SetNamedSecurityInfoW failed (Win32 5): grantWrite(E:\MY\HTML\givera-website)`，文件读写正常但 shell / node / git 全跑不了。
   - 根因：工作区目录缺 `WRITE_OWNER` 权限（`writeDac=true`、`writeOwner=false`），DSH 给沙箱补写权限时失败。
   - 处理：用 `diagnose-windows-sandbox-acl` 技能一次跑完「诊断 + 备份 + 修复 + 复核」，给当前用户补 FullControl，复核 `writeOwner=true`。
   - 备份与回滚脚本在 `.acl-recovery/`（**已加进 `.gitignore`，不进仓库**），报告 `.acl-recovery/acl-report-a09e9ee1d36b4941a29d6ba08c6c844a.jsonl`。
2. 静态验证（`node` / `git` 恢复后立刻跑）：
   - 语法检查：`functions/` 下 **33 个 `.js` 全部通过** `node --check`（按 ESM 检查）。
   - 新增 `scripts/smoke-test.mjs`：11 条纯逻辑/防御分支用例，**11/11 通过**（`toInt`/`toStr`/`pickComponent`/`applyStockDelta`/`EMAIL_RE`/限流 fail-open 与上限/`hasScope`/令牌格式）。
   - HTML 引用检查：`inventory.html` 26 个 `$("id")` 全部有对应元素；`devices.html` 9/9；模板字符串没有未闭合。
3. 顺手加固两处（验证时发现的）：
   - `functions/_lib/inventory.js`：`pickComponent` 现在对 `null`/非对象 body 也不抛错。
   - 抽出纯函数 `applyStockDelta(before, delta)` 和常量 `MAX_ABS_DELTA`，`stock.js` 改用它 —— 出入库「不扣成负数 / 账实一致」这条核心规则从此有单测覆盖。
4. 清理：删 `.dsh-write-test.txt` 失败（沙箱写权限时好时坏），改为写进 `.gitignore`；`.acl-recovery/` 同样忽略。

**为什么**

前三轮代码全是"写完没跑过"。安全改动（登录锁定、限流、鉴权）一旦在线上抛异常，会把登录和发信一起打死，所以必须先把能验证的部分验证掉再交付。

**结果**

- 33 个函数文件语法 OK；11/11 单测通过；两个新页面的 DOM 引用自洽。
- **仍然没有部署**，也没有对真实 D1 跑过任何接口（本地没有 wrangler 配置，D1 绑在 Cloudflare 控制台，本地起不了 Pages 开发服）。
- 沙箱写权限不稳定：`pwsh` 有时能写工作区、有时报"访问被拒绝"，文件工具（read/write/edit）始终正常。所以改文件统一走文件工具。

**下一步**

1. 用户拍板是否现在部署（推 GitHub → Cloudflare Pages 自动构建）。
2. 部署后按 `docs/02-使用-库存与备份.md` 第 5 节自测四项。
3. 环境变量配好、登录验证通过后，删掉 `login.js` 里的 `LEGACY_*` 回退分支。

---

## 2026-12-11 22:3x · 第三轮：库存 MVP + 设备令牌 + 本地备份脚本（9 个新文件，未部署验证）

**做了什么**

1. 数据表（惰性建表，不用去 D1 控制台执行 SQL）
   - `components`：名称/类别/规格型号/封装/数量/低库存阈值/位置/数据手册/备注/图片
   - `stock_movements`：每次出入库一条流水（delta 正负、reason、note）
   - `device_tokens`：设备令牌（token、name、scopes、last_used_at、revoked）
2. 接口
   - `functions/api/components/index.js`：`GET` 列表（搜索/类别/低库存过滤，支持 `feed:read` 令牌）+ `POST` 新增（仅管理员）
   - `functions/api/components/[id].js`：`GET` 详情含最近 50 条流水 / `PUT` 改资料（数量不允许直接改）/ `DELETE`
   - `functions/api/components/[id]/stock.js`：`POST` 出入库，扣减不允许为负，按实际扣减量记流水
   - `functions/api/components-export.js`：`GET` 全量导出 JSON（含流水）或 CSV（带 BOM，Excel 直接开）
   - `functions/api/device-tokens/index.js` + `[id].js`：令牌创建（只返回一次）/ 列表 / 吊销
3. 页面
   - `public/admin/inventory.html`：卡片式库存列表（手机优先）、搜索、只看低库存、±1 快记、改总数、编辑/删除、JSON/CSV 备份按钮
   - `public/admin/devices.html`：令牌管理
   - `admin/index`、`admin/personal`、`admin/firmwares` 三个页面导航加「🔩 库存」
4. 脚本
   - `scripts/backup.ps1`：用 `GIVERA_DEVICE_TOKEN` 拉 JSON+CSV 到 `%USERPROFILE%\GiveraBackup`，保留 60 天，写 `backup.log`
5. 文档
   - 新增 `docs/02-使用-库存与备份.md`（操作手册：日常用法、建令牌、计划任务、恢复办法、开发板选型、部署清单）
   - 更新 `docs/README.md`、`docs/01-需求-元器件库存系统.md`（路线图打勾 + 记下用户答复）

**为什么**

用户答复"云端为主 + 家里副本""先做库存页面""电脑用浏览器+自动备份""开发板还没定"。所以先交付能立刻用起来的三件套：手机能改、电脑能改、本地能自动备份；开发板只铺令牌地基。

**结果**

- 全部写完，**没有任何命令验证**（pwsh 仍不可用），**没有提交/部署**。
- 新增文件 9 个，改动 5 个（3 个后台页面导航 + 2 份文档）。
- 设计取舍：
  - 数量只能通过 `/stock` 改（有流水可追溯），`PUT` 忽略 quantity。
  - 删除元器件会连带删除其流水（不做软删除，简单优先）。
  - `POST /api/components` 不开放给设备令牌，避免令牌被用来批量灌垃圾。
  - 恢复没有一键接口，已在 02 文档写了「手动重录 / 脚本重灌」两种兜底。

**下一步**

1. 用户部署（`deploy.bat`）后按 02 文档第 5 节自测四项。
2. 自测通过 → 录 20 条真实元器件试用一周，看字段够不够。
3. 再决定开发板（建议先拿旧手机当看板试）。

---

## 2026-12-11 22:1x · 第二轮：用户拍板 + 安全加固（改了 7 个后端文件，未验证/未部署）

**用户拍板**（回答 docs/01 的 4 个问题）

| 问题 | 答复 |
|---|---|
| 数据放哪 | 云端为主 + 家里存一份副本；「加密的有时候不会开，所以如果专门电脑开机了再备份，尽量自动备份」 |
| 开发板 | 还没定，先做库存页面；「硬件你帮我一起想，要便宜一点，但要能删改编辑」 |
| 电脑端 | 浏览器 + 每天自动备份脚本 |
| 下一步 | 先修安全问题，目前仍是预构想阶段 |

**做了什么**

1. `functions/api/auth/login.js` 重写：
   - 管理员账号优先读环境变量 `ADMIN_EMAIL` / `ADMIN_PASSWORD`；
   - 没配环境变量时回退旧账号，旧密码不再以明文字面量出现（改成字符码数组 `LEGACY_PASSWORD_CODES`，**这只防肉眼扫代码，不是真安全**，配好环境变量后要删）；
   - 新增登录失败锁定：表 `login_attempts`（惰性 `CREATE TABLE IF NOT EXISTS`），同一「邮箱 + IP」10 分钟失败 5 次锁 15 分钟，返回 429；
   - 密码比较改 `timingSafeEqual` 定长比较。
2. `functions/api/data.js`：`GET` 改为必须 admin 登录，未登录 401（原来任何人可读全站配置）。
3. `functions/_lib/auth.js`：`verifyPassword` 遇到格式异常的存量哈希直接判失败，不再抛异常；比较改定长。
4. 新增 `functions/_lib/ratelimit.js`：通用限流 `hit(env, key, {max, windowSec, minIntervalSec})`，表 `rate_limits` 惰性创建，出错时放行（限流是加固，不能把功能打死）。
5. `send-code.js`：邮箱 trim + 格式校验 + `purpose` 白名单；同一邮箱同一用途 60 秒 1 次、1 小时 5 次。
6. `register.js` / `forgot.js`：验证码最多试 10 次 / 10 分钟，防爆破；`forgot` 改密后删除该邮箱所有旧 session（原来改完密码旧登录态仍然有效）。

**为什么**

用户要求先进「预构想」阶段的安全收尾，再动库存功能。这几个洞都是能直接拿到管理员权限或刷爆发信额度的级别。

**结果**

- 代码已改完，**没有跑过任何命令验证**（pwsh 仍然不可用），也**没有提交/部署**。
- 新增两张表（`login_attempts`、`rate_limits`）会在首次调用时自动创建，不需要手动执行 SQL。

**用户要手动做的事**

1. Cloudflare → Pages 项目 `home` → Settings → Environment variables 加：
   - `ADMIN_EMAIL`、`ADMIN_PASSWORD`（强密码）
   - `RESEND_API_KEY`（如果还没配）
   - 加完 **重新部署一次**才生效（Pages 环境变量不热更新）。
2. 部署：`deploy.bat`（需要本机 shell 可用）。
3. 部署后自测：`/api/data` 未登录应返回 401；管理员后台正常登录；连续输错密码 5 次应被锁 15 分钟。

**遗留 / 风险**

- `LEGACY_EMAIL` / `LEGACY_PASSWORD_CODES` 回退分支：环境变量配好并验证登录成功后，应删掉这段，否则旧弱密码永远可登。
- `deploy.bat` 把 `functions/**` 也 `git add -A` 进去，改完记得提交，否则线上还是旧代码。

---

## 2026-12-11 21:2x · 第一轮：摸底 + 需求梳理（未改任何功能代码）

**做了什么**

1. 通读仓库：`public/`（9 个页面）、`functions/`（28 个接口 + 3 个 lib）、`i18n-src/`、`deploy.bat`、`.gitignore`、`.wrangler/` 缓存。
2. 反推出 D1 的 7 张表：`users`、`sessions`、`verification_codes`、`items`、`firmwares`、`notes`、`site_data`。
3. 确认「私人数据」= `/admin/personal` + `/api/notes`，字段只有 名称/描述/主图/图集。
4. 确认全站**没有**文档库、没有笔记 Markdown、没有 AI 助手；唯一的 AI 是机翻（Workers AI m2m100 → MyMemory 降级）。
5. 新建 `docs/00-现状-网站结构.md`（全站结构、接口、表、部署、风险）。
6. 新建 `docs/01-需求-元器件库存系统.md`（需求拆解、数据模型、三端方案、备份、路线图、待拍板问题）。
7. 新建本文件 `docs/devlog.md`。

**为什么**

用户要做「电子元器件库存」，先要把网站吃透，判断哪些能复用、哪些必须新建，并回答「站里有没有能存文档/记录的地方」。

**结果**

- 方案结论：现有地基可复用约 70%；`notes` 撑不起库存；必须新建 `components` + `stock_movements` + 导出接口 + 设备 Token。
- 发现 2 个 P0 安全问题：`functions/api/auth/login.js:3-4` 硬编码管理员密码；`/api/data` 的 GET 无鉴权。
- 发现本机 `pwsh` 不可用：`SetNamedSecurityInfoW failed (Win32 5): grantWrite(E:\MY\HTML\givera-website)`。文件读写正常，shell / node / git 全部跑不了。

**下一步（等用户确认）**

1. 拍板：数据放 Cloudflare 还是纯局域网；开发板 ESP32 还是树莓派；电脑端要浏览器+备份脚本还是要桌面软件；要不要条码。
2. 确认后进阶段 1：建表 + `/api/components` + `/admin/inventory` 页面。
3. 修 `pwsh` 的权限问题（否则无法 `node i18n-src/build.mjs`、无法 `git push`）。

**遗留**

- 根目录有个 `.dsh-write-test.txt`（测写权限用的），shell 恢复后删掉。
- `docs/` 不在 `public/` 下，所以**不会被发布**；想在手机上阅读，需要在阶段 2 加一个 `/admin/docs` 阅读页。

---

## 待办清单（滚动更新）

- [x] P0 修硬编码管理员密码 → 环境变量（代码已改，等用户配 Cloudflare 环境变量 + 部署验证）
- [x] P0 `/api/data` GET 加 admin 鉴权（代码已改，待部署验证）
- [x] 登录失败锁定 + 发信/验证码限流
- [ ] 部署后验证：`/api/data` 未登录=401、错误密码 5 次=锁 15 分钟
- [ ] 环境变量配好且验证通过后，删除 `login.js` 里的 `LEGACY_*` 回退分支
- [x] 阶段 1：`components` / `stock_movements` 建表 + CRUD 接口（代码完成，待部署验证）
- [x] 阶段 1：`public/admin/inventory.html`（代码完成，待真实数据试用）
- [x] 阶段 2：`/api/components-export` + `scripts/backup.ps1`（代码完成，待跑一次验证）
- [x] 阶段 3 地基：`device_tokens` + 令牌页 `/admin/devices`
- [ ] 部署后自测四项（见 `docs/02-使用-库存与备份.md` 第 5 节）
- [x] 提交并推送 GitHub（`ff99d1b`，Cloudflare 自动构建）
- [ ] 确认线上真实域名，再跑自测四项 → 域名 `givera.qzz.io` 已确认，安全项已验
- [ ] 管理员登录后验：自动建表、增删改、令牌、备份脚本（改动数据库，留给用户做）
- [ ] Cloudflare 环境变量 `ADMIN_EMAIL` / `ADMIN_PASSWORD` / `RESEND_API_KEY` 配好并重新部署
- [ ] 本机 git 提权问题（`.git` 缺低完整性标记，需管理员 `icacls`）—— 目前靠提权执行绕过
- [ ] 录 20 条真实元器件试用一周，回收"字段够不够"的反馈
- [ ] 阶段 3：ESP32 固件 + 分页接口 + 中文字库
- [ ] 阶段 4：条码/二维码扫码页、低库存邮件提醒
- [x] 修本机 pwsh 权限（ACL）—— 第四轮已修，备份/回滚在 `.acl-recovery/`
- [x] 删除 `.dsh-write-test.txt` —— 删不掉（沙箱写权限不稳），已写进 `.gitignore`，不影响仓库
- [x] 静态验证：33 个函数文件 `node --check` 全过 + `scripts/smoke-test.mjs` 11/11
- [ ] 本地跑一次 `scripts/backup.ps1`（要真实令牌，部署后才能测）
- [x] OTA：方案文档（`docs/ota/README.md`）+ 签名/发布/验收三件套脚本（第十五轮）
- [ ] OTA：开 R2 桶 + 自定义域名 `ota.qzz.io` + WAF Skip + Cache Rule（用户操作，见 `docs/ota/README.md` §4）
- [ ] OTA：配 GitHub Secrets（`R2_*` / `OTA_SIGN_*`），先发 staging 再 `verify.ps1 -Env prod` 验收
- [ ] 把 `docs/ota/handoff-firmware.md`（CONTRACT-1）转给固件 AI，确认按契约实现「两次 SHA-256 验签 + 404/Range/断点续传」
