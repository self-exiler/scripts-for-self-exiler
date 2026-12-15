# Kotlin 项目打包规则

目录结构、三层单一入口、产物命名、tag 驱动版本号、构建/发布分离、测试拦截——与 SKILL.md 的通用规则一致。本文件只讲 Kotlin 特有部分。

## 0. 先分清是哪一种 Kotlin 产物

Kotlin 一个仓库里经常同时存在多个产物，打包方式完全不同，**先问清要出哪些**：

| 产物 | 构建方式 | 受制于 |
|---|---|---|
| Android APK / AAB | Gradle + AGP `assembleRelease` / `bundleRelease` | 签名、`versionCode`、R8 |
| Compose Desktop 安装包 | `jpackage`（Compose 插件包装）`packageMsi` / `packageDeb` | **必须在目标 OS 上构建**、WiX 3.x |
| Compose Desktop 便携版 | `createDistributable` 产出的 app-image 目录 → zip | 无 |
| Kotlin/Native CLI | `linkReleaseExecutable<Os><Arch>` | 交叉编译能力有限 |

这份规则**不覆盖 macOS 产物**（DMG / `.app` / Kotlin/Native macosArm64），原因见 SKILL.md 顶部。

## 1. Android：Gradle 打包

### 1.1 版本号放在 gradle.properties

```properties
app.versionName=1.2.0
app.versionCode=42
```

`build.gradle.kts` 里读：

```kotlin
val appVersionName: String by project
val appVersionCode: String by project
android { defaultConfig { versionName = appVersionName; versionCode = appVersionCode.toInt() } }
```

集中在这个文件的好处是 `bump.ps1` 一行正则就能改，不用碰 Kotlin 代码。`bump.ps1` 的目标表已内置这两条。

**代价**：`gradle.properties` 里装着会变的版本号，所以 Gradle 缓存 key **必须排除它**：

```yaml
key: gradle-cache-${{ hashFiles('**/*.gradle.kts', '**/gradle-wrapper.properties') }}
# 不要加 '**/gradle.properties' —— 每次 bump 版本都会让缓存全废
```

### 1.2 签名

```kotlin
signingConfigs {
    create("release") {
        storeFile = System.getenv("ANDROID_KEYSTORE_FILE")?.let { file(it) }
        storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD")
        keyAlias = System.getenv("ANDROID_KEY_ALIAS")
        keyPassword = System.getenv("ANDROID_KEY_PASSWORD")
    }
}
```

**关键点：secrets 缺席时不能让配置阶段就崩。** PR 构建没有签名 secrets，如果 `file(null)` 直接抛异常，连 `assembleDebug` 都跑不起来。用 `?.let` 判空，并在 `buildTypes.release` 里只在 `storeFile != null` 时应用签名配置（否则出未签名包，供 CI 验证编译通过）。

CI 侧：keystore 用 base64 存 secret，解码到 `$RUNNER_TEMP`，用 `ANDROID_KEYSTORE_FILE` 环境变量传路径。见 `assets/reusable-build.yml` 的解码步骤。

### 1.3 APK 还是 AAB

| 分发渠道 | 产物 | 任务 |
|---|---|---|
| GitHub Release / 侧载 | APK | `assembleRelease` |
| Google Play | AAB | `bundleRelease` |

两个都要就都跑，**不要只出 AAB** —— 用户从 GitHub 下载 AAB 是装不上的。本技能的产物命名只覆盖 `.apk`；出 AAB 时命名 `软件名-android-arm64-版本号.aab` 并单独说明用途。

### 1.4 productFlavors 出双产物

上游 zhihu++ 的 Full / Lite 就是这种形态：同一份代码两个规格，并行出两个包。

```kotlin
flavorDimensions += "edition"
productFlavors {
    create("full") { dimension = "edition" }
    create("lite") { dimension = "edition" }
}
```

```bash
./gradlew assembleFullRelease assembleLiteRelease
# 产物：app/build/outputs/apk/full/release/app-full-release.apk
#       app/build/outputs/apk/lite/release/app-lite-release.apk
```

约定：

- **产物必须重命名为 `软件名-full-android-arm64-版本号.apk`** —— Gradle 的默认名 `app-full-release.apk` 完全无法区分版本，用户下载后分不清装的是哪个。
- **R8 混淆产出的 `mapping.txt` 要单独 zip 带上 Release**，否则线上崩溃栈无法还原。它是给开发者用的，不是给用户的 —— Release 说明里要写清"不需要下载 mapping.zip"。
- flavor 的开关量（是否启用某功能）通过 `buildConfigField` 注入，不要在同一份代码里判断包名。

### 1.5 三个通用坑

- **`chmod +x ./gradlew`**：Windows 上提交的仓库，`gradlew` 往往没有执行位，Linux/macOS runner 直接 `Permission denied`。第一步就加这个。
- **内存与并行**：runner 只有 7GB 内存，KMP + AGP 很容易 OOM。加 `-Dorg.gradle.jvmargs="-Xmx5120m"` 和 `--max-workers=2`。
- **lint 先跑**：`./gradlew ktlintCheck`（或 detekt）几秒钟出结果，放在编译之前，能省掉大量"编译 8 分钟后才发现格式错"的等待。

