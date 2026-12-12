<#
  离线签名 / 验签工具（ECDSA P-256 + SHA-256，纯 PowerShell，不依赖 openssl）
  ---------------------------------------------------------------
  兼容 Windows PowerShell 5.1 与 PowerShell 7。

  【签名约定】设备端必须按同一约定验：
    - 对「固件 SHA-256 的小写十六进制字符串（64 字符 ASCII）」签名/验签
    - 算法 ECDSA P-256 + SHA-256
    - 签名编码默认 DER（base64 后放进 manifest.sig）；-Format P1363 输出裸 r||s(64B)

  首次生成密钥（私钥只留本机，绝不进仓库）：
    .\sign-firmware.ps1 -NewKey -KeyDir .\keys

  签名（输出 sha256 + size + sig，直接贴进 manifest）：
    .\sign-firmware.ps1 -Firmware .\firmware.bin -KeyDir .\keys

  验签：
    .\sign-firmware.ps1 -Firmware .\firmware.bin -KeyDir .\keys -VerifyOnly -Sig "BASE64..."

  生成的 keys\ 目录：
    ota-private.json   私钥（自定义 JSON，只给本脚本用；保密）
    ota-public.pem     公钥 PEM(SPKI)，直接嵌进固件
    ota-public.raw.txt 未压缩 EC 点的 base64：0x04 || X || Y，共 65 字节（备用；固件主线请用 pem）
#>
[CmdletBinding()]
param(
  [string]$Firmware = '',
  [string]$KeyDir = '',
  [string]$Sig = '',
  [switch]$NewKey,
  [switch]$OverwriteKeys,
  [switch]$VerifyOnly,
  [ValidateSet('Der', 'P1363')][string]$Format = 'Der'
)

$ErrorActionPreference = 'Stop'

# PS 5.1 有时在 param 默认值里拿不到 $PSScriptRoot（用 -File 调用时为空字符串），
# 所以钥匙目录放到 param 之后再算。
if (-not $KeyDir) {
  $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } elseif ($PSCommandPath) { Split-Path -Parent $PSCommandPath } else { (Get-Location).Path }
  $KeyDir = Join-Path $scriptDir 'keys'
}

function ConvertTo-B64([byte[]]$b) { return [Convert]::ToBase64String($b) }
function ConvertFrom-B64([string]$s) { return [Convert]::FromBase64String($s.Trim()) }

function Get-DerLen([int]$n) {
  if ($n -lt 0x80) { return [byte[]]@($n) }
  $tmp = New-Object System.Collections.Generic.List[byte]
  while ($n -gt 0) { $tmp.Insert(0, [byte]($n -band 0xFF)); $n = $n -shr 8 }
  $out = New-Object System.Collections.Generic.List[byte]
  $out.Add([byte](0x80 -bor $tmp.Count))
  $out.AddRange($tmp)
  return $out.ToArray()
}

function New-Tlv([byte]$tag, [byte[]]$content) {
  $len = Get-DerLen $content.Length
  $out = New-Object byte[] (1 + $len.Length + $content.Length)
  $out[0] = $tag
  [Array]::Copy($len, 0, $out, 1, $len.Length)
  [Array]::Copy($content, 0, $out, 1 + $len.Length, $content.Length)
  return $out
}

