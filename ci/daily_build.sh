#!/bin/bash
# =============================================================================
# daily_build.sh [dev|stable|all]      默认 dev
#   dev    = triton-ascend main-dev + AscendNPU-IR master   （开发线）
#   stable = triton-ascend main     + AscendNPU-IR stable   （稳定线）
#   all    = 先 dev 再 stable，串行（cron 用这个）
#
#   工作区：dev 沿用历史路径 ~/ws_daily/{src,build,payload,state}（保住热构建缓存）；stable 在 ~/ws_daily/stable/ 下
#   共用：~/ws_daily/out（产物 + INDEX.md + latest-<variant> 软链）、~/ws_daily/logs
#
#   流程：同步两个仓库到最新（工作树强制干净、子模块更新）→ 默认宿主机直接构建 AscendNPU-IR
#   （USE_CONTAINER=1 可切回容器模式；产出 bishengir-compile/opt + hivmc + 按优化级别模板库 .bc，当前 26 个）
#   → 经上游 TRITON_ASCEND_BISHENGIR_PATH 打进 TA wheel（二合一）
#   → 打包到 out/<日期>_ta<sha8>_npuir<sha8>_<variant>/ → 发布到 GitHub release → 可选触发 POST_PUBLISH_HOOK
#
#   发布口径（2026-09-24 起）：**一个日期一条 release**（tag = 日期，如 20260924），两条线各一个
#   wheel asset —— GitHub 的 release 列表顺序不可设置，合并后页面每天一行、顺序天然固定。
#   `all` 模式下两条线都构建完才发布（子进程用 PUBLISH_DEFER=1 跳过各自发布）；
#   单跑 dev/stable 时构建完立即发布，会并入当天那条 release（说明按变体分节合并）。
#   同日一天一包保护：当天已成功构建过则跳过（FORCE=1 强制重建）。
#
#   手动跑：~/ws_daily/daily_build.sh stable        （或 dev / all / --selftest / --selftest-all）
#   日志：  ~/ws_daily/logs/daily_<variant>_<日期>.log（发布日志 logs/publish_<日期>.log）
#   开关： JOBS=64 FORCE=1 PUBLISH=0 KEEP_DAYS=14 KEEP_MIN=3 KEEP_PER_VARIANT=1 POST_PUBLISH_HOOK=...
#   补跑特定 commit：STAMP=20261022 TA_COMMIT=<sha> NP_COMMIT=<sha> FORCE=1 PUBLISH=0 ./daily_build.sh dev
#     （STAMP 决定版本号与产物目录日期；两个 *_COMMIT 不设时行为不变，仍跟分支 tip）
# =============================================================================
set -uo pipefail

W=${WS_DAILY_ROOT:-$HOME/ws_daily}
VARIANT=${1:-${VARIANT:-dev}}

# ---------------------------------------------------------------- 失败看板
# 目的：构建出问题时，**登录构建机就能立刻看到**（.bashrc 调 check_failure.sh 读状态）。
#   state/health.txt   人读的最近一次状态（总体 + 各变体 + 日志路径）
#   state/ATTENTION    存在 = 有待确认的问题；登录提示由它触发，ack_last_failure.sh 消除
# 规则：FAIL / PARTIAL_TA_ONLY / CONTAINER_DOWN / 发布真失败 → 置 ATTENTION；
#       只有「all 跑完且两条线都是 OK（不是 SKIPPED_UNCHANGED）」或手动 ack 才清除。
mark_health() {   # $1=overall(OK|PARTIAL|FAIL|SKIPPED)  $2=detail  $3=clear(bool: 仅 all 且无跳过时为 1)
  local overall=$1 detail=$2 clear=${3:-0} ts hs_dir hstate
  ts=$(date '+%F %T')
  hs_dir=${HEALTH_STATE_DIR:-$W/state}
  mkdir -p "$hs_dir"
  hstate=$hs_dir/health.txt
  {
    echo "updated: $ts"
    echo "overall: $overall"
    echo "detail: $detail"
    echo "run: variant=$VARIANT clear=$clear"
    echo "log: ${LOG:-（all 模式看各变体日志与 logs/publish_*.log）}"
    echo "--- 各变体最近一次 ---"
    for pair in "dev:$W/state/last_run.txt" "stable:$W/stable/state/last_run.txt"; do
      pn=${pair%%:*}; pr=${pair#*:}
      [ -f "$pr" ] && printf '%-8s %s\n' "$pn" "$(tail -1 "$pr")"
    done
  } > "$hstate"
  case "$overall" in
    FAIL|PARTIAL|CONTAINER_DOWN) printf '%s  overall=%s  %s\n' "$ts" "$overall" "$detail" > "$hs_dir/ATTENTION" ;;
    *) [ "$clear" = 1 ] && rm -f "$hs_dir/ATTENTION" ;;
  esac
  return 0
}

# all：串行跑两个变体（互不干扰，各自加锁）；两条线都建完后**一次性**发布成同一条 release
if [ "$VARIANT" = "all" ]; then
  rc=0
  STAMP=${STAMP:-$(date +%Y%m%d)}
  export STAMP
  START_TS=$(date +%s)     # 用于判断某变体"本次是否真的跑过"（状态文件是否在本次之后被写过）
  PUBLISH_DEFER=1          # 子进程只构建不发布，否则会变成两条 release（旧口径）
  export PUBLISH_DEFER
  if [ "${SELFTEST_CHILD:-0}" = "1" ]; then
    HEALTH_STATE_DIR=$(mktemp -d)
    export HEALTH_STATE_DIR
    trap 'rm -rf "$HEALTH_STATE_DIR"' EXIT
  fi
  for v in dev stable; do
    echo "[$(date '+%F %T')] ========== 变体 $v =========="
    # stderr 追加进该变体自己的日志：bash 自身的报错（语法外的运行时错误、unbound variable 等）
    # 不走 log()，cron 又会把 stderr 丢进 /dev/null —— 2026-10-05 的崩溃就是这样无声无息的
    _errlog="${LOGDIR:-$W/logs}/daily_${v}_${STAMP}.log"
    [ "${SELFTEST_CHILD:-0}" = "1" ] && _errlog="${LOGDIR:-$W/logs}/daily_selftest_${STAMP}.log"
    "$0" "$v" 2>>"$_errlog"
    vrc=$?
    [ "$vrc" -ne 0 ] && rc=1
    echo "[$(date '+%F %T')] ========== 变体 $v 结束（rc=$vrc） =========="
  done

  # ---- 发布：一个日期一条 release，把当天两条线的 wheel 一起发上去 ----
  PUB_RC=0                     # 0=成功/未启用；2=无凭据（预期，不算问题）；其它=真失败
  PDIRS=()
  if [ "${SELFTEST_CHILD:-0}" = "1" ]; then
    echo "[$(date '+%F %T')] [selftest-all] 跳过真实发布与 post-publish 钩子"
  elif [ "${PUBLISH:-1}" = "1" ] && [ -x "$W/publish_release.sh" ]; then
    for st in "$W/state/last_run.txt" "$W/stable/state/last_run.txt"; do
      [ -f "$st" ] || continue
      line=$(tail -1 "$st")
      stat=$(printf '%s' "$line" | sed -n 's/.* status=\([^ ]*\).*/\1/p')
      case "$stat" in
        OK|PARTIAL_TA_ONLY) ;;                 # 本次真的产出了新东西
        *) continue ;;                         # SKIPPED_UNCHANGED / FAIL：别把上一版当本次产物重复发布
      esac
      d=$(printf '%s' "$line" | sed -n 's/.* out=\([^ ]*\).*/\1/p')
      # 只发「本次运行当天」的产物目录：本轮失败时状态文件里仍是上一版的 out=，
      # 不加这道过滤就会把昨天的包当成今天的重新发布一遍（2026-10-06 实测踩到）
      case "$(basename "${d:-none}")" in
        "${STAMP}"*) ;;
        *) echo "[$(date '+%F %T')] 跳过非本日产物目录：${d:-无}（仅重发当天）"; continue ;;
      esac
      if [ -n "$d" ] && [ -d "$d" ] && ls "$d"/*.whl >/dev/null 2>&1; then PDIRS+=("$d"); fi
    done
    if [ ${#PDIRS[@]} -gt 0 ]; then
      PLOG=$W/logs/publish_${STAMP}.log
      echo "[$(date '+%F %T')] ========== 发布 release（${#PDIRS[@]} 条线：$(basename -a "${PDIRS[@]}" | tr '\n' ' ')） =========="
      if "$W/publish_release.sh" "${PDIRS[@]}" >"$PLOG" 2>&1; then
        PUB_RC=0
        echo "[$(date '+%F %T')] ========== 发布完成（日志 $PLOG） =========="
      else
        pv=$?
        PUB_RC=$pv
        echo "[$(date '+%F %T')] ========== 发布退出码=$pv（未配凭据=2 属预期；细节见 $PLOG） =========="
      fi
      grep -E "^publish:" "$PLOG" 2>/dev/null | tail -6
    else
      echo "[$(date '+%F %T')] ========== 没有可发布的产物，跳过发布 =========="
    fi
  fi
  # ---- 失败看板：汇总两条线 + 发布结果 → state/health.txt + state/ATTENTION（登录即可见）----
  OV=OK; DET=""; NSKIP=0; NRAN=0; NOCLEAR=0
  for pair in "dev:$W/state/last_run.txt" "stable:$W/stable/state/last_run.txt"; do
    n=${pair%%:*}; st=${pair#*:}
    if [ ! -f "$st" ]; then OV=FAIL; DET="$DET $n=无记录"; NOCLEAR=1; continue; fi
    # 状态文件不是本次写的 → 该变体本轮没跑（典型：另一实例持锁，本轮让位）→ 不算成功、也不清提示
    if [ "$(stat -c %Y "$st" 2>/dev/null || echo 0)" -lt $((START_TS-2)) ]; then
      DET="$DET $n=本次未运行(锁占用?)"; NOCLEAR=1; continue
    fi
    NRAN=$((NRAN+1))
    s=$(printf '%s' "$(tail -1 "$st")" | sed -n 's/.* status=\([^ ]*\).*/\1/p')
    case "$s" in
      OK) ;;
      SKIPPED_UNCHANGED) NSKIP=$((NSKIP+1)) ;;
      PARTIAL_TA_ONLY) [ "$OV" = FAIL ] || OV=PARTIAL; DET="$DET $n=PARTIAL_TA_ONLY" ;;
      *) OV=FAIL; DET="$DET $n=${s:-未知}" ;;
    esac
  done
  case "$PUB_RC" in
    0|2) ;;                                   # 2 = 未配凭据，属预期
    *) OV=FAIL; DET="$DET 发布失败(rc=$PUB_RC)" ;;
  esac
  # 子变体退出码非 0 但状态文件没反映（例如被 kill / 崩溃 / 脚本报错，来不及写 last_run.txt）→ 也算失败
  if [ "$rc" -ne 0 ] && [ "$OV" = OK ]; then OV=FAIL; DET="$DET 子变体退出码=$rc（状态文件没更新，疑似崩溃/脚本错误）"; fi
  # 一条都没真跑：只有子进程全部 rc=0（典型：另一实例持锁，本轮让位）才是 SKIPPED_LOCK；
  # rc≠0 说明是崩溃/脚本错误 → 保持 FAIL 并置 ATTENTION。
  # ⚠️ 2026-10-05/06 两天就是因为这里被无条件覆盖成 SKIPPED_LOCK，失败被静默了（登录提示没亮）。
  if [ "$NRAN" -eq 0 ]; then
    if [ "$rc" -eq 0 ]; then OV=SKIPPED_LOCK; else OV=FAIL; DET="$DET（两条线都没写状态且子进程 rc=$rc）"; fi
  fi
  [ -n "$DET" ] || DET="两条线都正常"
  CLEAR=0
  [ "$OV" = OK ] && [ "$NSKIP" -eq 0 ] && [ "$NOCLEAR" -eq 0 ] && CLEAR=1   # 都真跑成功才清提示
  mark_health "$OV" "$DET" "$CLEAR"
  if [ "${SELFTEST_CHILD:-0}" != "1" ] && [ ${#PDIRS[@]} -gt 0 ]; then
    if [ -x "$W/check_snapshots.py" ]; then
      echo "[$(date '+%F %T')] ========== commit 快照核对（非阻断） =========="
      WS_DAILY_ROOT="$W" python3 "$W/check_snapshots.py" --date "$STAMP" || true
    fi
    # 在 health.txt 更新完毕后再触发 post-publish 钩子（如内部镜像同步），避免同步脚本误判构建尚未结束
    POST_PUBLISH_HOOK=${POST_PUBLISH_HOOK:-$W/post_publish_hook.sh}
    if [ "$PUB_RC" = "0" ] && [ "${SYNC_AFTER_PUBLISH:-1}" = "1" ] && [ -x "$POST_PUBLISH_HOOK" ]; then
      echo "[$(date '+%F %T')] ========== 发布后触发 post-publish 钩子 =========="
      WS_DAILY_ROOT="$W" POST_PUBLISH_STAMP="$STAMP" "$POST_PUBLISH_HOOK"
      src=$?
      if [ "$src" = "0" ]; then
        echo "[$(date '+%F %T')] ========== post-publish 钩子完成 =========="
      else
        echo "[$(date '+%F %T')] ========== post-publish 钩子退出码 $src（非致命，定时任务会继续兜底） =========="
      fi
    fi
  fi
  case "$OV" in
    OK)
      echo "[$(date '+%F %T')] ========== 失败看板 overall=OK（$DET）$([ $CLEAR = 1 ] && echo '，已清除登录提示') =========="
      exit $rc ;;
    SKIPPED_LOCK)
      echo "[$(date '+%F %T')] ========== 失败看板 overall=SKIPPED_LOCK（$DET）→ 本轮让位给另一实例，登录提示不变 =========="
      exit 0 ;;
    *)
      echo "[$(date '+%F %T')] ========== 失败看板 overall=$OV（$DET）→ 登录时会看到提示（消除：$W/ack_last_failure.sh） =========="
      exit 1 ;;
  esac
