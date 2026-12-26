<#
  OTA 线上验证脚本：逐条检查「硬性要求」
  ---------------------------------------------------------------
    .\verify.ps1 -Env staging -Device s3
    .\verify.ps1 -Env prod -Device c3 -KeepTemp
    .\verify.ps1 -Env prod -Device s3 -Local        # 离线校验仓库 public/...（不联网，适合提交前）
    .\verify.ps1 -Env prod -Device s3 -SkipVersions # 跳过 versions.json 多版本检查（兼容旧部署）
    .\verify.ps1 -Env prod -Device s3 -SkipThemes   # 跳过主题中心检查

  主题中心（themes）只部署在生产 /clock/themes/（固定契约路径）；-Env staging 时自动跳过。

  检查项（默认在线，原有 1~7 项保留）：
    1. 域名有 IPv4 A 记录
    2. TLS 1.2+ 可用，证书链完整，证书剩余天数
    3. manifest：200 / application/json / no-store / 字段合法
    4. 固件：200 / 准确 Content-Length / octet-stream / 无压缩 / Accept-Ranges
    5. Range：206 + Content-Range
    6. 整包 SHA-256 与 manifest 一致
    7. 不存在的路径返回 404（不是 200 HTML）
    8. versions.json：200 / json / no-store / schema、device、groups、releases、排序合法
    9. versions.json 每个 release 的 .bin：可达 / size / sha256 与条目一致
   10. manifest 的 build 在 versions.json releases 中，且 size/sha256/sig/url/version 一致
   11. themes/index.json（仅 prod）：200 / json / no-store / 结构合法
   12. themes 每个主题：theme.json 200+size+sha256+no-store+字段合法；files[] 与 preview.jpg 可下载且 size/sha256 匹配、Content-Type 正确、可缓存
  -Local：不联网，校验仓库里的 manifest.json、versions.json、每个 release 的 .bin、_headers，以及 themes（仅 prod）。
#>
[CmdletBinding()]
param(
  [ValidateSet('staging', 'prod')][string]$Env = 'staging',
  [ValidateSet('s3', 'c3')][string]$Device = 's3',
  [switch]$KeepTemp,
  [switch]$CertOnly,
  [switch]$Local,
  [switch]$SkipVersions,
  [switch]$SkipThemes
)

$ErrorActionPreference = 'Continue'
$script:Root = $PSScriptRoot
$repoRoot = (Resolve-Path (Join-Path $script:Root '..\..')).Path
$cfg = Get-Content -LiteralPath (Join-Path $script:Root 'ota.config.json') -Raw -Encoding utf8 | ConvertFrom-Json
$hostName = $cfg.environments.$Env.host
$basePath = $cfg.environments.$Env.basePath
if ([string]::IsNullOrWhiteSpace([string]$basePath)) { $basePath = '/clock' }
if (-not $basePath.StartsWith('/')) { $basePath = '/' + $basePath }
while ($basePath.Length -gt 1 -and $basePath.EndsWith('/')) { $basePath = $basePath.Substring(0, $basePath.Length - 1) }
$results = New-Object System.Collections.ArrayList

function Check([string]$name, [scriptblock]$body) {
  Write-Host ("{0,-46}" -f $name) -NoNewline
  try {
    $detail = & $body
    [void]$results.Add([pscustomobject]@{ name = $name; ok = $true; detail = [string]$detail })
    Write-Host "PASS" -ForegroundColor Green
    if ($detail) { Write-Host ("    " + $detail) -ForegroundColor DarkGray }
  } catch {
    [void]$results.Add([pscustomobject]@{ name = $name; ok = $false; detail = $_.Exception.Message })
    Write-Host "FAIL" -ForegroundColor Red
    Write-Host ("    " + $_.Exception.Message) -ForegroundColor DarkGray
  }
}

function DoCurl {
  param([string[]]$A)
  $old = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { $out = & curl.exe @A 2>$null } finally { $ErrorActionPreference = $old }
  $ex = $LASTEXITCODE
  if ($ex -ne 0) { throw "curl 失败（exit=$ex，可能是域名解析/TLS/网络问题）：$($A -join ' ')" }
  $code = 0
  if ($out) { $code = [int]($out | Select-Object -Last 1) }
  return @{ code = $code; exit = $ex }
}

function Headers([string]$file) {
  $h = @{}
  foreach ($line in (Get-Content -LiteralPath $file -Raw -Encoding utf8 -ErrorAction SilentlyContinue) -split "`r?`n") {
    if ($line -match '^(?<k>[A-Za-z0-9\-]+):\s*(?<v>.*)$') { $h[$Matches.k.ToLowerInvariant()] = $Matches.v.Trim() }
  }
  return $h
}

function TempPath([string]$ext = '.tmp') { Join-Path ([IO.Path]::GetTempPath()) ('otav-' + [guid]::NewGuid().ToString('N') + $ext) }

function Assert-ManifestObject($m) {
  if ($null -eq $m) { throw "manifest 没取到" }
  foreach ($f in 'schema', 'device', 'build', 'version', 'url', 'size', 'sha256', 'sig', 'min_build', 'mandatory', 'notes') {
    if ($null -eq $m.PSObject.Properties[$f]) { throw "缺字段 $f" }
  }
  if ($m.schema -ne 1) { throw "schema=$($m.schema)" }
  if ($m.device -notin @('s3', 'c3')) { throw "device=$($m.device)" }
  if ($m.device -ne $Device) { throw "device=$($m.device)，但这个 URL 是 $Device 的" }
  if ([long]$m.build -le 0) { throw "build=$($m.build)" }
  if ($m.sha256 -notmatch '^[0-9a-f]{64}$') { throw "sha256 不是 64 位十六进制：$($m.sha256)" }
  if ([long]$m.size -le 0) { throw "size=$($m.size)" }
  if ([long]$m.min_build -gt [long]$m.build) { throw "min_build($($m.min_build)) > build($($m.build))" }
  if (-not ([string]$m.url).StartsWith('https://')) { throw "url 不是 https" }
  if (-not ($m.mandatory -is [bool])) { throw "mandatory 不是布尔" }
  if ([string]::IsNullOrWhiteSpace([string]$m.sig)) { return "注意：sig 为空（仅测试可以，上线必须签）" }
  return "build=$($m.build) version=$($m.version) size=$($m.size)"
}

