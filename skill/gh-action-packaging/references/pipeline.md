# 工作流拓扑与编排

讲怎么把"多平台 × 多档位"的发布流水线组织成**一份定义 + 多个入口**。构建命令本身不在这里（在 build.ps1），版本号规则在 [versioning.md](versioning.md)。

## 1. 标准拓扑

```
                    ┌─ build-windows (windows-latest) ─┐
trigger (tag/push/  ├─ build-linux   (ubuntu-latest)  ─┼─→ publish ─→ GitHub Release
 dispatch)          └─ build-android (ubuntu-latest)  ─┘        （+ Actions artifact）
        │
        └─ prepare（算版本号、校验一致性）
```

三条硬性规则：

1. **构建 job 只产出 artifact，不认识 Release。** 里面不出现 `action-gh-release`、不出现 `contents: write` 的发布逻辑。
2. **只有一个 publish job 碰 Release。** 它 `needs` 全部构建 job，`download-artifact` 汇聚到一个目录，再统一发布。
3. **版本号在 prepare 阶段算一次，往下传。** 不要在多个 job 里各自从 `github.ref` 推导——一旦有人改了推导规则，各处就会不一致。

## 2. 为什么要构建/发布分离

反面写法（很多项目的默认形态）：

```yaml
# ❌ 每个平台 job 各自发 Release
build-windows:
  steps: [build, softprops/action-gh-release@v2 with files: *.msi]
build-linux:
  steps: [build, softprops/action-gh-release@v2 with files: *.AppImage]
```

必然遇到的问题：

- **竞态**：两个 job 同时对一个不存在的 Release 执行 create → 一个成功一个 422；或同时创建一个 tag 的草稿。
- **文件不齐**：先完成的 job 发布的 Release 只含自己平台的产物，用户看到的是半成品。
- **notes 被覆盖**：第二个 job 的 `generate_release_notes` 覆盖第一个的。
- **重跑困难**：想补一个平台，只能连带重发整个 Release。

分离后 publish job 是唯一写入方，天然串行、天然看到全量文件。

## 3. artifact 汇聚写法

构建 job 命名带统一前缀：

```yaml
- uses: actions/upload-artifact@v4
  with:
    name: ${{ inputs.name }}-windows-x64      # name 是 workflow_call 的输入
    path: installer/output/*
    if-no-files-found: error
```

publish job 用 pattern + merge-multiple 把所有平台拉平到一个目录：

```yaml
- uses: actions/download-artifact@v4
  with:
    pattern: ${{ inputs.name }}-*        # 通配所有平台
    path: dist
    merge-multiple: true                 # 关键：拉平，不要保留子目录，否则 glob 要写成 dist/*/*
```

然后 `files: dist/*` 配 `fail_on_unmatched_files: true`。

> 注意 `merge-multiple` 省略时的行为：每个 artifact 落到独立子目录 `dist/<artifact-name>/`，`dist/*.msi` 就匹配不到，会静默少传文件。这是最高频的踩坑点。

## 4. 可复用工作流的约束清单

`on: workflow_call` 有几个不直观的限制，写模板时必须避开：

| 约束 | 说明 |
|---|---|
| `permissions` 不能超过调用者 | 可复用工作流声明 `contents: write`，而调用者没给，则整个调用失败。**调用方顶层也要写 `permissions`** |
| `secrets` 必须显式声明或继承 | 在 `on.workflow_call.secrets` 里列出来，调用方传 `secrets: inherit` 或逐个传 |
| `inputs` 无默认值就是必填 | 可选输入必须给 `default`，否则调用方漏传直接报错 |
| 只能用 `./.github/workflows/xxx.yml` 引用 | 本地引用必须是仓库相对路径，不能是 `owner/repo/...`（跨仓库才用那个形式） |
| `github.ref` / `github.ref_name` 继承调用者 | 可复用工作流里拿到的 ref 是触发者的，不需要额外传 |
| 不能嵌套超过 4 层 | 一般用不到，但别设计成层层委托 |

调用方写法：

```yaml
jobs:
  release:
    uses: ./.github/workflows/reusable-build.yml
    with:
      name: Release
      version: ${{ needs.prepare.outputs.version }}
      publish: true
    secrets: inherit
```

## 5. 触发器的三种形态