fi

case "$VARIANT" in
  dev)    ROOT=$W;        DEF_TA=main-dev; DEF_NP=master ;;   # dev 工作区沿用历史路径（~/ws_daily/{src,build,payload,state}），保留热构建缓存
  stable) ROOT=$W/stable; DEF_TA=main;     DEF_NP=stable ;;
  --selftest)     ROOT=$W; DEF_TA=main-dev; DEF_NP=master ;;  # 前置段自检（见下方 selftest 分支），不构建
  --selftest-all) ROOT=$W; DEF_TA=main-dev; DEF_NP=master ;;  # 包装路径自检：跑完整 all 包装，子进程只跑前置段
  *) echo "未知变体 '$VARIANT'（可选 dev / stable / all / --selftest / --selftest-all）"; exit 2 ;;
esac
TA_BRANCH=${TA_BRANCH:-$DEF_TA}
NP_BRANCH=${NP_BRANCH:-$DEF_NP}
TA_REPO=$ROOT/src/triton-ascend
NP_REPO=$ROOT/src/AscendNPU-IR
NP_BUILD=$ROOT/build/npuir
PAYLOAD=$ROOT/payload
STATE=$ROOT/state
OUT=$W/out
LOGDIR=$W/logs

USE_CONTAINER=${USE_CONTAINER:-0}   # 2026-11-06 起默认在宿主机直接构建（USE_CONTAINER=1 可切回容器模式）
CONTAINER=${CONTAINER:-ubuntu20}
CONTAINER_USER=${CONTAINER_USER:-$(id -un)}   # 容器内以当前用户执行
JOBS=${JOBS:-64}
KEEP_DAYS=${KEEP_DAYS:-14}
KEEP_MIN=${KEEP_MIN:-3}
KEEP_PER_VARIANT=${KEEP_PER_VARIANT:-1}
# LLVM 选择：优先用 pin + third_party/ascend/patch/llvm_patch_<pin>.patch 重建的那套
# （GitHub 官方 CI 就是这个口径：补丁会补回 Bufferization_ToMemrefOp 与 HiF8，并把 ToTensorOp 的 printer
#  改成 bishengir 能吃的短形式 `: memref<...>`；缺这两点时 dev 编不过 / kernel 在 bishengir 解析失败）。
# 没有重建版就退回旧的未打补丁版（仍能用，但会有上述兼容问题，check_llvm 会告警）。
if [ -z "${LLVM_PREBUILT:-}" ]; then
  for _cand in "$HOME/workspace/llvm-f6ded0b-ascend" "$HOME/workspace/llvm"; do
    [ -x "$_cand/bin/llvm-config" ] && { LLVM_PREBUILT=$_cand; break; }
  done
fi
LLVM_PREBUILT=${LLVM_PREBUILT:-$HOME/workspace/llvm}
# 【2026-11-17 已移除】stable 线原先钉旧 CANN 的逻辑已删除：stable 合并适配后，两条线统一用 ~/Ascend/cann。
# 若将来 stable 又出现老枚举依赖，再按需加回。
CANN_ROOT=${CANN_ROOT:-$(readlink -f "$HOME/Ascend/cann")}   # 安装器维护的 CANN 软链（如 ~/Ascend/cann）
CANN_ENV=${CANN_ENV:-$CANN_ROOT/set_env.sh}
CANN_BISHENG=${CANN_BISHENG:-$CANN_ROOT/tools/bisheng_compiler/bin}
LLVM_SEED=${LLVM_SEED:-$HOME/workspace/AscendNPU-IR/third-party/llvm-project}
PY311=${PY311:-$HOME/miniconda3/envs/py311/bin}

STAMP=${STAMP:-$(date +%Y%m%d)}   # 可用环境变量覆盖：演练/补跑时用 STAMP=20260924test，避免踩当天已发布的产物目录
LOG=$LOGDIR/daily_${VARIANT}_$STAMP.log
OUTDIR=""
mkdir -p "$LOGDIR" "$OUT" "$STATE" "$ROOT/src" "$ROOT/build"

# 单实例锁（按变体；all 模式下两个变体各自加锁、串行执行；自检模式不构建，跳过构建锁）
if [ "$VARIANT" != "--selftest" ] && [ "$VARIANT" != "--selftest-all" ] && [ "${SELFTEST_CHILD:-0}" != "1" ]; then
  exec 9>"$STATE/lock"
  flock -n 9 || { echo "[$(date '+%F %T')] [$VARIANT] 已有实例在运行，本轮跳过"; exit 0; }
fi

log() { echo "[$(date '+%F %T')] [$VARIANT] $*" | tee -a "$LOG"; }
in_container() {
  if [ "${USE_CONTAINER:-0}" = "1" ]; then
    docker exec -u "$CONTAINER_USER" "$CONTAINER" nice -n 10 bash -lc "$1"
  else
    nice -n 10 bash -lc "$1"      # 宿主机模式（默认）
  fi
}

