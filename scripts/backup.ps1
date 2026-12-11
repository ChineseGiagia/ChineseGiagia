# Givera 元器件库存 —— 本地备份脚本
#
# 作用：从网站把库存全量导出到本地（JSON 含出入库流水 + CSV 方便 Excel 打开）。
# 用法：
#   1. 在后台 /admin/devices 建一个令牌（勾选「备份读取」）
#   2. 第一次：setx GIVERA_DEVICE_TOKEN "dvt_xxxx"   （设置完重开终端）
#   3. 手动跑：pwsh -File .\scripts\backup.ps1
#   4. 自动跑：见 docs/02-使用-库存与备份.md 里的计划任务步骤
#
# 说明：只读，不会改线上数据。

param(
  [string]$BaseUrl = "https://givera.qzz.io",
  [string]$Token   = $env:GIVERA_DEVICE_TOKEN,
  [string]$OutDir  = "$env:USERPROFILE\GiveraBackup",
  [int]$KeepDays   = 60
)

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($Token)) {
  Write-Error "缺少设备令牌：先设置环境变量 GIVERA_DEVICE_TOKEN（后台 /admin/devices 里创建）。"
  exit 2
}
if ($BaseUrl.EndsWith("/")) { $BaseUrl = $BaseUrl.TrimEnd("/") }

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$day   = Get-Date -Format "yyyyMMdd"
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

$headers = @{ "X-Device-Token" = $Token }
$log = Join-Path $OutDir "backup.log"

function Write-Log($msg) {
  $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
  Write-Host $line
  Add-Content -Path $log -Value $line -Encoding UTF8
}

try {
  $jsonPath = Join-Path $OutDir "components-$day.json"
  $csvPath  = Join-Path $OutDir "components-$day.csv"

  # 同一天多次运行会覆盖当天文件（git 式快照不合适，库存是全量数据）
  $resp = Invoke-WebRequest -Uri "$BaseUrl/api/components-export?format=json" `
    -Headers $headers -UseBasicParsing -TimeoutSec 60
  if ($resp.StatusCode -ne 200) { throw "HTTP $($resp.StatusCode)" }
  $payload = $resp.Content
  Set-Content -Path $jsonPath -Value $payload -Encoding UTF8 -NoNewline

  $parsed = $payload | ConvertFrom-Json
  $counts = $parsed.counts

  $csvResp = Invoke-WebRequest -Uri "$BaseUrl/api/components-export?format=csv" `
    -Headers $headers -UseBasicParsing -TimeoutSec 60
  if ($csvResp.StatusCode -ne 200) { throw "CSV HTTP $($csvResp.StatusCode)" }
  Set-Content -Path $csvPath -Value $csvResp.Content -Encoding UTF8

  Write-Log ("OK 元器件 {0} 条 / 流水 {1} 条 -> {2}" -f $counts.components, $counts.movements, $OutDir)

  # 清理过期备份
  $cutoff = (Get-Date).AddDays(-$KeepDays)
  Get-ChildItem -Path $OutDir -File |
    Where-Object { $_.Name -match '^components-\d{8}\.(json|csv)$' -and $_.LastWriteTime -lt $cutoff } |
    ForEach-Object { Remove-Item $_.FullName -Force; Write-Log "删除过期备份 $($_.Name)" }

  exit 0
}
catch {
  Write-Log "FAILED: $($_.Exception.Message)"
  exit 1
}