function Get-P1363FromDer([byte[]]$der) {
  # 完全内联解析，避免 PSReference/索引转换的坑
  if ($der[0] -ne 0x30) { throw 'DER: 期望 SEQUENCE 标签' }
  $i = 1
  $b = [int]$der[$i]; $i++
  if (($b -band 0x80) -ne 0) {
    $n = $b -band 0x7F
    for ($k = 0; $k -lt $n; $k++) { $i++ }
  }
  # --- r ---
  if ($der[$i] -ne 0x02) { throw 'DER: r 不是 INTEGER' }
  $i++
  $rlen = [int]$der[$i]; $i++
  if (($rlen -band 0x80) -ne 0) {
    $n = $rlen -band 0x7F; $rlen = 0
    for ($k = 0; $k -lt $n; $k++) { $rlen = ($rlen -shl 8) -bor [int]$der[$i]; $i++ }
  }
  $r = New-Object byte[] $rlen
  [Array]::Copy($der, $i, $r, 0, $rlen); $i += $rlen
  # --- s ---
  if ($der[$i] -ne 0x02) { throw 'DER: s 不是 INTEGER' }
  $i++
  $slen = [int]$der[$i]; $i++
  if (($slen -band 0x80) -ne 0) {
    $n = $slen -band 0x7F; $slen = 0
    for ($k = 0; $k -lt $n; $k++) { $slen = ($slen -shl 8) -bor [int]$der[$i]; $i++ }
  }
  $s = New-Object byte[] $slen
  [Array]::Copy($der, $i, $s, 0, $slen)
  $r = Strip-Num $r; $s = Strip-Num $s
  if ($r.Length -gt 32 -or $s.Length -gt 32) { throw '签名数值超出 P-256 范围' }
  $out = New-Object byte[] 64
  [Array]::Copy($r, 0, $out, 32 - $r.Length, $r.Length)
  [Array]::Copy($s, 0, $out, 64 - $s.Length, $s.Length)
  return $out
}

function Strip-Num([byte[]]$v) {
  $a = $v
  while ($a.Length -gt 1 -and $a[0] -eq 0) { $a = $a[1..($a.Length - 1)] }
  return [byte[]]$a
}

function New-DerFromP1363([byte[]]$sig) {
  if ($sig.Length -ne 64) { throw "P1363 签名必须是 64 字节，实际 $($sig.Length)" }
  $r = Pad-Num $sig[0..31]
  $s = Pad-Num $sig[32..63]
  $content = [byte[]]((New-Tlv 0x02 $r) + (New-Tlv 0x02 $s))
  return (New-Tlv 0x30 $content)
}

function Pad-Num([byte[]]$v) {
  $i = 0
  while ($i -lt ($v.Length - 1) -and $v[$i] -eq 0) { $i++ }
  $a = [byte[]]$v[$i..($v.Length - 1)]
  if ($a[0] -band 0x80) { return [byte[]](@(0) + $a) }
  return $a
}