# 容器兜底：容器重启策略可能是 no，机器重启后不一定在跑
ensure_container() {
  if [ "${USE_CONTAINER:-0}" != "1" ]; then
    log "宿主机模式（USE_CONTAINER=0）：跳过容器检查"
    return 0
  fi
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -x "$CONTAINER" >/dev/null; then
    log "容器 $CONTAINER 未运行 → 尝试 docker start"
    docker start "$CONTAINER" >>"$LOG" 2>&1 || log "⚠️ docker start 失败（重启后若用户会话未建立，挂载点可能缺失）"
    for _ in $(seq 1 12); do
      docker exec -u "$CONTAINER_USER" "$CONTAINER" true >>"$LOG" 2>&1 && break
      sleep 5
    done
  fi
  if docker exec -u "$CONTAINER_USER" "$CONTAINER" true >>"$LOG" 2>&1; then
    log "容器 $CONTAINER 可用 ✅"
  else
    log "❌ 容器 $CONTAINER 不可用，终止（手动 docker start $CONTAINER 后重跑）"
    echo "$(date '+%F %T') variant=$VARIANT status=CONTAINER_DOWN log=$LOG" > "$STATE/last_run.txt"
    mark_health CONTAINER_DOWN "容器 $CONTAINER 起不来（docker start 后重试仍不可用）" 0
    exit 1
  fi
}

