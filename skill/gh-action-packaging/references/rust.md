# Rust 项目打包规则

目录结构、三层单一入口、产物命名、tag 驱动版本号、构建/发布分离、测试拦截——与 SKILL.md 的通用规则一致。本文件只讲 Rust 特有部分。

## 1. 版本字段：Cargo.toml 的坑

```toml
[package]
name = "songyue-launcher"
version = "1.2.0"        # ← 只改这一处
```

**`version` 在 Cargo.toml 里会出现很多次** —— 每个 `[dependencies.xxx]` 都可能有自己的 `version = "1.0"`。全局正则替换会把所有依赖版本改成项目版本，构建直接崩或静默拉到错误版本。

`bump.ps1` 的目标表必须标 `OnlyFirst`：

```powershell
@{ Path='Cargo.toml'; Pattern='^version\s*=\s*"[^"]*"'; Replace="version = `"$numeric`""; OnlyFirst=$true }
```

并把锚点写死为行首 `^version`（依赖版本是缩进过的，行首匹配天然只命中 `[package]` 段）。改完断言一次：重新读 `[package]` 段的 version 确实变了，没有则抛错。

**workspace 继承**时版本在根 `Cargo.toml` 的 `[workspace.package]`，成员 crate 写 `version.workspace = true`。这时目标表只改根文件一行即可。

### build.ps1 要把版本注入二进制

`cargo build` 不会读 `-Version` 参数，光改 Cargo.toml 不够（CI 里 checkout 后文件是 tag 对应的版本，看起来"恰好对"，但本地构建时会漂）。两种做法：

```powershell
# 推荐：编译期注入，二进制里能读到，且不依赖 Cargo.toml 是否已 bump
$env:APP_VERSION = $Version
# 代码里： option_env!("APP_VERSION").unwrap_or(env!("CARGO_PKG_VERSION"))
```

这样 `--version` 输出的版本永远等于打包版本，可用于排查漂移。

## 2. "自包含"在 Rust 里的形态

Rust 产物天然不依赖目标机装运行时，但仍要问用户并确认链接形态：

- **MSVC（默认）**：`x86_64-pc-windows-msvc`，动态链接 CRT（vcruntime），目标机基本都有 VC++ Redistributable；体积小。
- **静态 CRT**：`-C target-feature=+crt-static`，CRT 内嵌进 exe，真正单文件免依赖（对应 .NET 的 self-contained 语义）。确认无 DLL 依赖冲突时优先推荐。
- **musl 全静态**（Linux 产物）：`x86_64-unknown-linux-musl`，零 glibc 版本地狱，任何 Linux 可跑；纯 Rust 项目好用，链 C 依赖（openssl 等）时要换 vendored 特性或 rusqlite bundled。

打包脚本里做成参数：`-StaticCrt`（Windows）、`-Musl`（Linux）。

## 3. 编译选项（做进 build.ps1 参数或 Cargo profile 分层）

在 `Cargo.toml` 里建 `[profile.release]` 基线，构建脚本不覆盖只透传 `--profile`：

```toml
[profile.release]
lto = "fat"        # 或 "thin"：编译更慢、运行更快/更小
codegen-units = 1  # 最佳优化；1 比 16 慢很多
strip = "symbols"  # 去符号表，体积可减一半以上
panic = "abort"    # 可选：不需要 unwind 时减体积（去掉则栈回溯没了）
opt-level = 3      # 体积敏感可换 "s"/"z"（性能下降）
```

与用户确认的映射关系（对标 .NET 的 AOT/R2R）：
- 极致优化 = `lto="fat"` + `codegen-units=1`（编译最慢）
- 平衡 = `lto="thin"` + `codegen-units=16`
- 必开 `strip = "symbols"`，否则 release 二进制动辄几十 MB 全是调试符号。

## 4. Windows MSI：cargo-wix

用 `cargo-wix`（内部就是 WiX toolset，与 .NET 端同一套 Product.wxs 语义）：

```powershell
cargo install cargo-wix          # 装一次（CI 与本地都要）
cargo wix init                   # 一次，生成 wix\ 目录，之后手工维护、入 git
cargo wix --release -o installer/output/
```

要点：
- 产物默认名 `xxx-0.1.0-x86_64.msi`，打包后按命名规则重命名为 `软件名-windows-x64-版本号.msi`。
- MSI `ProductVersion` 只能是数字段，`0.4.1beta` 要剥后缀（与 .NET 端同一规则）。cargo-wix 从 Cargo.toml 读 version，所以 **bump 后必须重新生成或让脚本改写 `wix/main.wxs` 里的 Version**。
- `UpgradeCode` 由 cargo-wix 生成后**永不再改**；组件 GUID 默认按路径派生。
- 不用 cargo-wix 也可以：脚本里 `dotnet tool install wix` + 手写 `Product.wxs` + `wix build`，与 .NET 流程共用一套 wxs 经验。二选一，cargo-wix 更省事，手写控制力更强（能做 Bundle 依赖检测）。

## 5. Linux：musl 静态二进制最省事

Rust 出 Linux 包比 .NET 简单得多 —— musl 静态产物就是**单个文件**，不需要带目录树：

```powershell
rustup target add x86_64-unknown-linux-musl
cargo build --release --target x86_64-unknown-linux-musl --locked
# 产物：target/x86_64-unknown-linux-musl/release/<app>  —— 直接就是 AppDir 的 usr/bin/<app>
```

AppImage 与 deb 的具体打包流程见 [linux.md](linux.md)。Rust 特有两点：

- **musl 静态产物不要声明 `depends`**（或只声明桌面环境必需项），否则 deb 会把 glibc 之类拉进来，白白破坏静态链接的价值。
- **glibc 动态产物**要检查最低 glibc 要求：`objdump -T <bin> | grep GLIBC_ | sed 's/.*GLIBC_//' | sort -uV | tail -1`，然后把 `depends: libc6 (>= X.Y)` 写进 nfpm，否则在老发行版上启动即 `version 'GLIBC_2.38' not found`。

## 6. Android APK：cargo-ndk + Gradle 壳

Rust 库进 APK 的标准链路——Rust 编译成 `.so`，由 Android Gradle 项目打 APK：

```powershell
rustup target add aarch64-linux-android armv7-linux-androideabi
cargo install cargo-ndk

