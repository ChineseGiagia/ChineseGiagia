# OTA 固件端交接契约（CONTRACT-1.1）

> 这份文件是**服务器侧（网页 AI）↔ 固件侧（嵌入式 AI）**之间的唯一契约。
> 服务器侧实现的任何 URL、字段、签名、HTTP 行为，都以本文为准。
> 契约变化必须升版本号（CONTRACT-1.2…）并在两边同时公告；服务器侧保证**向后兼容最近 3 个 build**。
>
> **v1.1 变更（2026-12-12，只改域名/路径，字段和签名完全不变）**：
> 托管从 Cloudflare R2 改成**现有 Cloudflare Pages 站点**（免费、不绑卡），
> 基址由 `https://ota.qzz.io` 改为 **`https://givera.qzz.io`**，路径仍是 `/clock/...`；预发改成 `/clock-staging/...`。
> 设备端只需改一个配置常量 `OTA_BASE = "https://givera.qzz.io/clock"`；证书根不变（`GlobalSign ECC Root CA - R4`）。

---

## 0. 角色边界

| 角色 | 负责 | 不负责 |
| --- | --- | --- |
| 网页 AI（本仓库） | 站点、`docs/ota/` 文档与脚本、`public/clock/` 下的 manifest 生成、发布/回滚、验收脚本 | 不写 ESP32 固件代码 |
| 固件 AI | S3/C3 的 HTTP 客户端、验签、A/B 分区刷写、ESP-NOW 转发、失败回退 | 不改服务器 URL/manifest 格式（要改先提需求，走 §10） |
| 你（人） | 私钥离线备份、把固件交给我发布、拍板上线 | Cloudflare 侧**不用再操作**（不建桶、不绑卡、不装 wrangler） |

---

## 1. URL（永久，发布后不再覆盖）

```
生产 prod : https://givera.qzz.io/clock/s3/manifest.json
            https://givera.qzz.io/clock/s3/firmware/<build>.bin
            https://givera.qzz.io/clock/c3/manifest.json
            https://givera.qzz.io/clock/c3/firmware/<build>.bin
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
| 证书 | 自定义域名证书由 Cloudflare 自动签发；根 CA 见 `docs/ota/certs/` |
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
5. `build <= local_build` → 不升级（除非 `mandatory` 且 `build > local_build`）。
6. `build < min_build` → 拒绝（防止刷回会被封的旧版）。
7. TLS 证书校验**不许跳过**；**先 SNTP 对时再走 TLS**（ESP32 时间不对会直接验不过证书）。
8. C3 刷写前必须检查剩余空间（4MB flash、LittleFS 分区不能删）；空间不够时只提示"有新固件"，不要动分区表。

---

## 6. 两台设备的分工建议（服务器侧视角）

- **C3**：长期在线，负责轮询自己的 manifest；空间够就自己升，不够就置"有新固件"标志。
- **S3**：常不在线，回家连上 WiFi 后：① 检查自己的 manifest 并升级；② 检查 C3 的 manifest，若 C3 还没升，则**下载 C3 固件 → 先按 §3 验签 → 再经 ESP-NOW 转发给 C3**（服务器不区分是谁来下载）。
- S3 转发前必须做完整 `sha256 + sig` 校验，不要只比大小。

---

## 7. 证书与根 CA

- 当前实测链（2026-12-12，`verify.ps1 -CertOnly` 实测 TLS 1.3、剩 64 天）：`givera.qzz.io` → `WE1 / Google Trust Services` → **`GlobalSign ECC Root CA - R4`**（自签，NotAfter 2027-02-15）。
- 根证书已导出：[certs/globalsign-ecc-root-r4.pem](certs/globalsign-ecc-root-r4.pem)。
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
.\docs\ota\verify.ps1 -Env staging -Device s3   # 7 项全过
.\docs\ota\verify.ps1 -Env staging -Device c3
```

---

## 10. 改契约的流程

1. 固件 AI 提需求（要什么字段/什么行为）→ 你转给网页 AI。
2. 网页 AI 评估兼容性，能兼容就做（旧 build 保持可下载）；不能兼容就升 CONTRACT 版本并同时公告。
3. **禁止**固件端偷偷改 URL 结构、自己拼 manifest 字段名、或把 `sig` 当成对固件原始字节的签名。
