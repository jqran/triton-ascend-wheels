# ws_daily —— 主线每日构建（两条产品线，二合一 wheel）

每天 **01:00（CST）**（cron，`TZ=Asia/Shanghai daily_build.sh all`）在构建机（Ubuntu 24.04、默认宿主机直接构建）上串行构建并发布**两条产品线**：

| 变体 | 源码 | release 里的 asset 形如 | 说明 |
|---|---|---|---|
| **dev** | triton-ascend `main-dev` + AscendNPU-IR `master` | `triton_ascend-3.6.0.post<YYYYMMDD>.dev0+git<sha8>-*.whl` | 开发线，最新特性 |
| **stable** | triton-ascend `main` + AscendNPU-IR `stable` | `triton_ascend-3.6.0.post<YYYYMMDD>+git<sha8>-*.whl` | 稳定线 |

> 版本号演变：
> - 2026-09-30 前文件名不含日期（`3.6.0.dev0+git<sha8>` / `3.6.0+git<sha8>`）；
> - 2026-09-30 ～ 2026-12-10：`version.txt` 为 `3.6.0-dev` / `3.6.0`，产出 `.dev<YYYYMMDD>` / `.post<YYYYMMDD>`；
> - 2026-12-15 起：上游 `main-dev` 的 `version.txt` 改为 `3.6.0.post`，脚本自动为 dev 追加 `.dev` 标记（归一化为 `3.6.0.post<YYYYMMDD>.dev0+git<sha8>`），保证两条线永不撞名。

两条线各自独立工作区、独立构建缓存、独立 state，**产物共用一个 `out/`**，并按**日期**合并发布成同一条 release（tag 形如 `20261218`，两条线各一个 wheel asset）。

## 每条线的流程

1. **一天一包检查**：若今天已有成功构建（`state/last_ok_day.txt` 且对应产物目录存在），直接跳过并退出码 0（`FORCE=1` 或指定 `TA_COMMIT`/`NP_COMMIT` 补跑时绕过）。
2. **同步源码**：`fetch`（带不可达代理自动回退直连与低速超时）→ `checkout -f -B` → `reset --hard` → `clean -fd`，保证 git status 干净；子模块更新（`llvm-project` 优先走本地种子 `$LLVM_SEED`，不够新自动回退上游网络）。
3. **构建 AscendNPU-IR**（默认宿主机模式 `USE_CONTAINER=0`，可设 `USE_CONTAINER=1` 切回容器）：产出 `bishengir-compile`、`bishengir-opt`、`hivmc` 与按优化级别拆分的模板库 `.bc`（当前 26 个，含 `host.{O0,O2}.bc` 及 `meta_op.*.{920r1,c220,c310}.{O0,O2}.bc`）。
   - **不再打包 `hivmc-a5`**（2026-09-25 起）：它只是 `hivmc` 的同内容副本，源码中 0 个调用点（A5 走 `bishengir-compile` 内 regbase 流水线，A3 仅用 `hivmc --version` 探测）。删掉后 wheel 体积减少约 43 MB。
   - **版本自检**：构建后核对 `bishengir-opt --version` 自报 commit 与源码 HEAD 一致；不一致自动清缓存重试一次，仍不一致则拒绝打包旧工具链。
4. **整理 payload 与构建 TA wheel**：通过 `TRITON_ASCEND_BISHENGIR_PATH` 把 payload 打进 `triton/backends/ascend/bishengir/`，并在打包后校验 wheel 内必需二进制与 `.bc` 存在。
5. **落盘与轮转**：落盘到 `out/<日期>_ta<sha8>_npuir<sha8>_<variant>/`（wheel + payload tar.gz + `BUILD_INFO.txt`），按 `KEEP_DAYS`/`KEEP_MIN`/`KEEP_PER_VARIANT` 清理过期产物并保护 `latest-*` 软链，刷新 `out/INDEX.md`。
6. **发布与后置钩子**：`all` 模式两条线都建完后**合并发布成一条 release** → **https://github.com/jqran/triton-ascend-wheels**；看板写入后执行可选快照校验（`check_snapshots.py`）和可选 `POST_PUBLISH_HOOK`（默认 `$WS_DAILY_ROOT/post_publish_hook.sh`）。

