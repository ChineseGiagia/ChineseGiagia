<#
  主题中心发布脚本 —— Cloudflare Pages 静态主题（生产固定路径 /clock/themes/）
  -------------------------------------------------------------------
  契约：
    GET /clock/themes/index.json               主题索引（no-store）
    GET /clock/themes/<id>/theme.json          主题定义（UTF-8、<= 4KB、no-store）
    GET /clock/themes/<id>/wallpaper.rgb565    320x240 RGB565 小端（153600 字节，可缓存）
    GET /clock/themes/<id>/preview.jpg         预览图 JPEG（可缓存）
  其余 themes/<id>/... 资源列在 theme.json 的 files[] 中。

  本脚本做的事：
    1. 校验源目录 E:\themes\<id>\theme.json + files[] + preview.jpg：字段、路径安全、size/sha256、JPEG 魔数。
    2. 读旧 public/clock/themes/index.json：保留其他主题；同 id 原地替换；新 id 追加。
    3. 计算 theme.json 字节 size/sha256，生成 index.json（schema=1, device=s3, updated_at UTC）。
    4. 在 public/_headers 中幂等替换 "# >>> theme: <id> >>>" 块：
       theme.json no-store；资源与 preview 可缓存（public, max-age=86400）+ 正确 Content-Type。
    5. 备份旧 index.json 到 docs/ota/backups/themes/，写入 public/clock/themes/<id>/、index.json、_headers。
    6. 自检后 git add/commit（默认 git push；-NoPush 只本地提交）。
  主题只部署在生产 /clock/themes/（固定契约路径，预发不提供主题）。

  用法（在 docs/ota 目录下）：
    .\publish-theme.ps1 -ThemeDir E:\themes\cool-blue -DryRun    # 只校验并打印将生成的 index/_headers，不改仓库
    .\publish-theme.ps1 -ThemeDir E:\themes\cool-blue -NoPush    # 本地提交，不推送
    .\publish-theme.ps1 -ThemeDir E:\themes\new-theme            # 提交并推送
  发布后等 1~2 分钟，再跑：
    .\verify.ps1 -Env prod -Device s3
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ThemeDir,
  [string]$Id = '',
  [switch]$DryRun,
  [switch]$NoPush
)

$ErrorActionPreference = 'Stop'
$script:Root = $PSScriptRoot
$repoRoot = (Resolve-Path (Join-Path $script:Root '..\..')).Path
$cfg = Get-Content -LiteralPath (Join-Path $script:Root 'ota.config.json') -Raw -Encoding utf8 | ConvertFrom-Json
if ($cfg.backend -ne 'pages') { throw "ota.config.json 里 backend=$($cfg.backend)，这个脚本只处理 pages" }

$publicDir = Join-Path $repoRoot ([string]$cfg.pages.publicDir)
$publicRel = ([string]$cfg.pages.publicDir).TrimEnd('\/')
$themesDir = Join-Path $publicDir 'clock\themes'
$indexFile = Join-Path $themesDir 'index.json'
$headersFile = Join-Path $publicDir '_headers'
$backupDir = Join-Path $script:Root 'backups\themes'
$nl = [string][char]10

function JsonStr([string]$s) {
  if ($null -eq $s) { return '""' }
  return ($s | ConvertTo-Json -Compress)
}