function New-KeyFiles {
  $priv = Join-Path $KeyDir 'ota-private.json'
  if ((Test-Path $priv) -and -not $OverwriteKeys) {
    throw "已存在私钥 $priv —— 更换公钥必须给所有设备重刷固件；确需更换请先备份旧密钥，再加 -OverwriteKeys 运行。"
  }
  New-Item -ItemType Directory -Force -Path $KeyDir | Out-Null
  $ec = [System.Security.Cryptography.ECDsa]::Create([System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
  $p = $ec.ExportParameters($true)
  $obj = [ordered]@{
    curve = 'P-256'
    d = (ConvertTo-B64 $p.D)
    x = (ConvertTo-B64 $p.Q.X)
    y = (ConvertTo-B64 $p.Q.Y)
  }
  Set-Content -LiteralPath (Join-Path $KeyDir 'ota-private.json') -Value ($obj | ConvertTo-Json) -Encoding UTF8

  # 手工构造 SubjectPublicKeyInfo（不依赖 .NET 5+ 的 ExportSubjectPublicKeyInfo）
  $oidEc = New-Tlv 0x06 ([byte[]]@(0x2A,0x86,0x48,0xCE,0x3D,0x02,0x01))
  $oidP256 = New-Tlv 0x06 ([byte[]]@(0x2A,0x86,0x48,0xCE,0x3D,0x03,0x01,0x07))
  $algId = New-Tlv 0x30 ([byte[]]($oidEc + $oidP256))
  $point = [byte[]](@(0x04) + $p.Q.X + $p.Q.Y)
  $bitStr = New-Tlv 0x03 ([byte[]](@(0x00) + $point))
  $spki = New-Tlv 0x30 ([byte[]]($algId + $bitStr))
  $b64 = [Convert]::ToBase64String($spki, [System.Base64FormattingOptions]::InsertLineBreaks)
  Set-Content -LiteralPath (Join-Path $KeyDir 'ota-public.pem') -Value ("-----BEGIN PUBLIC KEY-----`n$b64`n-----END PUBLIC KEY-----`n") -Encoding ASCII
  Set-Content -LiteralPath (Join-Path $KeyDir 'ota-public.raw.txt') -Value (ConvertTo-B64 $point) -Encoding ASCII

  Write-Host '已生成密钥：' -ForegroundColor Green
  Write-Host "  私钥（保密）：$(Join-Path $KeyDir 'ota-private.json')"
  Write-Host "  公钥 PEM    ：$(Join-Path $KeyDir 'ota-public.pem')"
  Write-Host "  公钥 raw    ：$(Join-Path $KeyDir 'ota-public.raw.txt')"
  $ec.Dispose()
}

function Import-PrivateKey {
  $path = Join-Path $KeyDir 'ota-private.json'
  if (-not (Test-Path -LiteralPath $path)) { throw "找不到私钥：$path（先跑 -NewKey）" }
  $j = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
  $ec = [System.Security.Cryptography.ECDsa]::Create()
  $pt = New-Object System.Security.Cryptography.ECPoint
  $pt.X = ConvertFrom-B64 $j.x
  $pt.Y = ConvertFrom-B64 $j.y
  $p = New-Object System.Security.Cryptography.ECParameters
  $p.Curve = [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256
  $p.D = ConvertFrom-B64 $j.d
  $p.Q = $pt
  $ec.ImportParameters($p)
  return $ec
}

if ($NewKey) { New-KeyFiles; exit 0 }

if (-not $Firmware) { throw '必须给 -Firmware' }
$fwPath = (Resolve-Path -LiteralPath $Firmware).Path
$sha = (Get-FileHash -LiteralPath $fwPath -Algorithm SHA256).Hash.ToLowerInvariant()
$size = (Get-Item -LiteralPath $fwPath).Length
Write-Host ("固件   : {0}" -f $fwPath)
Write-Host ("大小   : {0:N0} 字节" -f $size)
Write-Host ("sha256 : {0}" -f $sha) -ForegroundColor Cyan

$data = [Text.Encoding]::ASCII.GetBytes($sha)

if ($VerifyOnly) {
  if (-not $Sig) { throw '验签必须给 -Sig' }
  $raw = ConvertFrom-B64 $Sig
  if ($raw.Length -eq 64 -and $Format -ne 'Der') { $p1363 = $raw }
  else {
    $p1363 = Get-P1363FromDer $raw
    if ($null -eq $p1363) { throw '无法解析 DER 签名' }
  }
  $ec = Import-PrivateKey
  $ok = $ec.VerifyData($data, $p1363, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
  $ec.Dispose()
  if ($ok) { Write-Host '验签通过 ✅' -ForegroundColor Green; exit 0 }
  Write-Host '验签失败 ❌' -ForegroundColor Red; exit 1
}

$ec = Import-PrivateKey
$rawSig = [byte[]]$ec.SignData($data, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
$ec.Dispose()
# 无论 .NET Framework 还是 .NET 5+，默认返回 P1363(64 字节)；若不是则按 DER 处理
if ($rawSig.Length -ne 64) { $der = $rawSig; $rawSig = Get-P1363FromDer $der } else { $der = New-DerFromP1363 $rawSig }
$sigOut = if ($Format -eq 'P1363') { ConvertTo-B64 $rawSig } else { ConvertTo-B64 $der }

Write-Host ''
Write-Host 'manifest 里填这三项：' -ForegroundColor Green
Write-Host ('  "size": ' + $size)
Write-Host ('  "sha256": "' + $sha + '"')
Write-Host ('  "sig": "' + $sigOut + '"')
Write-Host ''
Write-Host ('直接传给发布脚本： -Sha256 ' + $sha + ' -Sig "' + $sigOut + '"') -ForegroundColor DarkGray