# ---- 探测实际构建环境 OS / glibc ----
BUILD_ENV_STR=""
detect_build_env() {
  local info os glibc
  info=$(in_container '
    os=$(. /etc/os-release 2>/dev/null && printf "%s" "${PRETTY_NAME:-unknown}")
    glibc=$(ldd --version 2>&1 | head -n1 | grep -oE "[0-9]+\.[0-9]+" | tail -n1 || printf "?")
    printf "%s|%s" "$os" "$glibc"
  ' 2>/dev/null || echo "unknown|?")
  os=${info%%|*}
  glibc=${info#*|}
  [ -n "$os" ] || os="unknown"
  [ -n "$glibc" ] || glibc="?"
  if [ "${USE_CONTAINER:-0}" = "1" ]; then
    BUILD_ENV_STR="container:$CONTAINER ($os / glibc $glibc)"
  else
    BUILD_ENV_STR="host ($os / glibc $glibc)"
  fi
}

# ---- 网络/代理策略（2026-09-30 事故）------------------------------------------------
# 背景：若 ~/.gitconfig 里配置了不可达的 http(s).proxy，git 会在 0 ms 内全部失败
#       （"Couldn't connect to server"）→ 整晚不出包。
# 规则：探测配置里的代理是否真的可连（≤3 s）：可连就照旧走它（通常更快），
#       连不上就临时禁用代理直连（实测直连可用），并把实际模式写进日志/BUILD_INFO。
GIT_NET_MODE="未探测"
PROXY_OPTS=()
probe_git_proxy() {
  local p h port
  p=$(git config --get https.proxy 2>/dev/null || true)
  [ -n "$p" ] || p=$(git config --get http.proxy 2>/dev/null || true)
  if [ -z "$p" ]; then PROXY_OPTS=(); GIT_NET_MODE="无代理（直连）"; return 0; fi
  h=${p#*://}; h=${h%%/*}; port=${h##*:}; h=${h%%:*}
  if [ "$port" = "$h" ]; then
    case "$p" in https://*) port=443 ;; *) port=80 ;; esac
  fi
  if timeout 3 bash -c "exec 3<>/dev/tcp/$h/$port" 2>/dev/null; then
    PROXY_OPTS=(); GIT_NET_MODE="代理可用（$p）"
  else
    PROXY_OPTS=(-c http.proxy= -c https.proxy=); GIT_NET_MODE="代理 $p 不可达 → 走直连"
  fi
}

# 带兜底的 git 调用：先按探测结论，失败再换另一种模式（每种最多 2 次）
gitnet() {
  local i
  # 单次尝试最多卡 30 秒（github 直连常见"连上但不回包"，实测能空转 130+ 秒）
  local T=(-c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30)
  for i in 1 2; do
    if [ ${#PROXY_OPTS[@]} -eq 0 ]; then
      git "${T[@]}" "${PROXY_OPTS[@]}" "$@" && return 0
      git "${T[@]}" -c http.proxy= -c https.proxy= "$@" && { GIT_NET_MODE="$GIT_NET_MODE（直连兜底成功）"; return 0; }
    else
      git "${T[@]}" "${PROXY_OPTS[@]}" "$@" && return 0
      git "${T[@]}" "$@" && { GIT_NET_MODE="$GIT_NET_MODE（代理兜底成功）"; return 0; }
    fi
    [ $i -lt 2 ] && sleep 5
  done
  return 1
}

# ---- LLVM 前置检查 ----
# 官方口径（2026-10-23 查清）：TA 的 C++ 用「pin 的 LLVM + third_party/ascend/patch/llvm_patch_<pin>.patch」，
# 补丁会往 MLIR 里补回 Bufferization_ToMemrefOp 与 HiF8 等定义；缺补丁时上游只要用到就编不过
# （表现：dev 失败、stable 正常、日志里 "no member named 'ToMemrefOp'" 或 "Variable not defined: 'HiF8'"）
check_llvm() {
  local bc="$LLVM_PREBUILT/include/mlir/Dialect/Bufferization/IR/BufferizationOps.td"
  local tc="$LLVM_PREBUILT/include/mlir/IR/CommonTypeConstraints.td"
  local ver has_tomemref=0 has_hif8=0
  ver=$("$LLVM_PREBUILT/bin/llvm-config" --version 2>/dev/null || echo "?")
  if [ -f "$bc" ] && grep -q "def Bufferization_ToMemrefOp" "$bc"; then has_tomemref=1; fi
  if [ -f "$tc" ] && grep -q "def HiF8" "$tc"; then has_hif8=1; fi
  if [ "$has_tomemref" -eq 1 ] && [ "$has_hif8" -eq 1 ]; then
    log "LLVM: $LLVM_PREBUILT ($ver) 含 Ascend 补丁 ✓（ToMemrefOp + HiF8 可用）"
  else
    local miss=""
    [ "$has_tomemref" -eq 1 ] || miss="$miss Bufferization_ToMemrefOp"
    [ "$has_hif8" -eq 1 ] || miss="$miss HiF8"
    log "⚠️ LLVM: $LLVM_PREBUILT ($ver) 补丁不完整 ✗（缺:${miss}）"
    log "   → 上游代码若依赖缺失定义会编不过；官方口径是 pin + third_party/ascend/patch/llvm_patch_<pin>.patch"
  fi
}

# ---- ccache 路径自愈 ----
# Triton / NPUIR 的 CMake 会把 `which ccache` 的**绝对路径**写进 CMakeCache.txt 和 build.ninja；
# 之后 ccache 一挪位置（2026-11-09 从 ~/bin 挪到 ~/.local/bin），cmake --build 就直接 exit 127（找不到工具）。
# 构建前扫一遍已知 build 目录，把**已失效**的 ccache 路径替换成当前可用的那个。
fixup_stale_ccache() {
  local cc cur f fixed=0
  cc=$(command -v ccache 2>/dev/null || true)
  if [ -z "$cc" ]; then
    for c in "$HOME/.local/bin/ccache" "$HOME/bin/ccache"; do
      [ -x "$c" ] && { cc=$c; break; }
    done
  fi
  [ -n "$cc" ] || { log "[ccache] ⚠️ 找不到 ccache，跳过自愈"; return 0; }
  for f in "$TA_REPO"/build/cmake.*/CMakeCache.txt "$TA_REPO"/build/cmake.*/build.ninja \
           "$NP_BUILD"/CMakeCache.txt "$NP_BUILD"/build.ninja; do
    [ -f "$f" ] || continue
    for cur in $(grep -ohE "/[^ \"=:;']*/ccache" "$f" 2>/dev/null | sort -u); do
      [ -x "$cur" ] && continue
      sed -i "s|$cur|$cc|g" "$f" 2>/dev/null && {
        log "[ccache] 修正失效路径：$cur → $cc（${f#$ROOT/}）"
        fixed=1
      }
    done
  done
  [ "$fixed" = 1 ] || log "[ccache] 路径自检通过（$cc）"
}

# ---- 本地兼容修补：LLVM 未打 Ascend 补丁时，把 third_party/ascend 里的旧 bufferization API 名改回新名 ----
# 背景（2026-10-23 查清）：官方 LLVM = pin + third_party/ascend/patch/llvm_patch_<pin>.patch（补回 ToMemrefOp）；
# 若 LLVM 未打补丁（只有 ToBufferOp），上游改回旧 API 名后会编不过。
# 该修补等价于用回之前的代码；LLVM 换成官方补丁版后这里自动不生效。
fixup_bufferization_api() {
  local root="$ROOT/src/triton-ascend" files
  # 只改 TA 仓**已跟踪**的源码（用 git grep，避免把 build/ 下的副本算进来）；
  # 并**排除子模块** AscendNPU-IR（NPUIR 用它自己的 LLVM 编，不能动）
  files=$(git -C "$root" grep -l "bufferization::ToMemrefOp" -- '*.cc' '*.cpp' '*.h' '*.hpp' \
            ':!third_party/ascend/AscendNPU-IR' 2>/dev/null || true)
  [ -z "$files" ] && return 0
  if grep -q "def Bufferization_ToMemrefOp" "$LLVM_PREBUILT/include/mlir/Dialect/Bufferization/IR/BufferizationOps.td" 2>/dev/null; then
    return 0      # LLVM 有官方补丁 → 源码不需要改
  fi
  log "⚠️ 本地兼容修补：把 $(printf '%s\n' "$files" | wc -l) 个文件里的 bufferization::ToMemrefOp → ToBufferOp"
  log "   （原因：本机 LLVM 未打 third_party/ascend/patch/llvm_patch_<pin>.patch；等价于上游 #2707 之前的代码）"
  printf '%s\n' "$files" | sed "s|^|$root/|" | xargs -r sed -i 's/bufferization::ToMemrefOp/bufferization::ToBufferOp/g'
  # ⚠️ 关键补充：构建期 third_party/ascend/build/setup_patch.py 会 checkout 一批文件再 apply
  # third_party/ascend/patch/triton-ascend-3.6.0.patch —— 那个 patch 里有一处把 buffer_ir.cc 的
  # ToBufferOp 改回 ToMemrefOp，所以只改工作区文件会被覆盖；这里连 patch 文件一起改（增删行数不变，仍可 apply）。
  local pfiles pf
  pfiles=$(grep -rl "bufferization::ToMemrefOp" "$root/third_party/ascend/patch" --include=*.patch 2>/dev/null || true)
  if [ -n "$pfiles" ]; then
    log "⚠️ 同步修补 patch 文件（共 $(printf '%s\n' "$pfiles" | wc -l) 个；否则构建期会被重新覆盖）"
    printf '%s\n' "$pfiles" | xargs -r sed -i 's/bufferization::ToMemrefOp/bufferization::ToBufferOp/g'
  fi
}

# ---- 版本后缀计算（供 TA wheel 与 selftest 复用）----
# 参数：$1=version.txt 内容  $2=YYYYMMDD  $3=variant(dev|stable)
compute_version_suffix() {
  local base verdate=$2 var=${3:-}
  base=$(printf '%s' "$1" | tr -d '[:space:]')
  case "$base" in
    *dev*)  printf '%s' "$verdate" ;;
    *post*) if [ "$var" = "dev" ]; then printf '%s.dev' "$verdate"; else printf '%s' "$verdate"; fi ;;
    *)      printf '.post%s' "$verdate" ;;
  esac
}

# ---- NPUIR 源码顶替兜底还原（EXIT trap 安全网）----
STUBBED_ABS_PATHS=()
restore_stubbed_srcs() {
  local s
  for s in "${STUBBED_ABS_PATHS[@]-}"; do
    [ -n "$s" ] && [ -f "$s.ws_daily_bak" ] && mv -f "$s.ws_daily_bak" "$s"
  done
}

# ---- wheel 内 bishengir 工具链打包完整性校验 ----
validate_wheel_bundle() {
  python3 - "$1" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    names = set(z.namelist())
req = [
    "triton/backends/ascend/bishengir/bin/bishengir-compile",
    "triton/backends/ascend/bishengir/bin/bishengir-opt",
    "triton/backends/ascend/bishengir/bin/hivmc",
]
missing = [r for r in req if r not in names]
bcs = [n for n in names if n.startswith("triton/backends/ascend/bishengir/lib/") and n.endswith(".bc")]
if missing or not bcs:
    print(f"missing={missing} bc_count={len(bcs)}")
    sys.exit(1)
bundled = [n for n in names if "bishengir/" in n]
print(f"{len(bundled)} 项")
PY
}

# ---- 清理过期产物（按变体/全局保留最新 KEEP_MIN 份 + 保护 latest-* 软链）----
prune_bucket() {
  local keep_days=$1 keep_min=$2 latest_dev=$3 latest_stable=$4
  shift 4
  local idx=0 dir
  for dir in "$@"; do
    idx=$((idx + 1))
    [ "$idx" -le "$keep_min" ] && continue
    [ -n "$latest_dev" ] && [ "$dir" = "$latest_dev" ] && continue
    [ -n "$latest_stable" ] && [ "$dir" = "$latest_stable" ] && continue
    if [ -n "$(find "$dir" -maxdepth 0 -mtime +"$keep_days" 2>/dev/null)" ]; then
      log "[清理] 删除过期产物目录：$(basename "$dir")"
      rm -rf "$dir"
    fi
  done
  return 0
}

prune_old_outputs() {
  local keep_days=${KEEP_DAYS:-14} keep_min=${KEEP_MIN:-3} per_var=${KEEP_PER_VARIANT:-1}
  local latest_dev latest_stable d
  latest_dev=$(readlink -f "$OUT/latest-dev" 2>/dev/null || true)
  latest_stable=$(readlink -f "$OUT/latest-stable" 2>/dev/null || true)
  local -a dev_dirs=() stable_dirs=() other_dirs=() all_dirs=()
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    if [ "$per_var" = "1" ]; then
      case "$(basename "$d")" in
        *_dev|*_dev_npuirFAILED)       dev_dirs+=("$d") ;;
        *_stable|*_stable_npuirFAILED) stable_dirs+=("$d") ;;
        *)                             other_dirs+=("$d") ;;
      esac
    else
      all_dirs+=("$d")
    fi
  done < <(find "$OUT" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | awk -F/ '{print $NF "\t" $0}' | sort -r | cut -f2-)

  if [ "$per_var" = "1" ]; then
    if [ ${#dev_dirs[@]} -gt 0 ]; then prune_bucket "$keep_days" "$keep_min" "$latest_dev" "$latest_stable" "${dev_dirs[@]}"; fi
    if [ ${#stable_dirs[@]} -gt 0 ]; then prune_bucket "$keep_days" "$keep_min" "$latest_dev" "$latest_stable" "${stable_dirs[@]}"; fi
    if [ ${#other_dirs[@]} -gt 0 ]; then prune_bucket "$keep_days" "$keep_min" "$latest_dev" "$latest_stable" "${other_dirs[@]}"; fi
  else
    if [ ${#all_dirs[@]} -gt 0 ]; then prune_bucket "$keep_days" "$keep_min" "$latest_dev" "$latest_stable" "${all_dirs[@]}"; fi
  fi
  return 0
}

# ---- 前置段自检（--selftest）：只跑「前置探测 + 关键纯逻辑单测」就退出，不构建 ----
# 起因（2026-10-05/06 两次整晚静默失败）：probe_git_proxy 的定义被放在调用点之后，
# 调用时 command not found、紧接着 $GIT_NET_MODE 未绑定 → set -u 直接终止（rc=1），
# 而 bash -n 查不出来、"source helper 单独测"也查不出来（没走真实脚本路径）。
# 以后改完脚本，除了 bash -n，必须再跑一次：daily_build.sh --selftest
if [ "$VARIANT" = "--selftest" ] || [ "${SELFTEST_CHILD:-0}" = "1" ]; then
  _was_child=${SELFTEST_CHILD:-0}
  VARIANT=selftest
  LOG=$LOGDIR/daily_selftest_$STAMP.log
  log "=== 前置段自检（环境 + 网络探测 + LLVM + ccache + 版本后缀，不构建）==="
  ensure_container
  probe_git_proxy
  check_llvm
  detect_build_env
  fixup_stale_ccache
  log "构建环境：$BUILD_ENV_STR"
  log "源码获取网络模式：$GIT_NET_MODE"
  # 版本后缀 4 组边界自测
  [ "$(compute_version_suffix "3.6.0-dev" "20261218" "dev")" = "20261218" ] || { log "❌ compute_version_suffix dev-dash 失败"; exit 1; }
  [ "$(compute_version_suffix "3.6.0.post" "20261218" "dev")" = "20261218.dev" ] || { log "❌ compute_version_suffix dev-post 失败"; exit 1; }
  [ "$(compute_version_suffix "3.6.0.post" "20261218" "stable")" = "20261218" ] || { log "❌ compute_version_suffix stable-post 失败"; exit 1; }
  [ "$(compute_version_suffix "3.6.0" "20261218" "stable")" = ".post20261218" ] || { log "❌ compute_version_suffix stable-plain 失败"; exit 1; }
  log "compute_version_suffix 4 组用例全部通过 ✓"
  log "✅ 前置段自检通过（无未定义变量/未定义函数）"
  [ "$_was_child" = "1" ] && { echo "[selftest] 前置段 OK（SELFTEST_CHILD，跳过构建）"; exit 0; }
  echo "✅ 自检通过：GIT_NET_MODE=$GIT_NET_MODE  BUILD_ENV=$BUILD_ENV_STR"
  exit 0
fi

# ---- 包装路径自检（--selftest-all）：跑完整的 all 包装（子进程只跑前置段），用于验证
#      看板/发布/rc 汇总这些"只在 all 分支里执行"的代码 —— 2026-10-06 的第二个 bug 就出在这里 ----
if [ "$VARIANT" = "--selftest-all" ]; then
  export SELFTEST_CHILD=1
  exec "$0" all
fi

FETCH_DEGRADED=""      # fetch 降级用本地引用的仓库名（记进日志与 BUILD_INFO）
: > "$STATE/stubbed_srcs.txt"

NPUIR_OK=1
TA_OK=1
log "==================== ws_daily 开始（$VARIANT） ===================="
log "TA=$TA_BRANCH  NPUIR=$NP_BRANCH  执行=$([ "${USE_CONTAINER:-0}" = "1" ] && echo "容器:$CONTAINER" || echo "宿主机")  -j $JOBS  保留 ${KEEP_DAYS}天/最少${KEEP_MIN}份/per_var=${KEEP_PER_VARIANT}"
log "CANN=$CANN_ROOT  工作区=$ROOT"
ensure_container
detect_build_env
log "构建环境：$BUILD_ENV_STR"
probe_git_proxy
log "源码获取网络模式：$GIT_NET_MODE"
check_llvm
fixup_stale_ccache

# ---------------------------------------------------------------- 1. 同步仓库
# 首次运行（克隆）：dev 变体通常已有；stable 变体第一次会自动克隆
bootstrap_repo() {  # bootstrap_repo <repo> <url> <branch> <name>
  local repo=$1 url=$2 br=$3 name=$4
  [ -d "$repo/.git" ] && return 0
  log "[$name] 首次：克隆 $url ($br)"
  for i in 1 2; do
    rm -rf "$repo"
    gitnet clone --branch "$br" --single-branch "$url" "$repo" >>"$LOG" 2>&1 && return 0
    log "[$name] 克隆失败（第 $i 次，网络模式：$GIT_NET_MODE）"
  done
  log "[$name] ❌ 克隆失败（网络模式：$GIT_NET_MODE）"; return 1
}

sync_repo() {
  local repo=$1 br=$2 name=$3 pin=${4:-} ok=0
  log "[$name] fetch origin/$br（网络模式：$GIT_NET_MODE）"
  if gitnet -C "$repo" fetch --prune origin "$br" >>"$LOG" 2>&1; then ok=1; fi
  if [ $ok -ne 1 ] && [ -n "$pin" ] && git -C "$repo" cat-file -e "${pin}^{commit}" 2>/dev/null; then
    # 补跑模式：指定 commit 本地已有 → 网络抖动不阻断（fetch 只是顺带更新分支引用）
    log "[$name] ⚠️ fetch 失败，但指定 commit ${pin:0:8} 本地已存在 → 继续"
    ok=1
  fi
  if [ $ok -ne 1 ] && git -C "$repo" rev-parse -q --verify "refs/remotes/origin/$br" >/dev/null 2>&1; then
    # 兜底：fetch 失败但本地有 origin/<branch> 引用 → 用本地（可能略旧）继续，别让整晚白跑
    # 2026-10-26 事故：github 直连抖动 → dev 整晚没出包；之后每天都会遇到，故加此降级
    log "[$name] ⚠️ fetch 失败 → 退回本地已有的 origin/$br（$(git -C "$repo" rev-parse --short=8 "origin/$br")），可能不是最新 tip"
    FETCH_DEGRADED="$FETCH_DEGRADED $name"
    ok=1
  fi
  [ $ok -eq 1 ] || { log "[$name] ❌ fetch 连续失败（网络模式：$GIT_NET_MODE）"; return 1; }
  if [ -n "$pin" ]; then
    # 指定 commit（补跑/回溯专用）：detached checkout 到该 commit，不再跟分支 tip
    git -C "$repo" cat-file -e "${pin}^{commit}" 2>/dev/null \
      || gitnet -C "$repo" fetch --prune origin "$pin" >>"$LOG" 2>&1 || true
    if ! git -C "$repo" cat-file -e "${pin}^{commit}" 2>/dev/null; then
      log "[$name] ❌ 指定 commit ${pin:0:8} 在本地与 origin 都取不到"; return 1
    fi
    git -C "$repo" checkout -f --detach "$pin" >>"$LOG" 2>&1 || { log "[$name] ❌ checkout ${pin:0:8} 失败"; return 1; }
    git -C "$repo" reset --hard "$pin" >>"$LOG" 2>&1
    git -C "$repo" clean -fd >>"$LOG" 2>&1
    local n2; n2=$(git -C "$repo" status --porcelain | wc -l)
    log "[$name] HEAD=$(git -C "$repo" rev-parse --short=8 HEAD)（指定 commit ${pin:0:8}）本地改动/未跟踪=$n2"
    return 0
  fi
  git -C "$repo" checkout -f -B "$br" "origin/$br" >>"$LOG" 2>&1 || { log "[$name] ❌ checkout 失败"; return 1; }
  git -C "$repo" reset --hard "origin/$br" >>"$LOG" 2>&1
  git -C "$repo" clean -fd >>"$LOG" 2>&1          # 丢未跟踪文件；.gitignore 的构建产物保留→增量编译
  local n; n=$(git -C "$repo" status --porcelain | wc -l)
  log "[$name] HEAD=$(git -C "$repo" rev-parse --short=8 HEAD) 本地改动/未跟踪=$n $([ "$n" -eq 0 ] && echo '✅ 干净' || echo '⚠️ 仍有脏项')"
  return 0
}

has_submodule() {
  git -C "$1" config -f .gitmodules --get-regexp '^submodule\..*\.path$' 2>/dev/null \
    | awk -v t="$2" '$2 == t {found=1} END {exit !found}'
}

update_submodules() {
  local repo=$1 name=$2
  log "[$name] 更新 submodule"
  git -C "$repo" submodule sync --recursive >>"$LOG" 2>&1
  if has_submodule "$repo" "third-party/llvm-project" && [ -e "$LLVM_SEED/.git" ]; then
    # 只有种子缺 pin 时才刷新种子：pin 不变 → 零网络开销；pin 变了 → 种子吸收一次增量（几百 MB），
    # 两条产品线共用（本地硬链接），避免各自去 gitcode 重复拉
    PIN=$(git -C "$repo" ls-tree HEAD third-party/llvm-project 2>/dev/null | awk '{print $3}')
    if [ -n "$PIN" ] && git -C "$LLVM_SEED" cat-file -e "${PIN}^{commit}" 2>/dev/null; then
      log "[$name] llvm 种子已含 pin ${PIN:0:12} → 跳过种子 fetch（省流量）"
    else
      log "[$name] llvm 种子缺 pin ${PIN:0:12} → 刷新种子（fetch --all，可能几百 MB）"
      gitnet -C "$LLVM_SEED" fetch --all --prune >>"$LOG" 2>&1 || log "[$name] ⚠️ llvm 种子 fetch 失败（继续，网络模式：$GIT_NET_MODE）"
    fi
    git -C "$repo" config submodule.third-party/llvm-project.url "$LLVM_SEED" >>"$LOG" 2>&1
    if git -C "$repo" -c protocol.file.allow=always submodule update --init third-party/llvm-project >>"$LOG" 2>&1; then
      log "[$name] llvm-project ← 本地种子 ✅"
    else
      log "[$name] ⚠️ 本地种子不够新，回退 gitcode 网络拉 llvm-project"
      git -C "$repo" submodule sync --recursive >>"$LOG" 2>&1
      gitnet -C "$repo" submodule update --init third-party/llvm-project >>"$LOG" 2>&1 \
        || log "[$name] ❌ llvm-project 更新失败（网络模式：$GIT_NET_MODE）"
    fi
  else
    has_submodule "$repo" "third-party/llvm-project" \
      && git -C "$repo" submodule update --init third-party/llvm-project >>"$LOG" 2>&1 \
      || true
  fi
  # 其余顶层子模块；不做 --recursive，避免 torch-mlir 里嵌套 llvm-project 巨量下载（bishengir 构建不需要它）
  git -C "$repo" submodule update --init >>"$LOG" 2>&1 || log "[$name] ⚠️ 部分顶层子模块更新失败"
  git -C "$repo" submodule status >>"$LOG" 2>&1
  log "[$name] submodule 状态：$(git -C "$repo" submodule status 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
}

# 一天一包：当天已经成功出过包 → 除非 FORCE=1（且未指定 commit 补跑），否则不再重编。
# 用独立的 last_ok_day.txt 记录，避免第二次跳过把 last_run.txt 写成 SKIPPED_UNCHANGED 后第三次又穿透重建。
if [ "${FORCE:-0}" != "1" ] && [ -z "${TA_COMMIT:-}" ] && [ -z "${NP_COMMIT:-}" ]; then
  _same_day_ok=0
  if [ -f "$STATE/last_ok_day.txt" ] && [ "$(tr -d '[:space:]' < "$STATE/last_ok_day.txt" 2>/dev/null)" = "$STAMP" ]; then
    _same_day_ok=1
  elif [ -f "$STATE/last_run.txt" ]; then
    lr_line=$(tail -1 "$STATE/last_run.txt")
    lr_day=$(printf '%s' "$lr_line" | cut -c1-10 | tr -d '-')
    lr_status=$(printf '%s' "$lr_line" | sed -n 's/.* status=\([^ ]*\).*/\1/p')
    [ "$lr_day" = "$STAMP" ] && [ "$lr_status" = "OK" ] && _same_day_ok=1
  fi
  if [ "$_same_day_ok" = "1" ]; then
    _today_out_ok=0
    if ls -d "$OUT/${STAMP}_"*_"$VARIANT"/*.whl >/dev/null 2>&1; then
      _today_out_ok=1
    else
      _latest_tgt=$(readlink -f "$OUT/latest-$VARIANT" 2>/dev/null || true)
      case "$(basename "${_latest_tgt:-none}")" in
        "${STAMP}_"*) [ -d "$_latest_tgt" ] && ls "$_latest_tgt"/*.whl >/dev/null 2>&1 && _today_out_ok=1 ;;
      esac
    fi
    if [ "$_today_out_ok" = "1" ]; then
      log "当天（$STAMP）已成功构建过 → 跳过本轮；要重建用 FORCE=1"
      echo "$(date '+%F %T') variant=$VARIANT status=SKIPPED_UNCHANGED out=$(readlink -f "$OUT/latest-$VARIANT" 2>/dev/null) log=$LOG" > "$STATE/last_run.txt"
      exit 0
    fi
  fi
fi

TA_SYNC=0; NP_SYNC=0
bootstrap_repo "$TA_REPO" https://github.com/triton-lang/triton-ascend.git "$TA_BRANCH" "triton-ascend"
bootstrap_repo "$NP_REPO" https://gitcode.com/Ascend/AscendNPU-IR.git "$NP_BRANCH" "AscendNPU-IR"
[ -d "$TA_REPO/.git" ] && sync_repo "$TA_REPO" "$TA_BRANCH" "triton-ascend" "${TA_COMMIT:-}" && TA_SYNC=1
[ -d "$NP_REPO/.git" ] && sync_repo "$NP_REPO" "$NP_BRANCH" "AscendNPU-IR" "${NP_COMMIT:-}" && NP_SYNC=1
[ "$NP_SYNC" -eq 1 ] && update_submodules "$NP_REPO" "AscendNPU-IR"
[ "$TA_SYNC" -eq 1 ] && update_submodules "$TA_REPO" "triton-ascend"

# 与上次成功构建完全同 commit 时跳过（FORCE=1 强制重建）
if [ "${FORCE:-0}" != "1" ] && [ "$TA_SYNC" -eq 1 ] && [ "$NP_SYNC" -eq 1 ] && [ -f "$STATE/last_success.txt" ]; then
  read -r LAST_TA LAST_NP < "$STATE/last_success.txt" 2>/dev/null || true
  CUR_TA=$(git -C "$TA_REPO" rev-parse HEAD); CUR_NP=$(git -C "$NP_REPO" rev-parse HEAD)
  if [ "${LAST_TA:-}" = "$CUR_TA" ] && [ "${LAST_NP:-}" = "$CUR_NP" ]; then
    log "两仓库 commit 与上次成功构建相同（TA ${CUR_TA:0:8} / NPUIR ${CUR_NP:0:8}），跳过本轮；要强制重建用 FORCE=1"
    echo "$(date '+%F %T') variant=$VARIANT status=SKIPPED_UNCHANGED out=$(readlink -f "$OUT/latest-$VARIANT" 2>/dev/null) log=$LOG" > "$STATE/last_run.txt"
    exit 0
  fi
fi

# ------------------------------------------------------ 2. 构建 AscendNPU-IR
if [ "${NP_SYNC:-0}" -eq 1 ]; then
  log "[NPUIR] 开始构建（bishengir + hivmc + 模板库 .bc）"
  # bisheng/ccec 路径变了必须重配：否则 build.sh 复用已配置的 build 目录，ninja 里仍指向旧 ccec
  CANN_MARK=$NP_BUILD/.ws_daily_cann
  mkdir -p "$NP_BUILD"   # 首次运行时目录还不存在，否则下面的标记文件写不进去（下一轮会误判"编译器变化"→白删 cache 全量重配）
  CMAKE_CLEANED=0
  if [ -f "$NP_BUILD/CMakeCache.txt" ] && [ "$(cat "$CANN_MARK" 2>/dev/null)" != "$CANN_BISHENG" ]; then
    log "[NPUIR] bisheng 编译器变化（$(cat "$CANN_MARK" 2>/dev/null || echo 无记录) → $CANN_BISHENG）→ 删 CMakeCache 强制重配"
    rm -f "$NP_BUILD/CMakeCache.txt"
    CMAKE_CLEANED=1
  fi
  echo "$CANN_BISHENG" > "$CANN_MARK"
  # 源码 commit 变了也必须重配：cmake 只在 configure 时把 AscendNPU-IR 版本号写进生成头，
  # 不重配就会出现"源码已到 11-16、包内 bishengir 仍自报 11-09"的静默漂移（2026-11-17 发现）
  NP_COMMIT_MARK=$NP_BUILD/.ws_daily_npuir_commit
  CUR_NP_FULL=$(git -C "$NP_REPO" rev-parse HEAD 2>/dev/null)
  if [ -f "$NP_BUILD/CMakeCache.txt" ] && [ -f "$NP_COMMIT_MARK" ] && [ "$(cat "$NP_COMMIT_MARK" 2>/dev/null)" != "$CUR_NP_FULL" ]; then
    log "[NPUIR] 源码 commit 变化（$(cut -c1-8 "$NP_COMMIT_MARK" 2>/dev/null) → ${CUR_NP_FULL:0:8}）→ 删 CMakeCache 强制重配（否则版本号不更新）"
    rm -f "$NP_BUILD/CMakeCache.txt"
    CMAKE_CLEANED=1
  fi
  NP_CMD="export PATH=$PY311:$HOME/.local/bin:\$PATH; source $CANN_ENV >/dev/null 2>&1; cd $NP_REPO && ./build-tools/build.sh \
--c-compiler $LLVM_PREBUILT/bin/clang --cxx-compiler $LLVM_PREBUILT/bin/clang++ \
'--add-cmake-options=-DLLVM_ENABLE_LLD=ON' --build-type Release -j $JOBS --enable-assertion \
-o $NP_BUILD -t --bisheng-compiler $CANN_BISHENG"
  in_container "$NP_CMD" >>"$LOG" 2>&1
  NP_BUILD_RC=$?
  log "[NPUIR] build.sh 退出码=$NP_BUILD_RC"

  if [ $NP_BUILD_RC -ne 0 ]; then
    # 回退模式：ninja 在第一个失败目标处停住（且失败会删输出）。已知场景：设备调试模板需要的宏
    # CCE_PRINT_CC 在旧 CANN（<9.3.0）的 ccec 里没有；它们又是 meta_op.*.bc 的链接输入，
    # 不处理会让模板库 .bc 全链不出来。做法：把这些源文件临时替换成空 TU，跑完链接/install 再还原。
    RESCUE_LOG=$STATE/npuir_rescue.log
    FAILED_SRCS=$STATE/failed_srcs.txt
    log "[NPUIR] ↻ 回退模式：ninja -k 0 → 空 TU 顶替编不过的模板 → 重新链接"
    in_container "export PATH=$PY311:$HOME/.local/bin:\$PATH; cd $NP_BUILD && ninja -k 0 -j $JOBS" >"$RESCUE_LOG" 2>&1
    log "[NPUIR] ninja -k 0 退出码=$?（失败目标见 $RESCUE_LOG）"
    awk '/^FAILED:/{getline c; n=split(c,a," "); for(i=1;i<=n;i++) if (a[i] ~ /\.cpp$/) print a[i]}' "$RESCUE_LOG" | sort -u > "$FAILED_SRCS"
    if [ -s "$FAILED_SRCS" ]; then
      STUBBED_ABS_PATHS=()
      trap restore_stubbed_srcs EXIT
      while read -r s; do
        [ -f "$s" ] || continue
        s_abs=$(readlink -f "$s" 2>/dev/null || printf '%s' "$s")
        s_rel=$(python3 -c 'import os,sys; a,b=sys.argv[1],sys.argv[2]; print(os.path.relpath(a,b) if os.path.commonpath([a,b])==b else os.path.basename(a))' "$s_abs" "$NP_REPO" 2>/dev/null || basename "$s_abs")
        cp -a "$s_abs" "$s_abs.ws_daily_bak" && printf 'extern "C" { }\n' > "$s_abs" && STUBBED_ABS_PATHS+=("$s_abs") && echo "$s_rel" >> "$STATE/stubbed_srcs.txt"
      done < "$FAILED_SRCS"
      log "[NPUIR] 顶替 $(wc -l < "$STATE/stubbed_srcs.txt") 个源文件（设备调试模板，缺 ccec 宏）：$(tr '\n' ' ' < "$STATE/stubbed_srcs.txt")"
      in_container "export PATH=$PY311:$HOME/.local/bin:\$PATH; cd $NP_BUILD && ninja -k 0 -j $JOBS" >>"$LOG" 2>&1
      log "[NPUIR] 顶替后 ninja 退出码=$?"
      in_container "export PATH=$PY311:$HOME/.local/bin:\$PATH; cd $NP_BUILD && ninja -k 0 install" >>"$LOG" 2>&1
      log "[NPUIR] ninja install 退出码=$?"
      restore_stubbed_srcs
      STUBBED_ABS_PATHS=()
      trap - EXIT
      log "[NPUIR] 源码已还原（$(wc -l < "$STATE/stubbed_srcs.txt") 个）"
    else
      log "[NPUIR] 未从日志解析到失败源文件，跳过顶替"
    fi
    mkdir -p "$NP_BUILD/bin" "$NP_BUILD/lib"
    for f in bishengir-compile bishengir-opt hivmc; do
      [ -f "$NP_BUILD/bin/$f" ] || cp -f "$NP_BUILD/install/bin/$f" "$NP_BUILD/bin/$f" 2>/dev/null
    done
    if ! ls "$NP_BUILD"/lib/*.bc >/dev/null 2>&1; then
      cp -f "$NP_BUILD"/install/lib/*.bc "$NP_BUILD/lib/" 2>/dev/null
    fi
    log "[NPUIR] 回退收集后：bin=$(ls "$NP_BUILD/bin" 2>/dev/null | wc -l) 个文件，lib 下 .bc=$(ls "$NP_BUILD"/lib/*.bc 2>/dev/null | wc -l) 个"
  fi

  for f in bin/bishengir-compile bin/bishengir-opt bin/hivmc; do
    [ -f "$NP_BUILD/$f" ] || { log "[NPUIR] ❌ 缺 $NP_BUILD/$f"; NPUIR_OK=0; }
  done
  ls "$NP_BUILD"/lib/*.bc >/dev/null 2>&1 || { log "[NPUIR] ❌ $NP_BUILD/lib 下没有 .bc"; NPUIR_OK=0; }

  # 新鲜度自检：要打包的目标是否都已最新（ninja -n 无待办）。
  # 起因：$NP_BUILD/lib 下的 .bc 是"覆盖不删除"，若某目标本次没编成功，上一轮旧产物会被静默打进包。
  STALE_WARN=""
  if [ $NPUIR_OK -eq 1 ]; then
    BC_TARGETS=$(find "$NP_BUILD/lib" -maxdepth 1 -type f \( -name 'host*.bc' -o -name 'meta_op.*.bc' \) ! -name '*.linked.bc' -printf 'lib/%f ' 2>/dev/null || true)
    # 排除 CMake 每次都会跑的 "Re-checking globbed directories" / "Re-running CMake"，它们不是我们的产物
    PENDING=$(in_container "export PATH=$PY311:$HOME/.local/bin:\$PATH; cd $NP_BUILD && ninja -n bin/bishengir-opt bin/bishengir-compile bin/hivmc $BC_TARGETS 2>/dev/null | grep -E '^\[' | grep -vE 'Re-checking globbed directories|Re-running CMake' | wc -l" || echo "?")
    if [ "${PENDING:-?}" = "0" ]; then
      log "[NPUIR] 新鲜度自检 ✅ 要打包的目标均为最新（ninja 无待办）"
    else
      STALE_WARN="ninja 待办 ${PENDING} 项（可能有旧产物残留）"
      log "[NPUIR] ⚠️ $STALE_WARN —— 请用 bishengir-opt --version / .bc 大小核对"
    fi
  fi
  [ $NPUIR_OK -eq 1 ] && log "[NPUIR] ✅ 产物齐全：$("$NP_BUILD/bin/bishengir-opt" --version 2>&1 | head -1)"

  # 版本自检：包内 bishengir 自报的 commit 必须等于当前源码 HEAD。
  # 不等 = cmake 的生成头没更新（configure 没跑），会静默把旧版本号打进包（2026-11-17 在 stable 线上发现）。
  BISH_VER_MISMATCH=""
  if [ $NPUIR_OK -eq 1 ]; then
    BISH_VER_LINE=$("$NP_BUILD/bin/bishengir-opt" --version 2>&1 | head -1)
    if [[ "$BISH_VER_LINE" != *"${CUR_NP_FULL:0:8}"* ]] && [ "${NP_BUILD_RC:-1}" -eq 0 ] && [ "$CMAKE_CLEANED" -eq 0 ]; then
      log "[NPUIR] ⚠️ 版本自检失败（$BISH_VER_LINE 不含 ${CUR_NP_FULL:0:8}）→ 删 CMakeCache 强制重配重试一次"
      rm -f "$NP_BUILD/CMakeCache.txt" "$NP_COMMIT_MARK"
      CMAKE_CLEANED=1
      in_container "$NP_CMD" >>"$LOG" 2>&1
      NP_BUILD_RC=$?
      log "[NPUIR] 重试 build.sh 退出码=$NP_BUILD_RC"
      BISH_VER_LINE=$("$NP_BUILD/bin/bishengir-opt" --version 2>&1 | head -1)
    fi
    if [[ "$BISH_VER_LINE" == *"${CUR_NP_FULL:0:8}"* ]]; then
      log "[NPUIR] 版本自检 ✅ 包内 bishengir 自报 commit = 源码 HEAD ${CUR_NP_FULL:0:8}"
      echo "$CUR_NP_FULL" > "$NP_COMMIT_MARK"
    else
      BISH_VER_MISMATCH="包内 bishengir 版本不含源码 HEAD ${CUR_NP_FULL:0:8}（$BISH_VER_LINE）"
      rm -f "$NP_BUILD/CMakeCache.txt" "$NP_COMMIT_MARK"
      if [ "${ALLOW_VERSION_MISMATCH:-0}" = "1" ]; then
        log "[NPUIR] ⚠️ 版本自检失败（ALLOW_VERSION_MISMATCH=1，仅告警）：$BISH_VER_MISMATCH"
      else
        log "[NPUIR] ❌ 版本自检失败，拒绝打包旧工具链：$BISH_VER_MISMATCH"
        NPUIR_OK=0
      fi
    fi
  fi
else
  log "[NPUIR] ❌ 源码同步失败，跳过构建"
  NPUIR_OK=0
fi

# ------------------------------------------------------- 3. 整理 bishengir payload
MISSING_BC=""
if [ $NPUIR_OK -eq 1 ]; then
  rm -rf "$PAYLOAD"
  mkdir -p "$PAYLOAD/bin" "$PAYLOAD/lib"
  cp -f "$NP_BUILD/bin/bishengir-compile" "$NP_BUILD/bin/bishengir-opt" "$NP_BUILD/bin/hivmc" "$PAYLOAD/bin/"
  # 不再打包 hivmc-a5（2026-09-24 决定，2026-09-25 起的包生效）——它是 hivmc 的同内容副本，实测没人调用：
  #   · A5（Ascend950PR，我们的 target）走 `bishengir-compile` 内的 **regbase 流水线**
  #     （`regbase/Driver.cpp: runRegBaseCompile` → `runRegBasePipeline`，in-process）；那条会起子进程
  #     `bishengir-compile-a5` 的分支**在源码里被注释掉了** → 整条 A5 路径不碰任何外部 hivmc
  #   · A3/910B 路径（`runBiShengIRPipeline`）也只把 `hivmc` 用于**版本探测**（`detectHIVMCVersion("hivmc")` →
  #     `$BISHENG_INSTALL_PATH` → `$PATH`，失败仅 warning、可用 --hivmc-version 指定），流水线同样 in-process
  #   · 源码里 `hivmc-a5` 有 **0 个调用点**（只有闭源时代遗留的子工程 target 名、测试 RUN 行、上游 packaging 的 cp）
  #   · 实测（2026-09-24，包 79d156db）：包内删掉 hivmc-a5 后回归 10/10 通过，
  #     且 PATH 金丝雀 0 次拦截（连 CANN 那份都没被回退调用）
  #   · 收益：wheel 里少一份独立压缩 ≈43MB（zip 不做内容去重）
  # 只收最终产物：排除 *.bc.linked.bc（llvm-link 的中间文件，正常构建会自己删，异常时会残留在 lib/ 下）
  for f in "$NP_BUILD"/lib/*.bc; do
    case "$(basename "$f")" in *.linked.bc) continue;; esac
    cp -f "$f" "$PAYLOAD/lib/" 2>/dev/null
  done
  chmod 755 "$PAYLOAD"/bin/*
  # 2026-10-10 起上游模板库按优化级别生成（host.O0/O2.bc …），无后缀的基名已不再产出；
  # 判定改成"每个基名至少有 O0 或 O2 变体"（bishengir-compile 运行期总是拼 .<opt>.bc 查找）
  EXPECT_BC="host meta_op.aic.c220 meta_op.aic.c310 meta_op.aiv.c220 meta_op.aiv.c310 meta_op.mix.aic.c220 meta_op.mix.aic.c310 meta_op.mix.aiv.c220 meta_op.mix.aiv.c310"
  for b in $EXPECT_BC; do
    if [ ! -f "$PAYLOAD/lib/$b.bc" ] && [ ! -f "$PAYLOAD/lib/$b.O0.bc" ] && [ ! -f "$PAYLOAD/lib/$b.O2.bc" ]; then
      MISSING_BC="$MISSING_BC $b.bc"
    fi
  done
  log "[payload] bin=$(ls "$PAYLOAD/bin" | tr '\n' ' ') | lib=$(ls "$PAYLOAD/lib"/*.bc | wc -l) 个 .bc | 体积=$(du -sh "$PAYLOAD" | cut -f1)"
  [ -n "$MISSING_BC" ] && log "[payload] ⚠️ 缺模板库:$MISSING_BC（已记入 BUILD_INFO）" || log "[payload] ✅ 模板库齐全（每个基名均有 O0/O2 变体）"
else
  log "[payload] 跳过（NPUIR 构建失败，将只出不含 bishengir 的 TA wheel）"
fi

# --------------------------------------------------------- 4. 构建 TA wheel
WHL=""
if [ "${TA_SYNC:-0}" -eq 1 ]; then
  ENTRY=setup.py
  [ -f "$TA_REPO/setup_ascend.py" ] && ENTRY=setup_ascend.py     # 9/21 前的老入口
  rm -f "$TA_REPO"/dist/*.whl 2>/dev/null
  BISH=""
  [ $NPUIR_OK -eq 1 ] && BISH="export TRITON_ASCEND_BISHENGIR_PATH=$PAYLOAD;"
  # 让 wheel 版本号带上日期（用户 2026-09-29 要求），例如：
  #   dev    → triton_ascend-3.6.0.dev20260929+git<sha8>-cp311-cp311-linux_x86_64.whl
  #   stable → triton_ascend-3.6.0.post20260929+git<sha8>-cp311-cp311-linux_x86_64.whl
  # 机制：third_party/ascend/build/setup_patch.py::_get_version() 组装
  #         基础版本(version.txt) + TRITON_WHEEL_VERSION_SUFFIX + "+git<sha8>"
  #   ⚠️ suffix 里不能带 "+"：会与追加的 +git 组成两个加号 → 非法 PEP 440
  #   dev 线    version.txt=3.6.0-dev → 直接接数字 3.6.0-dev20260929 → 归一化成 .dev20260929
  #   stable 线 version.txt=3.6.0     → 用 .post<日期> → 3.6.0.post20260929
  VERDATE=$(printf '%s' "$STAMP" | tr -cd '0-9' | cut -c1-8)
  [ ${#VERDATE} -eq 8 ] || VERDATE=$(date +%Y%m%d)
  # 版本后缀按 version.txt 的基名决定：
  #   3.6.0-dev  → <date>      （3.6.0-dev20261215 归一化成 .dev20261215）
  #   3.6.0.post → <date>      （3.6.0.post20261215）
  #   3.6.0      → .post<date> （3.6.0.post20261215）
  # 上游 main-dev 的 version.txt 改成 3.6.0.post 后，旧逻辑只判 "dev"，会再拼一个 .post
  # → 3.6.0.post.post<date>（PEP440 非法）→ bdist_wheel 直接 InvalidVersion
  VSFX=$(compute_version_suffix "$(cat "$TA_REPO/version.txt" 2>/dev/null)" "$VERDATE" "${VARIANT:-}")
  fixup_bufferization_api
  log "[TA] 构建 wheel（入口 $ENTRY，bishengir 注入=$([ $NPUIR_OK -eq 1 ] && echo 是 || echo 否)，版本后缀=${VSFX}，基础版本=$(cat "$TA_REPO/version.txt" 2>/dev/null)）"
  # ~/.local/bin 前置：真 ccache 4.14.3 装在那里（Triton 构建走 TRITON_BUILD_WITH_CCACHE=true，从 PATH 取 ccache）
  TA_CMD="source $CANN_ENV >/dev/null 2>&1; cd $TA_REPO && export PATH=$PY311:$HOME/.local/bin:\$PATH LLVM_SYSPATH=$LLVM_PREBUILT MAX_JOBS=$JOBS \
TRITON_WHEEL_VERSION_SUFFIX='$VSFX' \
TRITON_BUILD_WITH_CCACHE=true TRITON_BUILD_WITH_CLANG_LLD=true TRITON_BUILD_PROTON=OFF \
TRITON_APPEND_CMAKE_ARGS='-DTRITON_BUILD_UT=OFF'; $BISH python $ENTRY bdist_wheel"
  in_container "$TA_CMD" >>"$LOG" 2>&1
  TA_BUILD_RC=$?
  log "[TA] bdist_wheel 退出码=$TA_BUILD_RC"
  WHL=$(ls -t "$TA_REPO"/dist/*.whl 2>/dev/null | head -1)
  BUNDLED="0 项"
  if [ "$TA_BUILD_RC" -ne 0 ]; then
    log "[TA] ❌ bdist_wheel 失败（退出码=$TA_BUILD_RC）"
    TA_OK=0
  elif [ -z "$WHL" ]; then
    log "[TA] ❌ dist/ 下没有 wheel"
    TA_OK=0
  elif [ $NPUIR_OK -eq 1 ]; then
    if BUNDLED=$(validate_wheel_bundle "$WHL"); then
      log "[TA] ✅ 产出 $(basename "$WHL") $(du -h "$WHL" | cut -f1)（bishengir: $BUNDLED）"
    else
      log "[TA] ❌ wheel 内缺少必需的 bishengir 工具链文件：$BUNDLED"
      TA_OK=0
    fi
  else
    log "[TA] ✅ 产出 $(basename "$WHL") $(du -h "$WHL" | cut -f1)（无 bishengir 注入）"
  fi
else
  log "[TA] ❌ 源码同步失败，跳过构建"
  TA_OK=0
fi

# ------------------------------------------------------------ 5. 打包与留存
if [ $TA_OK -eq 1 ] && [ -n "$WHL" ]; then
  TA8=$(git -C "$TA_REPO" rev-parse --short=8 HEAD)
  NP8=$(git -C "$NP_REPO" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)
  SUF=""; [ $NPUIR_OK -eq 1 ] || SUF="_npuirFAILED"
  OUTDIR=$OUT/${STAMP}_ta${TA8}_npuir${NP8}_${VARIANT}${SUF}
  mkdir -p "$OUTDIR"
  cp -f "$WHL" "$OUTDIR"/
  [ $NPUIR_OK -eq 1 ] && tar -czf "$OUTDIR/bishengir-payload-npuir${NP8}.tar.gz" -C "$PAYLOAD" .
  {
    echo "=== ws_daily BUILD INFO ==="
    echo "date: $(date '+%F %T %Z')"
    echo "variant: $VARIANT (triton-ascend $TA_BRANCH + AscendNPU-IR $NP_BRANCH)"
    echo "triton-ascend: branch=$TA_BRANCH commit=$(git -C "$TA_REPO" rev-parse HEAD)"
    [ -n "${FETCH_DEGRADED:-}" ] && echo "⚠️ 源码获取降级：$FETCH_DEGRADED 的 fetch 失败，用了本地已有的 origin 引用（可能不是最新 tip）"
    echo "AscendNPU-IR:  branch=$NP_BRANCH commit=$(git -C "$NP_REPO" rev-parse HEAD 2>/dev/null) (build_ok=$NPUIR_OK)"
    echo "wheel: $(basename "$WHL")  size=$(du -h "$WHL" | cut -f1)"
    echo "源码获取网络: ${GIT_NET_MODE:-未探测}"
    echo "wheel 版本后缀: ${VSFX:-未设置}（基础版本 $(cat "$TA_REPO/version.txt" 2>/dev/null | tr -d '\n')，日期取自 ${VERDATE:-?}）"
    echo "wheel 内 bishengir 条目: $BUNDLED"
    echo "NPUIR 构建: build.sh 退出码=${NP_BUILD_RC:-?}$([ "${NP_BUILD_RC:-1}" -ne 0 ] && [ $NPUIR_OK -eq 1 ] && echo '（已用 ninja -k 0 + 空 TU 顶替回退）')"
    echo "空 TU 顶替的模板源文件: $([ -s "$STATE/stubbed_srcs.txt" ] && tr '\n' ' ' < "$STATE/stubbed_srcs.txt" || echo 无)"
    echo "模板库缺失: ${MISSING_BC:-无}"
    echo "模板库条目: $([ $NPUIR_OK -eq 1 ] && echo "$(ls "$PAYLOAD/lib"/*.bc 2>/dev/null | wc -l) 个 .bc" || echo "0 个 .bc")"
    echo "产物新鲜度: ${STALE_WARN:-全新（ninja 无待办）}"
    [ -n "${BISH_VER_MISMATCH:-}" ] && echo "⚠️ bishengir 版本自检失败: $BISH_VER_MISMATCH"
    echo "payload: $([ $NPUIR_OK -eq 1 ] && echo "bishengir-payload-npuir${NP8}.tar.gz ($(du -sh "$PAYLOAD" | cut -f1))" || echo "无")"
    echo "构建环境: ${BUILD_ENV_STR:-unknown}  jobs=$JOBS  log=$LOG"
    echo "cann: $CANN_ROOT ($("$CANN_BISHENG/ccec" --version 2>/dev/null | grep -oE 'clang version [0-9.]+' | head -1))"
    echo
    echo "--- triton-ascend commit ---"; git -C "$TA_REPO" log -1 --format='%H%n%cd%n%s%n%n%B'
    echo "--- AscendNPU-IR commit ---"; git -C "$NP_REPO" log -1 --format='%H%n%cd%n%s%n%n%B' 2>/dev/null
    echo "--- triton-ascend submodules ---"; git -C "$TA_REPO" submodule status
    echo "--- AscendNPU-IR submodules ---"; git -C "$NP_REPO" submodule status 2>/dev/null
    echo "--- bishengir 版本 ---"
    if [ $NPUIR_OK -eq 1 ]; then "$PAYLOAD/bin/bishengir-opt" --version 2>&1 | head -3; else echo "NPUIR 构建失败，无工具链"; fi
    # ⚠️ 只列真实产物：BUILD_INFO.txt 是这次重定向的目标（此刻为空/半成品），把它的 hash 写进自己毫无意义
    echo "--- 产物 md5 ---"; (cd "$OUTDIR" && for f in ./*; do [ "$(basename "$f")" = BUILD_INFO.txt ] || md5sum "$f"; done 2>/dev/null)
  } > "$OUTDIR/BUILD_INFO.txt"
  ln -sfn "$OUTDIR" "$OUT/latest-$VARIANT"
  log "[打包] $OUTDIR（wheel + payload + BUILD_INFO）"

  # 先清理过期产物再刷新 INDEX.md，保证索引与目录一致
  prune_old_outputs

  # INDEX.md（含变体列）
  {
    echo "# ws_daily 产物索引（自动生成）"
    echo
    echo "更新: $(date '+%F %T %Z')"
    echo
    echo "| 目录 | 变体 | TA commit | NPUIR commit | wheel 内 bishengir |"
    echo "|---|---|---|---|---|"
    for d in "$OUT"/*/; do
      [ -L "${d%/}" ] && continue
      [ -f "$d/BUILD_INFO.txt" ] || continue
      printf '| `%s` | %s | %s | %s | %s |\n' "$(basename "$d")" \
        "$(sed -n 's/^variant: \([^ ]*\).*/\1/p' "$d/BUILD_INFO.txt" | head -1)" \
        "$(sed -n 's/^triton-ascend: branch=.* commit=\([0-9a-f]\{8\}\).*/\1/p' "$d/BUILD_INFO.txt")" \
        "$(sed -n 's/^AscendNPU-IR:  branch=.* commit=\([0-9a-f]\{8\}\).*/\1/p' "$d/BUILD_INFO.txt")" \
        "$(sed -n 's/^wheel 内 bishengir 条目: //p' "$d/BUILD_INFO.txt")"
    done
  } > "$OUT/INDEX.md"

  # 发布到 GitHub release（best-effort：没配凭据 / 上传失败都不影响构建结果）
  # all 模式下子进程被父进程设了 PUBLISH_DEFER=1：两条线都建完由父进程合并发布成一条 release
  if [ "${PUBLISH:-1}" = "1" ] && [ "${PUBLISH_DEFER:-0}" != "1" ] && [ -x "$W/publish_release.sh" ]; then
    log "[发布] 上传 wheel 到 GitHub release（repo=${GH_RELEASE_REPO:-jqran/triton-ascend-wheels}）"
    if "$W/publish_release.sh" "$OUTDIR" >>"$LOG" 2>&1; then
      log "[发布] ✅ 完成"
    else
      log "[发布] ⚠️ 退出码=$?（未配置凭据会走到这里，属预期；细节见日志）"
    fi
  fi
fi

# ------------------------------------------------------------------ 6. 收尾
if [ $TA_OK -eq 1 ] && [ $NPUIR_OK -eq 1 ]; then STATUS=OK
elif [ $TA_OK -eq 1 ]; then STATUS=PARTIAL_TA_ONLY
else STATUS=FAIL; fi
log "==================== ws_daily 结束（$VARIANT） status=$STATUS ===================="
echo "$(date '+%F %T') variant=$VARIANT status=$STATUS out=${OUTDIR:-none} log=$LOG" > "$STATE/last_run.txt"
# 失败看板（单变体：成功也不清提示，避免掩盖另一条线的问题；清除要靠 all 全绿或手动 ack）
case "$STATUS" in
  OK)              mark_health OK      "本变体 OK" 0 ;;
  PARTIAL_TA_ONLY) mark_health PARTIAL "本变体 PARTIAL_TA_ONLY（TA 成功、NPUIR 失败，包内无工具链）" 0 ;;
  *)               mark_health FAIL    "本变体 $STATUS" 0 ;;
esac
if [ "$STATUS" = OK ]; then
  echo "$(git -C "$TA_REPO" rev-parse HEAD) $(git -C "$NP_REPO" rev-parse HEAD)" > "$STATE/last_success.txt"
  echo "$STAMP" > "$STATE/last_ok_day.txt"
else
  exit 1
fi
