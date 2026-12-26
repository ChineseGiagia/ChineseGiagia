# OTA 固件端交接契约（CONTRACT-1.3）—— 给固件 AI 的唯一文件

> ## 📌 固定入口：永远只有这一个文件
>
> | 用法 | 地址 |
> | --- | --- |
> | 本地打开 | `E:\MY\HTML\givera-website\docs\ota\handoff-firmware.md` |
> | 网页看 | https://github.com/ChineseGiagia/ChineseGiagia/blob/main/docs/ota/handoff-firmware.md |
> | **直接发给 AI（永远最新）** | https://raw.githubusercontent.com/ChineseGiagia/ChineseGiagia/main/docs/ota/handoff-firmware.md |
>
> - 本文**自包含**：URL、manifest 字段、签名规则、已签名测试向量、根证书 PEM、HTTP/TLS 实测、发布回滚、变更记录都在这一份里，不需要再找别的文件。
> - **文件名和路径固定，不要改名**（改名会断掉上面的链接）。内容要改时**只在文件内升版本号**，并把变更写进 §11。
> - 契约变化必须升版本号并在此登记；服务器侧保证**向后兼容最近 3 个 build**。
>
> **v1.3 变更（2026-12-26，新增 versions.json 多版本清单；manifest.json 字段/顺序/含义完全不变）**：
> 新增 `<base>/<device>/versions.json`（§2.1），列出全部可下载版本并按 `stable`/`testing`/`archive` 分组；设备"设置 → 固件升级"按 §2.2 流程显示分组列表并可升级/降级，自动检查只提示不自动下载。
> `manifest.json` 仍是"最新版本指针"，严格 11 字段不变；旧固件只读 manifest 的升级逻辑继续可用。当前线上分组：S3 2026121206(testing) + 2026121205/2026121203(archive)；C3 2026121206(testing) + 2026121205/2026121204/2026121203/2026121202(archive)；暂无 stable。
>
> **v1.2 变更（2026-12-12，只做澄清与补充，设备端行为与 v1.1 完全相同）**：
> 把 `sig` 的签名对象**明确钉死为 Mode A**（`ASCII(lowercase_hex(SHA256(firmware)))`，DER 编码）——§3 一直就是这个定义，从不存在“对 manifest 签名”的版本；
> 新增 §3.1 已签名测试向量、§4 的 TLS 1.2/404 实测值、§7 内嵌根证书 PEM、§11 变更记录。
>
> **v1.1 变更（2026-12-12，只改域名/路径，字段和签名完全不变）**：
> 托管从 Cloudflare R2 改成**现有 Cloudflare Pages 站点**（免费、不绑卡），
> 基址由 `https://ota.qzz.io` 改为 **`https://givera.qzz.io`**，路径仍是 `/clock/...`；预发改成 `/clock-staging/...`。
> 设备端只需改一个配置常量 `OTA_BASE = "https://givera.qzz.io/clock"`；证书根不变（`GlobalSign ECC Root CA - R4`）。

---

## 0. 角色边界

| 角色 | 负责 | 不负责 |
| --- | --- | --- |
| 网页 AI（本仓库） | 站点、`docs/ota/` 文档与脚本、`public/clock/` 下的 manifest.json 与 versions.json 生成、发布/回滚、验收脚本；保留全部历史 .bin | 不写 ESP32 固件代码 |
| 固件 AI | S3/C3 的 HTTP 客户端、验签、A/B 分区刷写、ESP-NOW 转发、失败回退 | 不改服务器 URL/manifest 格式（要改先提需求，走 §10） |
| 你（人） | 私钥离线备份、把固件交给我发布、拍板上线 | Cloudflare 侧**不用再操作**（不建桶、不绑卡、不装 wrangler） |

---

## 1. URL（永久，发布后不再覆盖）

