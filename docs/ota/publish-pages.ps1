<#
  OTA 发布脚本 —— Cloudflare Pages 免费方案（不需要 R2，不需要绑银行卡）
  -------------------------------------------------------------------
  原理：固件就是仓库里的静态文件，放在 public/clock/<设备>/firmware/<build>.bin。
        git push 后 Cloudflare Pages 自动构建，整个部署原子替换：
        新部署没就绪前，线上仍然是旧部署（旧 manifest + 旧固件都还能下载）。

  用法（在 docs/ota 目录下）：
    .\publish-pages.ps1 -Env staging -Device s3 -FirmwarePath E:\fw\s3.bin `
        -Build 2026121201 -Version 1.1.1 -Notes "修复录像停止问题"
    .\publish-pages.ps1 -Env prod -Device c3 -FirmwarePath E:\fw\c3.bin `
        -Build 2026121201 -Version 1.0.8 -Signature "<固件 AI 给的 base64>" -Notes "..." 
    .\publish-pages.ps1 ... -DryRun      # 只算哈希、写文件、打印计划，不提交不推送
    .\publish-pages.ps1 ... -NoPush      # 提交到本地，不推送（自己看一眼再推）

  发布后等 1~2 分钟，再跑：
    .\verify.ps1 -Env staging -Device s3