function Test-SafeRel([string]$rel, [string]$themeId) {
  if ([string]::IsNullOrWhiteSpace($rel)) { return $false }
  if ($rel.StartsWith('/') -or $rel.Contains('\') -or $rel.Contains('..')) { return $false }
  if ($rel -notmatch '^themes/[a-z0-9][a-z0-9-]*/[A-Za-z0-9._/-]+$') { return $false }
  if ($rel.IndexOf('//') -ge 0) { return $false }
  return $rel.StartsWith("themes/$themeId/")
}

function Resolve-ThemeRel([string]$rel) {
  return (Join-Path $themesDir (($rel.Substring(7)) -replace '/', '\'))
}

function Get-ContentType([string]$rel) {
  $ext = [IO.Path]::GetExtension($rel).ToLowerInvariant()
  switch ($ext) {
    '.jpg'  { return 'image/jpeg' }
    '.jpeg' { return 'image/jpeg' }
    '.png'  { return 'image/png' }
    default { return 'application/octet-stream' }
  }
}

function Get-HeaderRuleFromText([string]$text, [string]$path) {
  $lines = @($text -split "\n")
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

function Assert-ThemeIndexObject($idx, [string]$where) {
  if ($null -eq $idx) { throw "$where 没取到" }
  foreach ($f in 'schema', 'device', 'updated_at', 'themes') {
    if ($null -eq $idx.PSObject.Properties[$f]) { throw "$where 缺字段 $f" }
  }
  if ([int]$idx.schema -ne 1) { throw "$where schema=$($idx.schema)，期望 1" }
  if ([string]$idx.device -ne 's3') { throw "$where device=$($idx.device)，期望 s3" }
  if ([string]$idx.updated_at -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$') { throw "$where updated_at 格式非法：$($idx.updated_at)" }
  $themes = @($idx.themes)
  if ($themes.Count -lt 1) { throw "$where 的 themes 为空" }
  $seen = @{}
  foreach ($t in $themes) {
    foreach ($f in 'id', 'name', 'version', 'description', 'manifest', 'preview', 'size', 'sha256', 'updated_at') {
      if ($null -eq $t.PSObject.Properties[$f]) { throw "$where 的 theme 条目缺字段 $f" }
    }
    $tid = [string]$t.id
    if ($tid -notmatch '^[a-z0-9][a-z0-9-]{0,31}$') { throw "$where 的 theme id 非法：$tid" }
    if ($seen.ContainsKey($tid)) { throw "$where 的 theme id 重复：$tid" }
    $seen[$tid] = $true
    if ([string]::IsNullOrWhiteSpace([string]$t.name)) { throw "$where 的 theme $tid name 为空" }
    if ([string]::IsNullOrWhiteSpace([string]$t.version)) { throw "$where 的 theme $tid version 为空" }
    if ([string]::IsNullOrWhiteSpace([string]$t.description)) { throw "$where 的 theme $tid description 为空" }
    if ([string]$t.manifest -ne "themes/$tid/theme.json") { throw "$where 的 theme $tid manifest=$($t.manifest)，期望 themes/$tid/theme.json" }
    if ([string]$t.preview -ne "themes/$tid/preview.jpg") { throw "$where 的 theme $tid preview=$($t.preview)，期望 themes/$tid/preview.jpg" }
    if ([long]$t.size -le 0 -or [long]$t.size -gt 4096) { throw "$where 的 theme $tid size 非法：$($t.size)" }
    if ([string]$t.sha256 -notmatch '^[0-9a-f]{64}$') { throw "$where 的 theme $tid sha256 不是 64 位小写十六进制" }
    if ([string]$t.updated_at -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$') { throw "$where 的 theme $tid updated_at 格式非法：$($t.updated_at)" }
  }
  return $themes.Count
}

function Build-IndexJson([string]$updatedAt, $entries) {
  $blocks = New-Object System.Collections.ArrayList
  foreach ($e in $entries) {
    $lines = @(
      '    {'
      ('      "id": {0},' -f (JsonStr ([string]$e['id'])))
      ('      "name": {0},' -f (JsonStr ([string]$e['name'])))
      ('      "version": {0},' -f (JsonStr ([string]$e['version'])))
      ('      "description": {0},' -f (JsonStr ([string]$e['description'])))
      ('      "manifest": {0},' -f (JsonStr ([string]$e['manifest'])))
      ('      "preview": {0},' -f (JsonStr ([string]$e['preview'])))
      ('      "size": {0},' -f ([long]$e['size']))
      ('      "sha256": {0},' -f (JsonStr ([string]$e['sha256'])))
      ('      "updated_at": {0}' -f (JsonStr ([string]$e['updated_at'])))
      '    }'
    )
    [void]$blocks.Add(($lines -join $nl))
  }
  $head = @(
    '{'
    '  "schema": 1,'
    '  "device": "s3",'
    ('  "updated_at": {0},' -f (JsonStr $updatedAt))
    '  "themes": ['
  )
  $tail = @(
    '  ]'
    '}'
  )
  return (($head -join $nl) + $nl + ($blocks -join (',' + $nl)) + $nl + ($tail -join $nl) + $nl)
}

function Build-ThemeHeaderBlock([string]$themeId, $theme) {
  $lines = New-Object System.Collections.ArrayList
  [void]$lines.Add("# >>> theme: $themeId >>>")
  [void]$lines.Add("/clock/themes/$themeId/theme.json")
  [void]$lines.Add('  Cache-Control: no-store, no-cache, must-revalidate')
  [void]$lines.Add('  Content-Type: application/json; charset=utf-8')
  [void]$lines.Add('  Access-Control-Allow-Origin: *')
  $rels = New-Object System.Collections.ArrayList
  foreach ($f in @($theme.files)) { [void]$rels.Add([string]$f.path) }
  $prev = [string]$theme.wallpaper.preview
  if (-not $rels.Contains($prev)) { [void]$rels.Add($prev) }
  foreach ($rel in $rels) {
    [void]$lines.Add('')
    [void]$lines.Add("/clock/$rel")
    [void]$lines.Add('  Cache-Control: public, max-age=86400')
    [void]$lines.Add("  Content-Type: $(Get-ContentType $rel)")
    [void]$lines.Add('  Access-Control-Allow-Origin: *')
  }
  [void]$lines.Add("# <<< theme: $themeId <<<")
  return ($lines -join $nl)
}

# ------------------------------------------------ 1. 读取并校验源主题
if (-not (Test-Path -LiteralPath $ThemeDir)) { throw "主题源目录不存在：$ThemeDir" }
$srcDir = (Resolve-Path -LiteralPath $ThemeDir).Path
$srcThemeFile = Join-Path $srcDir 'theme.json'
if (-not (Test-Path -LiteralPath $srcThemeFile)) { throw "缺少 $srcThemeFile" }
$themeBytes = [IO.File]::ReadAllBytes($srcThemeFile)
if ($themeBytes.Length -le 0) { throw "theme.json 是空文件" }
if ($themeBytes.Length -gt 4096) { throw "theme.json 超过 4KB（$($themeBytes.Length) 字节）" }
if ($themeBytes.Length -ge 3 -and $themeBytes[0] -eq 0xEF -and $themeBytes[1] -eq 0xBB -and $themeBytes[2] -eq 0xBF) { throw "theme.json 必须 UTF-8 无 BOM" }
$theme = ([Text.Encoding]::UTF8.GetString($themeBytes)) | ConvertFrom-Json

foreach ($f in 'schema', 'id', 'name', 'version', 'author', 'description', 'palette', 'font', 'icon', 'animation', 'wallpaper', 'files') {
  if ($null -eq $theme.PSObject.Properties[$f]) { throw "theme.json 缺字段 $f" }
}
if ([int]$theme.schema -ne 1) { throw "theme.json schema=$($theme.schema)，期望 1" }
$themeId = [string]$theme.id
if ($themeId -notmatch '^[a-z0-9][a-z0-9-]{0,31}$') { throw "theme.json id 非法：$themeId（只允许小写字母/数字/-，1~32 位）" }
if (-not [string]::IsNullOrWhiteSpace($Id) -and $Id -ne $themeId) { throw "-Id '$Id' 与 theme.json 的 id '$themeId' 不一致" }
foreach ($f in 'name', 'version', 'author', 'description') {
  if ([string]::IsNullOrWhiteSpace([string]$theme.$f)) { throw "theme.json 的 $f 为空" }
}
$paletteKeys = 'bg', 'card', 'card2', 'border', 'text', 'sub', 'accent', 'accent2', 'green', 'yellow', 'red', 'cyan'
foreach ($k in $paletteKeys) {
  if ($null -eq $theme.palette.PSObject.Properties[$k]) { throw "theme.json 的 palette 缺 $k" }
  if ([string]$theme.palette.$k -notmatch '^#[0-9A-Fa-f]{6}$') { throw "theme.json 的 palette.$k 不是 #RRGGBB：$($theme.palette.$k)" }
}
if ($null -eq $theme.font.PSObject.Properties['scale'] -or [double]$theme.font.scale -le 0) { throw "theme.json 的 font.scale 非法" }
if ([string]::IsNullOrWhiteSpace([string]$theme.icon.style)) { throw "theme.json 的 icon.style 为空" }
if ([string]::IsNullOrWhiteSpace([string]$theme.animation.style)) { throw "theme.json 的 animation.style 为空" }
if ([double]$theme.animation.duration_ms -le 0) { throw "theme.json 的 animation.duration_ms 非法" }
if ([string]::IsNullOrWhiteSpace([string]$theme.animation.easing)) { throw "theme.json 的 animation.easing 为空" }

$wp = $theme.wallpaper
foreach ($f in 'file', 'width', 'height', 'format', 'size', 'sha256', 'preview') {
  if ($null -eq $wp.PSObject.Properties[$f]) { throw "theme.json 的 wallpaper 缺 $f" }
}
if ([int]$wp.width -ne 320 -or [int]$wp.height -ne 240) { throw "wallpaper 尺寸 $($wp.width)x$($wp.height)，期望 320x240" }
if ([string]$wp.format -ne 'rgb565le') { throw "wallpaper.format=$($wp.format)，期望 rgb565le" }
if ([long]$wp.size -ne 153600) { throw "wallpaper.size=$($wp.size)，期望 153600" }
if ([string]$wp.sha256 -notmatch '^[0-9a-f]{64}$') { throw "wallpaper.sha256 不是 64 位小写十六进制" }
if (-not (Test-SafeRel ([string]$wp.file) $themeId)) { throw "wallpaper.file 路径非法：$($wp.file)" }
if ([string]$wp.preview -ne "themes/$themeId/preview.jpg") { throw "wallpaper.preview=$($wp.preview)，期望 themes/$themeId/preview.jpg" }

$files = @($theme.files)
if ($files.Count -lt 1) { throw "theme.json 的 files 为空" }
$prefix = "themes/$themeId/"
$seen = @{}
foreach ($f in $files) {
  foreach ($k in 'path', 'size', 'sha256') {
    if ($null -eq $f.PSObject.Properties[$k]) { throw "theme.json 的 files 条目缺字段 $k" }
  }
  $rel = [string]$f.path
  if (-not (Test-SafeRel $rel $themeId)) { throw "files 路径非法：$rel" }
  if ($seen.ContainsKey($rel)) { throw "files 路径重复：$rel" }
  $seen[$rel] = $f
  if ([long]$f.size -le 0) { throw "$rel 的 size 非法：$($f.size)" }
  if ([string]$f.sha256 -notmatch '^[0-9a-f]{64}$') { throw "$rel 的 sha256 不是 64 位小写十六进制" }
  $srcFile = Join-Path $srcDir ($rel.Substring($prefix.Length) -replace '/', '\')
  if (-not (Test-Path -LiteralPath $srcFile)) { throw "缺少主题文件：$srcFile（$rel）" }
  $len = (Get-Item -LiteralPath $srcFile).Length
  if ($len -ne [long]$f.size) { throw "$rel 大小 $len，theme.json 声明 $($f.size)" }
  $h = (Get-FileHash -LiteralPath $srcFile -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($h -ne [string]$f.sha256) { throw "$rel sha256=$h，theme.json 声明 $($f.sha256)" }
}
if (-not $seen.ContainsKey([string]$wp.file)) { throw "wallpaper.file 不在 files 中：$($wp.file)" }
$wf = @($files | Where-Object { [string]$_.path -eq [string]$wp.file })[0]
if ([long]$wf.size -ne [long]$wp.size) { throw "wallpaper.size 与 files 中不一致" }
if ([string]$wf.sha256 -ne [string]$wp.sha256) { throw "wallpaper.sha256 与 files 中不一致" }

$srcPreview = Join-Path $srcDir 'preview.jpg'
if (-not (Test-Path -LiteralPath $srcPreview)) { throw "缺少预览图：$srcPreview（themes/$themeId/preview.jpg）" }
$prevBytes = [IO.File]::ReadAllBytes($srcPreview)
if ($prevBytes.Length -lt 3 -or $prevBytes[0] -ne 0xFF -or $prevBytes[1] -ne 0xD8 -or $prevBytes[2] -ne 0xFF) { throw "preview.jpg 不是 JPEG" }

$themeSha = (Get-FileHash -LiteralPath $srcThemeFile -Algorithm SHA256).Hash.ToLowerInvariant()
$themeSize = $themeBytes.Length
$nowUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

# ------------------------------------------------ 2. 读取旧 index 并合并（保留其他主题，同 id 替换）
$oldEntries = New-Object System.Collections.ArrayList
if (Test-Path -LiteralPath $indexFile) {
  $oldText = [IO.File]::ReadAllText($indexFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
  $oldIdx = $oldText | ConvertFrom-Json
  [void](Assert-ThemeIndexObject $oldIdx '旧 index.json')
  foreach ($t in @($oldIdx.themes)) {
    $entry = [ordered]@{
      id = [string]$t.id
      name = [string]$t.name
      version = [string]$t.version
      description = [string]$t.description
      manifest = [string]$t.manifest
      preview = [string]$t.preview
      size = [long]$t.size
      sha256 = [string]$t.sha256
      updated_at = [string]$t.updated_at
    }
    [void]$oldEntries.Add($entry)
  }
}

$newEntry = [ordered]@{
  id = $themeId
  name = [string]$theme.name
  version = [string]$theme.version
  description = [string]$theme.description
  manifest = "themes/$themeId/theme.json"
  preview = "themes/$themeId/preview.jpg"
  size = [long]$themeSize
  sha256 = $themeSha
  updated_at = $nowUtc
}
$entries = New-Object System.Collections.ArrayList
$replaced = $false
foreach ($e in $oldEntries) {
  if ([string]$e['id'] -eq $themeId) {
    [void]$entries.Add($newEntry)
    $replaced = $true
  } else {
    [void]$entries.Add($e)
  }
}
if (-not $replaced) { [void]$entries.Add($newEntry) }

# 核对所有历史主题的本地文件仍与旧 index 一致（同 id 用即将发布的源文件）
foreach ($e in $entries) {
  $eid = [string]$e['id']
  if (-not (Test-SafeRel ([string]$e['manifest']) $eid) -or [string]$e['manifest'] -ne "themes/$eid/theme.json") { throw "index 条目 $eid 的 manifest 路径非法" }
  if (-not (Test-SafeRel ([string]$e['preview']) $eid) -or [string]$e['preview'] -ne "themes/$eid/preview.jpg") { throw "index 条目 $eid 的 preview 路径非法" }
  if ($eid -eq $themeId) { continue }
  $tf = Resolve-ThemeRel ([string]$e['manifest'])
  if (-not (Test-Path -LiteralPath $tf)) { throw "历史主题 $eid 缺少 theme.json：$tf" }
  $len = (Get-Item -LiteralPath $tf).Length
  if ($len -ne [long]$e['size']) { throw "历史主题 $eid 的 theme.json 大小 $len 与旧 index.size=$($e['size']) 不一致" }
  $h = (Get-FileHash -LiteralPath $tf -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($h -ne [string]$e['sha256']) { throw "历史主题 $eid 的 theme.json sha256=$h 与旧 index=$($e['sha256']) 不一致" }
  $pf = Resolve-ThemeRel ([string]$e['preview'])
  if (-not (Test-Path -LiteralPath $pf)) { throw "历史主题 $eid 缺少 preview.jpg：$pf" }
}

$indexJson = Build-IndexJson $nowUtc $entries

# ------------------------------------------------ 3. 更新 _headers（幂等替换主题块）
if (-not (Test-Path -LiteralPath $headersFile)) { throw "缺少 $headersFile" }
$hdrText = [IO.File]::ReadAllText($headersFile, [Text.Encoding]::UTF8).TrimStart([char]0xFEFF)
$hdrText = [regex]::Replace($hdrText, "\r\n", $nl)
$idxRulePattern = '(?m)^/clock/themes/index\.json[ \t]*$'
if (-not [regex]::IsMatch($hdrText, $idxRulePattern)) {
  throw "public/_headers 缺少 /clock/themes/index.json 规则（no-store）；请先手工加入该规则"
}
$block = Build-ThemeHeaderBlock $themeId $theme
$blockPattern = '(?ms)^# >>> theme: ' + [regex]::Escape($themeId) + ' >>>\n.*?^# <<< theme: ' + [regex]::Escape($themeId) + ' <<<(?:\n|$)'
$m = [regex]::Match($hdrText, $blockPattern)
if ($m.Success) {
  $hdrText = $hdrText.Substring(0, $m.Index) + $block + $nl + $hdrText.Substring($m.Index + $m.Length)
} else {
  if (-not $hdrText.EndsWith($nl)) { $hdrText += $nl }
  $hdrText += $nl + $block + $nl
}

# 写盘前校验最终 _headers 文本
$idxRule = Get-HeaderRuleFromText $hdrText '/clock/themes/index.json'
if ($null -eq $idxRule -or [string]$idxRule['cache-control'] -notmatch 'no-store') { throw "public/_headers 的 /clock/themes/index.json 规则缺少 no-store" }
$rule = Get-HeaderRuleFromText $hdrText "/clock/themes/$themeId/theme.json"
if ($null -eq $rule -or [string]$rule['cache-control'] -notmatch 'no-store') { throw "public/_headers 的 /clock/themes/$themeId/theme.json 规则缺少 no-store" }
$checkRels = @()
foreach ($f in $files) { $checkRels += [string]$f.path }
if ($checkRels -notcontains [string]$wp.preview) { $checkRels += [string]$wp.preview }
foreach ($rel in $checkRels) {
  $rr = Get-HeaderRuleFromText $hdrText "/clock/$rel"
  if ($null -eq $rr) { throw "public/_headers 缺少规则 /clock/$rel" }
  if ([string]$rr['cache-control'] -notmatch 'max-age|immutable') { throw "public/_headers 的 /clock/$rel 应可缓存" }
  $wantCt = Get-ContentType $rel
  if ([string]$rr['content-type'] -notlike "$wantCt*") { throw "public/_headers 的 /clock/$rel Content-Type=$($rr['content-type'])，期望 $wantCt" }
}

# ------------------------------------------------ 4. 打印摘要 / DryRun
$themeRepoRel = "$publicRel/clock/themes/$themeId"
$indexRepoRel = "$publicRel/clock/themes/index.json"
$headersRepoRel = "$publicRel/_headers"
$destThemeDir = Join-Path $themesDir $themeId
$srcIsDest = ($srcDir.TrimEnd('\').ToLowerInvariant() -eq $destThemeDir.TrimEnd('\').ToLowerInvariant())

Write-Host ""
Write-Host "主题发布（Pages 生产 /clock/themes）" -ForegroundColor Cyan
Write-Host ("  id          {0}" -f $themeId)
Write-Host ("  名称/版本   {0} / {1}" -f $theme.name, $theme.version)
Write-Host ("  theme.json  {0} 字节  sha256={1}" -f $themeSize, $themeSha)
Write-Host ("  主题文件    {0} 个 + preview.jpg（{1} 字节）" -f $files.Count, $prevBytes.Length)
Write-Host ("  index       {0}（共 {1} 个主题）" -f $indexRepoRel, $entries.Count)
Write-Host ("  目标目录    {0}" -f $themeRepoRel)
if ($srcIsDest) { Write-Host "  源目录就是仓库目标目录：跳过复制，只更新 index/_headers" -ForegroundColor DarkGray }

if ($DryRun) {
  Write-Host ""
  Write-Host "--- 将写入的文件 ---" -ForegroundColor Cyan
  if (-not $srcIsDest) {
    Write-Host ("  {0}/theme.json" -f $themeRepoRel)
    foreach ($f in $files) { Write-Host ("  {0}/{1}" -f $themeRepoRel, ([string]$f.path).Substring($prefix.Length)) }
    Write-Host ("  {0}/preview.jpg" -f $themeRepoRel)
  }
  Write-Host ("  {0}" -f $indexRepoRel)
  Write-Host ("  {0}（替换/追加 # >>> theme: {1} >>> 块）" -f $headersRepoRel, $themeId)
  if (Test-Path -LiteralPath $indexFile) { Write-Host ("  （旧 index.json 将备份到 {0}）" -f $backupDir) -ForegroundColor DarkGray }
  Write-Host ""
  Write-Host "--- index.json ---" -ForegroundColor Cyan
  Write-Host $indexJson
  Write-Host "--- _headers（主题块）---" -ForegroundColor Cyan
  Write-Host $block
  Write-Host ""
  Write-Host "DryRun：未写入任何文件、未备份、未提交。" -ForegroundColor Yellow
  exit 0
}

# ------------------------------------------------ 5. 备份旧 index
$stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
if (Test-Path -LiteralPath $indexFile) {
  New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
  $bak = Join-Path $backupDir ("index-{0}.json" -f $stamp)
  Copy-Item -LiteralPath $indexFile -Destination $bak -Force
  Write-Host ("  旧 index.json 已备份 -> {0}" -f $bak) -ForegroundColor DarkGray
}

# ------------------------------------------------ 6. 写入主题目录 / index.json / _headers
New-Item -ItemType Directory -Force -Path $themesDir | Out-Null
if (-not $srcIsDest) {
  if (Test-Path -LiteralPath $destThemeDir) { Remove-Item -LiteralPath $destThemeDir -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $destThemeDir | Out-Null
  Copy-Item -LiteralPath $srcThemeFile -Destination (Join-Path $destThemeDir 'theme.json') -Force
  foreach ($f in $files) {
    $rel = [string]$f.path
    $dst = Join-Path $destThemeDir ($rel.Substring($prefix.Length) -replace '/', '\')
    $dstParent = Split-Path -Parent $dst
    if (-not (Test-Path -LiteralPath $dstParent)) { New-Item -ItemType Directory -Force -Path $dstParent | Out-Null }
    Copy-Item -LiteralPath (Join-Path $srcDir ($rel.Substring($prefix.Length) -replace '/', '\')) -Destination $dst -Force
  }
  Copy-Item -LiteralPath $srcPreview -Destination (Join-Path $destThemeDir 'preview.jpg') -Force
}
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[IO.File]::WriteAllText($indexFile, $indexJson, $utf8NoBom)
[IO.File]::WriteAllText($headersFile, $hdrText, $utf8NoBom)
Write-Host ("  已写入 {0}/、index.json、_headers" -f $themeRepoRel) -ForegroundColor Green

# ------------------------------------------------ 7. 写后自检
$verifyIdx = ([IO.File]::ReadAllText($indexFile, [Text.Encoding]::UTF8)) | ConvertFrom-Json
[void](Assert-ThemeIndexObject $verifyIdx '新 index.json')
$hit = @($verifyIdx.themes | Where-Object { [string]$_.id -eq $themeId })
if ($hit.Count -ne 1) { throw "写后自检失败：index.json 中 id=$themeId 的条目数=$($hit.Count)" }
if ([long]$hit[0].size -ne $themeSize -or [string]$hit[0].sha256 -ne $themeSha) { throw "写后自检失败：index.json 的 size/sha256 与 theme.json 不一致" }
$destThemeCheck = Join-Path $destThemeDir 'theme.json'
if ((Get-FileHash -LiteralPath $destThemeCheck -Algorithm SHA256).Hash.ToLowerInvariant() -ne $themeSha) { throw "写后自检失败：目标 theme.json 哈希不一致" }
foreach ($f in $files) {
  $rel = [string]$f.path
  $dst = Join-Path $destThemeDir ($rel.Substring($prefix.Length) -replace '/', '\')
  if (-not (Test-Path -LiteralPath $dst)) { throw "写后自检失败：缺少 $dst" }
  $len = (Get-Item -LiteralPath $dst).Length
  if ($len -ne [long]$f.size) { throw "写后自检失败：$rel 大小 $len，声明 $($f.size)" }
  $h = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash.ToLowerInvariant()
  if ($h -ne [string]$f.sha256) { throw "写后自检失败：$rel sha256=$h，声明 $($f.sha256)" }
}
$hdrAfter = [IO.File]::ReadAllText($headersFile, [Text.Encoding]::UTF8)
$ruleAfter = Get-HeaderRuleFromText ($hdrAfter -replace "\r\n", $nl) "/clock/themes/$themeId/theme.json"
if ($null -eq $ruleAfter -or [string]$ruleAfter['cache-control'] -notmatch 'no-store') { throw "写后自检失败：_headers 的 theme.json 规则未生效" }
Write-Host "  写后自检通过" -ForegroundColor Green

# ------------------------------------------------ 8. 提交并推送
$paths = @($themeRepoRel, $indexRepoRel, $headersRepoRel)
Push-Location $repoRoot
$prevEap = $ErrorActionPreference
try {
  $ErrorActionPreference = 'Continue'
  & git add -- $paths 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "git add 失败（exit=$LASTEXITCODE）" }
  $msg = "theme: publish {0} {1}" -f $themeId, $theme.version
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
Write-Host "  等 1~2 分钟后执行： .\verify.ps1 -Env prod -Device s3"
Write-Host ("  index 地址：  https://givera.qzz.io/clock/themes/index.json")
Write-Host ("  theme 地址：  https://givera.qzz.io/clock/themes/{0}/theme.json" -f $themeId)
if (-not $NoPush) { Write-Host "  回滚：git revert 本次提交并 push；或把 backups/themes 里的旧 index.json 拷回再提交" }