一个 `reusable-build.yml` 配一个 `release.yml`，用 `if` + `with` 区分：

```yaml
jobs:
  # 形态一：正式发布（推 v* tag）
  release:
    if: startsWith(github.ref, 'refs/tags/')
    uses: ... with: { name: Release, publish: true, prerelease: false }

  # 形态二：手动验证（只出 Actions 产物，不建 Release）
  dry-run:
    if: github.event_name == 'workflow_dispatch' && !inputs.nightly
    uses: ... with: { name: DryRun, publish: false }

  # 形态三：nightly 滚动预发布
  nightly:
    if: github.event_name == 'workflow_dispatch' && inputs.nightly
    uses: ... with: { name: Nightly, publish: true, prerelease: true, rolling_tag: nightly }
```

**`if` 的字符串前缀务必带尾斜杠。** `startsWith(github.ref, 'refs/heads')` 少一个 `/` 会让分支和 tag 之外的场景误命中——zhihu-plus-plus 的 `build.yml:17` 就是这样，导致分支 push 时"夜间版"和"精简版"两个 job 各跑一遍完整矩阵构建，CI 消耗双倍。写成 `'refs/heads/'` 和 `'refs/tags/'`。

## 6. nightly 滚动发布

要点：**固定一个 tag（如 `nightly`），每次删掉旧的 Release 和 tag 再重建。** 这样下载链接恒定，用户不用每次找新 URL。

```yaml
- name: 删除旧 nightly Release 与 tag
  if: inputs.rolling_tag != ''
  uses: actions/github-script@v7
  with:
    script: |
      const tag = '${{ inputs.rolling_tag }}';
      const { owner, repo } = context.repo;

      // 分页列出所有 Release，删掉同 tag 的（可能出现多个残留）
      const releases = await github.paginate(github.rest.repos.listReleases, { owner, repo, per_page: 100 });
      for (const r of releases.filter(x => x.tag_name === tag)) {
        core.info(`删除 Release ${r.id} (${r.name || r.tag_name})`);
        await github.rest.repos.deleteRelease({ owner, repo, release_id: r.id });
      }

      // 删 tag：不存在时 GitHub 返回 422，必须显式吞掉，否则整个 job 挂掉
      try {
        await github.rest.git.deleteRef({ owner, repo, ref: `tags/${tag}` });
      } catch (e) {
        if (e.status === 422) core.info(`tag ${tag} 不存在，跳过`);
        else throw e;
      }
```

然后 `action-gh-release` 用 `tag_name: ${{ inputs.rolling_tag }}` 时会自动重建 tag 指向当前 commit。

三点注意：

- **Release 必须先删，tag 才能删。** 反过来的顺序会在 Release 上留下悬空引用。
- **422 必须显式处理**，这是首次运行（tag 还不存在）的必经路径。
- **rolling 的版本号不能是固定值**，否则 MSI 无法覆盖升级。见 [versioning.md](versioning.md) 第 3 节。

## 7. Release notes

分两种：

**正式发布** —— 用 GitHub 自动生成的分类 notes，再拼上人工说明：

```yaml
- id: notes
  uses: actions/github-script@v7
  with:
    script: |
      const { data } = await github.rest.repos.generateReleaseNotes({
        owner: context.repo.owner, repo: context.repo.repo,
        tag_name: context.ref.replace('refs/tags/', ''),
      });
      return data.body;
    result-encoding: string
```

`generateReleaseNotes` 比 `action-gh-release` 的 `generate_release_notes: true` 好在**能拿到文本再拼装**（前置下载指引、前置兼容性说明），而不是被动接受它生成的内容。

**nightly** —— 自己算 `上次正式 tag 之后的 commits`：

```javascript
const { data: tags } = await github.rest.repos.listTags({ owner, repo, per_page: 100 });
const lastReleaseTag = tags.find(t => t.name !== 'nightly');   // 跳过自己的滚动 tag
const since = lastReleaseTag
  ? (await github.rest.repos.getCommit({ owner, repo, ref: lastReleaseTag.commit.sha })).data.commit.committer.date
  : new Date(Date.now() - 24*3600*1000).toISOString();        // 兜底：24 小时内

const { data: commits } = await github.rest.repos.listCommits({ owner, repo, since, per_page: 50 });
```

## 8. 测试分级（构建昂贵时必做）

