<#
  OTA 线上验证脚本：逐条检查「硬性要求」
  ---------------------------------------------------------------
    .\verify.ps1 -Env staging -Device s3
    .\verify.ps1 -Env prod -Device c3 -KeepTemp
    .\verify.ps1 -Env prod -Device s3 -Local        # 离线校验仓库 public/...（不联网，适合提交前）
    .\verify.ps1 -Env prod -Device s3 -SkipVersions # 跳过 versions.json 多版本检查（兼容旧部署）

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
  -Local：不联网，校验仓库里的 manifest.json、versions.json、每个 release 的 .bin、_headers。
#>
[CmdletBinding()]
param(
  [ValidateSet('staging', 'prod')][string]$Env = 'staging',
  [ValidateSet('s3', 'c3')][string]$Device = 's3',
  [switch]$KeepTemp,
  [switch]$CertOnly,
  [switch]$Local,
  [switch]$SkipVersions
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