#>
[CmdletBinding()]
param(
  [ValidateSet('staging', 'prod')][string]$Env = 'staging',
  [ValidateSet('s3', 'c3')][string]$Device = 's3',
  [Parameter(Mandatory)][string]$FirmwarePath,
  [Parameter(Mandatory)][int64]$Build,
  [Parameter(Mandatory)][string]$Version,
  [string]$Notes = '',
  [string]$Signature = '',
  [int64]$MinBuild = 0,
  [switch]$Mandatory,
  [switch]$DryRun,
  [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
$script:Root = $PSScriptRoot
$repoRoot = (Resolve-Path (Join-Path $script:Root '..\..')).Path
$cfg = Get-Content -LiteralPath (Join-Path $script:Root 'ota.config.json') -Raw -Encoding utf8 | ConvertFrom-Json

if ($cfg.backend -ne 'pages') { throw "ota.config.json 里 backend=$($cfg.backend)，这个脚本只处理 pages；R2 请用 publish.ps1" }

$envCfg = $cfg.environments.$Env
$hostName = [string]$envCfg.host
$basePath = [string]$envCfg.basePath
if ([string]::IsNullOrWhiteSpace($basePath)) { $basePath = '/clock' }
if (-not $basePath.StartsWith('/')) { $basePath = '/' + $basePath }
while ($basePath.Length -gt 1 -and $basePath.EndsWith('/')) { $basePath = $basePath.Substring(0, $basePath.Length - 1) }

$publicDir = Join-Path $repoRoot ([string]$cfg.pages.publicDir)
$publicRel = ([string]$cfg.pages.publicDir).TrimEnd('\/')

function ToRepoRel([string]$relFromPublicRoot) {
  return $publicRel + '/' + $relFromPublicRoot.TrimStart('/')
}

$fwRelFromPublic = "$basePath/$Device/firmware/$Build.bin"
$manRelFromPublic = "$basePath/$Device/manifest.json"
$destFw = Join-Path $publicDir (($fwRelFromPublic.TrimStart('/')) -replace '/', '\')
$destMan = Join-Path $publicDir (($manRelFromPublic.TrimStart('/')) -replace '/', '\')
$fwRelRepo = ToRepoRel $fwRelFromPublic
$manRelRepo = ToRepoRel $manRelFromPublic

# ------------------------------------------------ 1. 校验固件
$src = (Resolve-Path -LiteralPath $FirmwarePath).Path
if (-not $src.EndsWith('.bin', [StringComparison]::OrdinalIgnoreCase)) {
  Write-Warning "固件文件名不是 .bin：$([IO.Path]::GetFileName($src))，仍然继续"
}
$size = (Get-Item -LiteralPath $src).Length
if ($size -le 0) { throw "固件是空文件：$src" }
if ($size -gt 25MB) { throw "固件 $size 字节超过 Pages 单文件 25MiB 上限，这个方案放不下；只能改用 R2/对象存储" }

$sha = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash.ToLowerInvariant()
$url = "https://$hostName$basePath/$Device/firmware/$Build.bin"

Write-Host ""
Write-Host "OTA 发布（Pages）" -ForegroundColor Cyan
Write-Host ("  环境      {0}  ->  https://{1}{2}" -f $Env, $hostName, $basePath)
Write-Host ("  设备      {0}" -f $Device)
Write-Host ("  build     {0}" -f $Build)
Write-Host ("  版本      {0}" -f $Version)
Write-Host ("  大小      {0:N0} 字节" -f $size)
Write-Host ("  sha256    {0}" -f $sha)
Write-Host ("  目标      {0}" -f $fwRelRepo)
if ([string]::IsNullOrWhiteSpace($Signature)) {
  Write-Warning "sig 为空：仅可用于联调，正式发布请带固件 AI 给的签名"
}

# ------------------------------------------------ 2. 准备 manifest（严格按契约：字段顺序 / 2 空格缩进）
function JsonStr([string]$s) {
  if ($null -eq $s) { return '""' }
  return ($s | ConvertTo-Json -Compress)
}
$json = @(
  '{'
  '  "schema": 1,'
  ('  "device": {0},' -f (JsonStr $Device))
  ('  "build": {0},' -f $Build)
  ('  "version": {0},' -f (JsonStr $Version))
  ('  "url": {0},' -f (JsonStr $url))
  ('  "size": {0},' -f $size)
  ('  "sha256": {0},' -f (JsonStr $sha))
  ('  "sig": {0},' -f (JsonStr $Signature))
  ('  "min_build": {0},' -f $MinBuild)
  ('  "mandatory": {0},' -f $(if ($Mandatory) { 'true' } else { 'false' }))
  ('  "notes": {0}' -f (JsonStr $Notes))
  '}'
) -join "`n"
$json += "`n"

# 生成完自检：必须能被解析，且关键字段与输入一致
$check = $json | ConvertFrom-Json
if ([int64]$check.build -ne $Build -or [int64]$check.size -ne $size -or $check.sha256 -ne $sha) {
  throw "manifest 自检失败：build/size/sha256 与输入不一致"
}

# ------------------------------------------------ 3. 备份旧 manifest（回滚用）
$backupDir = Join-Path $script:Root ("backups\$Env\$Device")
if (Test-Path -LiteralPath $destMan) {
  try {
    $old = Get-Content -LiteralPath $destMan -Raw -Encoding utf8 | ConvertFrom-Json
    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $bak = Join-Path $backupDir ("manifest-{0}-{1}.json" -f $old.build, $stamp)
    Copy-Item -LiteralPath $destMan -Destination $bak -Force
    Write-Host ("  旧 manifest 已备份 -> {0}" -f $bak) -ForegroundColor DarkGray
  } catch {
    Write-Warning "旧 manifest 读不出来，跳过备份：$($_.Exception.Message)"
  }
}

# ------------------------------------------------ 4. 写入站点目录
if ($DryRun) {
  Write-Host ""
  Write-Host "[DryRun] 将写入：" -ForegroundColor Yellow
  Write-Host ("  {0}" -f $destFw)
  Write-Host ("  {0}" -f $destMan)
  Write-Host $json
  exit 0
}

New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destFw) | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destMan) | Out-Null
Copy-Item -LiteralPath $src -Destination $destFw -Force
[IO.File]::WriteAllText($destMan, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host ("  已写入 {0} 与 manifest.json" -f $fwRelRepo) -ForegroundColor Green

# ------------------------------------------------ 5. 只保留最近 N 个 build
$keep = [int]$cfg.keepBuilds
if ($keep -lt 1) { $keep = 3 }
$fwDir = Split-Path -Parent $destFw
$olds = Get-ChildItem -LiteralPath $fwDir -Filter '*.bin' -File |
  ForEach-Object {
    if ($_.BaseName -match '^\d+$') {
      [pscustomobject]@{ File = $_; Build = [int64]$_.BaseName }
    }
  } |
  Sort-Object Build -Descending
$toDelete = @($olds | Select-Object -Skip $keep)
foreach ($o in $toDelete) {
  if ($o.Build -eq $Build) { continue }
  Remove-Item -LiteralPath $o.File.FullName -Force
  Write-Host ("  清理旧固件 {0}（仍保留在 git 历史里）" -f $o.File.Name) -ForegroundColor DarkGray
}

# ------------------------------------------------ 6. 提交并推送
$paths = @($fwRelRepo, $manRelRepo)
Push-Location $repoRoot
$prevEap = $ErrorActionPreference
try {
  # git 会把进度写到 stderr，PowerShell 5.1 在 EAP=Stop 下会把它当致命错误（exit 1），这里临时放宽
  $ErrorActionPreference = 'Continue'
  & git add -- $paths 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "git add 失败（exit=$LASTEXITCODE）" }
  $msg = "ota({0}): {1} build {2} ({3})" -f $Env, $Device, $Build, $Version
  & git commit -m $msg -- $paths 2>&1 | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "git commit 失败（exit=$LASTEXITCODE），可能没有变化" }
  if ($NoPush) {
    Write-Host "  已提交到本地，没有推送（-NoPush）" -ForegroundColor Yellow
  } else {
    & git push origin HEAD 2>&1 | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "git push 失败（exit=$LASTEXITCODE）" }
    Write-Host "  已推送，Cloudflare Pages 开始自动部署" -ForegroundColor Green
  }
} finally { $ErrorActionPreference = $prevEap; Pop-Location }

Write-Host ""
Write-Host "下一步：" -ForegroundColor Cyan
Write-Host ("  等 1~2 分钟后执行： .\verify.ps1 -Env {0} -Device {1}" -f $Env, $Device)
Write-Host ("  manifest 地址：    https://{0}{1}/{2}/manifest.json" -f $hostName, $basePath, $Device)
if (-not $NoPush -and -not $DryRun) { Write-Host "  回滚：git revert 本次提交并 push；或把 backups 里的旧 manifest 拷回再发一次" }
