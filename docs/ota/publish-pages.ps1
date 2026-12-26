<#
  OTA 发布脚本 —— Cloudflare Pages 免费方案（不需要 R2，不需要绑银行卡）
  -------------------------------------------------------------------
  原理：固件就是仓库里的静态文件，放在 public/clock/<设备>/firmware/<build>.bin。
        git push 后 Cloudflare Pages 自动构建，整个部署原子替换：
        新部署没就绪前，线上仍然是旧部署（旧 manifest + 旧固件都还能下载）。

  多版本（CONTRACT-1.3，2026-12-26）：
    - 保留 manifest.json（最新版本，11 字段顺序不变），同时维护同目录 versions.json（多版本清单）：
      读旧 versions.json → 保留历史 release（同 build 替换）→ 插入本次条目
      → 按 ota.config.json 的 groups 顺序 + build 降序排序 → 写回。
    - -Group 指定版本分组（默认 stable），必须在 ota.config.json 的 groups 中；
      可选 -GroupName 覆盖该分组显示名（同步更新该组已有 release 的 group_name）。
    - keepBuilds=0 表示全部保留（默认）；>0 时保留最近 N 个 build，
      但 versions.json 引用的 .bin 永不删除。
    - 发布前核对 versions.json 引用的每个历史 .bin 存在且 size/sha256 一致。

  用法（在 docs/ota 目录下）：
    .\publish-pages.ps1 -Env staging -Device s3 -FirmwarePath E:\fw\s3.bin `
        -Build 2026121201 -Version 1.1.1 -Group testing -Notes "修复录像停止问题"
    .\publish-pages.ps1 -Env prod -Device c3 -FirmwarePath E:\fw\c3.bin `
        -Build 2026121201 -Version 1.0.8 -Group stable -Signature "<固件 AI 给的 base64>" -Notes "..."
    .\publish-pages.ps1 ... -Group testing -GroupName "公测版"
    .\publish-pages.ps1 ... -DryRun      # 只算哈希、打印将生成的 manifest/versions，不写文件、不备份、不提交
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
  [string]$Group = 'stable',
  [string]$GroupName = '',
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

