# Linux 产物：AppImage 与 deb/rpm

Linux 没有统一的安装包格式，所以第一步不是选工具，而是**问清目标发行版**。

## 1. 决策树

```
用户是否需要锁定发行版？
├─ 不限制（任何发行版都能跑）  →  AppImage
│                                 单文件、免安装、跨发行版；缺点是体积大、不接管系统菜单
├─ 锁定（如只支持 Debian/Ubuntu）→  deb（nfpm，可一并出 rpm）
│                                 体积小、进系统包管理、能声明依赖；缺点是换发行版要重打
└─ 两者都要                      →  AppImage 给通用用户下载，deb 给发行版仓库/企业部署
```

不确定时默认 **AppImage**：它对用户的门槛最低，且不需要为每个发行版维护一份打包配置。

产物命名仍遵守总则：`软件名-linux-x64-版本号.AppImage` / `.deb`。

## 2. AppImage

### 2.1 AppDir 目录规范

AppImage 的本质是"一个自带目录结构的 squashfs"。以下五个元素缺一个就跑不起来：

```
AppDir/
├── AppRun                          # 必须可执行，入口
├── <icon-name>.png                 # 必须在根目录，且文件名 == .desktop 里 Icon= 的值
├── .DirIcon -> <icon-name>.png     # 符号链接，指向根目录图标
├── <app>.desktop                   # 桌面入口
└── usr/
    ├── bin/<app>                   # 启动脚本或二进制
    ├── lib/<app>/...               # .NET 发布目录 / 资源
    └── share/icons/hicolor/512x512/apps/<icon-name>.png
```

**根目录那份图标和 hicolor 里那份都要有**：`appimagetool` 只认根目录那份（校验用），hicolor 那份是安装到系统后桌面环境取图标用。少根目录那份 → appimagetool 直接报错退出。

### 2.2 AppRun 与 .desktop

```sh
# AppRun
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
exec "$HERE/usr/bin/<app>" "$@"
```

```ini
# <app>.desktop
[Desktop Entry]
Type=Application
Name=YourApp
Comment=一句话说明
Exec=AppRun
Icon=<icon-name>
Terminal=false
Categories=Utility;
```

`Exec=AppRun` 不是笔误 —— AppImage 运行时会把 AppRun 暴露成入口，写绝对路径反而在挂载点变化后失效。

### 2.3 打包命令与版本钉死

```bash
APPIMAGETOOL_VER=1.9.1
# 1.9.1 / x86_64 的真实 sha256（换版本必须同步换这个值，否则 sha256sum --check 会当场失败）
APPIMAGETOOL_SHA256=e69845e21cda8d9dfb62b843b0db524aeb7e34b1f4bb7e9f09d8409b3bf8df73
TOOL="$RUNNER_TEMP/appimagetool-x86_64.AppImage"

curl -fsSL -o "$TOOL" \
  "https://github.com/AppImage/appimagetool/releases/download/${APPIMAGETOOL_VER}/appimagetool-x86_64.AppImage"
printf '%s  %s\n' "$APPIMAGETOOL_SHA256" "$TOOL" | sha256sum --check --status -
chmod +x "$TOOL"

# ARCH 必须显式给：交叉场景下 appimagetool 的自动探测会错
export ARCH=x86_64
"$TOOL" --appimage-extract-and-run "$APPDIR" "$OUT"
```

四个坑：

- **不要用 `releases/latest`**。appimagetool 的最新 release 是 `continuous` 这个滚动 tag，指向随时变化的构建。必须钉具体的版本号（如 `1.9.1`），否则每次 CI 都可能在用不同的打包器。
- **`--appimage-extract-and-run` 必须加**。CI 容器里没有 FUSE，直接执行 AppImage 会报 `Cannot mount AppImage`。这个参数让它先解包再跑。
- **`ARCH` 必须显式设置**。不设时 appimagetool 从主机架构推断，在 arm64 runner 上打 x64 包会得到架构标注错误的产物。
- **下载大文件要走 `RUNNER_TEMP`**，不要落在工作区里 —— 否则会被后续的 `upload-artifact` glob 误收进去。

### 2.4 打包后自检

> 本技能默认不做产物校验，所以这里不是流水线步骤。**只在排查故障时手动执行**：

```bash
# 能解出 squashfs 说明镜像完整（解不出 = 产物损坏）
"$OUT" --appimage-extract >/dev/null 2>&1 && echo OK
rm -rf squashfs-root
```

这是定位"构建成功但包打不开"最快的手段 —— 通常原因是 AppDir 里有断链的符号链接，或 `.DirIcon` 指向了不存在的文件。

### 2.5 .NET 项目的特殊注意

- 发布目录里有几十个 `.dll`，**必须整目录带进 AppDir**，不能只拷主程序。
- 自包含发布的产物依赖 `libicu`（除非启用了 `InvariantGlobalization=true`）和 `libssl`。目标机缺这两个会启动即崩。AppImage 里没法声明依赖，只能在文档里写清，或改用 `InvariantGlobalization`。
- 若用了 Avalonia/GTK，不要试图打包 GTK 库 —— 缠上 X11/GL 的版本地狱，让用户装系统包更稳。