## 目录与工具清单

```
~/ws_daily/
├── daily_build.sh         # 主入口（[dev|stable|all|--selftest|--selftest-all]）
├── publish_release.sh     # 按日期合并发布 release（支持 --dry-run / --existing-body-file）
├── check_failure.sh       # 登录失败看板（由 .bashrc 调用，无告警时静默）
├── ack_last_failure.sh    # 确认并清除登录失败提示
├── check_fn_order.sh      # shell 函数定义顺序自检（含缩进块调用检测）
├── check_snapshots.py     # 对比 BUILD_INFO 与固定时刻（默认 01:00 CST）git --first-parent 快照
├── README.md
├── src/ build/ payload/ state/      # dev 线（保住热构建缓存）；state/ 含 health.txt、ATTENTION
├── stable/{src,build,payload,state} # stable 线
├── out/                             # 两条线共用：<日期>_..._dev/、<日期>_..._stable/、INDEX.md、latest-*
└── logs/                            # daily_<variant>_<日期>.log、publish_<日期>.log
```

## 失败看板（登录就知道）

构建或同步出问题时不用翻日志：`state/ATTENTION`（或 `state/ATTENTION.sync`）一旦存在，登录终端就会打印醒目提示（没问题时静默零打扰）：

- **判定规则**：任一变体 `FAIL`/`PARTIAL_TA_ONLY`/`CONTAINER_DOWN`、发布真失败（退出码非 0 非 2）、或子进程退出码非 0 但状态文件未更新 → 置 `ATTENTION`；只有 `all` 跑完且两条线都 `OK`（非 `SKIPPED_UNCHANGED`）或手动 ack 才清除。
- **锁占用**：另一实例正在跑时本轮让位 → `overall: SKIPPED_LOCK`，不覆盖原提示。
- **看详情**：`cat ~/ws_daily/state/health.txt`
- **消除提示**：`~/ws_daily/ack_last_failure.sh`（内容追加进 `health.txt` 后删 `ATTENTION*`）

## 常用命令

```bash
~/ws_daily/daily_build.sh dev            # 只跑开发线
~/ws_daily/daily_build.sh stable         # 只跑稳定线
~/ws_daily/daily_build.sh all            # 两条线串行（cron 用的就是这个）
FORCE=1 ~/ws_daily/daily_build.sh stable # 强制重建（忽略一天一包与同 commit 跳过）
~/ws_daily/daily_build.sh --selftest     # 前置探测与纯逻辑自检（不构建）
~/ws_daily/daily_build.sh --selftest-all # all 包装路径自检（不触发发布、不覆盖生产 health.txt）
~/ws_daily/check_fn_order.sh ~/ws_daily/daily_build.sh
~/ws_daily/check_snapshots.py --all      # 核对本地产物 commit 是否等于 01:00 CST 快照
~/ws_daily/publish_release.sh --dry-run ~/ws_daily/out/latest-dev
```

可调环境变量：`TA_BRANCH`/`NP_BRANCH`、`TA_COMMIT`/`NP_COMMIT`、`STAMP`、`JOBS`（默认 64）、`KEEP_DAYS`/`KEEP_MIN`/`KEEP_PER_VARIANT`（14/3/1）、`FORCE`、`PUBLISH`（0 关闭发布）、`SYNC_AFTER_PUBLISH`（0 关闭发布后钩子）、`POST_PUBLISH_HOOK`、`USE_CONTAINER`（0 宿主机/1 容器）、`CONTAINER`、`LLVM_PREBUILT`、`LLVM_SEED`、`CANN_ROOT`/`CANN_ENV`/`CANN_BISHENG`。

