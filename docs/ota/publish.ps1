<#
  OTA 发布脚本（Cloudflare R2 + 自定义域名）
  ---------------------------------------------------------------
  用法（在最常见的情况下）：

    # 1) 先发 staging
    .\publish.ps1 -Env staging -Device s3 -Build 2026121201 -Version 1.1.1 `
                  -Firmware .\firmware.bin -Notes "修复录像停止问题" -Sig "BASE64..."

    # 2) staging 用 verify.ps1 验完再发 prod
    .\publish.ps1 -Env prod -Device s3 -Build 2026121201 -Version 1.1.1 `
                  -Firmware .\firmware.bin -Notes "修复录像停止问题" -Sig "BASE64..."

    # 回滚（把上一个备份 manifest 原样发回去）
    .\publish.ps1 -Env prod -Device s3 -Rollback

    # 只演练，不上传
    .\publish.ps1 -Env staging -Device c3 -Build 2026121202 -Version 1.1.2 -Firmware .\c3.bin -DryRun

  设计要点：
  1. 固件先传，校验通过后才动 manifest；manifest 是单个 PUT，天然原子。
  2. 固件 key 带 build 号，发布后永不覆盖（脚本默认拒绝覆盖，除非 -Force）。
  3. manifest 上传后立刻回读校验，失败自动把上一个 manifest 发回去。
  4. 只保留最近 N 个 build（默认 3），当前 manifest 指向的那个永不删。
  5. 所有动作写日志到 .ota/logs/，备份在 .ota/backups/，历史在 .ota/history/。
#>
[CmdletBinding()]
param(
  [ValidateSet('staging', 'prod')][string]$Env = 'staging',
  [ValidateSet('s3', 'c3')][string]$Device = 's3',

  [long]$Build = 0,
  [string]$Version = '',
  [string]$Firmware = '',
  [string]$Notes = '',
  [string]$Sig = '',
  [long]$MinBuild = 0,
  [switch]$Mandatory,
  [string]$Sha256 = '',

  # 传了完整 manifest 文件就原样上传（字段/顺序/格式一律不动），只做校验
  [string]$Manifest = '',

  [switch]$DryRun,
  [switch]$Force,
  [switch]$SkipDeepVerify,

  [switch]$Rollback,
  [string]$RestoreFrom = '',
  [int]$KeepBuilds = 0
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ---------------------------------------------------------------- 基础
$script:Root = $PSScriptRoot
$script:Cfg = Get-Content -LiteralPath (Join-Path $script:Root 'ota.config.json') -Raw -Encoding utf8 | ConvertFrom-Json
$script:StateDir = Join-Path $script:Root '.ota'
foreach ($d in @('backups', 'logs', 'history')) {
  New-Item -ItemType Directory -Force -Path (Join-Path $script:StateDir $d) | Out-Null
}
$script:EnvDir = Join-Path $script:StateDir "backups\$Env"
New-Item -ItemType Directory -Force -Path $script:EnvDir | Out-Null

$script:HostName = $Cfg.environments.$Env.host
$script:Bucket = $Cfg.environments.$Env.bucket
$script:MaxKeep = if ($KeepBuilds -gt 0) { $KeepBuilds } else { [int]$Cfg.keepBuilds }
$script:Log = [ordered]@{ at = (Get-Date).ToString('o'); env = $Env; device = $Device; steps = @() }

function Say([string]$msg, [string]$color = 'Gray') { Write-Host $msg -ForegroundColor $color }
function Step([string]$msg) {
  Say ""
  Say "== $msg ==" 'Cyan'
  $script:Log.steps += [ordered]@{ step = $msg; at = (Get-Date).ToString('o') }
}
function Assert([bool]$cond, [string]$msg) { if (-not $cond) { throw $msg } }

function Esc-Json([string]$s) {
  if ($null -eq $s) { return '""' }
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.Append('"')
  foreach ($ch in $s.ToCharArray()) {
    switch -CaseSensitive ($ch) {
      '"' { [void]$sb.Append('\"'); continue }
      '\' { [void]$sb.Append('\\'); continue }
      "`n" { [void]$sb.Append('\n'); continue }
      "`r" { [void]$sb.Append('\r'); continue }
      "`t" { [void]$sb.Append('\t'); continue }
      default {
        if ([int]$ch -lt 0x20) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) }
        else { [void]$sb.Append($ch) }
      }
    }
  }
  [void]$sb.Append('"')
  return $sb.ToString()
}

