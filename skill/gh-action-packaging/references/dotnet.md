# .NET 项目打包规则

目录结构、三层单一入口、产物命名、tag 驱动版本号、构建/发布分离、测试拦截——与 SKILL.md 的通用规则一致。本文件只讲 .NET 特有部分。

## 1. 版本字段放哪

.NET 项目把版本集中到 `Directory.Build.props`，不要散落在各个 `.csproj`：

```xml
<Project>
  <PropertyGroup>
    <Version>1.2.0</Version>
    <FileVersion>1.2.0</FileVersion>
    <AssemblyVersion>1.2.0.0</AssemblyVersion>
    <Product>SongYueLauncher</Product>
    <Company>YourName</Company>
  </PropertyGroup>
</Project>
```

这三个字段各有用途，**都要改**，`bump.ps1` 的目标表里三行都要有：

| 字段 | 用途 | 约束 |
|---|---|---|
| `Version` | NuGet 包版本 + 程序集信息版本，可带 `-beta` | 语义化版本 |
| `FileVersion` | 资源管理器"详细信息"里显示的**文件版本** | 数字为主 |
| `AssemblyVersion` | 程序集绑定版本，**必须四段数字** | `1.2.0.0` |

`AssemblyVersion` 漏改的后果：系统里所有版本都是新的，唯独"详细信息"页显示旧版本，用户截图来问"到底装的是哪个版本"。

### build.ps1 要显式传版本

```powershell
dotnet publish $project -c Release --self-contained $sc -p:WindowsAppSDKSelfContained=$wasc `
  -p:Version=$Version -p:FileVersion=$numeric -p:AssemblyVersion=$numeric.0 `
  -o $publishDir --nologo -v minimal
if ($LASTEXITCODE -ne 0) { throw "dotnet publish 失败（退出码 $LASTEXITCODE）" }
```

不传也可以（SDK 会读 `Directory.Build.props`），但**显式传能保证"文件名里的版本"和"程序集里的版本"来自同一个变量**，这是防漂移最省事的一招。

## 2. build.ps1 要点（全部来自实战踩坑）

- **参数化**：`-Version`（必传）、`-Full`/`-SelfContained`、`-AOT`、`-R2R`、`-SkipPublish`（复用 publish 产物加速调试）、`-AppImage`、`-Deb`、`-Android`。工作流只传这些开关，不在 YAML 里写 `dotnet publish`。
- **显式写死 publish 参数**，不要依赖 `.pubxml`（常被 gitignore，隐式默认会漂移成坏包）：
  ```powershell
  dotnet publish $project -c Release --self-contained $sc -p:WindowsAppSDKSelfContained=$wasc -o $publishDir --nologo -v minimal
  if ($LASTEXITCODE -ne 0) { throw "dotnet publish 失败（退出码 $LASTEXITCODE）" }
  ```
- **版本号拆分**（文件名用全串，MSI 用数字段）：
  ```powershell
  if (-not ($Version -match '^(\d+(?:\.\d+){0,3})')) { throw "无法解析数字主版本：$Version" }
  $numeric = $Matches[1]
  ```
  四段版本（nightly 的 `1.2.0.37`）能直接匹配；三段 `1.2.0` 匹配成 `1.2.0`，塞给 MSI 时补零成 `1.2.0.0`。

## 3. Windows：WiX MSI

installer/ 下维护三个文件：

- `Product.wxs` — MSI 定义
- `Bundle.wxs` — Bundle 引导安装器（检测/下载依赖）
- `harvest.wxs` — 发布目录收割文件（构建时生成或手工维护）

要点：

- **WiX 稳定 GUID**：组件 GUID 由相对路径派生（同一份代码重复打包得到稳定 GUID），否则升级安装不会正确替换旧文件。`UpgradeCode` 一经发布**不得更改**，Bundle 的升级码与 MSI 的分开。
- **WiX v4 没有 Files 目录收割**（v5 才有），Heat 要额外装扩展；可自己扫描发布目录生成 `harvest.wxs`。
- **ProductVersion 限制**：只能 1–4 段数字。`0.4.1beta` 必须剥成 `0.4.1`，直接传会被拒或产出畸形包。
- **非自包含的依赖链路**：构建期把运行时安装包下载到 `cache/`、算 SHA1 和大小注入 `Bundle.wxs`；安装期由 Bundle 检测锚点（如注册表/文件存在性）决定是否下载执行。
- CI 里装 WiX：`dotnet tool install --global wix --version 5.0.2`（钉版本）。Bundle 扩展由 build.ps1 按需补装。

## 4. Linux：发布目录 → AppImage / deb

.NET 自包含发布到 Linux 的产物是"一个目录 + 一堆 dll"，两种格式的处理见 [linux.md](linux.md)。.NET 特有的只有三点：

- **整目录进包**，不能只拷主程序。
- **默认依赖 `libicu` 和 `libssl`**。AppImage 无法声明依赖，若目标环境可能缺，加 `<InvariantGlobalization>true</InvariantGlobalization>` 去掉 ICU 依赖（代价是失去区域性格式化）。
- **启动器脚本套壳**：`/usr/bin/<app>` 是一个 sh 脚本，`exec /usr/lib/<app>/<app>.dll` 的宿主二进制，并设 `DOTNET_ROOT` 指向包内目录 —— 不要假设目标机装了 dotnet。

## 5. Android（.NET APK 直出）

以下命令是 `build.ps1` 里 `-Android` 分支的内容，**不要写在 YAML 里**：

```powershell
dotnet publish src/AndroidApp/AndroidApp.csproj -c Release -f net10.0-android `
  -p:AndroidPackageFormat=apk -p:ApplicationVersion=$versionCode `
  -p:ApplicationDisplayVersion=$Version `
  -o installer/output-android
```

- `ApplicationVersion` = `versionCode`（整数，单调递增）；`ApplicationDisplayVersion` = `versionName`（字符串）。两个都要传。
- 签名用 CI secrets base64 解码到临时文件：`-p:AndroidKeyStore=true -p:AndroidSigningKeyStore=... -p:AndroidSigningKeyPass / AndroidSigningStorePass`。
- 产物重命名为 `软件名-android-arm64-版本号.apk`。
- 需要 `dotnet workload install android`，CI 里加这一步（钉 SDK 版本）。

## 6. 工作流里 .NET 的 setup 块

```yaml
- uses: actions/setup-dotnet@v6
  with:
    dotnet-version: '10.0.x'          # 钉大版本，别用 latest
- name: 安装 WiX v5
  if: runner.os == 'Windows'
  run: dotnet tool install --global wix --version 5.0.2
```

`dotnet-version: '10.0.x'` 这种 patch 浮动的写法是有意的：拿安全补丁，但不会被 11.0 突然打断构建。要完全可复现就钉到 `10.0.100`。