## 发布（GitHub release）

**口径：一个日期一条 release**（tag = 日期，如 `20261218`），当天两条线各一个 wheel asset：

- **为什么合并**（2026-09-24 定）：GitHub 的 release 列表顺序无法直接通过发布时间字段稳定控制；合并成一条后页面每天一行，顺序天然固定（同时仍用合成 commit 把 `created_at` 设为构建时间以稳定跨天排序）。
- **增量更新**：release 已存在时先 `GET` 再按 `<!-- variant:xxx -->` 分节与顶部汇总表行同步合并更新，未涉及变体原样保留。
- **同名策略**：asset 已存在时对比 sha256 digest（无 digest 时比大小）与 `state == uploaded`；内容一致跳过，内容不同或上传残件则删旧重传。
- **URL 编码**：上传时对 asset 名做 URL 编码，防止 `+` 被转成空格或 `.`。
- **鉴权**：`$GH_TOKEN_FILE`（默认 `~/.config/ws_daily/gh_token`）或 `~/.local/bin/gh auth token`（通过临时 `0600` curl 配置文件与环境变量传递，不出现在命令行参数中）。没有凭据时返回退出码 2。

## 依赖环境与换机迁移清单

新机器部署 `ws_daily` 时按以下清单准备依赖：

1. **基础工具**：`git`、`bash`、`flock`、`python3`、`curl`、`ccache`（确保 `PATH` 中可用）。
2. **Python 环境**：Conda Python 3.11 环境（默认 `$HOME/miniconda3/envs/py311/bin`，可通过 `PY311` 覆盖）。
3. **预编译并打补丁的 LLVM**：按 `triton-ascend/cmake/llvm-hash.txt` 固定 commit 拉取 LLVM，应用 `third_party/ascend/patch/llvm_patch_<pin>.patch` 后使用 `clang/clang++`（带 `-DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF`）编译到 `$LLVM_PREBUILT`；确认同时包含 `Bufferization_ToMemrefOp` 与 `HiF8`（`daily_build.sh --selftest` 会自动校验）。
4. **CANN 工具链**：安装并维护软链（默认 `$HOME/Ascend/cann`，可通过 `CANN_ROOT` 指定），确保 `set_env.sh` 与 `tools/bisheng_compiler/bin` 可用。
5. **发布凭据**：配置 `~/.config/ws_daily/gh_token`（`umask 077`，仅授权目标仓 Contents 读写）或执行 `~/.local/bin/gh auth login`。
6. **定时任务（crontab）**：若构建机系统时区为 UTC，需写 UTC 时刻并显式注入 `TZ=Asia/Shanghai`（例如 `0 17 * * * TZ=Asia/Shanghai ...` 对应北京时间 01:00）。
7. **可选后置镜像同步钩子**：若需发布后推送至内部镜像，部署不入公开仓库的 `$WS_DAILY_ROOT/post_publish_hook.sh` 并预先完成目标机免密认证与 `known_hosts` 信任。

## 已知坑（都已在脚本里处理）

- **换 CANN 或源码 commit 变更后必须删 `CMakeCache.txt`**：通过 `.ws_daily_cann` 与 `.ws_daily_npuir_commit` 标记自动检测并清理，版本自检不匹配时还会自动重配重试一次。
- **旧 CANN（<9.3.0）编译设备调试模板可能缺少 `CCE_PRINT_CC`**：脚本兜底用 `ninja -k 0` 解析失败源文件、以相对路径记录并在 `EXIT` trap 保护下临时替换为空 TU 再还原。
- **构建目录不能随便搬家**：`CMakeCache.txt` / `build.ninja` 中包含绝对路径；若 `ccache` 位置变化，`fixup_stale_ccache` 会自动替换失效路径。
- **`set -uo pipefail` 下管道 `SIGPIPE`**：避免 `cmd | grep -q` 导致上游退出码 141 误判失败。