# 严格按约定字段和顺序生成 manifest（给不手工写 manifest 的情况用）
function New-ManifestText {
  param([string]$Dev, [long]$B, [string]$Ver, [string]$Url, [long]$Size,
    [string]$Sha, [string]$Signature, [long]$MinB, [bool]$Mando, [string]$Note)
  $lines = @(
    '{'
    '  "schema": 1,'
    '  "device": ' + (Esc-Json $Dev) + ','
    '  "build": ' + $B + ','
    '  "version": ' + (Esc-Json $Ver) + ','
    '  "url": ' + (Esc-Json $Url) + ','
    '  "size": ' + $Size + ','
    '  "sha256": ' + (Esc-Json $Sha) + ','
    '  "sig": ' + (Esc-Json $Signature) + ','
    '  "min_build": ' + $MinB + ','
    '  "mandatory": ' + ($(if ($Mando) { 'true' } else { 'false' })) + ','
    '  "notes": ' + (Esc-Json $Note)
    '}'
  )
  return ($lines -join "`n") + "`n"
}

# ---------------------------------------------------------------- curl 封装
function ConvertFrom-HeaderText([string]$Text) {
  $h = @{}
  foreach ($line in ($Text -split "`r?`n")) {
    if ($line -match '^(?<k>[A-Za-z0-9\-]+):\s*(?<v>.*)$') {
      $h[$Matches.k.ToLowerInvariant()] = $Matches.v.Trim()
    }
  }
  return $h
}

function Invoke-CurlRaw {
  param([string[]]$CurlArgs)
  $old = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { $lines = & curl.exe @CurlArgs 2>$null } finally { $ErrorActionPreference = $old }
  $ex = $LASTEXITCODE
  if ($ex -ne 0) { throw "curl 失败（exit=$ex）：$($CurlArgs -join ' ')  <-- 域名解析 / TLS / 网络问题" }
  $code = 0
  if ($lines) { $code = [int]($lines | Select-Object -Last 1) }
  return @{ Code = $code; Lines = $lines; Exit = $ex }
}

function Invoke-Head([string]$Url) {
  $hdr = [IO.Path]::GetTempFileName()
  try {
    $r = Invoke-CurlRaw @('-sS', '--ssl-no-revoke', '-I', '-D', $hdr, '-o', 'NUL', '-w', '%{http_code}', $Url)
    return @{ Status = $r.Code; Headers = (ConvertFrom-HeaderText (Get-Content -LiteralPath $hdr -Raw -Encoding utf8)) }
  } finally { Remove-Item $hdr -Force -ErrorAction SilentlyContinue }
}

function Invoke-Get([string]$Url, [string]$OutFile) {
  $hdr = [IO.Path]::GetTempFileName()
  try {
    $r = Invoke-CurlRaw @('-sS', '--ssl-no-revoke', '-D', $hdr, '-o', $OutFile, '-w', '%{http_code}', $Url)
    return @{ Status = $r.Code; Headers = (ConvertFrom-HeaderText (Get-Content -LiteralPath $hdr -Raw -Encoding utf8)) }
  } finally { Remove-Item $hdr -Force -ErrorAction SilentlyContinue }
}