function Get-GroupIndexOf($groups, [string]$gid) {
  for ($i = 0; $i -lt $groups.Count; $i++) {
    if ([string]$groups[$i].id -eq $gid) { return $i }
  }
  return -1
}

function Assert-VersionsObject($v) {
  if ($null -eq $v) { throw "versions.json 没取到" }
  foreach ($f in 'schema', 'device', 'updated_at', 'groups', 'releases') {
    if ($null -eq $v.PSObject.Properties[$f]) { throw "versions.json 缺字段 $f" }
  }
  if ([int]$v.schema -ne 1) { throw "schema=$($v.schema)，期望 1" }
  if ($v.device -notin @('s3', 'c3')) { throw "device=$($v.device)" }
  if ($v.device -ne $Device) { throw "device=$($v.device)，但这个 URL 是 $Device 的" }
  if ([string]::IsNullOrWhiteSpace([string]$v.updated_at)) { throw "updated_at 为空" }
  $groups = @($v.groups)
  if ($groups.Count -lt 1) { throw "groups 为空" }
  $ids = @()
  foreach ($g in $groups) {
    if ([string]::IsNullOrWhiteSpace([string]$g.id)) { throw "groups 有空 id" }
    if ([string]::IsNullOrWhiteSpace([string]$g.name)) { throw "groups 有空 name（id=$($g.id)）" }
    if ($ids -contains [string]$g.id) { throw "groups 的 id 重复：$($g.id)" }
    $ids += [string]$g.id
  }
  $releases = @($v.releases)
  if ($releases.Count -lt 1) { throw "releases 为空" }
  $seen = @{}
  $prevGroupIdx = -1
  $prevBuild = [int64]0
  foreach ($r in $releases) {
    $b = [int64]$r.build
    foreach ($f in 'build', 'version', 'group', 'group_name', 'url', 'size', 'sha256', 'sig', 'min_build', 'mandatory', 'notes', 'published_at') {
      if ($null -eq $r.PSObject.Properties[$f]) { throw "release 缺字段 $f（build=$b）" }
    }
    if ($b -le 0) { throw "release build 非法：$($r.build)" }
    if ($seen.ContainsKey([string]$b)) { throw "release build 重复：$b" }
    $seen[[string]$b] = $true
    if ([string]::IsNullOrWhiteSpace([string]$r.version)) { throw "build $b 的 version 为空" }
    $gidx = Get-GroupIndexOf $groups ([string]$r.group)
    if ($gidx -lt 0) { throw "build $b 的 group '$($r.group)' 不在 groups 中" }
    if ([string]::IsNullOrWhiteSpace([string]$r.group_name)) { throw "build $b 缺 group_name" }
    if ([string]$r.group_name -ne [string]$groups[$gidx].name) { throw "build $b 的 group_name='$($r.group_name)' 与 groups 中 '$($groups[$gidx].name)' 不一致" }
    $expectedUrl = "https://$hostName$basePath/$Device/firmware/$b.bin"
    if ([string]$r.url -ne $expectedUrl) { throw "build $b 的 url=$($r.url)，期望 $expectedUrl" }
    if ([long]$r.size -le 0) { throw "build $b 的 size 非法：$($r.size)" }
    if ([string]$r.sha256 -notmatch '^[0-9a-f]{64}$') { throw "build $b 的 sha256 不是 64 位小写十六进制" }
    if ([string]::IsNullOrWhiteSpace([string]$r.sig)) { throw "build $b 的 sig 为空" }
    if ([long]$r.min_build -lt 0 -or [long]$r.min_build -gt $b) { throw "build $b 的 min_build=$($r.min_build) 非法" }
    if (-not ($r.mandatory -is [bool])) { throw "build $b 的 mandatory 不是布尔" }
    if ([string]$r.published_at -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$') { throw "build $b 的 published_at 格式非法：$($r.published_at)" }
    # 排序：分组顺序递增；同组 build 严格降序
    if ($gidx -lt $prevGroupIdx) { throw "releases 顺序不符合 groups 顺序（build $b 的 group '$($r.group)' 位置错误）" }
    if ($gidx -eq $prevGroupIdx -and $b -ge $prevBuild) { throw "同一分组内 build 未按降序排列（build $b 出现在 build $prevBuild 之后）" }
    $prevGroupIdx = $gidx
    $prevBuild = $b
  }
  return @{ groups = $groups.Count; releases = $releases.Count }
}

function Assert-ManifestInVersions($m, $v) {
  if ($null -eq $m) { throw "manifest 没取到" }
  if ($null -eq $v) { throw "versions.json 没取到" }
  $hit = @($v.releases | Where-Object { [int64]$_.build -eq [int64]$m.build })
  if ($hit.Count -ne 1) { throw "versions.json 里没有 manifest 的 build $($m.build)" }
  $r = $hit[0]
  if ([long]$r.size -ne [long]$m.size) { throw "build $($m.build) 的 size 与 manifest 不一致" }
  if ([string]$r.sha256 -ne [string]$m.sha256) { throw "build $($m.build) 的 sha256 与 manifest 不一致" }
  if ([string]$r.url -ne [string]$m.url) { throw "build $($m.build) 的 url 与 manifest 不一致" }
  if ([string]$r.sig -ne [string]$m.sig) { throw "build $($m.build) 的 sig 与 manifest 不一致" }
  if ([string]$r.version -ne [string]$m.version) { throw "build $($m.build) 的 version 与 manifest 不一致" }
  return "manifest build=$($m.build) 已收录"
}

function Get-HeaderRule($lines, [string]$path) {
  $idx = -1
  for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^\S' -and $lines[$i].Trim() -eq $path) { $idx = $i; break }
  }
  if ($idx -lt 0) { return $null }
  $h = @{}
  for ($i = $idx + 1; $i -lt $lines.Count; $i++) {
    $ln = $lines[$i]
    if ($ln -match '^\S') { break }
    if ($ln -match '^\s+([A-Za-z0-9\-]+):\s*(.*)$') { $h[$Matches[1].ToLowerInvariant()] = $Matches[2].Trim() }
  }
  return $h
}

