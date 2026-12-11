# docs —— 工程文档索引

> 这里放**不对外发布**的工程文档（`public/` 之外，Cloudflare Pages 不会发布）。
> 想在手机上查看，需要先做「文档库」页面（见 `devlog.md` 阶段 4）。

| 文件 | 内容 |
|---|---|
| [00-现状-网站结构.md](./00-现状-网站结构.md) | 全站目录、页面权限、接口清单、表结构、环境变量、部署链路、已知问题 |
| [01-需求-元器件库存系统.md](./01-需求-元器件库存系统.md) | 需求拆解、数据模型、手机/电脑/开发板三端方案、备份策略、路线图、已拍板决策 |
| [02-使用-库存与备份.md](./02-使用-库存与备份.md) | **怎么操作**：库存页用法、设备令牌、Windows 自动备份、恢复办法、开发板选型、部署清单 |
| [devlog.md](./devlog.md) | 逐次改动日志 + 滚动待办 |

## 快速结论（2026-12-11 更新）

- 网站 = Cloudflare Pages + Functions + D1 + GitHub 当文件仓库，纯 HTML/原生 JS。
- 原有「私人数据」只是 notes（名称/描述/图片），撑不起库存；现已另建库存系统。
- 已落地并部署（域 `givera.qzz.io`）：
  - `components` / `stock_movements` / `device_tokens` / `component_files` / `login_attempts` / `rate_limits` 六张表（全部惰性建表，无需手动 SQL）
  - `/api/components`、`/api/components/<id>`、`/api/components/<id>/stock`、`/api/components/<id>/files`（附件）、`/api/components-export`、`/api/device-tokens`
  - `/admin/inventory`（手机可用，带图片/技术文件附件、改数量需「确定」）、`/admin/devices`（令牌管理）
  - `scripts/backup.ps1` 本地日备份
  - 安全：管理员密码改环境变量（旧账号后门已删）、`/api/data` 加鉴权、登录锁定、发信/验证码限流
- 附件存储（自动分档，不用选）：≤1.8MB 进 D1 BLOB（私有）；绑了 R2（变量名 `BUCKET`）→ ≤50MB 存 R2（私有）；没 R2 但配了 `GH_TOKEN` → ≤60MB 存 GitHub Release（⚠ 仓库公开）；前端上传图片会自动压缩到 <900KB。
- 图片自动存三份：原图 / 预览图（点开用，≤320KB）/ 缩略图（列表用，≤60KB），老图可在附件面板一键补齐。
- 下一步：录一批真实数据试一周 → 再决定开发板型号（建议先拿旧手机当看板试）。