## 3. deb / rpm：用 nfpm

`nfpm` 是单二进制配置驱动打包器，一份 `nfpm.yaml` 同时出 deb、rpm、apk、archlinux，比 `dpkg-deb` 手拼目录树省事得多。

### 3.1 安装（钉版本 + 校验和）

```bash
NFPM_VER=2.48.0
# 2.48.0 / Linux_x86_64 的真实 sha256（来自该 release 的 checksums.txt）
NFPM_SHA256=6d7f9a28b2f397934403950fcbba83f598b08d02edbe79a0815b3b4897341750
curl -fsSL -o "$RUNNER_TEMP/nfpm.tgz" \
  "https://github.com/goreleaser/nfpm/releases/download/v${NFPM_VER}/nfpm_${NFPM_VER}_Linux_x86_64.tar.gz"
printf '%s  %s\n' "$NFPM_SHA256" "$RUNNER_TEMP/nfpm.tgz" | sha256sum --check --status -
tar -xzf "$RUNNER_TEMP/nfpm.tgz" -C "$RUNNER_TEMP" nfpm
sudo install -m 0755 "$RUNNER_TEMP/nfpm" /usr/local/bin/nfpm
```

> nfpm 每个 release 都附 `checksums.txt`。换版本时从那里取新值，不要凭记忆改。

### 3.2 配置

见 [../assets/nfpm.yaml](../assets/nfpm.yaml) 模板。要点：

- **`version`** 用环境变量注入（`${VERSION}`，nfpm 原生支持 env 展开）。deb 版本可含 `~`：`1.2.0~rc1` 排序低于 `1.2.0`，是预发布的标准写法。
- **`arch`** 必须是 deb 的架构名：`amd64`（不是 `x86_64`）、`arm64`。要和文件名的 `x64`/`arm64` 做一层映射，别混用。
- **`contents`** 的落地路径遵循 FHS：
  - 程序与资源 → `/usr/lib/<app>/`（不要 `/opt`，除非是"整目录自包含"的第三方软件）
  - 启动器 → `/usr/bin/<app>`（`file_info: mode: 0755`）
  - 桌面入口 → `/usr/share/applications/<app>.desktop`
  - 图标 → `/usr/share/icons/hicolor/512x512/apps/<app>.png`
- **`depends`** 是 deb 最有价值的地方 —— 把运行时依赖真的写出来（`libicu76`、`libssl3`），让 `apt` 负责解决，比在 AppImage 里静默失败好得多。

### 3.3 打包装箱

```bash
VERSION="$1" nfpm package -f installer/nfpm.yaml -p deb \
  -t "installer/output/${APP}-linux-x64-${1}.deb"
```

`-t` 直接给出目标文件全名，一步到位，不用打完再重命名 —— 这一步是产物命名一致性的关键，别漏。

### 3.4 postinst / prerm 脚本

装完要刷新桌面数据库和图标缓存，否则新装的程序在应用菜单里要等下次登录才出现：

```sh
# postinst
#!/bin/sh
set -e
update-desktop-database -q /usr/share/applications || true
gtk-update-icon-cache -q /usr/share/icons/hicolor || true
```

用 `|| true` 是合理的 —— 精简容器里可能没装这俩工具，但不该因此让安装失败。注意这是**唯一**允许用 `|| true` 的场景（订阅脚本里的可选增强），不要用在构建步骤里。

在 `nfpm.yaml` 里声明：`scripts: { postinstall: installer/linux/postinst, preremove: installer/linux/prerm }`。

## 4. 本地与 CI 同源

Linux 打包逻辑不要写在 workflow 里，让 `build.ps1` 的 Linux 分支去调。CI 的 Linux job 只做两件事：装工具链（`pwsh` + 钉版本的 appimagetool/nfpm）、执行 `build.ps1`。

```yaml
- name: 构建 Linux 产物
  shell: pwsh
  run: ./installer/build.ps1 -Version '${{ inputs.version }}' -AppImage -Deb
```

`-AppImage` / `-Deb` 是开关参数，与 `-Full`、`-AOT` 同理 —— 让"出哪些格式"是脚本的参数，而不是 YAML 的分支。

## 5. 验收

- [ ] `chmod +x` 后直接运行 `.AppImage`（**不**加 `--appimage-extract-and-run`）能启动 —— 说明镜像可挂载
- [ ] `.desktop` 里的 `Icon=` 与图标文件名逐字符一致（大小写敏感）
- [ ] `dpkg -i` 装完，应用菜单里能找到入口、图标显示正常（不显示说明 hicolor 路径或尺寸目录错了）
- [ ] `dpkg -r` / `apt remove` 能干净卸载，`/usr/lib/<app>` 无残留
- [ ] `dpkg -I xxx.deb` 显示的 Version 与文件名一致
- [ ] arm64 产物在 arm64 机器上能跑（交叉打包最容易在这里翻车）
