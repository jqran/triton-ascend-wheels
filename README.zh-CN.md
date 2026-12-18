# triton-ascend-wheels

[English](README.md) | **中文**

[triton-ascend](https://github.com/triton-lang/triton-ascend) 的**每日自动构建** wheel 发布点。

每个 release 对应**一天**的构建，产物是**二合一 wheel**：triton-ascend 本体 + AscendNPU-IR 的 bishengir 工具链
（`bishengir-compile` / `bishengir-opt` / `hivmc` + 模板库 `.bc`，当前共 26 个），装完即自带工具链，
不需要再单独往环境里部署 bishengir。

> 2026-09-25 起不再随包提供 `hivmc-a5`：它只是 `hivmc` 的同内容副本（同一颗二进制两个名字），源码里没有任何
> 调用点（A5 走 `bishengir-compile` 内的 regbase 流水线，A3 只用 `hivmc --version` 做版本探测）。
> **20260924 及更早的 release 里仍带 `hivmc-a5`（wheel 内 13 项），是正常的。**

> 2026-10-10 起 wheel 大了约 39MB：上游 AscendNPU-IR 开始构建**按优化级别的模板库**（`.O0` / `.O2` 变体，
> MR !3967），`bishengir-compile` 运行期按优化级别 / CANN 版本挑选对应位码，所以相关变体都要随包发
> （当前 `lib/` 下为 26 个 `.bc`：`host.{O0,O2}.bc` 及 `meta_op.*.{920r1,c220,c310}.{O0,O2}.bc`）。

## 构建方式

| 项 | 值 |
|---|---|
| 触发 | 每天 01:00（CST）自动构建两条线；两个仓库 commit 都没变时跳过 |
| **dev 线** | triton-ascend `main-dev` + AscendNPU-IR `master` |
| **stable 线** | triton-ascend `main` + AscendNPU-IR `stable` |
| 同步 | fetch 到最新、`reset --hard` 保证工作树干净、子模块指针同步更新 |
| 环境 | **Ubuntu 24.04 / glibc 2.39**（宿主机直接构建；2026-11-09 之前历史包在 Ubuntu 20.04 / glibc 2.31 容器内构建） |
| Python | cp311 |
| 平台 | linux_x86_64 |

每个 release 的说明里都给出**各组件完整 commit id**（含子模块 `llvm-project` / `shmem` / `torch-mlir` 指针）、
构建环境与 **glibc 版本**、wheel 的 **md5**，以及该次构建的已知问题。

## 安装

```bash
pip install --no-deps --force-reinstall <release 中 wheel 的下载地址>
```

外部依赖自行确保：CANN toolkit、torch-npu（当前配套 2.7.1.post8）。

wheel 自身的运行要求：Linux x86_64、CPython 3.11、**glibc >= 2.38**、**libstdc++ >= GLIBCXX_3.4.32**（2026-11-09 起构建；更早历史包要求 glibc >= 2.29 / GLIBCXX_3.4.26）。

## 命名约定

- release tag：**日期**，例如 `20261218`（一天一条 release，两条线各一个 wheel asset）
- release 标题：`2026-12-18 · dev + stable`（**2026-09-28 起去掉了 `[每日] ` 前缀**）
- wheel 文件名：`triton_ascend-<版本>+git<8位>-cp311-cp311-linux_x86_64.whl`，**版本号里带构建日期**：
  - **dev 线**：2026-12-15 起由于上游 `main-dev` 的 `version.txt` 改为 `3.6.0.post`，命名为 `triton_ascend-3.6.0.post<YYYYMMDD>.dev0+git<8位>-...whl`；此前为 `3.6.0.dev<YYYYMMDD>+git<8位>-...whl`
  - **stable 线**：`triton_ascend-3.6.0.post<YYYYMMDD>+git<8位>-...whl`
- ⚠️ **2026-09-30 之前**构建的包名不含日期（`3.6.0.dev0+git<8位>` / `3.6.0+git<8位>`）
- ⚠️ **2026-09-24 之前**的 release 是**每条线一条**（tag 形如 `20260923-ta7b4ee867-npuir15a14c58-dev`）；
  这批历史已**迁移**成按日期的 release（`20260922`/`20260923`/`20260924`，每条含两个 wheel），旧 tag 已删除

## 校验

```bash
md5sum triton_ascend-*.whl          # 与 release 说明里的 md5 对照
python - <<'PY'
import zipfile, glob
z = zipfile.ZipFile(glob.glob("triton_ascend-*.whl")[0])
n = [x for x in z.namelist() if "bishengir/" in x]
print(len(n), "bishengir entries")   # 当前为 29（3 个 bin + 26 个 .bc：.O0/.O2 变体）
                                     # 20261010 时期为 30（3 + 27）；20260925–20261009 为 12；20260924 及更早为 13
PY
```

## 两条产品线

仓库每天（01:00）自动构建两条线，**合并发布在同一条 release 里**（tag = 日期）：

| 线 | 源码 | asset |
|---|---|---|
| dev | triton-ascend `main-dev` + AscendNPU-IR `master` | `triton_ascend-3.6.0.post<YYYYMMDD>.dev0+git<8位>-cp311-cp311-linux_x86_64.whl` |
| stable | triton-ascend `main` + AscendNPU-IR `stable` | `triton_ascend-3.6.0.post<YYYYMMDD>+git<8位>-cp311-cp311-linux_x86_64.whl` |

> 为什么一天一条：GitHub 的 release 列表顺序无法设置（实测 `created_at`/`updated_at`/`published_at` 都不是排序键），
> 一天两条时同一晚的 dev/stable 会在页面上互换位置。合并后页面每天一行，顺序天然固定。

**历史 release 全部保留**（不自动清理），便于回滚到早先的构建。下载：

```bash
# 最新一晚（两条线的 wheel 一起下）
gh release download --repo jqran/triton-ascend-wheels

# 指定日期
gh release download 20261218 --repo jqran/triton-ascend-wheels

# 只要某一条线（注意：2026-12-15 起 dev 包名也含 .post<日期>.dev0，直接用 *.post*.whl 会匹配到两条线）
gh release download 20261218 --repo jqran/triton-ascend-wheels --pattern '*.dev*.whl'            # 仅 dev
gh release download 20261218 --repo jqran/triton-ascend-wheels --pattern '*.post[0-9]*+git*.whl' # 仅 stable（早期无 post 的包请去掉 --pattern 全下）
```

## 缺日期与已知问题

有些日期完全没有 release（构建机离线、临时故障），有些早期日期只出了一条线，少数老 wheel 还带已知缺陷。
这些都在 **[RELEASE_LOG.zh-CN.md](RELEASE_LOG.zh-CN.md)** 里按日期逐条记录 —— 用老包之前请先看一眼。

二合一 wheel 是怎么构建、怎么把 bishengir 打进包的（含源码摘录与自检清单）：
[docs/wheel-packaging.zh-CN.md](docs/wheel-packaging.zh-CN.md)。

## 构建脚本

本仓库的包由 `ci/` 里的脚本自动产出，可直接复用：

| 文件 | 作用 |
|---|---|
| `ci/daily_build.sh` | 每日构建主脚本（默认宿主机直接构建 `USE_CONTAINER=0`，可切换容器模式）：一天一包检查 → 同步两个仓库 → 构建 AscendNPU-IR（`bishengir-compile/opt` + `hivmc` + 26 个模板 `.bc`）与版本自检 → 经 `TRITON_ASCEND_BISHENGIR_PATH` 打进 TA wheel（二合一）并校验内容 → 打包与轮转 → 发布 → 看板与可选 `POST_PUBLISH_HOOK`。支持 `dev` / `stable` / `all` / `--selftest` / `--selftest-all` |
| `ci/publish_release.sh` | 把一天的产物目录发到**同一条** release（tag = 日期，说明与顶部汇总表按变体合并）。支持 `--dry-run` / `--existing-body-file`。幂等：内容一致跳过、内容不同或残件则删旧重传 |
| `ci/check_failure.sh` | 登录失败看板（读取 `state/ATTENTION` / `ATTENTION.sync`，无告警时静默） |
| `ci/ack_last_failure.sh` | 确认并清除登录失败提示，同时把记录追加到 `state/health.txt` |
| `ci/check_fn_order.sh` | 检查 shell 脚本中函数定义顺序（覆盖顶层及缩进块调用） |
| `ci/check_snapshots.py` | 校验 `BUILD_INFO.txt` commit 与固定时刻（默认 `01:00 +0800`）`git --first-parent` 快照一致 |
| `ci/README.md` | 使用说明：目录布局、环境变量、发布口径、换机迁移清单与已知坑 |

依赖：Linux（Ubuntu 24.04 宿主机或可选容器）+ git + python3 + curl + ccache；路径都通过 `${HOME}` / 环境变量推导，不绑定具体机器。
