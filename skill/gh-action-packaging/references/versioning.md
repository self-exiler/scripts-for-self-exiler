# 版本号：单一真相与 tag 策略

版本号是打包流水线里最容易漂移的东西，也是坏包最常见的原因。本文定义"版本号从哪来、往哪去、怎么校验"。

## 1. 版本号有四个消费者

同一个版本串必须同时满足四个地方，任何一处不一致都是坏包：

| 消费者 | 约束 | 例 |
|---|---|---|
| 产物文件名 | 人类可读，可含 `beta`/`rc` | `SongYueLauncher-windows-x64-0.4.1beta.msi` |
| 源码内版本字段 | 语言/框架各自的规则 | `<Version>0.4.1</Version>` / `Cargo.toml` / `versionName` |
| **MSI ProductVersion** | **只能是 1–4 段数字**，`0.4.1beta` 会被 WiX 拒或产出畸形包 | `0.4.1.0` |
| git tag / Release 标题 | 与文件名一致，供人检索 | `v0.4.1beta` |

当前 skill 的历史缺口就是只写了"版本号取 tag 去 v 前缀"，没说 tag 从哪来、怎么保证和源码字段一致。

## 2. bump.ps1 是唯一入口

**不要用 CI 做版本号变更。** 用本地脚本：

```
installer/bump.ps1 -Version 1.2.0            # 改源码字段 → 提交 → 打 tag v1.2.0
installer/bump.ps1 -Version 1.2.0 -Push      # 再 push 分支与 tag，触发发布
installer/bump.ps1 -Version 1.2.0 -NoTag     # 只改文件，不提交（先本地验证）
installer/bump.ps1 -PrintVersion             # 打印当前源码版本（CI 算 nightly 基数用）
installer/bump.ps1 -Verify v1.2.0            # 校验 tag 与源码版本一致，不一致抛错（CI 用）
```

四个理由选它而不是"CI bump-version 工作流"：

- **符合本技能的立身原则**：本地能力与 CI 完全同源，出问题本地就能复现。
- **不会触发循环构建**：CI 里 bot commit + push 会再次触发同一批 workflow，需要额外用 `[skip ci]` 或 job 排除来兜，容易漏。
- **tag 与文件变更在同一个原子操作里**，不会出现"改了文件没打 tag"或"打了 tag 没改文件"。
- **离线可用**，不需要 `contents: write` 之外的任何权限。

> 什么时候适合 CI bump：手机端发版、需要多人协作时点一下按钮。代价是上面的循环触发问题和 bot 提交噪音。zhihu-plus-plus 选了这条路（`bump-version.yml`），因为它有 versionCode 自增需求且发版频繁。

### 目标字段表要写在脚本顶部

不同项目版本字段位置不同，`bump.ps1` 用一张可编辑的表驱动，避免每次改脚本逻辑：

