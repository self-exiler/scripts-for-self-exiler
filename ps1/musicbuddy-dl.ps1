<#
    musicbuddy-dl.ps1 — 扒取 MusicBuddy 分享页音频

用法：
    .\musicbuddy-dl.ps1 -Url "https://www.musicbuddy.cn/pages/share/<hash>"
    .\musicbuddy-dl.ps1 -Url "..." -OutDir "D:\Music"

原理：
    1) 分享页 hash 就是 songId，直接调
       GET https://www.musicbuddy.cn/openapi/musicbuddy/audio/share/result?songId=<hash>
    2) 返回 JSON 里带已签名的 CDN 直链 audioUrl（带 sign 与 t 过期时间）
    3) 用该直链下载 mp3，同时可另存封面与歌词
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Url,

    [string]$OutDir = (Get-Location).Path,

    # 额外下载封面图 / 歌词
    [switch]$WithCover,
    [switch]$WithLyric
)

$ErrorActionPreference = 'Stop'

# ---- 1. 从分享链接里抠出 hash（songId）--------------------------------
if ($Url -match 'share/([A-Za-z0-9_\-]+)') {
    $songId = $Matches[1]
}
elseif ($Url -match '^[A-Za-z0-9_\-]{8,}$') {
    $songId = $Url          # 直接传 songId 也行
}
else {
    throw "无法从 '$Url' 里解析出 share hash，请传完整的分享页链接。"
}

Write-Host "songId : $songId"

# ---- 2. 调分享结果接口 ------------------------------------------------
$api = "https://www.musicbuddy.cn/openapi/musicbuddy/audio/share/result?songId=$songId"
$headers = @{
    'Referer'    = 'https://www.musicbuddy.cn/'
    'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'
}

try {
    $resp = Invoke-WebRequest -Uri $api -Headers $headers -UseBasicParsing -TimeoutSec 30
}
catch {
    throw "接口请求失败：$($_.Exception.Message)"
}

$json = $resp.Content | ConvertFrom-Json
if ($json.code -ne '0') {
    throw "接口返回错误 code=$($json.code) message=$($json.message)"
}

$data = $json.data
if (-not $data.audioUrl) {
    throw "接口未返回 audioUrl。status=$($data.status) errorMessage=$($data.errorMessage)"
}

# ---- 3. 落盘 ------------------------------------------------------------
if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}
$OutDir = (Resolve-Path -LiteralPath $OutDir).Path

function Save-Remote {
    param([string]$RemoteUrl, [string]$DestPath, [hashtable]$ExtraHeaders)
    if (-not $RemoteUrl) { return $false }
    $h = @{}
    foreach ($k in $ExtraHeaders.Keys) { $h[$k] = $ExtraHeaders[$k] }
    try {
        Invoke-WebRequest -Uri $RemoteUrl -OutFile $DestPath -UseBasicParsing -TimeoutSec 120 -Headers $h
        return $true
    }
    catch {
        Write-Warning "下载失败：$RemoteUrl -> $($_.Exception.Message)"
        return $false
    }
}

# 文件名清洗
$title = ("{0} - {1}" -f $data.songName, $data.singerName)
$safe = $title -replace '[\\/:*?"<>|]', '_'
$mp3Path = Join-Path $OutDir "$safe.mp3"

Write-Host "音频直链 : $($data.audioUrl)"
Write-Host "保存到   : $mp3Path"

if (Save-Remote -RemoteUrl $data.audioUrl -DestPath $mp3Path -ExtraHeaders $headers) {
    $size = (Get-Item -LiteralPath $mp3Path).Length
    Write-Host ("✅ 音频下载完成：{0}  ({1:N0} 字节)" -f $mp3Path, $size) -ForegroundColor Green
}
else {
    Write-Warning "音频下载失败，可以手动复制上面的直链到浏览器下载。"
}

# 封面
if ($WithCover -and $data.coverUrl) {
    $coverPath = Join-Path $OutDir "$safe.jpg"
    if (Save-Remote -RemoteUrl $data.coverUrl -DestPath $coverPath -ExtraHeaders $headers) {
        Write-Host ("✅ 封面：{0}" -f $coverPath) -ForegroundColor Green
    }
}

# 歌词
if ($WithLyric -and $data.lyric) {
    $lrcPath = Join-Path $OutDir "$safe.txt"
    $lrc = $data.lrcLyric
    if (-not $lrc) { $lrc = $data.lyric }
    [System.IO.File]::WriteAllText($lrcPath, $lrc, [System.Text.UTF8Encoding]::new($false))
    Write-Host ("✅ 歌词：{0}" -f $lrcPath) -ForegroundColor Green
}

Write-Host ""
Write-Host "提示：直链带 sign/t 签名，有有效期；过期后重跑脚本即可拿到新签名。" -ForegroundColor Yellow