### 1.6 build.ps1 的 Android 分支

```powershell
if ($Android) {
    $env:ANDROID_VERSION_CODE = $versionCode
    ./gradlew --no-daemon -Dorg.gradle.jvmargs="-Xmx5120m" --max-workers=2 `
        assembleFullRelease assembleLiteRelease
    if ($LASTEXITCODE -ne 0) { throw "gradle assembleRelease 失败（退出码 $LASTEXITCODE）" }

    $map = @{
        'app/build/outputs/apk/full/release/app-full-release.apk' = "$appName-full-android-arm64-$Version.apk"
        'app/build/outputs/apk/lite/release/app-lite-release.apk' = "$appName-lite-android-arm64-$Version.apk"
    }
    foreach ($src in $map.Keys) {
        if (-not (Test-Path $src)) { throw "预期产物不存在：$src（检查 flavor 名与 buildType）" }
        Copy-Item $src (Join-Path $outDir $map[$src])
    }
}
```

`Test-Path` 检查不能省：flavor 改名后 Gradle 任务名会变，产物路径静默失配，最后表现为"上传步骤报 if-no-files-found"这种远处的错误。

## 2. Compose Desktop（Windows / Linux）

### 2.1 必须在目标 OS 上构建

Compose Desktop 底层是 `jpackage`，**不做交叉打包**。Windows 的 MSI 只能在 Windows 上出，Linux 的 deb 只能在 Linux 上出。所以走 `matrix` 双平台，而不是想着一台机器全出。

这也是为什么本技能的矩阵不是"可选项"而是必需的。

### 2.2 用明确的格式任务，不用 ForCurrentOS

```bash
./gradlew :desktopApp:packageMsi      # Windows
./gradlew :desktopApp:packageDeb      # Linux
```

`packageReleaseDistributionForCurrentOS` 看着通用，实际上把"出什么格式"交给了 `targetFormats(...)` 里的配置——CI 里不写清跑的是哪个任务，改一次 `build.gradle.kts` 就可能悄悄改变 CI 行为。**显式指定任务名**。

产物落在 `desktopApp/build/compose/binaries/main/` 下，按格式分子目录（`msi/`、`deb/`、`app-image/`）。**不要假设文件名**，用 find 找再重命名：

```bash
msi="$(find desktopApp/build/compose/binaries -name '*.msi' | head -n 1)"
test -n "$msi" || { echo "::error::没找到 MSI，检查 packageMsi 任务是否成功"; exit 1; }
cp "$msi" "$OUT/$APP-windows-x64-$VERSION.msi"
```

### 2.3 `packageVersion` 的三段 0–255 硬约束（重要）

```kotlin
nativeDistributions {
    packageVersion = "1.2.0"
}
```

jpackage/WiX 对 MSI 版本的要求比 Windows Installer 本身更严：**恰好三段数字，每段 0–255**。这带来两个直接后果：

1. **`1.2.0-beta` 会被拒**，必须传 `$numeric`（`bump.ps1` 里已算好，就是 `$numeric3`）。
2. **四段 nightly 版本 `1.2.0.37` 在这里用不了** —— 与 [versioning.md](versioning.md) 里"nightly 用四段保证 MSI 可覆盖升级"的方案冲突。

所以 Compose Desktop 项目的 nightly 只有两条出路：

- **推荐**：nightly 的桌面端**只出便携包**（`createDistributable` 产出的 app-image 打 zip，或 AppImage），不出 MSI。用户解压即用，也不会污染系统里已装的正式版。
- 若坚持 nightly 要出可安装 MSI：不能靠 Compose 的 jpackage，得改用手写 WiX（与 .NET 端同一套 `Product.wxs` 语义），那里四段 ProductVersion 是可用的。成本明显更高。

**这不是可选的风格问题，是构建会直接失败。** 排期时先定清楚。

### 2.4 Windows 要 WiX 3.x，不要装 WiX v5

`jpackage` 出 MSI 依赖 WiX Toolset **3.x** 的 `candle.exe` / `light.exe`。而 .NET 那条链路用的是 `dotnet tool install wix --version 5.x`，**两者不通用**：装了 v5 不会提供 jpackage 需要的 v3 二进制。

- `windows-latest` 镜像历来自带 WiX 3.14，通常可以直接用。
- 若镜像变更导致缺失，显式装 WiX 3.x（choco `wixtoolset`），**不要**用 `dotnet tool install wix` 来补。
- 排查手段：打包失败时看 jpackage 的报错里是否提到 `light.exe` / `candle.exe` 找不到。

### 2.5 Linux：`TargetFormat.AppImage` 只给目录，不给文件

这是最容易踩的一个：Compose 的 AppImage 目标**只产出 jpackage 的 app-image 目录**，不会生成单个 `.AppImage` 文件。必须再用 `appimagetool` 封装一次。

上游 zhihu++ 就是这么做的，完整流程（含 appimagetool 钉版本 + 校验和 + AppDir 规范）见 [linux.md](linux.md) 第 2 节。Compose 这边额外注意：

- app-image 目录结构是 `.../app/<AppName>/{bin,lib,...}`，可直接当作 AppDir 的基础。
- 需要**额外补三样**：根目录 `AppRun`、`<icon>.png`（文件名必须等于 `.desktop` 里 `Icon=` 的值）、`.DirIcon` 符号链接。Compose 生成的 `bin/<launcher>` 是真正的启动器，`AppRun` 去 exec 它。
- 图标来源：Compose 的 icon 配置只作用于安装包，不落到 app-image 根目录，得自己 `cp` 一份过去。

### 2.6 便携版：`createDistributable`

```bash
./gradlew :desktopApp:createDistributable
# 产出 build/compose/binaries/main/app/<AppName>/ —— 自带 JRE，双击即用
```

这是**唯一可以跨平台验证的产物形态**（不需要 jpackage 的安装器部分），适合：

- nightly；
- 出问题时的降级方案（安装包打不出来，先给便携版用户用）；
- 本地调试打包流程（不用每次等 MSI 编译）。

打 zip 时用 `compress-archive` / `zip -r` 都行，命名 `软件名-windows-x64-版本号-portable.zip`。

## 3. Kotlin/Native CLI

单二进制产物，链路最简单，与 Rust 相似：

```bash
./gradlew linkReleaseExecutableLinuxX64
# 产物：build/bin/linuxX64/releaseExecutable/<name>.kexe
```

- 产物带 `.kexe` 后缀，**必须重命名为 `软件名-linux-x64-版本号`** 并 `chmod +x`，否则用户下载后无法直接运行。
- Kotlin/Native 默认静态链接大部分运行时，但**仍可能依赖 libz / libncurses 等系统库**，用 `ldd` 确认，把结果写进 nfpm 的 `depends`。
- 交叉编译支持有限：`linkReleaseExecutableMingwX64` 可以在 Linux 上出 Windows 产物，但涉及 C interop 时经常链不上。**优先在目标 OS 的 job 里原生编译**。

## 4. 工作流里的 Kotlin 工具链块

```yaml
- name: 安装 JDK
  uses: actions/setup-java@v6
  with:
    distribution: 'temurin'      # 或 zulu，团队统一即可
    java-version: '21'           # 按项目 toolchain 定，不要写 latest
    cache: 'gradle'