function Invoke-RangeHead([string]$Url, [string]$OutFile) {
  $hdr = [IO.Path]::GetTempFileName()
  try {
    $r = Invoke-CurlRaw @('-sS', '--ssl-no-revoke', '-r', '0-255', '-D', $hdr, '-o', $OutFile, '-w', '%{http_code}', $Url)
    return @{ Status = $r.Code; Headers = (ConvertFrom-HeaderText (Get-Content -LiteralPath $hdr -Raw -Encoding utf8)) }
  } finally { Remove-Item $hdr -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- wrangler 封装
function Invoke-Wrangler {
  param([string[]]$WArgs)
  $cmd = @($script:Cfg.wrangler) + $WArgs
  Say ("  > " + ($cmd -join ' ')) 'DarkGray'
  if ($DryRun) { Say '  [dry-run] 跳过实际执行' 'Yellow'; return }
  $exe = $cmd[0]
  $rest = if ($cmd.Count -gt 1) { $cmd[1..($cmd.Count - 1)] } else { @() }
  & $exe @rest | ForEach-Object { Say "    $_" 'DarkGray' }
  if ($LASTEXITCODE -ne 0) { throw "wrangler 执行失败（退出码 $LASTEXITCODE）：$($cmd -join ' ')" }
}

function Put-Object([string]$Key, [string]$File, [string]$ContentType, [string]$CacheControl) {
  Invoke-Wrangler @('r2', 'object', 'put', "$($script:Bucket)/$Key", "--file=$File",
    "--content-type=$ContentType", "--cache-control=$CacheControl")
}

function Delete-Object([string]$Key) {
  Invoke-Wrangler @('r2', 'object', 'delete', "$($script:Bucket)/$Key")
}

function Get-ManifestFromServer {
  $tmp = [IO.Path]::GetTempFileName()
  try {
    $r = Invoke-Get "https://$($script:HostName)/clock/$Device/manifest.json" $tmp
    $body = if ($r.Status -eq 200) { Get-Content -LiteralPath $tmp -Raw -Encoding utf8 } else { $null }
    return @{ Status = $r.Status; Headers = $r.Headers; Body = $body; Raw = $tmp }
  } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- 回滚模式
if ($Rollback) {
  Step "回滚 $Device @ $Env"
  $candidates = @(Get-ChildItem -LiteralPath $script:EnvDir -Filter "$Device-manifest-*.json" -File |
    Sort-Object LastWriteTime -Descending)
  if ($RestoreFrom) {
    Assert (Test-Path -LiteralPath $RestoreFrom) "找不到指定备份：$RestoreFrom"
    $src = (Resolve-Path -LiteralPath $RestoreFrom).Path
  } else {
    Assert ($candidates.Count -gt 0) "没有可回滚的备份（$script:EnvDir）"
    $src = $candidates[0].FullName
  }
  $text = Get-Content -LiteralPath $src -Raw -Encoding utf8
  $m = $text | ConvertFrom-Json
  Assert ($m.device -eq $Device) "备份里的 device=$($m.device)，和 -Device $Device 不一致"
  Say "将回滚到 build=$($m.build) version=$($m.version)（备份：$src）" 'Yellow'

  $key = "$($Cfg.objectKey.manifest -replace '\{device\}', $Device)"
  Put-Object $key $src $Cfg.headers.manifest.contentType $Cfg.headers.manifest.cacheControl

  $after = Get-ManifestFromServer
  Assert ($after.Status -eq 200) "回滚后 manifest 读取失败：HTTP $($after.Status)"
  $am = $after.Body | ConvertFrom-Json
  Assert ($am.build -eq $m.build) "回滚校验失败：服务器 build=$($am.build)，期望 $($m.build)"
  Say "回滚成功：线上 build=$($am.build)" 'Green'

  $script:Log.steps += [ordered]@{ rollbackTo = $m.build; source = $src }
  $script:Log.result = 'rollback-ok'
  $logPath = Join-Path $script:StateDir ("logs\rollback-$Env-$Device-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
  $script:Log | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $logPath -Encoding utf8
  exit 0
}

# ---------------------------------------------------------------- 参数校验
Step "校验参数"
Assert (-not [string]::IsNullOrWhiteSpace($Firmware) -or -not [string]::IsNullOrWhiteSpace($Manifest)) '必须给 -Firmware（或 -Manifest）'
Assert ($Build -gt 0) '必须给 -Build（单调递增的整数，如 2026121201）'
Assert (-not [string]::IsNullOrWhiteSpace($Version)) '必须给 -Version（如 1.1.1）'
Assert ($Version -match '^\d+\.\d+\.\d+$') "-Version 建议用 x.y.z，当前是：$Version"

$fwPath = if ($Firmware) { (Resolve-Path -LiteralPath $Firmware).Path } else { $null }
if ($fwPath) {
  Assert (Test-Path -LiteralPath $fwPath) "固件不存在：$fwPath"
}
$fwSize = if ($fwPath) { (Get-Item -LiteralPath $fwPath).Length } else { 0 }
$fwSha = if ($fwPath) { (Get-FileHash -LiteralPath $fwPath -Algorithm SHA256).Hash.ToLowerInvariant() } else { '' }

if ($Sha256) {
  Assert ($Sha256.ToLowerInvariant() -match '^[0-9a-f]{64}$') '-Sha256 必须是 64 位十六进制'
  if ($fwPath) { Assert ($Sha256.ToLowerInvariant() -eq $fwSha) "-Sha256 和文件实际值不一致：期望 $($Sha256.ToLower())，实际 $fwSha" }
  $fwSha = $Sha256.ToLowerInvariant()
}

$fwKey = $Cfg.objectKey.firmware -replace '\{device\}', $Device -replace '\{build\}', $Build
$manKey = $Cfg.objectKey.manifest -replace '\{device\}', $Device
$fwUrl = "https://$($script:HostName)/$fwKey"
$manUrl = "https://$($script:HostName)/$manKey"

Say ("环境   : {0}  ->  https://{1}  (bucket {2})" -f $Env, $script:HostName, $script:Bucket)
Say ("设备   : {0}" -f $Device)
Say ("build  : {0}" -f $Build)
Say ("固件   : {0}  ({1:N0} 字节)" -f $fwPath, $fwSize)
Say ("sha256 : {0}" -f $fwSha)
Say ("固件URL: {0}" -f $fwUrl)
if ([string]::IsNullOrWhiteSpace($Sig)) { Say "注意   : 没有给 -Sig，manifest 里签名会是空字符串（上线前必须补签名）" 'Yellow' }

$manText = $null
if ($Manifest) {
  Step "读取给定的 manifest（原样保留字段与格式）"
  $manPath = (Resolve-Path -LiteralPath $Manifest).Path
  $manText = Get-Content -LiteralPath $manPath -Raw -Encoding utf8
  $given = $manText | ConvertFrom-Json
  Assert ($given.schema -eq 1) "manifest.schema 必须是 1（现在 $($given.schema)）"
  Assert ($given.device -eq $Device) "manifest.device=$($given.device)，和 -Device $Device 不一致"
  Assert ([long]$given.build -eq $Build) "manifest.build=$($given.build)，和 -Build $Build 不一致"
  Assert ($given.sha256 -match '^[0-9a-f]{64}$') 'manifest.sha256 必须是 64 位十六进制'
  if ($fwPath) {
    Assert ($given.sha256.ToLowerInvariant() -eq $fwSha) "manifest.sha256 和固件实际哈希不一致：manifest=$($given.sha256)，实际=$fwSha"
    Assert ([long]$given.size -eq $fwSize) "manifest.size=$($given.size)，固件实际 $fwSize"
  }
  if (-not $DryRun -and ([string]$given.url) -ne $fwUrl) {
    Say "警告：manifest.url=$($given.url) 与目标 $fwUrl 不一致" 'Yellow'
    if (-not $Force) { throw "manifest.url 指向别的地址。确认要照原样发布就加 -Force" }
  }
  $fwSha = [string]$given.sha256
  $fwSize = if ($fwPath) { $fwSize } else { [long]$given.size }
}

# ---------------------------------------------------------------- 读当前线上状态并备份
Step "读取线上当前 manifest 并备份"
$current = Get-ManifestFromServer
$backupFile = $null
if ($current.Status -eq 200) {
  $curJson = $current.Body | ConvertFrom-Json
  Say ("当前线上: build={0} version={1} size={2}" -f $curJson.build, $curJson.version, $curJson.size)
  if (-not $Force) {
    Assert ([long]$Build -gt [long]$curJson.build) "新 build($Build) 必须大于线上 build($($curJson.build))；确实要重发/回退请加 -Force"
  }
  if ($curJson.sha256 -eq $fwSha) { Say "注意：新固件和线上 sha256 完全相同（是不是忘了重新编译？）" 'Yellow' }
  $backupFile = Join-Path $script:EnvDir ("$Device-manifest-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".json")
  Set-Content -LiteralPath $backupFile -Value $current.Body -Encoding utf8 -NoNewline
  Say "已备份旧 manifest -> $backupFile" 'DarkGray'
} elseif ($current.Status -eq 404) {
  Say "线上还没有 manifest（首次发布）" 'Yellow'
} else {
  throw "读取线上 manifest 失败：HTTP $($current.Status)（先确认域名/证书/缓存规则）"
}

# ---------------------------------------------------------------- 固件不可覆盖检查
Step "检查固件 URL 是否已被占用（URL 一旦发布不可覆盖）"
$head = Invoke-Head $fwUrl
if ($head.Status -eq 200) {
  if (-not $Force) {
    throw "固件 URL 已存在且可访问：$fwUrl`n发布后 URL 不允许覆盖。换一个新 build 号；确实要覆盖加 -Force（不推荐）"
  }
  Say "URL 已存在，-Force 覆盖（不推荐，设备缓存可能拿到旧字节）" 'Yellow'
} elseif ($head.Status -eq 404) {
  Say "URL 为空，可以发布" 'Green'
} else {
  Say "HEAD 返回 $($head.Status)，继续（上传后再验证）" 'Yellow'
}

# ---------------------------------------------------------------- 上传固件
Step "上传固件（immutable 长缓存）"
Put-Object $fwKey $fwPath $Cfg.headers.firmware.contentType $Cfg.headers.firmware.cacheControl

Step "校验固件：Content-Length / 类型 / Range"
$head = Invoke-Head $fwUrl
Assert ($head.Status -eq 200) "固件 HEAD 期望 200，实际 $($head.Status)"
$cl = [long]($head.Headers['content-length'])
Assert ($cl -eq $fwSize) "Content-Length=$cl，本地文件 $fwSize 字节，不一致"
$ct = [string]$head.Headers['content-type']
Assert ($ct -like 'application/octet-stream*') "Content-Type=$ct，期望 application/octet-stream"
Assert ([string]::IsNullOrEmpty([string]$head.Headers['content-encoding'])) "响应带了 Content-Encoding=$($head.Headers['content-encoding'])，固件不能被压缩"
$ar = [string]$head.Headers['accept-ranges']
Assert ($ar -match 'bytes') "Accept-Ranges=$ar，需要 bytes（断点重试）"
Say "  Content-Length / Content-Type / Accept-Ranges 正常" 'Green'

$rangeTmp = [IO.Path]::GetTempFileName()
try {
  $r1 = Invoke-RangeHead $fwUrl $rangeTmp
  Assert ($r1.Status -eq 206) "Range 请求期望 206，实际 $($r1.Status)"
  $cr = [string]$r1.Headers['content-range']
  Assert ($cr -eq "bytes 0-255/$fwSize") "Content-Range=$cr，期望 bytes 0-255/$fwSize"
  $rl = [long]$r1.Headers['content-length']
  Assert ($rl -eq 256) "Range 响应 Content-Length=$rl，期望 256"
  Say "  Range 206 + Content-Range 正常" 'Green'
} finally { Remove-Item $rangeTmp -Force -ErrorAction SilentlyContinue }

if (-not $SkipDeepVerify) {
  Step "整包下载并核对 SHA-256（顺便验证 GET 200 的准确字节数）"
  $dlTmp = Join-Path ([IO.Path]::GetTempPath()) ("ota-verify-" + [guid]::NewGuid().ToString('N') + '.bin')
  try {
    $g = Invoke-Get $fwUrl $dlTmp
    Assert ($g.Status -eq 200) "下载期望 200，实际 $($g.Status)"
    $dlSize = (Get-Item -LiteralPath $dlTmp).Length
    Assert ($dlSize -eq $fwSize) "下载得到 $dlSize 字节，期望 $fwSize"
    $dlSha = (Get-FileHash -LiteralPath $dlTmp -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert ($dlSha -eq $fwSha) "下载内容 SHA-256 不匹配：$dlSha != $fwSha"
    Say "  下载 $dlSize 字节，SHA-256 一致" 'Green'
  } finally { Remove-Item $dlTmp -Force -ErrorAction SilentlyContinue }
}

# ---------------------------------------------------------------- 组装 manifest
Step "准备 manifest"
if (-not $manText) {
  $manText = New-ManifestText -Dev $Device -B $Build -Ver $Version -Url $fwUrl -Size $fwSize `
    -Sha $fwSha -Signature $Sig -MinB $MinBuild -Mando $Mandatory.IsPresent -Note $Notes
}
$tmpMan = [IO.Path]::GetTempFileName()
$tmpMan2 = "$tmpMan.json"
Move-Item -LiteralPath $tmpMan -Destination $tmpMan2 -Force
Set-Content -LiteralPath $tmpMan2 -Value $manText -Encoding utf8 -NoNewline
Say "  manifest:" 'DarkGray'
$manText.TrimEnd() -split "`n" | ForEach-Object { Say "    $_" 'DarkGray' }

$manifestPushed = $false
try {
  # ---------------------------------------------------------------- 上传 manifest
  Step "上传 manifest（原子替换）"
  Put-Object $manKey $tmpMan2 $Cfg.headers.manifest.contentType $Cfg.headers.manifest.cacheControl
  $manifestPushed = $true

  Step "回读校验 manifest"
  $after = Get-ManifestFromServer
  Assert ($after.Status -eq 200) "manifest 回读期望 200，实际 $($after.Status)"
  $cc = [string]$after.Headers['cache-control']
  Assert ($cc -match 'no-store') "manifest Cache-Control=$cc，必须含 no-store"
  $ct2 = [string]$after.Headers['content-type']
  Assert ($ct2 -like 'application/json*') "manifest Content-Type=$ct2"
  $am = $after.Body | ConvertFrom-Json
  Assert ([long]$am.build -eq $Build) "回读 build=$($am.build)，期望 $Build"
  Assert ([string]$am.url -eq $fwUrl) "回读 url=$($am.url)，期望 $fwUrl"
  Assert ([long]$am.size -eq $fwSize) "回读 size=$($am.size)，期望 $fwSize"
  Assert ([string]$am.sha256 -eq $fwSha) "回读 sha256 不一致"
  Assert ([string]$am.device -eq $Device) "回读 device=$($am.device)"
  Say "  manifest 字段、缓存头、类型全部正确" 'Green'

  # 归档一份历史 manifest（便于以后从任何机器回滚）
  $histKey = "clock/$Device/history/$Build.json"
  Put-Object $histKey $tmpMan2 $Cfg.headers.manifest.contentType $Cfg.headers.manifest.cacheControl

  # ---------------------------------------------------------------- 保留 N 个旧 build
  Step "清理旧 build（保留最近 $($script:MaxKeep) 个，当前指向的不删）"
  $histFile = Join-Path $script:StateDir "history\$Env-$Device.json"
  $hist = @()
  if (Test-Path -LiteralPath $histFile) {
    $hist = @(Get-Content -LiteralPath $histFile -Raw -Encoding utf8 | ConvertFrom-Json)
  }
  $hist = $hist | Where-Object { [long]$_.build -ne $Build }
  $hist += [pscustomobject]@{ build = $Build; key = $fwKey; size = $fwSize; sha256 = $fwSha; url = $fwUrl; publishedAt = (Get-Date).ToString('o') }
  $keep = @($hist | Sort-Object build -Descending | Select-Object -First $script:MaxKeep)
  $drop = @($hist | Where-Object { $_.build -notin @($keep.build) })
  foreach ($d in $drop) {
    Say "  删除旧 build $($d.build) -> $($d.key)" 'DarkGray'
    Delete-Object $d.key
  }
  Set-Content -LiteralPath $histFile -Value (ConvertTo-Json -InputObject @($keep | Sort-Object build) -Depth 5) -Encoding utf8

  # ---------------------------------------------------------------- 完成
  $script:Log.result = 'published'
  $script:Log.build = $Build
  $script:Log.firmware = [ordered]@{ key = $fwKey; size = $fwSize; sha256 = $fwSha; url = $fwUrl }
  $script:Log.manifest = [ordered]@{ key = $manKey; url = $manUrl; backupOfPrevious = $backupFile }
  $script:Log.retired = @($drop | ForEach-Object { $_.build })

  Say ""
  Say "发布完成 🎉" 'Green'
  Say ("  manifest : {0}" -f $manUrl)
  Say ("  firmware : {0}" -f $fwUrl)
  Say ("  直链测试 : curl -sS -r 0-255 -o NUL -w '%{http_code}' {0}" -f $fwUrl) 'DarkGray'
  Say ""
  Say "下一步：.\verify.ps1 -Env $Env -Device $Device" 'Cyan'
}
catch {
  Say ""
  Say "失败：$($_.Exception.Message)" 'Red'
  $script:Log.result = 'failed'
  $script:Log.error = $_.Exception.Message
  if ($manifestPushed -and $backupFile) {
    Say "正在自动回滚 manifest 到发布前版本..." 'Yellow'
    try {
      Put-Object $manKey $backupFile $Cfg.headers.manifest.contentType $Cfg.headers.manifest.cacheControl
      $rb = Get-ManifestFromServer
      Say "已回滚，线上 build=$(($rb.Body | ConvertFrom-Json).build)" 'Yellow'
      $script:Log.autoRollback = 'ok'
    } catch {
      Say "自动回滚也失败了：$($_.Exception.Message)" 'Red'
      Say "手动恢复：.\publish.ps1 -Env $Env -Device $Device -Rollback -RestoreFrom `"$backupFile`"" 'Red'
      $script:Log.autoRollback = 'failed'
    }
  } elseif ($backupFile) {
    Say "manifest 尚未替换，线上仍是旧版本（旧 manifest 已备份：$backupFile）" 'DarkGray'
  }
  $logPath = Join-Path $script:StateDir ("logs\publish-$Env-$Device-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".json")
  $script:Log | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $logPath -Encoding utf8
  exit 1
}
finally {
  Remove-Item -LiteralPath $tmpMan2 -Force -ErrorAction SilentlyContinue
}

$logPath = Join-Path $script:StateDir ("logs\publish-$Env-$Device-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + ".json")
$script:Log | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $logPath -Encoding utf8
Say "日志：$logPath" 'DarkGray'
exit 0