不要每次都跑全量测试。用改动路径决定是否启动昂贵 job：

```yaml
- id: changes
  env:
    BASE: ${{ github.event.pull_request.base.sha }}
    HEAD: ${{ github.event.pull_request.head.sha }}
  run: |
    if [[ "${{ github.event_name }}" == "workflow_dispatch" ]]; then
      echo "required=true" >> "$GITHUB_OUTPUT"; exit 0
    fi
    if git diff --name-only "$BASE" "$HEAD" | grep -Eq '^(src/|installer/|\.github/workflows/)'; then
      echo "required=true"  >> "$GITHUB_OUTPUT"
    else
      echo "required=false" >> "$GITHUB_OUTPUT"
    fi
```

下游用 **job 级** `if` 消费这个输出（省掉整个 job 的启动开销，不是省掉一个步骤）：

```yaml
expensive-tests:
  needs: build
  if: needs.build.outputs.required == 'true'
```

需要 `actions/checkout` 配 `fetch-depth: 0`，否则 `git diff` 拿不到 base sha。

## 9. Gate job：把散落的检查收成一个

分支保护只允许勾有限数量的 required check。用一个 `if: always()` 的汇总 job 收敛：

```yaml
gate:
  if: always()
  needs: [lint, build, unit-tests, integration-tests]
  runs-on: ubuntu-latest
  steps:
    - env:
        LINT: ${{ needs.lint.result }}
        BUILD: ${{ needs.build.result }}
        UNIT: ${{ needs.unit-tests.result }}
        INTEG: ${{ needs.integration-tests.result }}
        INTEG_REQUIRED: ${{ needs.build.outputs.integration_required }}
      run: |
        test "$LINT"  = "success"
        test "$BUILD" = "success"
        test "$UNIT"  = "success"
        if [[ "$INTEG_REQUIRED" == "true" ]]; then
          test "$INTEG" = "success"
        else
          test "$INTEG" = "skipped"    # 被 if 跳过的必须是 skipped，不能是 failure
        fi
```

关键点：`if: always()` 保证即使上游失败也会执行；检查的是 `needs.<job>.result` 而不是退出码；被条件跳过的 job 结果是 `skipped`，要单独断言。

## 10. 依赖版本卫生

三条规则：

1. **用大版本 tag，不用 `@latest`，也不钉死 patch**。`@latest` 会随上游改动突然改变行为（换 node runtime、改默认参数），是最常见的"昨天还好今天挂了"；钉死 patch 则拿不到安全修复。
2. **需要完全可复现时（合规审计、要复现一年前的构建）钉到 commit SHA**：`actions/checkout@<40位sha>`。
3. **判断当前大版本靠查，不靠记忆**。`curl -s https://api.github.com/repos/<owner>/<repo>/releases/latest | grep tag_name`。写模板时顺手查一遍，写错的版本号会让每个用这个模板的人都撞墙。

下面这份快照是写模板时核实过的（2026-10），过期了按上面第 3 条查新的再改：

| action | 大版本 |
|---|---|
| `actions/checkout` | v7 |
| `actions/setup-dotnet` | v6 |
| `actions/upload-artifact` | v7 |
| `actions/download-artifact` | v8 |
| `actions/github-script` | v9 |
| `softprops/action-gh-release` | v3 |
| `Swatinem/rust-cache` | v2 |
| `android-actions/setup-android` | v4 |

外部工具（nfpm、appimagetool、WiX）用**具体版本号 + sha256**，不用大版本 —— 打包器的行为变化会直接改变产物内容，这类依赖必须精确可复现。特别是 appimagetool：它的 `latest` 是 `continuous` 滚动 tag，指向随时变化的构建，必须钉数字版本号。

## 11. 验收清单

上线前逐条过：

- [ ] 推 tag → 所有平台产物齐、命名正确、Release 只有一个、附件完整
- [ ] 手动 dispatch → 只出 Actions artifact，**没有**多出来的 Release
- [ ] 手动 nightly → `nightly` Release 被替换而不是新增一个，版本号比上次大
- [ ] 故意把产物名改错一位 → 构建失败在 `if-no-files-found: error`，而不是静默出空 Release
- [ ] 旧版安装包已装的情况下装新版 → 是替换升级，不是并排双装
- [ ] 重跑失败的单个平台 job → 不影响已发布的 Release