cargo ndk -t arm64-v8a -o ./android/app/src/main/jniLibs build --release
cd android && ./gradlew assembleRelease      # 或 bundleRelease 出 AAB
```

- 签名：keystore 以 base64 存 `secrets.ANDROID_KEYSTORE_BASE64`，CI 解码后由 `android/app/build.gradle` 的 `signingConfigs` 读环境变量。
- 产物重命名为 `软件名-android-arm64-版本号.apk`。
- 纯 Rust 命令行/无 GUI 的安卓目标不常见；GUI 类（Tauri、dioxus-mobile）走它们自己的 CLI，但产物命名和 Release 步骤仍遵守本技能。

## 7. build.ps1 骨架差异（相对 .NET 版）

```powershell
param([string]$Version = '0.1.0', [switch]$StaticCrt, [switch]$Musl, [switch]$SkipBuild, [switch]$Deb)

if (-not ($Version -match '^(\d+(?:\.\d+){0,3})')) { throw "无法解析数字主版本：$Version" }
$numeric = $Matches[1]
$env:APP_VERSION = $Version

$rustflags = if ($StaticCrt) { '-Ctarget-feature=+crt-static' } else { $env:RUSTFLAGS }
$env:RUSTFLAGS = $rustflags
$target = if ($Musl) { 'x86_64-unknown-linux-musl' } else { 'x86_64-pc-windows-msvc' }

if (-not $SkipBuild) {
    cargo build --release --target $target --locked
    if ($LASTEXITCODE -ne 0) { throw "cargo build 失败（退出码 $LASTEXITCODE）" }
}
# 收集 → 打 MSI/deb/AppImage → 重命名为 软件名-OS-平台-$Version.扩展名
```

- **`--locked` 必加**：CI 里禁止 `Cargo.lock` 漂移。没有 lock 的库 crate 不适用。
- 跨平台出 Linux 产物在 Windows 上跑不了，需在 ubuntu job 或交叉工具链（`cross`）里做。
- **缓存用 `Swatinem/rust-cache@v2`**，别手写 `actions/cache`：它已处理好 target 目录、registry、增量编译、以及"只撤销受影响的 crate"的 key 设计。手写版本十有八九会把 `target/` 缓存成跨 target-triple 复用，导致诡异的链接错误。

## 8. 工作流差异清单（相对 .NET 模板）

- setup 换：`dtolnay/rust-toolchain@stable`（或钉版本）+ 必要时 `rustup target add ...`；Windows MSI job 仍需 WiX（cargo-wix 自带或 `dotnet tool wix`）。
- 测试：`cargo test --locked`（构建前，失败中断发布）。
- **`cargo install cargo-wix` 很慢**（全量编译，几分钟）。CI 里要么缓存 `~/.cargo/bin`，要么改用手写 wxs + `dotnet tool install wix`（秒级）。
- 判断工具是否已装用 `command -v cargo-ndk || cargo install cargo-ndk`，**不要用 `cargo install cargo-ndk || true`** —— 后者会把真实安装失败吞掉，然后在下一步报一个毫不相关的错。
- 其余（版本号解析、upload-artifact、发布分离、fail_on_unmatched_files）与 .NET 模板完全相同。
