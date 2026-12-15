<#
.SYNOPSIS
    版本号的唯一入口：改源码内所有版本字段 + 提交 + 打 tag；或校验 / 打印当前版本。

.DESCRIPTION
    放置位置：installer/bump.ps1

    三个模式：
      默认（-Version）   改字段 → commit → tag。本地跑，不要在 CI 里做版本变更。
      -Verify <tag>      校验 tag 与源码版本一致，不一致抛错。CI 的 prepare 阶段调用。
      -PrintVersion      打印当前源码的数字版本段。CI 算 nightly 基数用。

.EXAMPLE
    ./installer/bump.ps1 -Version 1.2.0
    ./installer/bump.ps1 -Version 1.2.0 -Push
    ./installer/bump.ps1 -Verify v1.2.0
    ./installer/bump.ps1 -PrintVersion
#>
[CmdletBinding(DefaultParameterSetName = 'Bump', SupportsShouldProcess)]
param(
    [Parameter(ParameterSetName = 'Bump', Mandatory, Position = 0)]
    [string]$Version,

    [Parameter(ParameterSetName = 'Verify', Mandatory)]
    [string]$Verify,

    [Parameter(ParameterSetName = 'Print', Mandatory)]
    [switch]$PrintVersion,

    [switch]$NoCommit,
    [switch]$NoTag,
    [switch]$Push
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot    # installer/ 的上级即仓库根

# ═══════════════════════════════════════════════════════════════════
# 文件 I/O：必须绕开 Get-Content / Set-Content
#   - PowerShell 5.1 的 Get-Content -Raw 把无 BOM 的 UTF-8 当 ANSI 读，
#     项目文件里的中文注释会被读成乱码，再写回就永久损坏。
#   - Set-Content 在 5.1 默认写 ANSI，在 7 默认写 utf8NoBOM，两者行为不一致。
# 这里统一：检出 BOM → 明确按 UTF-8 解码 → 原样写回（保留原文件的 BOM 状态）。
# 若解码出现替换字符 U+FFFD，说明原文件其实是 ANSI/GBK 遗留文件，退回系统默认编码。
# ═══════════════════════════════════════════════════════════════════
function Read-TextFile {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $utf8 = New-Object System.Text.UTF8Encoding($false)

    if ($hasBom) {
        return @{ Text = $utf8.GetString($bytes, 3, $bytes.Length - 3); Bom = $true; Legacy = $false }
    }
    $text = $utf8.GetString($bytes)
    if ($text.IndexOf([char]0xFFFD) -ge 0) {
        # 不是合法 UTF-8，按遗留 ANSI 读，并原样按 ANSI 写回，避免二次损坏
        return @{ Text = [System.Text.Encoding]::Default.GetString($bytes); Bom = $false; Legacy = $true }
    }
    return @{ Text = $text; Bom = $false; Legacy = $false }
}

function Write-TextFile {
    param([string]$Path, [string]$Text, [bool]$HasBom, [bool]$Legacy)
    if ($Legacy) {
        [System.IO.File]::WriteAllText($Path, $Text, [System.Text.Encoding]::Default)
        return
    }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($HasBom)))
}

