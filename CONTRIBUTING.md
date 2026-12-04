# FingerEmpire 协作开发指南

本仓库是一个 Godot 4.7 的即时战略游戏项目（服务端权威、单机/联机/Steam 多平台）。
本指南约定两人（或多人）协作时的分支、提交、版本、发布与资源规范，避免互相踩坑。

---

## 1. 环境准备（新成员第一件事）

1. 安装 **Godot 4.7.2 stable**（本项目使用 `Godot_v4.7.2-stable_win64_console.exe` 作为无头运行器）。
2. `git clone https://github.com/3844775306-code/Godot-FingerEmpire.git`
3. 用 Godot 打开 `project.godot`，等待首次资源导入完成（`models/` 较大，约 1~3 分钟）。
4. 建议的本地 Git 配置：

```bash
git config core.autocrlf false      # 换行统一交给 .gitattributes
git config core.filemode false
```

5. 需要命令行发布时安装 GitHub CLI 并登录：`gh auth login`（需要 `repo` 权限）。

---

## 2. 分支策略（两人小团队）

| 分支 | 用途 | 规则 |
|---|---|---|
| `master` | 随时可运行的主线 | **不直接提交**，只通过 PR 合入；合并前必须能打开工程、无报错 |
| `feature/<简短描述>` | 新功能 | 从最新 `master` 切出，完成后开 PR |
| `fix/<简短描述>` | Bug 修复 | 同上 |
| `release/vX.Y.Z`（可选） | 发布准备 | 只做版本号、更新日志、打包验证 |

推荐流程：

```
git checkout master
git pull
git checkout -b feature/xxx
# 开发、提交（可多次）
git push -u origin feature/xxx
# 在 GitHub 上开 Pull Request → 对方 Review → 合并
```

**合并方式**：小改动用 Squash merge（保持 master 线性）；多人同时改同一大模块时用 Merge commit。

**注意**：Godot 场景文件（`.tscn`）和资源导入文件（`.import`）容易冲突。
约定：**同一个场景/资源文件同一时间只由一个人修改**；需要大改场景时先在 Issue 里说一声。

---

## 3. 提交规范

每次提交使用统一格式（与仓库根目录 `CLAUDE.md` 一致）：

```
<一句话说明改了什么>

修改时间: YYYY-MM-DD HH:MM
修改原因: <为什么改 / 修复什么 / 优化什么>
改动文件:
  - path/to/file1.gd  — 具体改动
  - path/to/file2.tscn — 具体改动
```

- 中文描述，第一行不超过 50 字；
- 一次提交只做一件事，别把“重命名 + 新功能 + 格式化”混在一起；
- 提交前跑：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools/ai_check_gate.ps1
```

该脚本会检查 AI 架构约束（R1~R4），退出码 0 才能提交（改动了 `scripts/ai/` 时必跑）。

### 版本号与更新日志

- 版本号唯一来源：`scripts/core/AppVersion.gd` 的 `VERSION / RELEASE_DATE`；
- 每次提交后运行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools/bump_version.ps1
```

- 输出 `VERSION_BUMPED vX -> vY` 时：在 `scripts/data/ChangelogData.gd` 顶部补一条更新日志，并把
  `AppVersion.gd`、`tools/version_state.json`、`ChangelogData.gd` 一起提交；
- 输出 `VERSION_SAME` 时：只提交 `tools/version_state.json`（记录计数）。

---

## 4. 资源与仓库体积

### 应当提交

- `scripts/` 代码、`scenes/` 场景、`resources/` 配置与音频；
- 资源导入元数据：`*.import`、`*.uid`（Godot 4.7 生成，必须提交，保证引用稳定）；
- `assets/`、`models/` 等实际素材；
- `docs/` 设计文档；`tools/` 构建/发布脚本。

### 禁止提交（已在 `.gitignore` 中）