- name: 修正 wrapper 执行位
  shell: bash
  run: chmod +x ./gradlew

- name: 缓存 Gradle
  uses: actions/cache@v6
  with:
    path: |
      ~/.gradle/caches
      ~/.gradle/wrapper
    # 只 hash 构建脚本与 wrapper 配置；gradle.properties 装着版本号，不能进 key
    key: gradle-${{ runner.os }}-${{ hashFiles('**/*.gradle.kts', '**/gradle-wrapper.properties') }}
    restore-keys: gradle-${{ runner.os }}-
```

三点：

- **`java-version` 要与项目的 toolchain 一致**。Gradle 自己的 daemon 用 JDK 17 能跑，但 Kotlin/JVM 编译目标可能要求 21 —— 不一致时报错信息会指向很偏的地方。
- **`cache: 'gradle'` 与手写 `actions/cache` 二选一**，两个都开是重复缓存，反而更慢。
- **`--no-daemon` 在 CI 里更稳**：单次构建场景下 daemon 只剩内存占用和残留状态的风险。

## 5. 测试与校验分级

| 层级 | 命令 | 成本 | 何时跑 |
|---|---|---|---|
| 格式 | `./gradlew ktlintCheck`（或 `detekt`） | 秒级 | 每次 |
| 单元测试 | `./gradlew :shared:jvmTest :app:testReleaseUnitTest` | 分钟级 | 每次 |
| 编译验证 | `./gradlew assembleDebug` | 分钟级 | 每次 |
| 仪器测试 | 模拟器 + `connectedAndroidTest` | 十几分钟 | 只在改动 Android 代码时 |

任务名随模块结构变化，**先在本地 `./gradlew tasks` 里确认真实名字再写进 CI** —— 猜出来的任务名会在 CI 里以 "Task not found" 失败，本地却完全看不出问题。

仪器测试的门槛用改动路径判定（`git diff --name-only`），见 [pipeline.md](pipeline.md) 第 8 节。

## 6. 验收

- [ ] Windows job 出 MSI，Linux job 出 AppImage 单文件（**不是目录**）与 deb
- [ ] `chmod +x ./gradlew` 在 Linux job 里存在（否则第一步就红）
- [ ] APK 文件名带版本号，不是 `app-release.apk`
- [ ] 改了 `gradle.properties` 里的版本号后，Gradle 缓存仍然命中（`Cache restored` 而非 `miss`）
- [ ] PR 构建（无签名 secrets）能通过编译，只是产物未签名
- [ ] `packageVersion` 三段、每段 ≤ 255；nightly 的桌面产物形态已确认（便携包还是放弃 MSI）
- [ ] 便携版解压后能直接启动，不需要用户装 JRE