```
生产 prod : https://givera.qzz.io/clock/<device>/versions.json      # 多版本清单（全部可下载版本 + 分组）
            https://givera.qzz.io/clock/<device>/manifest.json      # 最新版本指针（11 字段）
            https://givera.qzz.io/clock/<device>/firmware/<build>.bin
预发 staging: https://givera.qzz.io/clock-staging/...（同上路径）
```

- 固件文件名 = `manifest.build`，**同一 build 永不重写**；新版本换新 build 号。
- `device` 只能是 `s3` 或 `c3`。C3 的路径**不限制**只允许 C3 访问（S3 需要自己下载 C3 固件再经 ESP-NOW 转发）。
- 服务器**只读、无鉴权、无 Cookie、无 Token、无设备上报**。不要往 URL 里加任何秘密。

---

## 2. manifest 契约（严格 11 字段）

```json
{
  "schema": 1,
  "device": "s3",
  "build": 2026121201,
  "version": "1.1.1",
  "url": "https://givera.qzz.io/clock/s3/firmware/2026121201.bin",
  "size": 2439305,
  "sha256": "（64 位小写十六进制）",
  "sig": "（base64(DER)）",
  "min_build": 0,
  "mandatory": false,
  "notes": "修复录像停止问题"
}
```

| 字段 | 类型 | 约束 | 固件端怎么用 |
| --- | --- | --- | --- |
| `schema` | int | 必须 `1` | `!=1` → 拒绝升级（未知格式） |
| `device` | string | `"s3"` / `"c3"` | 必须等于自身，否则拒绝 |
| `build` | int | 单调递增，>0 | 与本地 build 比较，决定要不要升 |
| `version` | string | 人类可读 | 只用于显示 |
| `url` | string | 绝对 https URL | 下载地址（优先用它，不要自己拼） |
| `size` | int | 固件实际字节数 | 下载前可预检空间；下载后必须与实收字节数相等 |
| `sha256` | string | `^[0-9a-f]{64}$` 小写 | 整包校验 |
| `sig` | string | base64(DER) | 验签（见 §3） |
| `min_build` | int | ≥0 | `< min_build` 的设备拒绝升级（防降级/防老固件跳级） |
| `mandatory` | bool | — | 为 true 时设备应尽快升，不因用户关闭自动更新而跳过 |
| `notes` | string | 可空 | 只用于显示 |

**解析要求**：不要假设字段顺序（服务器生成时顺序固定，但你按 key 取值）；**未知/多余字段必须忽略**而不是报错；缺任何必需字段 → 拒绝升级。

### 2.1 versions.json 契约（多版本清单，CONTRACT-1.3 新增）

URL：`https://givera.qzz.io/clock/<device>/versions.json`（staging 为 `/clock-staging/...`），响应头 `Cache-Control: no-store, no-cache, must-revalidate`、`application/json; charset=utf-8`。JSON Schema：[versions.schema.json](versions.schema.json)。

```json
{
  "schema": 1,
  "device": "s3",
  "updated_at": "2026-12-26T01:10:00+08:00",
  "groups": [
    { "id": "stable", "name": "稳定版" },
    { "id": "testing", "name": "测试版" },
    { "id": "archive", "name": "历史版本" }
  ],
  "releases": [
    {
      "build": 2026121206,
      "version": "1.1.0",
      "group": "testing",
      "group_name": "测试版",
      "url": "https://givera.qzz.io/clock/s3/firmware/2026121206.bin",
      "size": 2439305,
      "sha256": "64位小写十六进制",
      "sig": "base64(DER)",
      "min_build": 0,
      "mandatory": false,
      "notes": "测试版",
      "published_at": "2026-12-12T21:53:12+08:00"
    }
  ]
}
```

