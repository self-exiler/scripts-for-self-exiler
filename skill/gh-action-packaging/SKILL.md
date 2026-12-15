---
name: gh-action-packaging
description: 用 GitHub Actions 打包并发布桌面/移动应用安装包的技能，覆盖 .NET、Rust、Kotlin(KMP/Compose Desktop)、Android 与 Linux 发行版包（Windows 出 WiX MSI/Bundle，Linux 按发行版策略出 AppImage 或 deb/rpm，Android 出 APK/AAB）。核心是三层单一入口：构建走仓库内 installer/build.ps1（本地与云端同源），工作流走 workflow_call 可复用工作流（触发器文件只做编排），版本号走 installer/bump.ps1（改源码字段+打 tag，CI 只校验一致性）。产物命名 软件名-操作系统-CPU平台-版本号.扩展名；支持 tag 正式发布与 nightly 滚动预发布，nightly 用四段版本号保证 MSI 可覆盖升级。当用户要"打包"、"出安装包"、"发 Release"、"加 CI 发布流水线"、"做 nightly 预发布"，或提到 WiX/MSI/APK/AAB/AppImage/deb/nfpm/自包含/AOT/R2R/LTO/musl/cargo-wix/cargo-ndk/Gradle/jpackage/Compose Desktop/productFlavors/ktlint/mapping.txt/可复用 workflow/workflow_call/versionCode 时使用本技能。
---

# GitHub Action 打包发布技能

为 .NET / Rust / Kotlin / Android 项目搭建"本地与云端同源"的打包发布管线。经验来自两个真实项目：ComfyuiLauncher（脚本即唯一构建入口）与 zhihu-plus-plus（工作流自身也做成唯一入口、构建与发布分离）。

> **不覆盖 macOS。** 未在真机验证过的 macOS 模板会把签名/公证/Gatekeeper 的坑转嫁给用户，宁可不写。用户要 macOS 包（DMG、`.app`、Kotlin/Native macosArm64）时明确说明不在范围内。

## 参考文件

动手前按需读，**不要一次读完**：

| 场景 | 读哪份 |
|---|---|
| .NET / .NET Android 项目 | [references/dotnet.md](references/dotnet.md) |
| Rust 项目 | [references/rust.md](references/rust.md) |
| Kotlin / KMP / Compose Desktop 项目 | [references/kotlin.md](references/kotlin.md) |
| 需要 Linux 产物（AppImage / deb / rpm） | [references/linux.md](references/linux.md) |
| 设计 job 拓扑、多平台矩阵、nightly、发布分离 | [references/pipeline.md](references/pipeline.md) |
| 定版本号规则、tag 策略、修版本漂移 | [references/versioning.md](references/versioning.md) |
| 直接改模板 | [assets/reusable-build.yml](assets/reusable-build.yml)（可复用工作流）· [assets/trigger-release.yml](assets/trigger-release.yml)（触发器）· [assets/bump.ps1](assets/bump.ps1) · [assets/nfpm.yaml](assets/nfpm.yaml) |

## 0. 开工前必须问清

用 AskUserQuestion 逐项确认，把决策权交给用户：

1. **依赖形态**（必问）
   - .NET：自包含（运行时内嵌，包大、离线可装）/ 框架依赖（包小，安装时下载运行时）。可两种都出：默认瘦身包 + `-Full` 开关出全量包。
   - Rust：默认已自包含；确认链接形态 —— MSVC 动态 CRT / `+crt-static` 静态 CRT / Linux `musl` 全静态。
   - Kotlin / Compose Desktop：jpackage 默认内嵌 JRE（无需另问）；但要确认**出安装包还是只要便携版**（`createDistributable` 的 app-image 目录打 zip，解压即用、不受安装器版本约束）。
2. **编译方式**（必问，做成脚本参数不要写死）
   - .NET：AOT（快、小，反射不兼容需先验证）/ R2R（折中）/ 默认 JIT（最稳）。
   - Rust：`lto` / `codegen-units` / `strip` 分层。
   - Kotlin：是否开 R8 混淆（minify）——开了就必须把 `mapping.txt` 打进 Release，否则线上崩溃栈无法还原。
3. **目标平台**：Windows 是否必需？是否需要 Linux？
4. **Linux 是否锁定发行版**（决定产物形态，见 references/linux.md）
   - 不限制发行版 → **AppImage**（单文件、跨发行版）
   - 锁定发行版（如 Debian/Ubuntu）→ **deb**（用 nfpm，可一并出 rpm；Compose Desktop 也可以直接 `packageDeb`）
   - 两者都要 → AppImage 给通用用户，deb 给发行版仓库
