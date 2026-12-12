<#
  OTA 线上验证脚本：逐条检查「硬性要求」
  ---------------------------------------------------------------
    .\verify.ps1 -Env staging -Device s3
    .\verify.ps1 -Env prod -Device c3 -KeepTemp

  检查项：
    1. 域名有 IPv4 A 记录
    2. TLS 1.2+ 可用，证书链完整，证书剩余天数
    3. manifest：200 / application/json / no-store / 字段合法
    4. 固件：200 / 准确 Content-Length / octet-stream / 无压缩 / Accept-Ranges
    5. Range：206 + Content-Range
    6. 整包 SHA-256 与 manifest 一致
    7. 不存在的路径返回 404（不是 200 HTML）
#>
[CmdletBinding()]
param(
  [ValidateSet('staging', 'prod')][string]$Env = 'staging',
  [ValidateSet('s3', 'c3')][string]$Device = 's3',
  [switch]$KeepTemp,
  [switch]$CertOnly
)

$ErrorActionPreference = 'Continue'
$script:Root = $PSScriptRoot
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
  foreach ($f in 'schema', 'device', 'build', 'version', 'url', 'size', 'sha256', 'sig', 'min_build', 'mandatory', 'notes') {
    if ($null -eq $m.$f) { throw "缺字段 $f" }
  }
  if ($m.schema -ne 1) { throw "schema=$($m.schema)" }
  if ($m.device -notin 's3', 'c3') { throw "device=$($m.device)" }
  if ($m.device -ne $Device) { throw "device=$($m.device)，但这个 URL 是 $Device 的" }
  if ([long]$m.build -le 0) { throw "build=$($m.build)" }
  if ($m.sha256 -notmatch '^[0-9a-f]{64}$') { throw "sha256 不是 64 位十六进制：$($m.sha256)" }
  if ([long]$m.size -le 0) { throw "size=$($m.size)" }
  if ([long]$m.min_build -gt [long]$m.build) { throw "min_build($($m.min_build)) > build($($m.build))" }
  if (-not $m.url.StartsWith('https://')) { throw "url 不是 https" }
  $script:man = $m
  if ([string]::IsNullOrWhiteSpace([string]$m.sig)) { "注意：sig 为空（仅测试可以，上线必须签）" }
  else { "build=$($m.build) version=$($m.version) size=$($m.size)" }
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