| 字段 | 类型 | 约束 / 设备端用法 |
| --- | --- | --- |
| `schema` | int | 必须 `1`；否则视为无效清单，回退只读 manifest.json |
| `device` | string | 必须等于自身 `s3`/`c3` |
| `updated_at` | string | ISO 8601 带时区，仅显示/调试用 |
| `groups` | array | `[{id,name}]`，顺序即展示顺序（当前 stable→testing→archive）；id 不重复、name 非空 |
| `releases` | array | 全部可下载版本，**已按 groups 顺序分组、组内 build 降序**；同 build 唯一；建议最多 20 条 |
| `build` | int | 目标 build；选择后重新拉 versions.json，按 build 精确匹配 release |
| `version` | string | 显示用 |
| `group` / `group_name` | string | 所属分组 id / 显示名；`group_name` 与 groups 中同 id 的 name 一致；显示时以 `group_name` 为准（也可用 groups 映射） |
| `url` | string | 该 build 固件下载地址（直接用，不要自己拼）；应与 manifest 同规则 |
| `size` / `sha256` / `sig` | — | 与 manifest 完全相同语义；**每次安装都必须校验 size、sha256、Mode A 签名**（升级和降级一样） |
| `min_build` | int | 仅允许安装 `build >= min_build` 的版本；降级同样受此约束 |
| `mandatory` | bool | 提示用；自动检查仍只提示不自动下载 |
| `notes` | string | 显示用 |
| `published_at` | string | ISO 8601 带时区，显示用 |

**清单合法性要求**：`schema=1`、`device` 等于自身、`groups`/`releases` 非空、每个 release 字段齐全且 `group` 在 groups 中、`group_name` 与 groups 一致、`url` 与 `build` 匹配、`size>0`、`sha256` 64 位小写 hex、`sig` 非空、`min_build <= build`、`mandatory` 为布尔。**未知字段忽略**；解析失败/超时/非 200/非 JSON → 回退为"只读 manifest.json 的单版本模式"，不要卡死设置页。
**当前 manifest.build 一定在 releases 中**，且同 build 的 size/sha256/sig/url/version 与 manifest 完全一致（服务器侧校验保证）。

### 2.2 设备端多版本流程（CONTRACT-1.3）

1. **自动检查**（联网对时/后台）：只拉 `manifest.json`（或先 versions.json 失败回退 manifest）比较 build；发现新版本只设"有新版本"提示并显示当前版本，**不得自动下载/重启**。
2. **设置 → 固件升级**：拉 `versions.json`（失败回退 `manifest.json`，把它当单版本清单展示）；显示当前固件 build/version；按 `groups` 顺序分组列出 release（带 build/version/group_name/notes 等短字段，标记当前版本与可升级/可降级）。
3. **选择与安装**：当前正在运行的 build **不可选/不可重复安装**。用户确认后**重新拉一次 versions.json**，按所选 build 找到对应 release（不要用旧列表缓存），然后下载 `release.url` → 校验 `size` + `sha256` + Mode A `sig`（降级也必须完整校验）→ 写入/切换分区。
4. **可升级/可降级规则**：
   - 升级：`target.build > current_build`；
   - 降级：`target.build < current_build` 且 **`target.build >= target.min_build`**，并完整校验 `size` + `sha256` + Mode A `sig`；设备可自行按空间/策略只允许降级到 `archive` 中的版本，但服务器清单提供全部历史版本。
   - `target.build < target.min_build` 一律拒绝。
5. **失败提示**：分别提示"已是最新版本"/"升级失败：<原因>"/"连不上 WiFi"；下载失败按 Range 续传逻辑处理（同 §5），换 build 必须从头下载。
6. **C3 资源限制**：C3 无 PSRAM，解析 versions.json 时**不要**把整份 JSON（含长 notes/sig）全部驻留内存后常驻；列表只存 build/version/group/group_name/notes(截断)/min_build 等短字段，`url/sha256/sig` 在选中后重拉清单时临时读取；160x128 屏用可滚动列表，列表项保持单行/少量行，不要一次画全部 release。
7. **向后兼容**：只读 manifest.json 的旧固件继续正常工作；服务器 manifest 的 11 字段/顺序/含义不变。设备新固件按 §2.2 实现；若 versions.json 是任何异常，保持旧流程可用。