function Test-SafeThemeRel([string]$rel, [string]$id) {
  if ([string]::IsNullOrWhiteSpace($rel)) { return $false }
  if ($rel.StartsWith('/') -or $rel.Contains('\') -or $rel.Contains('..')) { return $false }
  if ($rel -notmatch '^themes/[a-z0-9][a-z0-9-]*/[A-Za-z0-9._/-]+$') { return $false }
  if ($rel.IndexOf('//') -ge 0) { return $false }
  return $rel.StartsWith("themes/$id/")
}

function Get-ThemeContentType([string]$rel) {
  $ext = [IO.Path]::GetExtension($rel).ToLowerInvariant()
  switch ($ext) {
    '.jpg'  { return 'image/jpeg' }
    '.jpeg' { return 'image/jpeg' }
    '.png'  { return 'image/png' }
    default { return 'application/octet-stream' }
  }
}

function Assert-ThemeIndex($idx) {
  if ($null -eq $idx) { throw "themes/index.json 没取到" }
  foreach ($f in 'schema', 'device', 'updated_at', 'themes') {
    if ($null -eq $idx.PSObject.Properties[$f]) { throw "themes/index.json 缺字段 $f" }
  }
  if ([int]$idx.schema -ne 1) { throw "themes/index.json schema=$($idx.schema)，期望 1" }
  if ([string]$idx.device -ne 's3') { throw "themes/index.json device=$($idx.device)，期望 s3" }
  if ([string]$idx.updated_at -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$') { throw "themes/index.json updated_at 格式非法：$($idx.updated_at)" }
  $themes = @($idx.themes)
  if ($themes.Count -lt 1) { throw "themes/index.json 的 themes 为空" }
  $seen = @{}
  foreach ($t in $themes) {
    foreach ($f in 'id', 'name', 'version', 'description', 'manifest', 'preview', 'size', 'sha256', 'updated_at') {
      if ($null -eq $t.PSObject.Properties[$f]) { throw "theme 条目缺字段 $f" }
    }
    $id = [string]$t.id
    if ($id -notmatch '^[a-z0-9][a-z0-9-]{0,31}$') { throw "theme id 非法：$id" }
    if ($seen.ContainsKey($id)) { throw "theme id 重复：$id" }
    $seen[$id] = $true
    if ([string]::IsNullOrWhiteSpace([string]$t.name)) { throw "theme $id 的 name 为空" }
    if ([string]::IsNullOrWhiteSpace([string]$t.version)) { throw "theme $id 的 version 为空" }
    if ([string]::IsNullOrWhiteSpace([string]$t.description)) { throw "theme $id 的 description 为空" }
    $wantMan = "themes/$id/theme.json"
    $wantPrev = "themes/$id/preview.jpg"
    if ([string]$t.manifest -ne $wantMan) { throw "theme $id 的 manifest=$($t.manifest)，期望 $wantMan" }
    if ([string]$t.preview -ne $wantPrev) { throw "theme $id 的 preview=$($t.preview)，期望 $wantPrev" }
    if ([long]$t.size -le 0 -or [long]$t.size -gt 4096) { throw "theme $id 的 theme.json size 非法：$($t.size)" }
    if ([string]$t.sha256 -notmatch '^[0-9a-f]{64}$') { throw "theme $id 的 sha256 不是 64 位小写十六进制" }
    if ([string]$t.updated_at -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$') { throw "theme $id 的 updated_at 格式非法：$($t.updated_at)" }
  }
  return @{ themes = $themes.Count }
}

function Assert-ThemeObject($t, [string]$wantId) {
  if ($null -eq $t) { throw "theme $wantId 的 theme.json 没取到" }
  foreach ($f in 'schema', 'id', 'name', 'version', 'author', 'description', 'palette', 'font', 'icon', 'animation', 'wallpaper', 'files') {
    if ($null -eq $t.PSObject.Properties[$f]) { throw "theme $wantId 的 theme.json 缺字段 $f" }
  }
  if ([int]$t.schema -ne 1) { throw "theme $wantId 的 schema=$($t.schema)，期望 1" }
  if ([string]$t.id -ne $wantId) { throw "theme.json 的 id=$($t.id)，期望 $wantId" }
  foreach ($f in 'name', 'version', 'author', 'description') {
    if ([string]::IsNullOrWhiteSpace([string]$t.$f)) { throw "theme $wantId 的 $f 为空" }
  }
  $paletteKeys = 'bg', 'card', 'card2', 'border', 'text', 'sub', 'accent', 'accent2', 'green', 'yellow', 'red', 'cyan'
  foreach ($k in $paletteKeys) {
    if ($null -eq $t.palette.PSObject.Properties[$k]) { throw "theme $wantId 的 palette 缺 $k" }
    if ([string]$t.palette.$k -notmatch '^#[0-9A-Fa-f]{6}$') { throw "theme $wantId 的 palette.$k 不是 #RRGGBB：$($t.palette.$k)" }
  }
  if ($null -eq $t.font.PSObject.Properties['scale']) { throw "theme $wantId 的 font 缺 scale" }
  if ([double]$t.font.scale -le 0) { throw "theme $wantId 的 font.scale 非法：$($t.font.scale)" }
  if ([string]::IsNullOrWhiteSpace([string]$t.icon.style)) { throw "theme $wantId 的 icon.style 为空" }
  if ([string]::IsNullOrWhiteSpace([string]$t.animation.style)) { throw "theme $wantId 的 animation.style 为空" }
  if ([double]$t.animation.duration_ms -le 0) { throw "theme $wantId 的 animation.duration_ms 非法：$($t.animation.duration_ms)" }
  if ([string]::IsNullOrWhiteSpace([string]$t.animation.easing)) { throw "theme $wantId 的 animation.easing 为空" }
  $wp = $t.wallpaper
  foreach ($f in 'file', 'width', 'height', 'format', 'size', 'sha256', 'preview') {
    if ($null -eq $wp.PSObject.Properties[$f]) { throw "theme $wantId 的 wallpaper 缺 $f" }
  }
  if ([int]$wp.width -ne 320 -or [int]$wp.height -ne 240) { throw "theme $wantId 的 wallpaper 尺寸为 $($wp.width)x$($wp.height)，期望 320x240" }
  if ([string]$wp.format -ne 'rgb565le') { throw "theme $wantId 的 wallpaper.format=$($wp.format)，期望 rgb565le" }
  if ([long]$wp.size -ne 153600) { throw "theme $wantId 的 wallpaper.size=$($wp.size)，期望 153600" }
  if ([string]$wp.sha256 -notmatch '^[0-9a-f]{64}$') { throw "theme $wantId 的 wallpaper.sha256 不是 64 位小写十六进制" }
  if (-not (Test-SafeThemeRel ([string]$wp.file) $wantId)) { throw "theme $wantId 的 wallpaper.file 路径非法：$($wp.file)" }
  $wantPrev = "themes/$wantId/preview.jpg"
  if ([string]$wp.preview -ne $wantPrev) { throw "theme $wantId 的 wallpaper.preview=$($wp.preview)，期望 $wantPrev" }
  $files = @($t.files)
  if ($files.Count -lt 1) { throw "theme $wantId 的 files 为空" }
  $seen = @{}
  foreach ($f in $files) {
    foreach ($k in 'path', 'size', 'sha256') {
      if ($null -eq $f.PSObject.Properties[$k]) { throw "theme $wantId 的 files 条目缺字段 $k" }
    }
    $rel = [string]$f.path
    if (-not (Test-SafeThemeRel $rel $wantId)) { throw "theme $wantId 的 files 路径非法：$rel" }
    if ($seen.ContainsKey($rel)) { throw "theme $wantId 的 files 路径重复：$rel" }
    $seen[$rel] = $f
    if ([long]$f.size -le 0) { throw "theme $wantId 的 $rel size 非法：$($f.size)" }
    if ([string]$f.sha256 -notmatch '^[0-9a-f]{64}$') { throw "theme $wantId 的 $rel sha256 不是 64 位小写十六进制" }
  }
  if (-not $seen.ContainsKey([string]$wp.file)) { throw "theme $wantId 的 wallpaper.file 不在 files 中：$($wp.file)" }
  $wf = $seen[[string]$wp.file]
  if ([long]$wf.size -ne [long]$wp.size) { throw "theme $wantId 的 wallpaper.size 与 files 中不一致" }
  if ([string]$wf.sha256 -ne [string]$wp.sha256) { throw "theme $wantId 的 wallpaper.sha256 与 files 中不一致" }
  return "palette=$($paletteKeys.Count) files=$($files.Count) wallpaper=$([long]$wp.size) 字节"
}

function Write-Summary([string]$label) {
  Write-Host ""
  $failed = @($results | Where-Object { -not $_.ok })
  Write-Host ("{0}：{1}/{2} 通过" -f $label, ($results.Count - $failed.Count), $results.Count) -ForegroundColor $(if ($failed.Count) { 'Red' } else { 'Green' })
  if ($failed.Count) {
    Write-Host "失败项：" -ForegroundColor Red
    $failed | ForEach-Object { Write-Host ("  - " + $_.name + " : " + $_.detail) -ForegroundColor Red }
    exit 1
  }
}

# ================================================================ Local 模式（不联网）
if ($Local) {
  Write-Host ""
  Write-Host "OTA 本地校验（不联网）：$Env  device=$Device" -ForegroundColor Cyan
  Write-Host ""
  $publicDir = Join-Path $repoRoot ([string]$cfg.pages.publicDir)
  $localRel = ($basePath.TrimStart('/') + '/' + $Device)
  $localDir = Join-Path $publicDir ($localRel -replace '/', '\')
  $localMan = Join-Path $localDir 'manifest.json'
  $localVer = Join-Path $localDir 'versions.json'
  $localFwDir = Join-Path $localDir 'firmware'
  $script:localManObj = $null
  $script:localVerObj = $null

  Check '本地 manifest.json 字段合法' {
    if (-not (Test-Path -LiteralPath $localMan)) { throw "缺少 $localMan" }
    $m = (Get-Content -LiteralPath $localMan -Raw -Encoding utf8) | ConvertFrom-Json
    $detail = Assert-ManifestObject $m
    $script:localManObj = $m
    return $detail
  }

  Check '本地 versions.json 结构/排序合法' {
    if (-not (Test-Path -LiteralPath $localVer)) { throw "缺少 $localVer" }
    $v = (Get-Content -LiteralPath $localVer -Raw -Encoding utf8) | ConvertFrom-Json
    $info = Assert-VersionsObject $v
    $script:localVerObj = $v
    return "groups=$($info.groups) releases=$($info.releases)"
  }

  Check '_headers 给 versions.json 配 no-store' {
    $hf = Join-Path $publicDir '_headers'
    if (-not (Test-Path -LiteralPath $hf)) { throw "缺少 $hf" }
    $lines = @(Get-Content -LiteralPath $hf -Encoding utf8)
    $target = "$basePath/$Device/versions.json"
    $idx = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
      if ($lines[$i].Trim() -eq $target) { $idx = $i; break }
    }
    if ($idx -lt 0) { throw "_headers 缺少规则 $target" }
    $cc = $null
    for ($i = $idx + 1; $i -lt $lines.Count; $i++) {
      $ln = $lines[$i]
      if ($ln -match '^\S') { break }
      if ($ln -match '^\s+Cache-Control:\s*(.+)$') { $cc = $Matches[1].Trim() }
    }
    if (-not $cc -or $cc -notmatch 'no-store') { throw "$target 的 Cache-Control=$cc，缺 no-store" }
    return "Cache-Control=$cc"
  }

  if ($script:localVerObj) {
    foreach ($rel in @($script:localVerObj.releases)) {
      $script:curRel = $rel
      Check ("本地 release {0} .bin：存在 / size / sha256" -f [int64]$rel.build) {
        $r = $script:curRel
        $bf = Join-Path $localFwDir ("{0}.bin" -f [int64]$r.build)
        if (-not (Test-Path -LiteralPath $bf)) { throw "缺少 $bf" }
        $len = (Get-Item -LiteralPath $bf).Length
        if ($len -ne [long]$r.size) { throw "大小 $len，release.size=$($r.size)" }
        $h = (Get-FileHash -LiteralPath $bf -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($h -ne [string]$r.sha256) { throw "sha256=$h，release=$($r.sha256)" }
        return "$len 字节，sha256=$($h.Substring(0, 16))…"
      }
    }
  }

  Check 'manifest 的 build 在 versions.json 中' {
    return (Assert-ManifestInVersions $script:localManObj $script:localVerObj)
  }

  if ($Env -eq 'prod' -and -not $SkipThemes) {
    $themesRoot = Join-Path $publicDir 'clock\themes'
    $localThemeIndex = Join-Path $themesRoot 'index.json'
    $script:localThemeIdx = $null
    $script:localThemeObjs = @{}

    Check '本地 themes/index.json 结构合法' {
      if (-not (Test-Path -LiteralPath $localThemeIndex)) { throw "缺少 $localThemeIndex" }
      $idx = (Get-Content -LiteralPath $localThemeIndex -Raw -Encoding utf8) | ConvertFrom-Json
      $info = Assert-ThemeIndex $idx
      $script:localThemeIdx = $idx
      return "themes=$($info.themes)"
    }

    if ($script:localThemeIdx) {
      foreach ($th in @($script:localThemeIdx.themes)) {
        $script:curTheme = $th
        $script:curThemeId = [string]$th.id
        Check ("本地 theme {0} theme.json：存在 / size / sha256 / 字段" -f $script:curThemeId) {
          $t = $script:curTheme
          $tid = $script:curThemeId
          if (-not (Test-SafeThemeRel ([string]$t.manifest) $tid)) { throw "manifest 路径非法：$($t.manifest)" }
          $tf = Join-Path $themesRoot ((([string]$t.manifest).Substring(7)) -replace '/', '\')
          if (-not (Test-Path -LiteralPath $tf)) { throw "缺少 $tf" }
          $bytes = [IO.File]::ReadAllBytes($tf)
          if ($bytes.Length -ne [long]$t.size) { throw "theme.json 大小 $($bytes.Length)，index.size=$($t.size)" }
          if ($bytes.Length -gt 4096) { throw "theme.json 超过 4KB（$($bytes.Length) 字节）" }
          $sha = (Get-FileHash -LiteralPath $tf -Algorithm SHA256).Hash.ToLowerInvariant()
          if ($sha -ne [string]$t.sha256) { throw "theme.json sha256=$sha，index=$($t.sha256)" }
          $obj = ([Text.Encoding]::UTF8.GetString($bytes)) | ConvertFrom-Json
          $detail = Assert-ThemeObject $obj $tid
          if ([string]$obj.wallpaper.preview -ne [string]$t.preview) { throw "theme.json wallpaper.preview=$($obj.wallpaper.preview)，index.preview=$($t.preview)" }
          $script:localThemeObjs[$tid] = $obj
          return "size=$($bytes.Length) sha256=$($sha.Substring(0, 16))… $detail"
        }

        if ($script:localThemeObjs.ContainsKey($script:curThemeId)) {
          Check ("本地 theme {0} 资源文件：存在 / size / sha256" -f $script:curThemeId) {
            $obj = $script:localThemeObjs[$script:curThemeId]
            $files = @($obj.files)
            foreach ($f in $files) {
              $rel = [string]$f.path
              $pf = Join-Path $themesRoot ($rel.Substring(7) -replace '/', '\')
              if (-not (Test-Path -LiteralPath $pf)) { throw "缺少 $pf（$rel）" }
              $len = (Get-Item -LiteralPath $pf).Length
              if ($len -ne [long]$f.size) { throw "$rel 大小 $len，声明 $($f.size)" }
              $h = (Get-FileHash -LiteralPath $pf -Algorithm SHA256).Hash.ToLowerInvariant()
              if ($h -ne [string]$f.sha256) { throw "$rel sha256=$h，声明 $($f.sha256)" }
            }
            return "files=$($files.Count) 全部匹配"
          }

          Check ("本地 theme {0} preview.jpg：存在 / JPEG" -f $script:curThemeId) {
            $obj = $script:localThemeObjs[$script:curThemeId]
            $rel = [string]$obj.wallpaper.preview
            $pf = Join-Path $themesRoot ($rel.Substring(7) -replace '/', '\')
            if (-not (Test-Path -LiteralPath $pf)) { throw "缺少 $pf（$rel）" }
            $bytes = [IO.File]::ReadAllBytes($pf)
            if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xFF -or $bytes[1] -ne 0xD8 -or $bytes[2] -ne 0xFF) { throw "preview.jpg 不是 JPEG" }
            return "$($bytes.Length) 字节"
          }
        }
      }

      Check '本地 _headers 给 themes 配 no-store / 可缓存' {
        $hf = Join-Path $publicDir '_headers'
        if (-not (Test-Path -LiteralPath $hf)) { throw "缺少 $hf" }
        $lines = @(Get-Content -LiteralPath $hf -Encoding utf8)
        $idxRule = Get-HeaderRule $lines '/clock/themes/index.json'
        if ($null -eq $idxRule) { throw "_headers 缺少规则 /clock/themes/index.json" }
        if ([string]$idxRule['cache-control'] -notmatch 'no-store') { throw "/clock/themes/index.json 的 Cache-Control=$($idxRule['cache-control'])，缺 no-store" }
        if ([string]$idxRule['content-type'] -notlike 'application/json*') { throw "/clock/themes/index.json 的 Content-Type=$($idxRule['content-type'])" }
        foreach ($th in @($script:localThemeIdx.themes)) {
          $tid = [string]$th.id
          $rule = Get-HeaderRule $lines "/clock/themes/$tid/theme.json"
          if ($null -eq $rule) { throw "_headers 缺少规则 /clock/themes/$tid/theme.json" }
          if ([string]$rule['cache-control'] -notmatch 'no-store') { throw "/clock/themes/$tid/theme.json 的 Cache-Control=$($rule['cache-control'])，缺 no-store" }
          if (-not $script:localThemeObjs.ContainsKey($tid)) { continue }
          $obj = $script:localThemeObjs[$tid]
          $rels = @()
          foreach ($f in @($obj.files)) { $rels += [string]$f.path }
          $prev = [string]$obj.wallpaper.preview
          if ($rels -notcontains $prev) { $rels += $prev }
          foreach ($rel in $rels) {
            $path = "/clock/$rel"
            $rr = Get-HeaderRule $lines $path
            if ($null -eq $rr) { throw "_headers 缺少规则 $path" }
            if ([string]$rr['cache-control'] -notmatch 'max-age|immutable') { throw "$path 的 Cache-Control=$($rr['cache-control'])，应可缓存" }
            $wantCt = Get-ThemeContentType $rel
            if ([string]$rr['content-type'] -notlike "$wantCt*") { throw "$path 的 Content-Type=$($rr['content-type'])，期望 $wantCt" }
          }
        }
        return "index/theme.json no-store，资源文件与 preview 可缓存"
      }
    }
  } else {
    Write-Host "（themes 校验仅针对生产 /clock/themes，当前跳过）" -ForegroundColor DarkGray
  }

  Write-Summary '本地结果'
  Write-Host "全部通过 ✅" -ForegroundColor Green
  exit 0
}

# ================================================================ 在线模式
Write-Host ""
Write-Host "OTA 验证：$Env -> https://$hostName$basePath  (device=$Device)" -ForegroundColor Cyan
Write-Host ""

# ---------------------------------------------------------------- 1. DNS
Check 'IPv4 A 记录存在' {
  $a = Resolve-DnsName -Name $hostName -Type A -ErrorAction Stop | Where-Object { $_.IPAddress }
  if (-not $a) { throw "没有 A 记录（只有 AAAA 不行）" }
  ($a.IPAddress | Select-Object -First 3) -join ', '
}

# ---------------------------------------------------------------- 2. TLS
Check 'TLS 握手 + 证书链' {
  $tcp = New-Object System.Net.Sockets.TcpClient
  $tcp.Connect($hostName, 443)
  $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, { param($x, $y, $z, $w) $true })
  $ssl.AuthenticateAsClient($hostName)
  $tls = $ssl.SslProtocol
  $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)
  $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain
  $chain.ChainPolicy.RevocationMode = 'NoCheck'
  $built = $chain.Build($cert)
  $subjects = @($chain.ChainElements | ForEach-Object { $_.Certificate.Subject })
  $days = [math]::Floor(($cert.NotAfter - (Get-Date)).TotalDays)
  $ssl.Dispose(); $tcp.Close()
  if (-not $built) { throw "证书链验证失败" }
  if ($tls -lt [System.Security.Authentication.SslProtocols]::Tls12) { throw "TLS 版本太低：$tls" }
  if ($chain.ChainElements.Count -lt 2) { throw "服务器没有下发中间证书" }
  if ($days -lt 21) { throw "证书只剩 $days 天：$($cert.NotAfter)" }
  "TLS=$tls  剩余 $days 天  根=$($subjects[-1])"
}

if ($CertOnly) {
  Write-Host ''
  $bad = @($results | Where-Object { -not $_.ok })
  Write-Host ("证书检查：{0}/{1} 通过" -f ($results.Count - $bad.Count), $results.Count) -ForegroundColor $(if ($bad.Count) { 'Red' } else { 'Green' })
  if ($bad.Count) { $bad | ForEach-Object { Write-Host ("  - " + $_.name + " : " + $_.detail) -ForegroundColor Red }; exit 1 }
  exit 0
}

# ---------------------------------------------------------------- 3. manifest
$manBody = $null
$manifestOk = Check 'manifest：200 / json / no-store' {
  $hdr = TempPath; $body = TempPath '.json'
  try {
    $r = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $body, '-w', '%{http_code}', "https://$hostName$basePath/$Device/manifest.json")
    if ($r.code -ne 200) { throw "HTTP $($r.code)" }
    $h = Headers $hdr
    if ($h['content-type'] -notlike 'application/json*') { throw "Content-Type=$($h['content-type'])" }
    if ($h['cache-control'] -notmatch 'no-store') { throw "Cache-Control=$($h['cache-control'])，缺 no-store" }
    if ($h['cf-cache-status'] -match 'HIT') { throw "manifest 被 CDN 缓存了（cf-cache-status=HIT），检查 Cache Rule" }
    $script:manBody = Get-Content -LiteralPath $body -Raw -Encoding utf8
    "Cache-Control=$($h['cache-control'])  cf-cache-status=$($h['cf-cache-status'])"
  } finally { if (-not $KeepTemp) { Remove-Item $hdr, $body -Force -ErrorAction SilentlyContinue } }
}

$man = $null
Check 'manifest 字段合法' {
  if (-not $manBody) { throw "manifest 没取到" }
  $m = $manBody | ConvertFrom-Json
  $detail = Assert-ManifestObject $m
  $script:man = $m
  return $detail
}

if ($man) {
  $fwUrl = [string]$man.url

  # -------------------------------------------------------------- 4. HEAD
  $headInfo = Check '固件 HEAD：200 / 长度 / 类型 / 支持 Range' {
    $hdr = TempPath
    try {
      $r = DoCurl @('-sS', '--ssl-no-revoke', '-I', '-D', $hdr, '-o', 'NUL', '-w', '%{http_code}', $fwUrl)
      if ($r.code -ne 200) { throw "HTTP $($r.code)" }
      $h = Headers $hdr
      $cl = [long]$h['content-length']
      if ($cl -ne [long]$man.size) { throw "Content-Length=$cl，manifest.size=$($man.size)" }
      if ($h['content-type'] -notlike 'application/octet-stream*') { throw "Content-Type=$($h['content-type'])" }
      if ($h['content-encoding']) { throw "Content-Encoding=$($h['content-encoding'])，固件被压缩了" }
      if ($h['accept-ranges'] -notmatch 'bytes') { throw "Accept-Ranges=$($h['accept-ranges'])" }
      return "长度 $cl 字节，cf-cache-status=$($h['cf-cache-status'])"
    } finally { if (-not $KeepTemp) { Remove-Item $hdr -Force -ErrorAction SilentlyContinue } }
  }

  # -------------------------------------------------------------- 5. Range
  Check 'Range：206 + Content-Range' {
    $hdr = TempPath; $part = TempPath '.bin'
    try {
      $r = DoCurl @('-sS', '--ssl-no-revoke', '-r', '0-255', '-D', $hdr, '-o', $part, '-w', '%{http_code}', $fwUrl)
      if ($r.code -ne 206) { throw "HTTP $($r.code)（期望 206）" }
      $h = Headers $hdr
      $want = "bytes 0-255/$($man.size)"
      if ($h['content-range'] -ne $want) { throw "Content-Range=$($h['content-range'])，期望 $want" }
      $n = (Get-Item -LiteralPath $part).Length
      if ($n -ne 256) { throw "只拿到 $n 字节" }
      "Content-Range=$($h['content-range'])"
    } finally { if (-not $KeepTemp) { Remove-Item $hdr, $part -Force -ErrorAction SilentlyContinue } }
  }

  # -------------------------------------------------------------- 6. SHA-256
  Check '整包 SHA-256 一致' {
    $file = TempPath '.bin'
    try {
      $r = DoCurl @('-sS', '--ssl-no-revoke', '-o', $file, '-w', '%{http_code}', $fwUrl)
      if ($r.code -ne 200) { throw "HTTP $($r.code)" }
      $size = (Get-Item -LiteralPath $file).Length
      if ($size -ne [long]$man.size) { throw "下载 $size 字节，manifest.size=$($man.size)" }
      $sha = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
      if ($sha -ne [string]$man.sha256) { throw "sha256=$sha，manifest=$($man.sha256)" }
      "$size 字节，sha256=$($sha.Substring(0,16))…"
    } finally { if (-not $KeepTemp) { Remove-Item $file -Force -ErrorAction SilentlyContinue } }
  }

  # -------------------------------------------------------------- 7. 404
  Check '不存在的固件返回 404（不是 200 HTML）' {
    # 用随机文件名：固定名字一旦被 CDN 缓存成 200（历史 bug 留下的脏缓存），之后永远「返回了 200」，测不准
    $rand = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $probe = "https://$hostName$basePath/$Device/firmware/0-does-not-exist-$rand.bin"
    $hdr = TempPath; $body = TempPath
    try {
      $r = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $body, '-w', '%{http_code}', $probe)
      if ($r.code -eq 200) { throw "返回了 200" }
      if ($r.code -ne 404) { throw "返回 $($r.code)，期望 404" }
      "404 正常"
    } finally { if (-not $KeepTemp) { Remove-Item $hdr, $body -Force -ErrorAction SilentlyContinue } }
  }
}

# ---------------------------------------------------------------- 8~10. versions.json（多版本清单）
if (-not $SkipVersions) {
  $script:verBody = $null
  $script:ver = $null
  Check 'versions.json：200 / json / no-store' {
    $hdr = TempPath; $body = TempPath '.json'
    try {
      $r = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $body, '-w', '%{http_code}', "https://$hostName$basePath/$Device/versions.json")
      if ($r.code -ne 200) { throw "HTTP $($r.code)" }
      $h = Headers $hdr
      if ($h['content-type'] -notlike 'application/json*') { throw "Content-Type=$($h['content-type'])" }
      if ($h['cache-control'] -notmatch 'no-store') { throw "Cache-Control=$($h['cache-control'])，缺 no-store" }
      if ($h['cf-cache-status'] -match 'HIT') { throw "versions.json 被 CDN 缓存了（cf-cache-status=HIT）" }
      $script:verBody = Get-Content -LiteralPath $body -Raw -Encoding utf8
      "Cache-Control=$($h['cache-control'])  cf-cache-status=$($h['cf-cache-status'])"
    } finally { if (-not $KeepTemp) { Remove-Item $hdr, $body -Force -ErrorAction SilentlyContinue } }
  }

  Check 'versions.json 结构/分组/build 排序合法' {
    if (-not $script:verBody) { throw "versions.json 没取到" }
    $v = $script:verBody | ConvertFrom-Json
    $info = Assert-VersionsObject $v
    $script:ver = $v
    return "groups=$($info.groups) releases=$($info.releases)"
  }

  Check 'manifest 的 build 在 versions.json 中' {
    return (Assert-ManifestInVersions $script:man $script:ver)
  }

  if ($script:ver) {
    foreach ($rel in @($script:ver.releases)) {
      $script:curRel = $rel
      Check ("release {0} .bin：200 / size / sha256" -f [int64]$rel.build) {
        $r = $script:curRel
        $file = TempPath '.bin'; $hdr = TempPath
        try {
          $got = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $file, '-w', '%{http_code}', [string]$r.url)
          if ($got.code -ne 200) { throw "HTTP $($got.code)" }
          $h = Headers $hdr
          if ($h['content-type'] -notlike 'application/octet-stream*') { throw "Content-Type=$($h['content-type'])" }
          if ($h['content-encoding']) { throw "Content-Encoding=$($h['content-encoding'])，固件被压缩了" }
          $cl = [long]$h['content-length']
          if ($cl -ne [long]$r.size) { throw "Content-Length=$cl，release.size=$($r.size)" }
          $n = (Get-Item -LiteralPath $file).Length
          if ($n -ne [long]$r.size) { throw "下载 $n 字节，release.size=$($r.size)" }
          $sha = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
          if ($sha -ne [string]$r.sha256) { throw "sha256=$sha，release=$($r.sha256)" }
          return "$n 字节，sha256=$($sha.Substring(0, 16))…"
        } finally { if (-not $KeepTemp) { Remove-Item $file, $hdr -Force -ErrorAction SilentlyContinue } }
      }
    }
  }
}

# ---------------------------------------------------------------- 11~12. themes（主题中心，仅生产）
if ($Env -eq 'prod' -and -not $SkipThemes) {
  $script:themeIdx = $null
  $script:onlineThemeObjs = @{}

  Check 'themes/index.json：200 / json / no-store' {
    $hdr = TempPath; $body = TempPath '.json'
    try {
      $r = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $body, '-w', '%{http_code}', "https://$hostName/clock/themes/index.json")
      if ($r.code -ne 200) { throw "HTTP $($r.code)" }
      $h = Headers $hdr
      if ($h['content-type'] -notlike 'application/json*') { throw "Content-Type=$($h['content-type'])" }
      if ($h['cache-control'] -notmatch 'no-store') { throw "Cache-Control=$($h['cache-control'])，缺 no-store" }
      if ($h['cf-cache-status'] -match 'HIT') { throw "themes/index.json 被 CDN 缓存了（cf-cache-status=HIT）" }
      $script:themeIdx = (Get-Content -LiteralPath $body -Raw -Encoding utf8) | ConvertFrom-Json
      "Cache-Control=$($h['cache-control'])  cf-cache-status=$($h['cf-cache-status'])"
    } finally { if (-not $KeepTemp) { Remove-Item $hdr, $body -Force -ErrorAction SilentlyContinue } }
  }

  Check 'themes/index.json 结构合法' {
    if ($null -eq $script:themeIdx) { throw "themes/index.json 没取到" }
    $info = Assert-ThemeIndex $script:themeIdx
    return "themes=$($info.themes)"
  }

  if ($script:themeIdx) {
    foreach ($th in @($script:themeIdx.themes)) {
      $script:curOnlineTheme = $th
      $script:curOnlineThemeId = [string]$th.id
      Check ("theme {0} theme.json：200 / size / sha256 / no-store / 字段" -f $script:curOnlineThemeId) {
        $t = $script:curOnlineTheme
        $tid = $script:curOnlineThemeId
        $url = "https://$hostName/clock/$($t.manifest)"
        $hdr = TempPath; $file = TempPath '.json'
        try {
          $r = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $file, '-w', '%{http_code}', $url)
          if ($r.code -ne 200) { throw "HTTP $($r.code)" }
          $h = Headers $hdr
          if ($h['content-type'] -notlike 'application/json*') { throw "Content-Type=$($h['content-type'])" }
          if ($h['cache-control'] -notmatch 'no-store') { throw "Cache-Control=$($h['cache-control'])，缺 no-store" }
          if ($h['cf-cache-status'] -match 'HIT') { throw "theme.json 被 CDN 缓存了（cf-cache-status=HIT）" }
          $len = (Get-Item -LiteralPath $file).Length
          if ($len -ne [long]$t.size) { throw "theme.json 大小 $len，index.size=$($t.size)" }
          if ($len -gt 4096) { throw "theme.json 超过 4KB（$len 字节）" }
          $sha = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
          if ($sha -ne [string]$t.sha256) { throw "theme.json sha256=$sha，index=$($t.sha256)" }
          $bytes = [IO.File]::ReadAllBytes($file)
          $obj = ([Text.Encoding]::UTF8.GetString($bytes)) | ConvertFrom-Json
          $detail = Assert-ThemeObject $obj $tid
          if ([string]$obj.wallpaper.preview -ne [string]$t.preview) { throw "theme.json wallpaper.preview=$($obj.wallpaper.preview)，index.preview=$($t.preview)" }
          $script:onlineThemeObjs[$tid] = $obj
          return "size=$len sha256=$($sha.Substring(0, 16))… $detail"
        } finally { if (-not $KeepTemp) { Remove-Item $hdr, $file -Force -ErrorAction SilentlyContinue } }
      }
    }

    foreach ($th in @($script:themeIdx.themes)) {
      $script:curOnlineThemeId = [string]$th.id
      if (-not $script:onlineThemeObjs.ContainsKey($script:curOnlineThemeId)) { continue }

      Check ("theme {0} 资源文件：200 / size / sha256 / 可缓存" -f $script:curOnlineThemeId) {
        $obj = $script:onlineThemeObjs[$script:curOnlineThemeId]
        $files = @($obj.files)
        foreach ($f in $files) {
          $rel = [string]$f.path
          $url = "https://$hostName/clock/$rel"
          $hdr = TempPath; $file = TempPath '.bin'
          try {
            $got = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $file, '-w', '%{http_code}', $url)
            if ($got.code -ne 200) { throw "$rel HTTP $($got.code)" }
            $h = Headers $hdr
            $wantCt = Get-ThemeContentType $rel
            if ($h['content-type'] -notlike "$wantCt*") { throw "$rel Content-Type=$($h['content-type'])，期望 $wantCt" }
            if ($h['content-encoding']) { throw "$rel Content-Encoding=$($h['content-encoding'])，不应压缩" }
            if ($h['cache-control'] -notmatch 'max-age|immutable') { throw "$rel Cache-Control=$($h['cache-control'])，应可缓存" }
            $cl = [long]$h['content-length']
            if ($cl -ne [long]$f.size) { throw "$rel Content-Length=$cl，声明 $($f.size)" }
            $n = (Get-Item -LiteralPath $file).Length
            if ($n -ne [long]$f.size) { throw "$rel 下载 $n 字节，声明 $($f.size)" }
            $sha = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($sha -ne [string]$f.sha256) { throw "$rel sha256=$sha，声明 $($f.sha256)" }
          } finally { if (-not $KeepTemp) { Remove-Item $hdr, $file -Force -ErrorAction SilentlyContinue } }
        }
        return "files=$($files.Count) 全部匹配且可缓存"
      }

      Check ("theme {0} preview.jpg：200 / image/jpeg / 可缓存" -f $script:curOnlineThemeId) {
        $obj = $script:onlineThemeObjs[$script:curOnlineThemeId]
        $rel = [string]$obj.wallpaper.preview
        $url = "https://$hostName/clock/$rel"
        $hdr = TempPath; $file = TempPath '.jpg'
        try {
          $got = DoCurl @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $file, '-w', '%{http_code}', $url)
          if ($got.code -ne 200) { throw "$rel HTTP $($got.code)" }
          $h = Headers $hdr
          if ($h['content-type'] -notlike 'image/jpeg*') { throw "$rel Content-Type=$($h['content-type'])" }
          if ($h['content-encoding']) { throw "$rel Content-Encoding=$($h['content-encoding'])，不应压缩" }
          if ($h['cache-control'] -notmatch 'max-age|immutable') { throw "$rel Cache-Control=$($h['cache-control'])，应可缓存" }
          $bytes = [IO.File]::ReadAllBytes($file)
          if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xFF -or $bytes[1] -ne 0xD8 -or $bytes[2] -ne 0xFF) { throw "$rel 不是 JPEG" }
          return "$($bytes.Length) 字节，cf-cache-status=$($h['cf-cache-status'])"
        } finally { if (-not $KeepTemp) { Remove-Item $hdr, $file -Force -ErrorAction SilentlyContinue } }
      }
    }
  }
} else {
  Write-Host "（themes 校验仅针对生产 /clock/themes，当前跳过）" -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- 汇总
Write-Host ""
$failed = @($results | Where-Object { -not $_.ok })
Write-Host ("结果：{0}/{1} 通过" -f ($results.Count - $failed.Count), $results.Count) -ForegroundColor $(if ($failed.Count) { 'Red' } else { 'Green' })
if ($failed.Count) {
  Write-Host "失败项：" -ForegroundColor Red
  $failed | ForEach-Object { Write-Host ("  - " + $_.name + " : " + $_.detail) -ForegroundColor Red }
  exit 1
}
Write-Host "全部通过 ✅" -ForegroundColor Green
exit 0