| 内容 | 原因 |
|---|---|
| `.godot/` | 编辑器缓存，可重新生成 |
| `build/`、`android/` | 导出产物，动辄 1~2 GB |
| `FingerEmpire.exe/.pck`、`*.apk` | 导出安装包，走 GitHub Releases 分发 |
| `*.blend1` | Blender 自动备份 |
| `_commit_msg_*.txt`、`*.patch` | 本地临时文件 |
| `docs/ai-analysis/` 下的测试数据 | AI 压测原始数据，已清理、不再入库 |

### 大文件（Godot 素材）

当前仓库打包体积约 **200 MB**。GitHub 单文件上限 100 MB、仓库建议 < 2 GB。
如果以后模型/音频继续膨胀，推荐改用 **Git LFS** 管理 `models/**/*.glb`、`resources/audio/**/*.wav`、`ui_redesign/**/*.png`：

```bash
git lfs install
git lfs track "models/**/*.glb" "resources/audio/**/*.wav"
git add .gitattributes
```

> 迁移 LFS 需要重写历史，务必两人提前约定、统一执行，不要在协作中途单方面改。

---

## 5. 发布流程（谁发布谁按这个来）

1. 修改 `AppVersion.gd` 版本号 + 补 `ChangelogData.gd`；
2. 用 Godot 导出 Windows / Android / Web 安装包；
3. 上传安装包到 GitHub Releases：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools/publish_release.ps1 -Notes "本次更新说明"
```

4. 部署网页与更新清单：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools/deploy_web.ps1 -Godot "<Godot.exe 路径>"
```

5. 发布后验证：线上 `update.json` 的 `version` 必须等于 `AppVersion.VERSION`，三个下载入口均 200。

**发布铁律**：每个新版本都必须同时更新 Web / APK / Windows 三种入口，不允许只换网页不更新清单。

---

## 6. 团队协作工具

| 工具 | 用途 | 约定 |
|---|---|---|
| **Issues** | 记录 Bug / 需求 | 使用模板，写清复现步骤或验收标准；打标签（bug / feature / ai / art / audio / docs） |
| **Projects** | 看板 | Todo → In Progress → Review → Done，一人同时最多 2 张 In Progress |
| **Pull Request** | 代码评审 | 描述里写「改了什么 / 怎么验证 / 风险」；至少 1 人 Review；合并前 CI 通过 |
| **Discussions（可选）** | 设计讨论 | 大方向变更先讨论再开 Issue |

### PR 检查清单

- [ ] `git pull` 最新 `master` 且无冲突；
- [ ] Godot 打开工程无脚本报错（输出面板无 SCRIPT ERROR）；
- [ ] 改动 `scripts/ai/` 时 `tools/ai_check_gate.ps1` 通过；
- [ ] 版本号 / 更新日志按规范处理；
- [ ] 没有把 `.godot/`、导出产物、临时文件提交进来；
- [ ] 场景/资源冲突已在 PR 中说明。

---

## 7. 安全与保密

- **不要提交**：Android keystore、密码、Steam 正式 AppID、私钥、云端 token；
- 本地敏感文件放仓库外，或用环境变量；
- 仓库目前是 Public；如果计划商业化，提前讨论改成 Private（注意 GitHub Actions/Release 权限）。
- **Steam**：`steam_appid.txt` 当前是测试用 `480`，正式上线前由项目负责人替换。

---

## 8. 快速命令备忘

```bash
# 拉取并开始新功能
git checkout master && git pull
git checkout -b feature/xxx

# 提交检查
powershell -NoProfile -ExecutionPolicy Bypass -File tools/ai_check_gate.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools/bump_version.ps1

# 推送
git push -u origin feature/xxx

# 发布（需 gh 登录）
powershell -NoProfile -ExecutionPolicy Bypass -File tools/publish_release.ps1 -Notes "更新说明"
powershell -NoProfile -ExecutionPolicy Bypass -File tools/deploy_web.ps1 -Godot "<Godot.exe 路径>"
```