```powershell
$targets = @(
    # .NET
    @{ Path='Directory.Build.props'; Pattern='<Version>[^<]*</Version>';        Replace="<Version>$numeric</Version>" }
    @{ Path='Directory.Build.props'; Pattern='<FileVersion>[^<]*</FileVersion>'; Replace="<FileVersion>$numeric</FileVersion>" }
    # Rust
    @{ Path='Cargo.toml';            Pattern='^version\s*=\s*"[^"]*"';           Replace="version = `"$numeric`"";  OnlyFirst=$true }
    # Android
    @{ Path='app/build.gradle.kts';  Pattern='versionName\s*=\s*"[^"]*"';        Replace="versionName = `"$Version`"" }
    @{ Path='app/build.gradle.kts';  Pattern='versionCode\s*=\s*\d+';            Replace="versionCode = $versionCode" }
)
```

`OnlyFirst` 很重要：`Cargo.toml` 里 `version` 出现在 `[package]` 和每个 `[dependencies.x]` 里，全局替换会把所有依赖版本改成项目版本。**只替换第一处**，并加一条断言："替换前后 `[package]` 段的 version 确实变了"。

## 3. 版本号形态：正式版三段，nightly 四段

| 场景 | 形态 | 例 |
|---|---|---|
| 正式版 | `MAJOR.MINOR.PATCH[-pre]` | `1.2.0`、`1.2.0-rc.1` |
| nightly | `MAJOR.MINOR.PATCH.<run_number>` | `1.2.0.37` |
| MSI ProductVersion | 数字 1–4 段，pre 后缀必须剥掉 | `1.2.0.0` / `1.2.0.37` |

### 为什么 nightly 必须四段 —— Windows Installer 的硬约束

在同一个 `UpgradeCode` 下，**只有 ProductVersion 严格变大才允许 major upgrade**（替换旧版）。

如果 nightly 和正式版用同一个 `ProductVersion`，后果是二选一：

- 安装程序判定"已安装同版本"，**拒绝安装**；或
- 两个包 ProductCode 不同 → **并排双装**，用户机器上出现两份、开始菜单两个入口、卸载只删一个。

所以 nightly 必须带一个单调递增的分量。`.0.<run_number>` 是最省事的做法：`github.run_number` 在整个仓库生命周期内单调递增，天然满足。

基数（`MAJOR.MINOR.PATCH`）要取**当前开发中的下一个版本**（即源码里的版本字段），不要写死。这样：

```
nightly 1.2.0.37  →  正式 1.3.0   ：升级正常（1.3.0 > 1.2.0.37）
正式 1.3.0        →  新 nightly 1.3.0.12 ：升级正常
```

如果基数取 `0.0.0`，装过 nightly 的用户装正式版时 `1.3.0 > 0.0.0.37` 也能升，但版本号语义混乱、无法从版本号判断来源。**不要**取固定值。

CI 里算 nightly 版本：

```powershell
$base = ./installer/bump.ps1 -PrintVersion        # 源码里的 1.2.0
$version = "$base.$env:GITHUB_RUN_NUMBER"        # 1.2.0.37
```

### 其他安装格式的版本约束

| 格式 | 约束 |
|---|---|
| MSI（WiX 手写） | 1–4 段数字，每段 < 65536 |
| **MSI/deb（Compose Desktop 的 jpackage）** | **恰好 3 段数字，每段 ≤ 255** —— 比手写 WiX 严得多，四段 nightly 版本在这里直接构建失败 |
| deb（nfpm） | 版本串可含字母、`+`、`~`、`.`；`~` 排序低于空（`1.2.0~rc1` < `1.2.0`），适合预发布 |
| AppImage | 无约束（文件名里的字符串），但建议与 deb 保持一致 |
| APK | `versionCode` 整数单调递增（≤ 2100000000）；`versionName` 任意字符串 |
| Cargo | 语义化版本 `X.Y.Z[-pre][+build]` |

注意 deb 和 MSI 的差异：MSI 必须剥掉 pre 后缀，deb 应该保留并用 `~` 表达排序。`bump.ps1` 里要把 `$numeric` 和 `$Version` 分开维护。

> **Compose Desktop 是个特例，必须提前决定方案。** 它的 `packageVersion` 只接受三段、每段 ≤255，所以本文第 3 节"nightly 用四段版本号"的方案在 Compose 项目上不可用。两条出路：nightly 的桌面端只出便携包（推荐），或改用手写 WiX 打包以获得四段 ProductVersion。详见 [kotlin.md](kotlin.md) 第 2.3 节。

## 4. CI 侧的一致性校验

在 prepare 阶段做一次，失败即整条流水线不启动构建：

```yaml
- name: 校验 tag 与源码版本一致
  if: startsWith(github.ref, 'refs/tags/')
  shell: pwsh
  run: ./installer/bump.ps1 -Verify $env:GITHUB_REF_NAME
```

`-Verify` 的行为：读源码版本字段 → 与传入 tag（去 `v`）比较 → 不一致则：

```
throw "tag v1.2.1 与源码版本 1.2.0 不一致。请先用 bump.ps1 升版本，不要手打 tag。"
```

这条校验拦住的是最常见的漂移方式：**直接 `git tag v1.2.1` 推上去**，忘了改源码版本字段 → 装出来的包自称 1.2.0，文件名却是 1.2.1，MSI 的 ProductVersion 还是 1.2.0 → 用户装了新版但系统认为没升级，**下次永远升不上去**。

nightly 跳过该校验（版本号是算出来的，本来就不等于源码版本）。

## 5. Android 的 versionCode

`versionName` 可以重复（`1.2.0` 和 `1.2.0-rc.1` 之类），但 `versionCode` 必须**严格单调递增的整数**，否则 Play Store 拒收、侧载也无法覆盖升级。

两种策略：

- **自增**（推荐）：读当前值 +1 写回。zhihu-plus-plus 用这个，并在写入前校验上限：
  ```
  CURRENT_CODE >= 2100000000  →  报错 "versionCode 已耗尽"
  ```
  上限是 Android 的硬限制，提前炸掉比某天突然发不出去好。
- **编码**（`MAJOR*10000 + MINOR*100 + PATCH`）：可读性好，但 major 进位时容易撞号，且预发布版不好编码。

自增策略要求 `versionCode` 存**在能被 git 追踪且不与缓存 key 冲突的文件里**。放在 `gradle.properties` 时务必把它从缓存 key 的 `hashFiles` 里排除，否则每次 bump 都会让 Gradle 缓存全废。

## 6. 首版必须固定下来的东西

打包上线一次之后就改不动的东西，第一次就要问清楚：

- **`UpgradeCode`**（MSI）：一经发布不得更改。改了等于宣告"这是一个新软件"，老版本永远不会被升级。
- **`ProductCode`**：每次版本必须不同（用 `*` 自动生成，不要写死）。
- **组件 GUID 派生规则**：按相对路径派生（WiX 默认），保证同一文件在不同版本里 GUID 稳定，才能正确替换。
- **Bundle 的 UpgradeCode**：与 MSI 的分开，不要复用。
- **Android 签名 keystore**：换了 keystore 等于换了发布者身份，老用户无法覆盖升级。丢了就再也发不了更新——备份它。

## 7. 排查版本漂移的四步

用户报"装不上/装了两个/更新不了"时按顺序查：

1. **看产物文件名**里的版本 vs **Release 标题**里的版本 vs **tag** —— 三者应完全一致。
2. **从 MSI 里读 ProductVersion**：`msiexec /a <msi> /qb TARGETDIR=<tmp>` 后查，或用 Orca。与文件名版本对比。
3. **在目标机上看已安装版本**：`Get-Package` / 设置里的应用列表 / 注册表 `InstallLocation` 对应项。
4. **比对 `UpgradeCode`** 是否与旧版一致 —— 不一致就是永久无法升级。

第 2 步能一次性暴露"文件名对但 MSI 内部版本错"这类最隐蔽的问题（`build.ps1` 里版本剥离逻辑写错时就是这样）。