# ------------------------------------------------ 0. 分组配置校验
$groupDefs = @($cfg.groups)
if ($groupDefs.Count -eq 0) { throw "ota.config.json 缺少 groups 定义（至少要有 stable/testing/archive）" }
$groupIds = @($groupDefs | ForEach-Object { [string]$_.id })
foreach ($g in $groupDefs) {
  if ([string]::IsNullOrWhiteSpace([string]$g.id) -or [string]::IsNullOrWhiteSpace([string]$g.name)) {
    throw "ota.config.json 的 groups 里有空 id/name"
  }
}
if ($groupIds -notcontains $Group) {
  throw "-Group '$Group' 不合法；ota.config.json 的 groups 只允许：$($groupIds -join ', ')"
}
$groupCfg = @($groupDefs | Where-Object { [string]$_.id -eq $Group })[0]
$groupNameResolved = [string]$groupCfg.name
$groupNameOverride = $false
if (-not [string]::IsNullOrWhiteSpace($GroupName)) {
  $groupNameResolved = $GroupName.Trim()
  $groupNameOverride = $true
}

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
$verRelFromPublic = "$basePath/$Device/versions.json"
$destFw = Join-Path $publicDir (($fwRelFromPublic.TrimStart('/')) -replace '/', '\')
$destMan = Join-Path $publicDir (($manRelFromPublic.TrimStart('/')) -replace '/', '\')
$destVer = Join-Path $publicDir (($verRelFromPublic.TrimStart('/')) -replace '/', '\')
$fwRelRepo = ToRepoRel $fwRelFromPublic
$manRelRepo = ToRepoRel $manRelFromPublic
$verRelRepo = ToRepoRel $verRelFromPublic
$backupDir = Join-Path $script:Root ("backups\$Env\$Device")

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
Write-Host ("  分组      {0}（{1}）" -f $Group, $groupNameResolved)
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

# ------------------------------------------------ 3. 生成/合并 versions.json（多版本清单）
function New-ReleaseEntry {
  param(
    [int64]$BuildValue, [string]$VersionValue, [string]$GroupValue, [string]$GroupNameValue,
    [string]$UrlValue, [int64]$SizeValue, [string]$Sha256Value, [string]$SigValue,
    [int64]$MinBuildValue, [bool]$MandatoryValue, [string]$NotesValue, [string]$PublishedAtValue
  )
  return [pscustomobject]([ordered]@{
    build = [int64]$BuildValue
    version = [string]$VersionValue
    group = [string]$GroupValue
    group_name = [string]$GroupNameValue
    url = [string]$UrlValue
    size = [int64]$SizeValue
    sha256 = [string]$Sha256Value
    sig = [string]$SigValue
    min_build = [int64]$MinBuildValue
    mandatory = [bool]$MandatoryValue
    notes = [string]$NotesValue
    published_at = [string]$PublishedAtValue
  })
}

function Build-VersionsJson {
  param([string]$DeviceName, [string]$UpdatedAt, $Groups, $Releases)
  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add('{')
  $lines.Add('  "schema": 1,')
  $lines.Add(('  "device": {0},' -f (JsonStr $DeviceName)))
  $lines.Add(('  "updated_at": {0},' -f (JsonStr $UpdatedAt)))
  $lines.Add('  "groups": [')
  for ($i = 0; $i -lt $Groups.Count; $i++) {
    $g = $Groups[$i]
    $tail = if ($i -lt $Groups.Count - 1) { ',' } else { '' }
    $lines.Add(('    {{ "id": {0}, "name": {1} }}{2}' -f (JsonStr ([string]$g.id)), (JsonStr ([string]$g.name)), $tail))
  }
  $lines.Add('  ],')
  $lines.Add('  "releases": [')
  for ($i = 0; $i -lt $Releases.Count; $i++) {
    $r = $Releases[$i]
    $tail = if ($i -lt $Releases.Count - 1) { ',' } else { '' }
    $lines.Add('    {')
    $lines.Add(('      "build": {0},' -f ([int64]$r.build)))
    $lines.Add(('      "version": {0},' -f (JsonStr ([string]$r.version))))
    $lines.Add(('      "group": {0},' -f (JsonStr ([string]$r.group))))
    $lines.Add(('      "group_name": {0},' -f (JsonStr ([string]$r.group_name))))
    $lines.Add(('      "url": {0},' -f (JsonStr ([string]$r.url))))
    $lines.Add(('      "size": {0},' -f ([int64]$r.size)))
    $lines.Add(('      "sha256": {0},' -f (JsonStr ([string]$r.sha256))))
    $lines.Add(('      "sig": {0},' -f (JsonStr ([string]$r.sig))))
    $lines.Add(('      "min_build": {0},' -f ([int64]$r.min_build)))
    $lines.Add(('      "mandatory": {0},' -f $(if ([bool]$r.mandatory) { 'true' } else { 'false' })))
    $lines.Add(('      "notes": {0},' -f (JsonStr ([string]$r.notes))))
    $lines.Add(('      "published_at": {0}' -f (JsonStr ([string]$r.published_at))))
    $lines.Add(('    }}{0}' -f $tail))
  }
  $lines.Add('  ]')
  $lines.Add('}')
  return (($lines -join "`n") + "`n")
}

$groupsOut = @()
foreach ($g in $groupDefs) {
  $gid = [string]$g.id
  $gname = [string]$g.name
  if ($groupNameOverride -and $gid -eq $Group) { $gname = $groupNameResolved }
  $groupsOut += [pscustomobject]([ordered]@{ id = $gid; name = $gname })
}
$groupOrder = @{}
for ($i = 0; $i -lt $groupDefs.Count; $i++) { $groupOrder[[string]$groupDefs[$i].id] = $i }
$groupNameById = @{}
foreach ($g in $groupsOut) { $groupNameById[[string]$g.id] = [string]$g.name }

$oldReleases = @()
if (Test-Path -LiteralPath $destVer) {
  try {
    $oldVer = (Get-Content -LiteralPath $destVer -Raw -Encoding utf8) | ConvertFrom-Json
  } catch {
    throw "旧 versions.json 解析失败（$destVer）：$($_.Exception.Message)"
  }
  if ([int]$oldVer.schema -ne 1) { throw "旧 versions.json 的 schema=$($oldVer.schema)，只支持 1：$destVer" }
  if ([string]$oldVer.device -ne $Device) { throw "旧 versions.json 的 device=$($oldVer.device) 与 -Device $Device 不符：$destVer" }
  $oldReleases = @($oldVer.releases)
}

$byBuild = @{}
foreach ($r in $oldReleases) {
  if ($null -eq $r) { continue }
  $b = [int64]$r.build
  if ($b -le 0) { throw "旧 versions.json 有非法 build=$($r.build)" }
  $key = [string]$b
  if ($byBuild.ContainsKey($key)) { throw "旧 versions.json 里 build $b 重复出现，请先手工修复" }
  $rg = [string]$r.group
  if (-not $groupOrder.ContainsKey($rg)) {
    throw "旧 versions.json 里 build $b 的 group '$rg' 不在 ota.config.json 的 groups 中，请先手工修复"
  }
  if ([string]::IsNullOrWhiteSpace([string]$r.url) -or [int64]$r.size -le 0 -or [string]::IsNullOrWhiteSpace([string]$r.sha256)) {
    throw "旧 versions.json 里 build $b 缺少 url/size/sha256"
  }
  $rgn = [string]$r.group_name
  if ([string]::IsNullOrWhiteSpace($rgn)) { $rgn = $groupNameById[$rg] }
  if ($groupNameOverride -and $rg -eq $Group) { $rgn = $groupNameResolved }
  $byBuild[$key] = New-ReleaseEntry -BuildValue $b -VersionValue ([string]$r.version) -GroupValue $rg -GroupNameValue $rgn `
    -UrlValue ([string]$r.url) -SizeValue ([int64]$r.size) -Sha256Value ([string]$r.sha256) -SigValue ([string]$r.sig) `
    -MinBuildValue ([int64]$r.min_build) -MandatoryValue ([bool]$r.mandatory) -NotesValue ([string]$r.notes) -PublishedAtValue ([string]$r.published_at)
}

$now = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
$newRelease = New-ReleaseEntry -BuildValue $Build -VersionValue $Version -GroupValue $Group -GroupNameValue $groupNameResolved `
  -UrlValue $url -SizeValue $size -Sha256Value $sha -SigValue $Signature `
  -MinBuildValue $MinBuild -MandatoryValue ([bool]$Mandatory) -NotesValue $Notes -PublishedAtValue $now
$byBuild[[string]$Build] = $newRelease

$sortedReleases = @($byBuild.Values | Sort-Object @{ Expression = { [int]$groupOrder[[string]$_.group] } }, @{ Expression = { [int64]$_.build }; Descending = $true })
$verJson = Build-VersionsJson -DeviceName $Device -UpdatedAt $now -Groups $groupsOut -Releases $sortedReleases

# versions.json 自检 + 核对被引用的本地 .bin（本次 build 用源文件，其余用站点目录里的历史文件）
$verCheck = $verJson | ConvertFrom-Json
$checkBuilds = @($verCheck.releases | ForEach-Object { [int64]$_.build })
if ($checkBuilds -notcontains $Build) { throw "versions.json 自检失败：找不到 build $Build" }
if ($checkBuilds.Count -ne @($checkBuilds | Select-Object -Unique).Count) { throw "versions.json 自检失败：build 重复" }
$fwDir = Split-Path -Parent $destFw
foreach ($r in $sortedReleases) {
  $rb = [int64]$r.build
  if ($rb -eq $Build) {
    if ([string]$r.sha256 -ne $sha -or [int64]$r.size -ne $size) { throw "versions.json 自检失败：build $Build 与本次固件不一致" }
    continue
  }
  $bf = Join-Path $fwDir ("{0}.bin" -f $rb)
  if (-not (Test-Path -LiteralPath $bf)) {
    throw ("versions.json 引用的历史固件不存在：{0}（build {1}）。请先从 git 历史恢复该 .bin 再发布。" -f $bf, $rb)
  }
  $bi = Get-Item -LiteralPath $bf
  if ($bi.Length -ne [int64]$r.size) {
    throw ("历史固件大小与 versions.json 不一致：{0} 实际 {1}，记录 {2}" -f $bf, $bi.Length, $r.size)
  }
  $bh = (Get-FileHash -LiteralPath $bf -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($bh -ne [string]$r.sha256) { throw ("历史固件 sha256 与 versions.json 不一致：{0}" -f $bf) }
}

# ------------------------------------------------ 4. DryRun：只展示，不写文件/不备份/不提交
if ($DryRun) {
  Write-Host ""
  Write-Host "[DryRun] 不写任何文件、不备份、不提交。将写入：" -ForegroundColor Yellow
  Write-Host ("  {0}" -f $destFw)
  Write-Host ("  {0}" -f $destMan)
  Write-Host ("  {0}" -f $destVer)
  if (Test-Path -LiteralPath $destVer) {
    Write-Host ("  （旧 versions.json 将备份到 {0}）" -f $backupDir) -ForegroundColor DarkGray
  }
  Write-Host ""
  Write-Host "--- manifest.json ---" -ForegroundColor Cyan
  Write-Host $json
  Write-Host "--- versions.json ---" -ForegroundColor Cyan
  Write-Host $verJson
  Write-Host ("  releases 顺序：{0}" -f (($sortedReleases | ForEach-Object { "$($_.build)[$($_.group)]" }) -join ', ')) -ForegroundColor DarkGray
  exit 0
}

# ------------------------------------------------ 4b. 防止把线上最新 build 往回改（只对真实发布）
if (Test-Path -LiteralPath $destMan) {
  $curMan = $null
  try { $curMan = Get-Content -LiteralPath $destMan -Raw -Encoding utf8 | ConvertFrom-Json } catch { Write-Warning ("当前 manifest 读不出来，跳过 build 前进检查：{0}" -f $_.Exception.Message) }
  if ($curMan) {
    if ($Build -lt [int64]$curMan.build) {
      throw ("新 build {0} 小于当前 manifest.build {1}：发布新版本必须用更大的 build，不能把线上版本指针往回改" -f $Build, $curMan.build)
    }
    if ($Build -eq [int64]$curMan.build) {
      Write-Warning ("新 build 与当前 manifest.build 相同（{0}）：将替换 manifest/versions 中该 build 的条目" -f $Build)
    }
  }
}

# ------------------------------------------------ 5. 备份旧 manifest / versions（回滚用）
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
if (Test-Path -LiteralPath $destMan) {
  try {
    $old = Get-Content -LiteralPath $destMan -Raw -Encoding utf8 | ConvertFrom-Json
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $bak = Join-Path $backupDir ("manifest-{0}-{1}.json" -f $old.build, $stamp)
    Copy-Item -LiteralPath $destMan -Destination $bak -Force
    Write-Host ("  旧 manifest 已备份 -> {0}" -f $bak) -ForegroundColor DarkGray
  } catch {
    Write-Warning "旧 manifest 读不出来，跳过备份：$($_.Exception.Message)"
  }
}
if (Test-Path -LiteralPath $destVer) {
  try {
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $bakVer = Join-Path $backupDir ("versions-{0}.json" -f $stamp)
    Copy-Item -LiteralPath $destVer -Destination $bakVer -Force
    Write-Host ("  旧 versions.json 已备份 -> {0}" -f $bakVer) -ForegroundColor DarkGray
  } catch {
    Write-Warning "旧 versions.json 备份失败：$($_.Exception.Message)"
  }
}

# ------------------------------------------------ 6. 写入站点目录
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destFw) | Out-Null
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $destMan) | Out-Null
Copy-Item -LiteralPath $src -Destination $destFw -Force
[IO.File]::WriteAllText($destMan, $json, (New-Object System.Text.UTF8Encoding($false)))
[IO.File]::WriteAllText($destVer, $verJson, (New-Object System.Text.UTF8Encoding($false)))
Write-Host ("  已写入 {0}、manifest.json、versions.json" -f $fwRelRepo) -ForegroundColor Green

# ------------------------------------------------ 7. 保留策略：keepBuilds=0 全部保留；>0 保留最近 N 个 + versions.json 引用的
$keep = 0
if ($null -ne $cfg.keepBuilds) { $keep = [int]$cfg.keepBuilds }
$referenced = @{}
foreach ($r in $sortedReleases) { $referenced[[string]([int64]$r.build)] = $true }
$olds = @(Get-ChildItem -LiteralPath $fwDir -Filter '*.bin' -File |
  ForEach-Object {
    if ($_.BaseName -match '^\d+$') {
      [pscustomobject]@{ File = $_; Build = [int64]$_.BaseName }
    }
  } |
  Sort-Object Build -Descending)
if ($keep -le 0) {
  Write-Host ("  keepBuilds=0：保留全部固件（共 {0} 个 .bin，不清理）" -f $olds.Count) -ForegroundColor DarkGray
} else {
  for ($i = 0; $i -lt $olds.Count; $i++) {
    $o = $olds[$i]
    if ($i -lt $keep) { continue }
    if ($referenced.ContainsKey([string]$o.Build)) { continue }
    if ($o.Build -eq $Build) { continue }
    Remove-Item -LiteralPath $o.File.FullName -Force
    Write-Host ("  清理未被 versions.json 引用的旧固件 {0}（仍保留在 git 历史里）" -f $o.File.Name) -ForegroundColor DarkGray
  }
}

# ------------------------------------------------ 8. 提交并推送
$paths = @($fwRelRepo, $manRelRepo, $verRelRepo)
Push-Location $repoRoot
$prevEap = $ErrorActionPreference
try {
  # git 会把进度写到 stderr，PowerShell 5.1 在 EAP=Stop 下会把它当致命错误（exit 1），这里临时放宽
  $ErrorActionPreference = 'Continue'
  & git add -- $paths 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "git add 失败（exit=$LASTEXITCODE）" }
  $msg = "ota({0}): {1} build {2} ({3}) [{4}]" -f $Env, $Device, $Build, $Version, $Group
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
Write-Host ("  versions 地址：    https://{0}{1}/{2}/versions.json" -f $hostName, $basePath, $Device)
if (-not $NoPush -and -not $DryRun) { Write-Host "  回滚：git revert 本次提交并 push；或把 backups 里的旧 manifest/versions 拷回再发一次" }