5. **Kotlin 项目额外必问**（只有 Kotlin 才有这些问题，见 references/kotlin.md）
   - 出哪些产物：仅 Android / 仅桌面 / 两者？
   - Android 走 **APK**（GitHub 分发、侧载）还是 **AAB**（上 Google Play）？给 GitHub 用户发 AAB 是装不上的。
   - 是否要 **productFlavors 双规格**（如 Full / Lite 并行出两个包）？
6. **是否需要 nightly 通道**（分支开发期不用反复 bump 版本就能拿到可安装包）
   - **Compose Desktop 项目要特别注意**：jpackage 的 `packageVersion` 是"三段 × 每段 ≤255"的硬约束，本技能的**四段 nightly 版本在这里会直接构建失败**。必须先决定：nightly 桌面端只出便携包（推荐），还是放弃 nightly 的 MSI。
7. **基础信息**：应用名、Manufacturer、`UpgradeCode`（首版生成后**永不再改**）、x64/arm64、是否有测试项目、安卓签名密钥是否已配。

## 1. 三层单一入口（本技能的核心）

任何一层被绕过，就会出现"本地能跑、CI 出坏包"的漂移。三层必须各自唯一：

```
① 构建层  installer/build.ps1          唯一构建入口。所有编译参数、产物命名、打包逻辑都在这里。
                                      工作流里只允许出现 `./installer/build.ps1 -Version ...`，禁止复述 dotnet publish / cargo build。
② 编排层  .github/workflows/reusable-build.yml   on: workflow_call，唯一的工作流定义。
                                      矩阵、setup、测试、上传、发布全在这里写一次。
                                      触发器文件只做 if/with 编排，不写任何构建或发布逻辑。
③ 版本层  installer/bump.ps1           唯一版本号入口。改源码内所有版本字段 + 提交 + 打 tag。
                                      CI 只调 `bump.ps1 -Verify <tag>` 校验，不允许自己拼版本号。
```

**② 为什么重要**：多平台 × 多档位（正式/nightly/精简）时，如果每个组合写一份 YAML，YAML 之间就开始互相复述——和"工作流里复述构建步骤"是同一类病，只是晚一层发作。zhihu-plus-plus 用一份 `workflow_call` + 三个 `if` 覆盖了夜间版/精简版/正式版，`build.yml` 只有 36 行。

## 2. 目录结构

```
项目根/
├── src/                          # 源码
├── test/                         # 测试项目（有则必须进流水线）
├── installer/                    # 打包工具目录（全部入 git，除下列 ignore 项）
│   ├── build.ps1                 # 唯一构建入口（本地与 CI 共用）
│   ├── bump.ps1                  # 唯一版本号入口（改字段 + 打 tag / -Verify / -PrintVersion）
│   ├── nfpm.yaml                 # Linux deb/rpm 包描述（仅需 Linux 发行版包时）
│   ├── Product.wxs / Bundle.wxs  # WiX 定义（.NET / cargo-wix 手写时）
│   ├── cache/                    # 构建期下载的依赖（.gitignore）
│   ├── publish/                  # 构建中间产物（.gitignore）
│   └── output/                   # 最终安装包（.gitignore）
└── .github/workflows/
    ├── reusable-build.yml        # on: workflow_call —— 唯一工作流定义
    └── release.yml               # 触发器：tag / 手动 / nightly 编排
```

## 3. 铁律

- **产物命名**（固定）：
  ```
  软件名-操作系统-CPU平台-版本号.扩展名
  例：SongYueLauncher-windows-x64-1.2.0.msi
      SongYueLauncher-windows-x64-1.2.0.exe     （Bundle）
      SongYueLauncher-linux-x64-1.2.0.AppImage
      SongYueLauncher-linux-x64-1.2.0.deb
      SongYueLauncher-android-arm64-1.2.0.apk
  ```