---

## 3. 签名与验签（权威定义，已定稿 —— 只有一种，Mode A）

> **定稿声明（2026-12-12）**：服务器侧 `sign-firmware.ps1` 签的、设备要验的，**唯一**是下面 Mode A。
> 任何「签 manifest 去掉 sig 后的 payload / 签 JSON 序列化字节」的说法一律作废，不存在 Mode B。
> 如果你的实现里出现 payload 签名，那是旧文档误传 —— 以本节 + §3.1 实测向量为准。

- 算法：**ECDSA P-256 + SHA-256**；签名编码 **DER**；`sig = base64(DER)`。**不使用 P1363 裸 64 字节**。
- 签名对象：`sha_hex` —— 固件 SHA-256 的 **64 个 ASCII 字符（小写 hex）**，不是固件字节，也不是 manifest 文本。

- 所以设备端是**两次 SHA-256**：

```c
// 1) 固件字节 -> 32 字节 fw_digest -> 64 字符小写 hex
esp_sha256(fw_bytes, fw_len, fw_digest);
bytes_to_hex_lower(fw_digest, sha_hex64);
// 2) 与 manifest.sha256 逐字符比较（含长度 64）
if (strcmp(sha_hex64, m->sha256) != 0) reject();
// 3) 对 64 个 ASCII 字符再做一次 SHA-256 -> 32 字节 digest
esp_sha256((const uint8_t*)sha_hex64, 64, digest);
// 4) base64_decode(m->sig) -> DER
// 5) 用内置公钥验签（不是把 64 个 ASCII 字符当 digest 直接传）
mbedtls_pk_verify(pk, MBEDTLS_MD_SHA256, digest, 32, der, der_len);
// 6) 通过才允许 Update.end() / 切换启动分区
```

**公钥**（SPKI PEM，原样嵌进两台的固件）：

```pem
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEzmTSVQIJhrYPEkw+FWZtDLFkcAGx/OIaNQSYgb/8
FdYZyfyADr0LwPmzgTZdxLLxuBsxbiIo//DSSpeZGW6UrA==
-----END PUBLIC KEY-----
```

- SPKI DER 长度 **91 字节**；公钥指纹（SPKI 的 SHA-256）：`5f22adb0b46558be7a233e34ce98666b15a33d4359c5571c0adb275a31536a11`。
- `ota-public.raw.txt` = `0x04 || X || Y`，**65 字节**（备用格式，给 `mbedtls_ecp_point_read_binary`；主线用 pem）。
- **默认 S3 与 C3 共用同一密钥对**（S3 转发 C3 固件前可自行验签）。如果固件端要分开，必须先提出来（见 §10），否则发布脚本只签一把钥匙。
- 私钥永不出现在服务器/仓库；发布时 `sha256`/`sig` 由脚本基于最终 `firmware.bin` 现算。

### 3.1 已签名测试向量（可直接用来对验签器，2026-12-12 实测通过）

staging 上有一个**用真私钥签过**的测试固件，随便下载来验，验不过说明设备端实现有问题：

| 项 | 值 |
| --- | --- |
| manifest | `https://givera.qzz.io/clock-staging/s3/manifest.json`（build `2026120102`） |
| 固件 | `https://givera.qzz.io/clock-staging/s3/firmware/2026120102.bin` |
| size | `65536` |
| sha256 | `b03a3e1e12b699bd2c526e13a0d73f39b761de545f248b3d5faac391ad3b8d97` |
| sig（base64 DER） | `MEUCIQC1ksvn/JnzYaNmGfgFPIcDdx6ieytCoAMoCwKTDev5eAIgUojAp9r/Ae2TYJawFpb7OXCpo6WgNF6hDoilJQ8EMhY=` |