# ═══════════════════════════════════════════════════════════════════
# 读当前版本用：按顺序找第一个命中的来源
# ═══════════════════════════════════════════════════════════════════
$versionSources = @(
    @{ Path = 'Directory.Build.props'; Pattern = '<Version>([^<]+)</Version>' }
    @{ Path = 'Cargo.toml';            Pattern = '(?m)^version\s*=\s*"([^"]+)"' }
    # Kotlin / Android 常见做法：版本集中放 gradle.properties
    @{ Path = 'gradle.properties';     Pattern = '(?m)^app\.versionName\s*=\s*([^\r\n]+)' }
    @{ Path = 'app/build.gradle.kts';  Pattern = 'versionName\s*=\s*"([^"]+)"' }
    @{ Path = 'app/build.gradle';      Pattern = "versionName\s+['`"]([^'`"]+)['`"]" }
)

# versionCode 自增源（Android 硬限制 2100000000，耗尽后永远发不出新版）
$versionCodeSource = @{
    Paths   = @('gradle.properties', 'app/build.gradle.kts', 'app/build.gradle')
    Pattern = 'versionCode\s*[= ]\s*(\d+)'
    Max     = 2100000000
}

function Read-FirstVersion {
    foreach ($s in $versionSources) {
        $full = Join-Path $repoRoot $s.Path
        if (-not (Test-Path -LiteralPath $full)) { continue }
        $m = [regex]::Match((Read-TextFile -Path $full).Text, $s.Pattern)
        if ($m.Success) { return @{ Value = $m.Groups[1].Value; From = $s.Path } }
    }
    return $null
}

# ════════════════════════════════════
# 模式：-PrintVersion
# ════════════════════════════════════
if ($PrintVersion) {
    $found = Read-FirstVersion
    if (-not $found) {
        throw '找不到版本字段。请检查 bump.ps1 顶部的 $versionSources 是否与项目实际布局一致。'
    }
    # 只输出数字段（去掉 -beta 之类），供 CI 拼 nightly 的基数
    Write-Output ([regex]::Match($found.Value, '^\d+(?:\.\d+){0,3}').Value)
    return
}

# ════════════════════════════════════
# 模式：-Verify
# ════════════════════════════════════
if ($Verify) {
    $tagVersion = $Verify -replace '^v', ''
    $found = Read-FirstVersion
    if (-not $found) {
        throw '找不到版本字段，无法校验。请先修好 $versionSources。'
    }
    if ($found.Value -ne $tagVersion) {
        throw @"
tag $Verify 与源码版本 $($found.Value) 不一致（来源：$($found.From)）。

不要手打 tag。正确做法：
    ./installer/bump.ps1 -Version $tagVersion -Push

手打 tag 的后果：文件名是 $tagVersion，安装包自称 $($found.Value)，MSI ProductVersion 也还是旧的
→ 用户装了新版但系统认为没升级，下次永远升不上去。
"@
    }
    Write-Output "版本校验通过：$tagVersion（来源：$($found.From)）"
    return
}

# ════════════════════════════════════
# 模式：Bump（默认）
# ════════════════════════════════════
$m = [regex]::Match($Version, '^(?<num>\d+(?:\.\d+){1,2})(?:-(?<pre>[0-9A-Za-z.]+))?$')
if (-not $m.Success) {
    throw "版本号格式非法：'$Version'。应为 1.2 / 1.2.0 / 1.2.0-beta.1（nightly 的四段版本由 CI 计算，不要用它 bump）"
}

$parts  = $m.Groups['num'].Value -split '\.'
$major  = [int]$parts[0]
$minor  = if ($parts.Count -ge 2) { [int]$parts[1] } else { 0 }
$patch  = if ($parts.Count -ge 3) { [int]$parts[2] } else { 0 }

$semver     = "$major.$minor.$patch"      # 语义化版本 / 文件名基底 / MSI ProductVersion
$numeric3   = "$major.$minor.$patch"      # FileVersion
$asmVersion = "$major.$minor.$patch.0"    # AssemblyVersion 必须四段数字

# versionCode 自增
$versionCode = $null
foreach ($p in $versionCodeSource.Paths) {
    $full = Join-Path $repoRoot $p
    if (-not (Test-Path -LiteralPath $full)) { continue }
    $vm = [regex]::Match((Read-TextFile -Path $full).Text, $versionCodeSource.Pattern)
    if (-not $vm.Success) { continue }
    $current = [int]$vm.Groups[1].Value
    if ($current -ge $versionCodeSource.Max) {
        throw "versionCode 已耗尽（当前 $current，上限 $($versionCodeSource.Max)），Android 从此无法发新版。"
    }
    $versionCode = $current + 1
    break
}
if ($null -eq $versionCode) { $versionCode = 1 }

# ═══════════════════════════════════════════════════════════════════
# 目标表：这个项目的版本字段在哪、怎么改。
# 必须定义在 $semver / $asmVersion / $versionCode 之后 —— PowerShell 的
# 数组字面量在定义时就求值，放前面会把版本号插成空串。
# 只处理实际存在的文件，不存在的静默跳过（可以同时留着多套配置）。
# OnlyFirst=$true 用于 Cargo.toml：全局替换会把 dependencies 的版本一起改掉。
# ═══════════════════════════════════════════════════════════════════
$targets = @(
    # ── .NET ──
    @{ Path = 'Directory.Build.props'; Pattern = '<Version>[^<]*</Version>';                Replace = "<Version>$Version</Version>" }
    @{ Path = 'Directory.Build.props'; Pattern = '<FileVersion>[^<]*</FileVersion>';        Replace = "<FileVersion>$numeric3</FileVersion>" }
    @{ Path = 'Directory.Build.props'; Pattern = '<AssemblyVersion>[^<]*</AssemblyVersion>'; Replace = "<AssemblyVersion>$asmVersion</AssemblyVersion>" }
    # ── Rust（行首锚点，天然只命中 [package] 段的 version）──
    @{ Path = 'Cargo.toml'; Pattern = '(?m)^version\s*=\s*"[^"]*"'; Replace = "version = `"$semver`""; OnlyFirst = $true }
    # ── Kotlin / Android：版本集中在 gradle.properties ──
    # 用 [^\r\n]* 而不是 .* —— .NET 的 . 会吃掉 \r，CRLF 文件改完会变成混合行尾
    @{ Path = 'gradle.properties'; Pattern = '(?m)^app\.versionName[^\r\n]*'; Replace = "app.versionName=$Version" }
    @{ Path = 'gradle.properties'; Pattern = '(?m)^app\.versionCode[^\r\n]*'; Replace = "app.versionCode=$versionCode" }
    # ── Kotlin：Compose Desktop 的 packageVersion 必须三段、每段 ≤255，所以用 $numeric3 不用 $Version ──
    # 路径支持单层通配（*/build.gradle.kts），适配多模块工程的 desktopApp / composeApp 等模块名差异
    @{ Path = '*/build.gradle.kts'; Pattern = 'packageVersion\s*=\s*"[^"]*"'; Replace = "packageVersion = `"$numeric3`"" }
    # ── Android（版本直接写在 build 脚本里时）──
    @{ Path = 'app/build.gradle.kts'; Pattern = 'versionName\s*=\s*"[^"]*"';       Replace = "versionName = `"$Version`"" }
    @{ Path = 'app/build.gradle.kts'; Pattern = 'versionCode\s*=\s*\d+';           Replace = "versionCode = $versionCode" }
    @{ Path = 'app/build.gradle';     Pattern = "versionName\s+['`"][^'`"]*['`"]"; Replace = "versionName `"$Version`"" }
    @{ Path = 'app/build.gradle';     Pattern = 'versionCode\s+\d+';               Replace = "versionCode $versionCode" }
)

Write-Output "版本：$Version  →  semver=$semver  asm=$asmVersion  versionCode=$versionCode"

$changed = New-Object System.Collections.Generic.List[string]
$missing = New-Object System.Collections.Generic.List[string]

foreach ($t in $targets) {
    # 路径支持单层通配（如 */build.gradle.kts），用来适配多模块 Kotlin 工程里
    # desktopApp / composeApp 这类模块名差异。`**` 不支持，需要递归请自己展开。
    $rawPath = Join-Path $repoRoot $t.Path
    if ($t.Path -match '[*?]') {
        $resolved = @(Get-ChildItem -Path $rawPath -File -ErrorAction SilentlyContinue)
    }
    else {
        $resolved = @(Get-Item -LiteralPath $rawPath -ErrorAction SilentlyContinue)
    }
    if ($resolved.Count -eq 0) { $missing.Add($t.Path); continue }

    foreach ($item in $resolved) {
        $full = $item.FullName
        $rel  = $full.Substring($repoRoot.Length).TrimStart('\', '/')

        $file = Read-TextFile -Path $full
        $content = $file.Text
        $rx = [regex]::new($t.Pattern)
        # 注意：Regex.Replace 的 4 参重载第 4 位是 RegexOptions(int)，不是 count。
        # 限定替换次数要用实例方法 Replace(input, replacement, count)。
        $updated = if ($t.OnlyFirst) { $rx.Replace($content, $t.Replace, 1) } else { $rx.Replace($content, $t.Replace) }

        if ($updated -ne $content) {
            if ($PSCmdlet.ShouldProcess($rel, '替换版本字段')) {
                Write-TextFile -Path $full -Text $updated -HasBom $file.Bom -Legacy $file.Legacy
                $changed.Add("$rel  ←  $($t.Pattern)")
            }
        }
    }
}

if ($changed.Count -eq 0) {
    # 静默无操作是最坏结果：tag 打了、版本没改。必须炸。
    throw @"
没有任何文件被修改。可能原因：
  1) 版本号已经是 $Version（那就直接 ./installer/bump.ps1 -Verify v$Version 校验并手动打 tag）
  2) 目标表与项目实际布局不符 —— 检查 bump.ps1 顶部的 `$targets 里 Pattern 是否匹配
文件不存在的路径：$($missing -join ', ')
"@
}

Write-Output "已修改 $($changed.Count) 处："
$changed | ForEach-Object { Write-Output "  $_" }

# ── 自证：改完再读一次，确认读到的就是目标版本 ──
$after = Read-FirstVersion
if (-not $after) { throw '改完读不到版本字段，$versionSources 配置有问题' }
if (-not $after.Value.StartsWith($semver)) {
    throw "改完读回的版本是 '$($after.Value)'，与期望的 '$Version' 不符"
}
Write-Output "读回校验通过：$($after.Value)"

if ($NoCommit) {
    Write-Output '已跳过提交与打 tag（-NoCommit）'
    return
}

if ($PSCmdlet.ShouldProcess('git', "commit + tag v$Version")) {
    git -C $repoRoot add -A
    if ($LASTEXITCODE -ne 0) { throw 'git add 失败' }

    git -C $repoRoot commit -m "chore(release): v$Version"
    if ($LASTEXITCODE -ne 0) { throw 'git commit 失败（工作区没有变更，或 hook 拦下了）' }

    if (-not $NoTag) {
        git -C $repoRoot tag "v$Version"
        if ($LASTEXITCODE -ne 0) { throw "git tag v$Version 失败（tag 可能已存在）" }
        Write-Output "已创建 tag v$Version"
    }
}

if ($Push) {
    if ($PSCmdlet.ShouldProcess('origin', "push 分支与 tag v$Version")) {
        git -C $repoRoot push
        if ($LASTEXITCODE -ne 0) { throw 'git push 分支失败' }
        if (-not $NoTag) {
            git -C $repoRoot push origin "v$Version"
            if ($LASTEXITCODE -ne 0) { throw 'git push tag 失败' }
        }
        Write-Output '已推送，发布流水线应被触发'
    }
}
else {
    Write-Output "未推送。确认无误后执行：git push && git push origin v$Version"
}