- **版本号四处一致**：文件名 / 源码内版本字段 / git tag / Release 标题。任一处漂移都是坏包。由 `bump.ps1` 保证产生一致，由 CI `-Verify` 保证不被绕过。详见 [references/versioning.md](references/versioning.md)。
- **构建与发布必须分 job**：各平台构建 job 只 `upload-artifact`；单独的 publish job `needs: [...]` 汇聚后再发 Release。**禁止在每个构建 job 里各写一遍 `action-gh-release`** —— 多 job 并发创建同一个 Release 会互相打起来（422 / 重复草稿 / 附件覆盖）。
- **产物缺失必须当场炸**：`if-no-files-found: error` 与 `fail_on_unmatched_files: true` 都要开。产物名拼错时 glob 匹配不到会立刻失败，这是本技能主要的防线。
- **产物内容不做断言**：本项目有意不做"文件能否解包/版本号能否读出"的校验。已知代价：构建退出码 0 但产物损坏时，只能靠用户发现。**不要擅自加回**，除非用户明确要求。
- **调试符号随 Release 一起发**：Kotlin 的 `mapping.txt`（开 R8 时）、.NET 的 `.pdb`、Rust 的 `*.dSYM`/未 strip 二进制。这些对用户无用但对排查线上崩溃是刚需，漏发了等于永久丢失那一版的堆栈可读性。Release 说明里写清"普通用户不需要下载"。
- **测试拦截**：仓库有测试就在构建前插测试步骤（.NET `dotnet test`；Rust `cargo test --locked`；Kotlin `ktlintCheck` + 单测任务），非零退出中断发布。没有测试就不要加空跑步骤。
- **权限最小化**：`permissions: contents: write` 只给需要发 Release 的层。可复用工作流的 `permissions` **不能超过调用者**，否则直接失败。
- **secrets 不落盘**：Android keystore、签名证书用 `secrets.*` 在步骤内 base64 解码到临时文件，步骤结束即删；永不提交仓库。可复用工作流必须显式声明 `secrets:` 或调用方写 `secrets: inherit`。
- **钉版本 + 校验和**：CI 里下载的任何外部工具（appimagetool、nfpm、wix）都要钉版本号并校验 sha256，不要 `curl | sh`。
- **禁止用 `|| true` 掩盖失败**：`cargo install xxx || true` 这种写法会把真实安装失败吞掉，然后在下一步报更难查的错。要用 `command -v xxx || cargo install xxx`。
- **concurrency 取消过期 run**：PR/分支检查要 `cancel-in-progress: true`；**发布流程必须 `cancel-in-progress: false`**，不能取消正在上传附件的 Release。
- **缓存 key 排除会随版本号变动的文件**：缓存 key 用依赖清单 hash（`Cargo.lock` / `*.csproj` / `*.gradle.kts`），**不要**把 `Directory.Build.props`、`gradle.properties` 这类装着版本号的放进 hash —— 否则每次 bump 版本都会让缓存全废、CI 时间翻倍。

## 4. 落地清单

按顺序执行：

1. 走完第 0 节的提问，记下所有决策。
2. 建 `installer/`，写 `build.ps1`（参数化编译方式、显式 publish 参数、产物命名、版本号剥离）。细节按技术栈读对应参考文件。
   - Kotlin / Compose Desktop：`build.ps1` 里转调 `gradlew`，**不要**在 YAML 里写 gradle 任务；先手动跑通 `chmod +x ./gradlew` 与目标打包任务。
3. 写 `installer/bump.ps1`（改字段 + 提交 + 打 tag），把"这个项目的版本字段在哪"填进脚本顶部的目标表。
   - Kotlin 项目确认 `gradle.properties` 的 `app.versionName` / `app.versionCode` 与 Compose 的 `packageVersion` 都被覆盖到。
4. 本地跑通：`./installer/bump.ps1 -Version 1.2.0` → `./installer/build.ps1 -Version 1.2.0`，检查 output 产物名与行为。
5. 把 `assets/reusable-build.yml` 复制成 `.github/workflows/reusable-build.yml`，删掉不用的平台与工具链块，填 `UpgradeCode`/应用名/签名 secrets 名。
6. 把 `assets/trigger-release.yml` 复制成 `.github/workflows/release.yml`，按需启用 nightly 自动触发块。
7. 加 `.gitignore`（`installer/output`、`publish`、`cache`）。
8. 推 tag 验证端到端：`bump.ps1 -Version 0.1.0 -Push` → Actions 绿 → Release 附正确命名的安装包。
9. 验证覆盖升级：先装旧版，再装新版，确认是替换而不是并排双装（这条能一次性暴露 `UpgradeCode` 与 `ProductVersion` 的所有问题）。