**服务器侧复核方式**（设备端等价于第 3 步之后再 `mbedtls_pk_verify`）：

```bash
# 1) 下载固件
curl -o fw.bin https://givera.qzz.io/clock-staging/s3/firmware/2026120102.bin
# 2) 固件 sha256 必须等于 manifest.sha256
sha256sum fw.bin        # b03a3e1e12b699bd2c526e13a0d73f39b761de545f248b3d5faac391ad3b8d97
# 3) 把「64 字符小写 hex」当消息，验 DER 签名
printf '%s' b03a3e1e12b699bd2c526e13a0d73f39b761de545f248b3d5faac391ad3b8d97 > msg.txt
printf '%s' MEUCIQC1ksvn/JnzYaNmGfgFPIcDdx6ieytCoAMoCwKTDev5eAIgUojAp9r/Ae2TYJawFpb7OXCpo6WgNF6hDoilJQ8EMhY= | base64 -d > sig.der
openssl dgst -sha256 -verify ota-public.pem -signature sig.der msg.txt
# 期望输出：Verified OK
```

已实测：正确 hex → `Verified OK`；把 hex 首字符改掉 → `Verification failure`。注意 `msg.txt` **不能带换行**（设备端也是 64 字节裸 ASCII，无 `\0`、无 `\n`）。

---

## 4. 服务器对 HTTP 行为的保证

| 项 | 保证 |
| --- | --- |
| 协议 | 仅 HTTP/1.1（设备不需要 HTTP/2）；**TLS 1.2 和 1.3 都接受**（2026-12-12 实测：`openssl s_client -tls1_2` 握手 OK、`ECDHE-ECDSA-CHACHA20-POLY1305`、verify 0；不强制 1.3） |
| 证书 | 自定义域名证书由 Cloudflare 自动签发；根 CA 与完整链见 §7（PEM 已内嵌在本文件里，可直接复制） |
| 固件响应 | `200`，`Content-Length` **精确等于** `size`，`Content-Type: application/octet-stream`，**不压缩**（无 `Content-Encoding`） |
| Range | 支持；`Range: bytes=N-` → `206` + `Content-Range`；不支持时回 `200` 全量 |
| manifest 缓存 | `Cache-Control: no-store, no-cache, must-revalidate`（每次都是最新的） |
| 固件缓存 | `public, max-age=31536000, immutable`（同一 build 内容永不变化，可放心缓存） |
| 已发布内容 | 一旦某个 build 的 `.bin` 上过一次线，即使之后从仓库删掉，Cloudflare 边缘仍会按 `immutable` 继续返回它（实测 `cf-cache-status: HIT`、`Age` 增长）——这正是「旧版本还能下载」的机制；**下线一个坏版本靠改 manifest 指向，不靠删文件**（要真正删缓存只能后台 Purge） |
| 404 | 状态码 `404` + JSON 体 `{"ok":false,"error":"not_found"}`（2026-12-12 生产实测原文）；**绝不用 200 或 HTML 假装成功** |
| 日志 | 记录路径/状态/字节数/UA（可能为空），不含敏感信息 |

---

## 5. 固件端必须容忍/校验的情况

1. `Content-Length` 与实际收到字节数不符 → 丢包重试，**不刷写**。
2. 收到 `200` 但 body 是 HTML（被劫持/被 WAF 拦截页）→ 用 `sha256` 校验自然失败；**绝不能不看状态码就刷**。
3. 中途断网 → 用 `Range` 从已有字节继续；服务器回 `206` 就续传，回 `200` 就整包重下。
4. `size` 与实际字节数不一致 → 失败。
5. `build <= local_build` → 不升级（除非 `mandatory` 且 `build > local_build`）；**多版本手动降级**只在用户从 versions.json 列表中明确选择更低 build 时允许，且必须满足 `target.build >= target.min_build` 并完整校验 size/sha256/sig。
6. `build < min_build` → 拒绝（防止刷回会被封的旧版）。
7. TLS 证书校验**不许跳过**；**先 SNTP 对时再走 TLS**（ESP32 时间不对会直接验不过证书）。
8. C3 刷写前必须检查剩余空间（4MB flash、LittleFS 分区不能删）；空间不够时只提示"有新固件"，不要动分区表。
9. versions.json 解析失败 / 下载失败 / 超时 → 回退 manifest.json 单版本模式（仅提示 + 手动升级入口），不得让设置页卡死或自动重试刷机。
10. 当前正在运行的 build 永远不可安装（即使列表里出现也不能选）。

---

## 6. 两台设备的分工建议（服务器侧视角）

- **C3**：长期在线，负责轮询自己的 manifest；空间够就自己升，不够就置"有新固件"标志。C3 无 PSRAM：多版本列表只存短字段，选中后重拉 versions.json 取该 build 的 url/sha256/sig，见 §2.2 第 6 条。
- **S3**：常不在线，回家连上 WiFi 后：① 检查自己的 manifest 并升级；② 检查 C3 的 manifest，若 C3 还没升，则**下载 C3 固件 → 先按 §3 验签 → 再经 ESP-NOW 转发给 C3**（服务器不区分是谁来下载）。
- S3 转发前必须做完整 `sha256 + sig` 校验，不要只比大小。

---

## 7. 证书与根 CA

- 当前实测链（2026-12-12，`verify.ps1 -CertOnly` 实测 TLS 1.3、剩 64 天）：`givera.qzz.io` → `WE1 / Google Trust Services` → **`GlobalSign ECC Root CA - R4`**（自签，NotAfter 2027-02-15）。
- **根证书（直接复制下面 PEM 进固件，这是本文件的副本，不需要再找别的文件）**：

```
-----BEGIN CERTIFICATE-----
MIIB3DCCAYOgAwIBAgINAgPlfvU/k/2lCSGypjAKBggqhkjOPQQDAjBQMSQwIgYDVQQLExtHbG9i
YWxTaWduIEVDQyBSb290IENBIC0gUjQxEzARBgNVBAoTCkdsb2JhbFNpZ24xEzARBgNVBAMTCkds
b2JhbFNpZ24wHhcNMTIxMTEzMDAwMDAwWhcNMzgwMTE5MDMxNDA3WjBQMSQwIgYDVQQLExtHbG9i
YWxTaWduIEVDQyBSb290IENBIC0gUjQxEzARBgNVBAoTCkdsb2JhbFNpZ24xEzARBgNVBAMTCkds
b2JhbFNpZ24wWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAS4xnnTj2wlDp8uORkcA6SumuU5BwkW
ymOxuYb4ilfBV85C+nOh92VC/x7BALJucw7/xyHlGKSq2XE/qNS5zowdo0IwQDAOBgNVHQ8BAf8E
BAMCAYYwDwYDVR0TAQH/BAUwAwEB/zAdBgNVHQ4EFgQUVLB7rUW44kB/+wpu+74zyTyjhNUwCgYI
KoZIzj0EAwIDRwAwRAIgIk90crlgr/HmnKAWBVBfw147bmF0774BxL4YSFlhgjICICadVGNA3jdg
UM/I2O2dgq43mLyjj0xMqTQrbO/7lZsm
-----END CERTIFICATE-----
```

- 同一份 PEM 也在仓库 [certs/globalsign-ecc-root-r4.pem](certs/globalsign-ecc-root-r4.pem)，两者内容一致（改一处记得同步另一处）。
- Cloudflare 会轮换 CA，建议固件内置 3 个根：`GlobalSign ECC Root CA - R4` + `ISRG Root X1` + `GTS Root R4`。
- 自己检查链的命令：
  ```bash
  openssl s_client -showcerts -connect givera.qzz.io:443 -servername givera.qzz.io </dev/null
  ```
- 证书过期监控：Cloudflare Notifications + 每天跑一次 `docs/ota/verify.ps1 -CertOnly`。

---

## 8. 固件端验收清单

- [ ] 用本仓库 `sign-firmware.ps1` 签的测试固件，设备端 `mbedtls_pk_verify` 返回 0
- [ ] 改 1 个字节的固件 → 验签失败、拒绝刷写、设备照常启动
- [ ] 改 `manifest.sha256` → 校验失败
- [ ] 断网重连后 `Range` 续传成功（看服务器日志有 206）
- [ ] 请求一个不存在的 build → 收到 404 JSON，程序不崩、不刷写
- [ ] 设备时间未同步时 TLS 失败 → 对时后成功（验证 §5.7）

---

## 9. 服务器侧验收（网页 AI 跑）

```powershell
# 不联网校验仓库里的 manifest/versions/全部 .bin/_headers（提交前必跑）
.\docs\ota\verify.ps1 -Local -Env prod -Device s3
.\docs\ota\verify.ps1 -Local -Env prod -Device c3

# 联网验收（DNS/TLS/manifest/固件/Range/SHA/404 + versions.json 及每个 release 的 .bin）
.\docs\ota\verify.ps1 -Env staging -Device s3
.\docs\ota\verify.ps1 -Env staging -Device c3
```

`versions.json` 相关校验：200/JSON/no-store/非 HIT；`schema/device/groups/releases` 结构；排序（groups 顺序 + build 降序）、同 build 唯一、`group_name` 与 groups 一致、`url` 与 build 匹配、`published_at` 格式；manifest build 在 releases 且 size/sha256/sig/url/version 完全一致；每个 release 的 `.bin` HTTP 200、无压缩、长度与 size 一致、SHA-256 一致。旧版 1~7 项检查全部保留。

---

## 10. 改契约的流程

1. 固件 AI 提需求（要什么字段/什么行为）→ 你转给网页 AI。
2. 网页 AI 评估兼容性，能兼容就做（旧 build 保持可下载）；不能兼容就升 CONTRACT 版本并同时公告。
3. **禁止**固件端偷偷改 URL 结构、自己拼 manifest 字段名、或把 `sig` 当成对固件原始字节的签名。

---

## 11. 变更记录

| 版本 | 日期 | 变更 |
| --- | --- | --- |
| **v1.3** | 2026-12-26 | 新增 `<device>/versions.json` 多版本清单（stable/testing/archive 分组，全部历史版本保留）与设备端多版本选装/降级流程（§2.1、§2.2）；manifest.json 11 字段与签名规则完全不变；C3 无 PSRAM 列表约束；服务器 verify/publish 脚本支持 -Group/-Local 与 versions 校验。旧固件无需改动。 |
| **v1.2** | 2026-12-12 | 单文件化（固定路径 + 固定文件名 + raw 链接永远最新）；`sig` 明确钉死 Mode A（行为同 v1.1）；新增 §3.1 已签名测试向量、§4 TLS 1.2/404 实测、§7 内嵌根证书 PEM、§11 本表。**设备端不需要改代码** |
| v1.1 | 2026-12-12 | 托管 R2 → Cloudflare Pages；基址改为 `https://givera.qzz.io`；字段/签名完全不变 |
| v1.0 | 2026-12-12 | 初版契约（R2 + `/clock/` 路径 + Mode A 签名） |

## 12. 回执（固件 AI 验完发回来，方便我这边对账）

```text
设备端验签代码位置（文件/函数）：
实测 build：
实测 URL：
sha256 是否一致（Y/N）：
签名验证结果（OK / 失败原因）：
mbedtls_pk_verify 返回码：
versions.json 已接入（Y/N，分组/排序/回退 manifest/当前版本不可选/降级 min_build 校验）：
遇到的问题：
```
