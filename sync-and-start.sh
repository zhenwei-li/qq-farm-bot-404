#!/usr/bin/env bash
# 一键同步并启动 Docker。
# 默认（完整/开发机）模式：fetch upstream → merge upstream/main → push origin main → compose up -d --build。
# 仅同步模式（--sync-only，[FORK]）：fork 生产端专用，upstream → fork 只做 git，
#   fetch upstream/main → merge → push origin/main，**永不启动 Docker**；供 macOS launchd
#   的 sync-upstream-mac.sh 调用（每 30 分钟把上游同步进 fork）。
# 部署模式（--deploy / -d / --server 或 .deploy 标记）：fork 单一真源，只从 origin/${BRANCH} 快进对齐，
#   绝不 merge upstream、绝不 push；适用于 iStoreOS/OpenWrt 等无 Git 写凭据的匿名部署机。
#   upstream/main 由 Mac 端 sync-upstream-mac.sh（或 GitHub Actions workflow）自动同步到 origin/main，
#   部署机只需跟随 origin/main，因此始终不需要写凭据，也不会出现「HEAD 前进但容器未更新」的漂移。
#
# 安全原则：
#   1. upstream 永远只是默认模式 / 仅同步模式的 fetch 来源，任何情况下都不会向 upstream push。
#   2. 默认模式 / 仅同步模式唯一允许的 push 目标是 ${ORIGIN}（自己的 fork）；部署模式不 push。
#   3. 部署模式只在已跟踪文件干净、无本地独有提交时快进对齐；构建失败立即回滚 HEAD 到运行中版本。
#   4. 合并冲突立即 abort 并停止，不 push、不启动 Docker。
#   5. 兼容 bash 3.2 子集（禁用关联数组、mapfile、readarray、declare -A）。
#   6. --sync-only 分支永不调用 compose.sh（部署机才负责 Docker）。

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
# 由 auto-update.sh 快照执行时，脚本位于锁实例目录；通过环境变量指回真实仓库根目录。
if [[ -n "${DEPLOY_REPO_DIR:-}" ]]; then
  SCRIPT_DIR="$(cd -- "$DEPLOY_REPO_DIR" && pwd -P)"
fi
COMPOSE_SCRIPT="${DEPLOY_COMPOSE_SCRIPT:-$SCRIPT_DIR/compose.sh}"

# 共用库：提供上游滞后只读探测、.deploy-state 等能力（缺失时降级为仅告警）。
AU_SCRIPT_DIR="$SCRIPT_DIR"
if [[ -f "$SCRIPT_DIR/.deploy-common.sh" ]]; then
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/.deploy-common.sh" || true
fi

# ---- 可覆盖配置（同名环境变量优先级更高） --------------------------------
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/muyuewang/qq-farm-bot-404}"
UPSTREAM_REF="${UPSTREAM_REF:-upstream/main}"
BRANCH="${BRANCH:-main}"
ORIGIN="${ORIGIN:-origin}"
SYNC_SOURCE="${SYNC_SOURCE:-origin}"

DRY_RUN=0
IF_UPDATED=0
DEPLOY=0
DEPLOY_EXPLICIT=0
AUTO_DEPLOY_MARKER=0
BOOTSTRAP=0
SYNC_ONLY=0
DEPLOY_ARG=""
PRE_HEAD=""

# 拉取源 / 合并来源：默认模式固定 upstream；部署模式固定 origin（fork 单一真源）。
SYNC_REMOTE="upstream"
SYNC_REF="$UPSTREAM_REF"
NEEDS_UPSTREAM=1

# ---- 颜色输出：仅当 stderr 是 TTY 时启用，避免转义码污染日志 --------------
if [[ -t 2 ]] && command -v tput >/dev/null 2>&1; then
  RED="$(tput setaf 1 2>/dev/null || true)"
  GREEN="$(tput setaf 2 2>/dev/null || true)"
  YELLOW="$(tput setaf 3 2>/dev/null || true)"
  RESET="$(tput sgr0 2>/dev/null || true)"
else
  RED=""
  GREEN=""
  YELLOW=""
  RESET=""
fi

step() { printf '[步骤] %s\n' "$*"; }
info() { printf '       %s\n' "$*"; }
ok()   { printf '%s[完成]%s %s\n' "$GREEN" "$RESET" "$*"; }
warn() { printf '%s[警告]%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()  { printf '%s[错误]%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

# 兜底：任何未显式处理的命令失败也给出带颜色的提示。
trap 'rc=$?; printf "%s[错误]%s 第 %s 行命令执行失败（退出码 %s），已中止。\n" \
  "$RED" "$RESET" "$LINENO" "$rc" >&2; exit "$rc"' ERR

usage() {
  cat <<'EOF'
用法: bash sync-and-start.sh [选项]

默认（无参数，开发机）：完整同步流程
  1. 校验项目根目录 / 工作区干净 / 当前分支
  2. 幂等配置 upstream remote（只读来源）
  3. git fetch upstream
  4. git merge --no-edit upstream/main（冲突则 abort 并停止）
  5. git push origin main（只推自己的 fork）
  6. bash ./compose.sh up -d --build

部署模式（--deploy / -d / --server）：fork 单一真源，无 Git 写凭据
  1. 校验项目根目录 / 已跟踪文件干净 / 分支 main / 本地无 origin/main..HEAD 独有提交
  2. 不配置、不合并 upstream，拉取源固定 origin/main（SYNC_SOURCE=upstream 显式拒绝）
  3. 弱网重试 fetch origin main（仅单分支、低速超时、匿名只读）
  4. --if-updated：origin/main 已是 HEAD 祖先时跳过合并与 Docker 重建，退出 0
  5. git merge --ff-only origin/main；若 compose up -d --build 失败则 git reset --hard 回滚 HEAD
  6. bash ./compose.sh up -d --build；完成后 best-effort 只读探测 fork 落后上游并告警

仅同步模式（--sync-only，fork 生产端 / macOS launchd 用；绝不启动 Docker）
  1. 幂等配置 upstream 远端（只读来源）
  2. 弱网重试 fetch upstream/main（--no-tags、仅单分支）
  3. 隐含 --if-updated：upstream/main 已包含于 HEAD 且 HEAD == origin/main 时输出
     「已是最新版本」并退出 0
  4. git merge --no-edit upstream/main；冲突则列出冲突文件、git merge --abort 并退出 1
  5. git push origin main；被拒时（远端有新提交）先 fetch origin/main 并在其为 HEAD 祖先时
     合并后重试一次
  6. 跳过 compose，打印「已跳过 Docker 启动（--sync-only）」
  - 只要求 git，不检查 docker / compose.sh；未跟踪文件只告警不阻断
  - 不可与 --deploy / -d / --server / --bootstrap 同用（报错退出 2）
  - 忽略仓库根目录的 .deploy 标记文件（缺省即为本模式）

自动部署模式（仓库根目录的 .deploy 标记文件）：存在该文件且无参数运行时，自动进入部署模式
  （等同于 --deploy，从 origin/main 快进对齐，不 push），无需每次敲 --deploy。
  显式参数优先于标记文件；--full/--no-deploy 可强制回到完整模式（仍只 push origin）。

选项:
  -h, --help            显示本帮助
  -c, --check, --dry-run 仅做前置检查并打印将要执行的命令，不修改仓库、
                        不 fetch、不 push、不启动容器（零副作用）
  -d, --deploy, --server 部署机模式：只从 origin/main 快进对齐，不 push、不合并 upstream
  --full, --no-deploy    强制完整模式：即使存在 .deploy 标记文件也同步 upstream 并 push origin
  --if-updated, --auto  先 fetch，若来源已包含于 HEAD 则跳过合并与 Docker 重建，退出 0
  --sync-only           仅同步模式（fork 生产端）：fetch upstream → merge → push origin，
                        永不启动 Docker、不检查 docker/compose，隐含 --if-updated
  --bootstrap            部署模式一次性对齐：仅当工作区干净、无本地独有提交、分支正确时，
                        执行 git reset --hard origin/main 后重建容器（修复已分叉的旧部署机）

可用同名环境变量覆盖配置:
  UPSTREAM_URL  上游地址（默认 https://github.com/muyuewang/qq-farm-bot-404，仅完整/仅同步模式）
  UPSTREAM_REF  完整模式合并来源（默认 upstream/main）
  BRANCH        目标分支（默认 main）
  ORIGIN        完整模式推送目标 / 部署模式唯一拉取源（默认 origin）
  SYNC_SOURCE   仅支持 origin；部署模式显式拒绝 upstream（单一真源）
  FETCH_MAX_ATTEMPTS / FETCH_RETRY_DELAY  弱网 fetch 重试次数与间隔（默认 3 次 / 5 秒）
  UPSTREAM_PROBE_ENABLED / UPSTREAM_STALE_WARN_MINUTES  上游滞后探测开关与长期滞后告警阈值

安全约束: upstream 仅作为完整模式 / 仅同步模式的只读来源，脚本中不存在任何向 upstream 的 push；
          部署模式只认 origin/main 这一个真源，绝不自动合并 upstream；
          --sync-only 分支在算法上绝不调用 compose.sh（docker 由部署机负责）。
EOF
}

# 以 shell 可见的形式打印一条将要执行的命令。
print_cmd() {
  local index="$1"
  shift
  local rendered
  rendered="$(printf '%q ' "$@")"
  printf '  %s) %s\n' "$index" "${rendered% }"
}

# ---- 参数解析 --------------------------------------------------------------
while (($# > 0)); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    -c|--check|--dry-run|-n)
      DRY_RUN=1
      ;;
    -d|--deploy|--server)
      DEPLOY=1
      DEPLOY_EXPLICIT=1
      ;;
    --full|--no-deploy)
      DEPLOY=0
      DEPLOY_EXPLICIT=1
      ;;
    --if-updated|--auto)
      IF_UPDATED=1
      ;;
    --sync-only)
      SYNC_ONLY=1
      ;;
    --bootstrap)
      BOOTSTRAP=1
      DEPLOY=1
      DEPLOY_EXPLICIT=1
      ;;
    *)
      printf '%s[错误]%s 未知参数：%s\n' "$RED" "$RESET" "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

# [FORK] --sync-only 与部署模式 / --bootstrap 互斥：前者只做 upstream → fork 的 git 同步。
if [[ "$SYNC_ONLY" -eq 1 && ( "$BOOTSTRAP" -eq 1 || "$DEPLOY_EXPLICIT" -eq 1 && "$DEPLOY" -eq 1 ) ]]; then
  printf '%s[错误]%s --sync-only 不能与 --deploy / -d / --server / --bootstrap 同时使用：\n' "$RED" "$RESET" >&2
  printf '  --sync-only 用于 fork 生产端（upstream → fork，只做 git，不启动 Docker）；\n' >&2
  printf '  --deploy 用于部署机（origin/main → 本机，快进对齐并重建容器）。\n' >&2
  exit 2
fi

# ---- .deploy 标记文件自动检测 ----------------------------------------------
# 仅当命令行没有显式指定模式时才看标记文件；显式参数永远优先于标记文件。
# 标记文件只认仓库根目录（$SCRIPT_DIR/.deploy），且由 .gitignore 忽略、不入库。
# --sync-only 语义上等价于「显式指定模式」，必须忽略标记文件，否则会被切成部署模式。
if [[ "$DEPLOY_EXPLICIT" -eq 0 && "$SYNC_ONLY" -eq 0 && -f "$SCRIPT_DIR/.deploy" ]]; then
  DEPLOY=1
  AUTO_DEPLOY_MARKER=1
  printf '[信息] 检测到 .deploy 标记文件，自动进入部署模式（从 origin/main 快进对齐，不 push）。\n'
fi

if [[ "$DEPLOY" -eq 1 ]]; then
  DEPLOY_ARG=" --deploy"
elif [[ "$SYNC_ONLY" -eq 1 ]]; then
  DEPLOY_ARG=" --sync-only"
fi

# ---- 按模式确定拉取源（任何仓库操作之前完成） ------------------------------
if [[ "$DEPLOY" -eq 1 ]]; then
  if [[ "$SYNC_SOURCE" == "upstream" ]]; then
    die "部署模式拒绝 SYNC_SOURCE=upstream：fork 单一真源为 ${ORIGIN}/${BRANCH}（由 Mac 端 sync-upstream-mac.sh 将 upstream/main 自动同步到 fork）。部署机请运行 bash auto-update.sh；开发机同步上游请用默认模式 bash \"$SCRIPT_DIR/sync-and-start.sh\"。"
  fi
  if [[ "$SYNC_SOURCE" != "origin" ]]; then
    die "部署模式拉取源固定为 ${ORIGIN}/${BRANCH}，不支持 SYNC_SOURCE=${SYNC_SOURCE}（单一真源）。"
  fi
  SYNC_REMOTE="$ORIGIN"
  SYNC_REF="${ORIGIN}/${BRANCH}"
  NEEDS_UPSTREAM=0
  if [[ "$BOOTSTRAP" -eq 1 ]]; then
    # --bootstrap 强制重新对齐，忽略 --if-updated 的跳过语义。
    IF_UPDATED=0
  fi
elif [[ "$BOOTSTRAP" -eq 1 ]]; then
  die "--bootstrap 仅用于部署模式，请在部署机执行 bash auto-update.sh --bootstrap。"
fi

# [FORK] 仅同步模式：上游 → fork 的 git 同步，隐含 --if-updated（已最新即跳过），
# 拉取源仍是 upstream、push 目标仍是 origin，且绝不启动 Docker。
if [[ "$SYNC_ONLY" -eq 1 ]]; then
  IF_UPDATED=1
  SYNC_REMOTE="upstream"
  SYNC_REF="$UPSTREAM_REF"
  NEEDS_UPSTREAM=1
fi

# ---- 前置检查 --------------------------------------------------------------
step "检查运行环境..."

if [[ "$SCRIPT_DIR" == "/" || ! -f "$SCRIPT_DIR/package.json" ]] \
    || ! grep -Eq '"name"[[:space:]]*:[[:space:]]*"qq-farm-bot-ui"' "$SCRIPT_DIR/package.json"; then
  die "$SCRIPT_DIR 不是 qq-farm-bot 项目根目录，拒绝执行。"
fi

command -v git >/dev/null 2>&1 || die "未找到 git 命令，无法继续。"
if [[ "$SYNC_ONLY" -eq 1 ]]; then
  info "--sync-only 只做 git 同步，跳过 docker / compose 可用性检查。"
else
  command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，无法启动容器。"
  [[ -f "$COMPOSE_SCRIPT" ]] || die "缺少 ${COMPOSE_SCRIPT}，无法启动容器。"
fi

cd "$SCRIPT_DIR"

[[ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" == "true" ]] \
  || die "当前目录不是 git 工作区。"
WORKTREE_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[[ "$WORKTREE_ROOT" == "$SCRIPT_DIR" ]] \
  || die "git 仓库根目录为 ${WORKTREE_ROOT}，与脚本所在目录 $SCRIPT_DIR 不一致，拒绝执行。"

# 工作区保护：
#   - 已跟踪文件的任何未提交改动（修改/暂存/删除/冲突）一律中止，避免合并覆盖本地修改。
#   - 允许脚本自身、共用库与标记文件处于未跟踪/已修改状态（用户刚拿到脚本时还没 git add）。
#   - 未跟踪文件：完整模式下中止；部署模式下只告警不阻断。
SCRIPT_REL_PATH="${BASH_SOURCE[0]##*/}"
RAW_STATUS="$(git status --porcelain)"
TRACKED_DIRTY=""
UNTRACKED_FILES=""
if [[ -n "$RAW_STATUS" ]]; then
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    xy="${line:0:2}"
    path="${line:3}"
    case "$path" in
      *' -> '*) path="${path##* -> }" ;;
    esac
    case "$path" in
      "$SCRIPT_REL_PATH"|".deploy"|".deploy-common.sh"|"auto-update.sh"|".auto-update.lock"|".auto-update.lock."*) continue ;;
    esac
    if [[ "$xy" == "??" ]]; then
      UNTRACKED_FILES+="${UNTRACKED_FILES:+$'\n'}${path}"
    else
      TRACKED_DIRTY+="${TRACKED_DIRTY:+$'\n'}${line}"
    fi
  done <<< "$RAW_STATUS"
fi

if [[ -n "$TRACKED_DIRTY" ]]; then
  printf '%s[错误]%s 工作区存在未提交改动，已中止以保护你的本地修改：\n' "$RED" "$RESET" >&2
  git status --short >&2
  exit 1
fi

if [[ -n "$UNTRACKED_FILES" ]]; then
  if [[ "$DEPLOY" -eq 1 || "$SYNC_ONLY" -eq 1 ]]; then
    if [[ "$SYNC_ONLY" -eq 1 ]]; then
      warn "仓库目录存在未跟踪文件，--sync-only 忽略它们继续执行："
    else
      warn "仓库目录存在未跟踪文件，部署模式忽略它们继续执行："
    fi
    printf '%s\n' "$UNTRACKED_FILES" | awk '{ print "       ?? " $0 }' >&2
    info "如需清理，请先确认内容：git status --short；确认无用再删除或移出仓库。"
  else
    printf '%s[错误]%s 工作区存在未跟踪文件，已中止（避免漏提交新文件后直接部署）：\n' "$RED" "$RESET" >&2
    git status --short >&2
    printf '%s\n' \
      "提示：需要提交请 git add 后 commit；临时文件请删除或移出仓库。" \
      "      部署机可在仓库根目录 touch .deploy 后无参数运行，未跟踪文件将只告警不阻断。" >&2
    exit 1
  fi
fi

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[[ "$CURRENT_BRANCH" == "$BRANCH" ]] \
  || die "当前分支为 ${CURRENT_BRANCH}，目标分支为 ${BRANCH}；请先执行 git checkout ${BRANCH}。"

ORIGIN_URL="$(git remote get-url "$ORIGIN" 2>/dev/null || true)"
if [[ -z "$ORIGIN_URL" ]]; then
  if [[ "$DEPLOY" -eq 1 ]]; then
    die "未配置拉取源远端 ${ORIGIN}，无法继续。"
  else
    die "未配置推送目标远端 ${ORIGIN}，无法 push。"
  fi
fi

# 仅在使用 upstream 时才校验其配置；部署模式从 origin 拉取时无需 upstream。
if [[ "$NEEDS_UPSTREAM" -eq 1 ]]; then
  [[ -n "$UPSTREAM_URL" ]] || die "UPSTREAM_URL 不能为空。"
  [[ "$UPSTREAM_URL" != "$ORIGIN_URL" ]] \
    || die "UPSTREAM_URL 与 $ORIGIN 地址相同，请检查配置后重试。"
fi

# 只读地探测 upstream 远端当前状态，据此决定 add / set-url / skip。
# 部署模式从 origin 拉取时完全不碰 upstream。
UPSTREAM_CMD=()
if [[ "$NEEDS_UPSTREAM" -eq 1 ]]; then
  UPSTREAM_CURRENT_URL="$(git remote get-url upstream 2>/dev/null || true)"
  UPSTREAM_ACTION="skip"
  if [[ -z "$UPSTREAM_CURRENT_URL" ]]; then
    UPSTREAM_ACTION="add"
  elif [[ "$UPSTREAM_CURRENT_URL" != "$UPSTREAM_URL" ]]; then
    UPSTREAM_ACTION="set-url"
  fi
  case "$UPSTREAM_ACTION" in
    add)     UPSTREAM_CMD=(git remote add upstream "$UPSTREAM_URL") ;;
    set-url) UPSTREAM_CMD=(git remote set-url upstream "$UPSTREAM_URL") ;;
  esac
fi

# 部署模式前置校验：本地不得存在 origin/main..HEAD 独有提交（零副作用只读检查）。
# bootstrap 同样要求无本地独有提交，确保 reset --hard 不会丢弃任何本地工作。
check_no_local_only_commits() {
  local count
  if ! git rev-parse --verify --quiet "${SYNC_REF}^{commit}" >/dev/null 2>&1; then
    die "缺少本地远端跟踪引用 ${SYNC_REF}，请先执行一次 fetch 或检查 ${ORIGIN} 远端配置。"
  fi
  count="$(git rev-list --count "${SYNC_REF}..HEAD" 2>/dev/null || printf '1\n')"
  if [[ "$count" != "0" ]]; then
    if [[ "$BOOTSTRAP" -eq 1 ]]; then
      die "本地存在 ${count} 个 ${SYNC_REF}..HEAD 独有提交，--bootstrap 拒绝丢弃本地提交；请先备份并处理这些提交。"
    fi
    die "本地存在 ${count} 个 ${SYNC_REF}..HEAD 独有提交，拒绝自动对齐以免覆盖部署机本地提交。请先备份并手动处理这些提交（查看：git log --oneline ${SYNC_REF}..HEAD）：需要保留的请合并/cherry-pick，确认为误提交或旧分叉且可丢弃的请先备份再手动 git reset --hard ${SYNC_REF}；本地无独有提交后再执行 bash auto-update.sh --bootstrap 或等待下一轮 cron 自动对齐。"
  fi
}

if [[ "$DEPLOY" -eq 1 ]]; then
  check_no_local_only_commits
fi

info "项目根目录：$SCRIPT_DIR"
info "当前分支：${CURRENT_BRANCH}（已跟踪文件无未提交改动）"
if [[ "$DEPLOY" -eq 1 ]]; then
  info "运行模式：部署模式（--deploy），fork 单一真源 = ${SYNC_REF}，不 merge upstream、不 push。"
  if [[ "$BOOTSTRAP" -eq 1 ]]; then
    info "一次性对齐：--bootstrap（无本地独有提交，将 reset --hard ${SYNC_REF} 并重建容器）。"
  elif [[ "$IF_UPDATED" -eq 1 ]]; then
    info "更新检测：--if-updated（已最新时跳过合并与 Docker 重建）。"
  fi
  info "拉取来源：$SYNC_REMOTE -> ${ORIGIN_URL}（公开 fork，匿名只读）"
else
  info "推送目标：$ORIGIN -> $ORIGIN_URL"
  info "上游来源：${UPSTREAM_URL}（只读，永不 push）"
  if [[ "$SYNC_ONLY" -eq 1 ]]; then
    info "运行模式：仅同步模式（--sync-only，fork 生产端），只做 upstream → fork 的 git 同步，永不启动 Docker。"
    info "更新检测：--if-updated 已隐含（已最新时跳过合并与推送）。"
  elif [[ "$IF_UPDATED" -eq 1 ]]; then
    info "更新检测：--if-updated（已最新时跳过合并、推送与 Docker 重建）。"
  fi
fi

# ---- 检查 / dry-run 模式：只看不碰 ----------------------------------------
if [[ "$DRY_RUN" -eq 1 ]]; then
  step "前置检查通过。以下为将要执行的命令（检查模式零副作用：不修改仓库、不 fetch、不 push、不启动容器）："
  if [[ "$DEPLOY" -eq 1 ]]; then
    printf '  1) （跳过）upstream 远端配置与合并（部署模式只认 %s 单一真源）。\n' "$SYNC_REF"
    printf '  2) git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 fetch --no-tags %s +refs/heads/%s:refs/remotes/%s/%s（最多 3 次重试）\n' \
      "$SYNC_REMOTE" "$BRANCH" "$SYNC_REMOTE" "$BRANCH"
    printf '  3) 校验本地无 %s..HEAD 独有提交；若有则拒绝自动对齐并提示先备份/手动处理本地提交\n' "$SYNC_REF"
    if [[ "$BOOTSTRAP" -eq 1 ]]; then
      print_cmd 4 git reset --hard "$SYNC_REF"
    else
      if [[ "$IF_UPDATED" -eq 1 ]]; then
        printf '  4a) git merge-base --is-ancestor %s HEAD → 是则跳过合并与 Docker 重建\n' "$SYNC_REF"
      fi
      print_cmd 4 git merge --ff-only "$SYNC_REF"
    fi
    print_cmd 5 bash "$COMPOSE_SCRIPT" up -d --build
    printf '  6) 构建失败时：git reset --hard "$PRE_HEAD" 回滚 HEAD 与运行中镜像一致，下一轮 cron 重试\n'
    printf '  7) best-effort 只读探测 upstream/main 滞后并仅告警（不自动合并）\n'
  else
    if ((${#UPSTREAM_CMD[@]} > 0)); then
      print_cmd 1 "${UPSTREAM_CMD[@]}"
    else
      printf '  1) （跳过）upstream 远端已存在且 URL 一致，无需配置。\n'
    fi
    print_cmd 2 git fetch "$SYNC_REMOTE"
    print_cmd 3 git merge --no-edit "$SYNC_REF"
    print_cmd 4 git push "$ORIGIN" "$BRANCH"
    if [[ "$SYNC_ONLY" -eq 1 ]]; then
      printf '  5) 跳过 Docker 启动（--sync-only：只做 git 同步，绝不调用 compose.sh）。\n'
      if [[ "$IF_UPDATED" -eq 1 ]]; then
        printf '  3a) --if-updated（隐含）：%s 已包含于 HEAD 且 HEAD == %s/%s 时输出「已是最新版本」并退出 0\n' \
          "$SYNC_REF" "$ORIGIN" "$BRANCH"
      fi
      printf '  4a) push 被拒时：fetch %s/%s（最多 3 次）→ 若其为 HEAD 祖先则合并 → 重试一次 push\n' \
        "$ORIGIN" "$BRANCH"
      printf '  6) 打印新旧 HEAD，跳过 compose 与 Docker 访问地址提示\n'
    else
      print_cmd 5 bash "$COMPOSE_SCRIPT" up -d --build
    fi
  fi
  printf '\n'
  info "安全约束："
  info "  - upstream 仅作为完整模式 / 仅同步模式的只读来源，脚本中不存在任何向 upstream 的 push。"
  if [[ "$DEPLOY" -eq 1 ]]; then
    info "  - 部署模式只从 ${SYNC_REF} 快进对齐（不 push），绝不 git merge upstream/main。"
    info "  - 构建失败回滚 HEAD，避免 --if-updated 因 HEAD 已前进而永久跳过重建。"
    if [[ "$AUTO_DEPLOY_MARKER" -eq 1 ]]; then
      info "  - 本次部署模式由仓库根目录的 .deploy 标记文件自动触发（可用 --full 覆盖）。"
    fi
  elif [[ "$SYNC_ONLY" -eq 1 ]]; then
    info "  - --sync-only 只做 git 同步：绝不调用 compose.sh，绝不启动 Docker。"
    info "  - 一旦合并冲突，立即 git merge --abort 并停止，不会 push。"
    info "  - 忽略仓库根目录的 .deploy 标记文件（缺省模式就是仅同步）。"
  else
    info "  - 只有 fetch + merge + push 全部成功后才会启动 Docker。"
    info "  - 一旦合并冲突，立即 git merge --abort 并停止，不会 push / 启动容器。"
  fi
  printf '\n'
  info "真实执行：bash \"$SCRIPT_DIR/sync-and-start.sh\"${DEPLOY_ARG}"
  if [[ "$AUTO_DEPLOY_MARKER" -eq 1 ]]; then
    info "（上述部署模式由 .deploy 标记文件自动触发，无需显式传 --deploy。）"
  fi
  exit 0
fi

# ---- 1. 幂等配置 upstream 远端（仅默认模式） -------------------------------
if [[ "$NEEDS_UPSTREAM" -eq 0 ]]; then
  step "跳过 upstream 远端配置（部署模式以 ${SYNC_REF} 为单一真源）。"
else
  step "配置 upstream 远端（只读来源）..."
  if ((${#UPSTREAM_CMD[@]} > 0)); then
    "${UPSTREAM_CMD[@]}"
    ok "upstream 远端已配置：$UPSTREAM_URL"
  else
    ok "upstream 远端已存在且 URL 一致，跳过配置。"
  fi
fi

# ---- 2. fetch（部署模式只取 origin/main；默认模式只取 upstream/main） ------
# 只取目标分支、不取标签与 PR refs，减少弱网环境下传输量；
# 对 SSL EOF / 连接重置等瞬时网络错误做有限重试，并设置低速超时避免无限挂起。
FETCH_MAX_ATTEMPTS="${FETCH_MAX_ATTEMPTS:-3}"
FETCH_RETRY_DELAY="${FETCH_RETRY_DELAY:-5}"
FETCH_LOW_SPEED_LIMIT="${FETCH_LOW_SPEED_LIMIT:-1000}"
FETCH_LOW_SPEED_TIME="${FETCH_LOW_SPEED_TIME:-30}"
SYNC_BRANCH="${SYNC_REF#${SYNC_REMOTE}/}"
[[ "$SYNC_BRANCH" != "$SYNC_REF" ]] || SYNC_BRANCH="$BRANCH"

step "从 ${SYNC_REMOTE} 获取最新提交（分支 ${SYNC_BRANCH}）..."
FETCH_OK=0
for ((FETCH_ATTEMPT=1; FETCH_ATTEMPT<=FETCH_MAX_ATTEMPTS; FETCH_ATTEMPT++)); do
  if GIT_TERMINAL_PROMPT=0 git \
      -c "http.lowSpeedLimit=${FETCH_LOW_SPEED_LIMIT}" \
      -c "http.lowSpeedTime=${FETCH_LOW_SPEED_TIME}" \
      fetch --no-tags "$SYNC_REMOTE" \
        "+refs/heads/${SYNC_BRANCH}:refs/remotes/${SYNC_REMOTE}/${SYNC_BRANCH}"; then
    FETCH_OK=1
    break
  fi
  if ((FETCH_ATTEMPT < FETCH_MAX_ATTEMPTS)); then
    warn "第 ${FETCH_ATTEMPT}/${FETCH_MAX_ATTEMPTS} 次 fetch 失败，${FETCH_RETRY_DELAY} 秒后重试..."
    sleep "$FETCH_RETRY_DELAY"
  fi
done
if [[ "$FETCH_OK" -ne 1 ]]; then
  if [[ "$NEEDS_UPSTREAM" -eq 1 ]]; then
    die "git fetch $SYNC_REMOTE 失败（已重试 ${FETCH_MAX_ATTEMPTS} 次），请检查网络或上游地址：$UPSTREAM_URL"
  else
    die "git fetch $SYNC_REMOTE 失败（已重试 ${FETCH_MAX_ATTEMPTS} 次），请检查网络或远端地址：$ORIGIN_URL"
  fi
fi
ok "fetch 完成。"

if ! git rev-parse --verify --quiet "${SYNC_REF}^{commit}" >/dev/null; then
  if [[ "$DEPLOY" -eq 1 ]]; then
    die "找不到合并来源 ${SYNC_REF}，请检查拉取源与分支名。"
  else
    die "找不到合并来源 ${SYNC_REF}，请检查 UPSTREAM_REF 或上游分支名。"
  fi
fi

# fetch 更新了 origin/main 之后再复核一次无本地独有提交。
if [[ "$DEPLOY" -eq 1 ]]; then
  check_no_local_only_commits
fi

# ---- 3. 可选：已最新检测（必须在 fetch + ref + 本地分叉校验之后） ----------
# 用「合并来源是否已是 HEAD 的祖先」判断，避免无意义重复重建容器。
if [[ "$IF_UPDATED" -eq 1 ]]; then
  CURRENT_HEAD="$(git rev-parse HEAD)"
  LATEST_HEAD="$(git rev-parse "${SYNC_REF}^{commit}")"
  if git merge-base --is-ancestor "$LATEST_HEAD" "$CURRENT_HEAD"; then
    if [[ "$DEPLOY" -eq 1 ]]; then
      ok "已是最新版本（${SYNC_REF} 已包含于 ${CURRENT_HEAD:0:12}），跳过合并与 Docker 重建。"
      if declare -F au_probe_upstream_lag >/dev/null 2>&1; then
        au_probe_upstream_lag "$SYNC_REF" || true
      fi
      exit 0
    fi
    ORIGIN_HEAD="$(git rev-parse "${ORIGIN}/${BRANCH}^{commit}" 2>/dev/null || true)"
    if [[ "$CURRENT_HEAD" == "$ORIGIN_HEAD" ]]; then
      if [[ "$SYNC_ONLY" -eq 1 ]]; then
        ok "已是最新版本（${CURRENT_HEAD:0:12}）：上游无新提交且 fork 已推送，跳过合并与推送（--sync-only，不做 Docker）。"
      else
        ok "已是最新版本（${CURRENT_HEAD:0:12}）且本地已推送，跳过合并、推送与 Docker 重建。"
      fi
      exit 0
    fi
  fi
  info "检测到新版本或本地待推送提交（当前 ${CURRENT_HEAD:0:12}，来源 ${LATEST_HEAD:0:12}），继续同步。"
fi

# ---- 4. 对齐（记录对齐前 HEAD，作为构建失败回滚目标） ---------------------
PRE_HEAD="$(git rev-parse HEAD)"
if [[ "$DEPLOY" -eq 1 ]]; then
  if [[ "$BOOTSTRAP" -eq 1 ]]; then
    step "一次性对齐到 ${SYNC_REF}（--bootstrap，策略：reset --hard）..."
    if ! git reset --hard "$SYNC_REF"; then
      die "git reset --hard ${SYNC_REF} 失败，仓库未对齐；原 HEAD=${PRE_HEAD:0:12}。"
    fi
    ok "已对齐到 ${SYNC_REF}（对齐前 HEAD：${PRE_HEAD:0:12}）。"
  else
    step "快进对齐 ${SYNC_REF} 到 ${BRANCH}（策略：merge --ff-only）..."
    if ! git merge --ff-only "$SYNC_REF"; then
      printf '%s[错误]%s 快进对齐失败（本地存在独有提交或历史已分叉），已停止后续步骤。\n' \
        "$RED" "$RESET" >&2
      if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
        git merge --abort 2>/dev/null || true
      fi
      printf '%s\n' \
        "处理建议：" \
        "  1) 查看本地独有提交：git log --oneline ${SYNC_REF}..HEAD" \
        "  2) 备份并手动处理：保留用 merge/cherry-pick；可丢弃的先备份再 git reset --hard ${SYNC_REF}" \
        "  3) --bootstrap 同样拒绝丢弃本地独有提交，请勿直接执行；本地无独有提交后再跑：" \
        "     bash \"$SCRIPT_DIR/sync-and-start.sh\"${DEPLOY_ARG}" >&2
      exit 1
    fi
    ok "快进对齐完成（对齐前 HEAD：${PRE_HEAD:0:12}）。"
  fi
else
  step "合并 $SYNC_REF 到 ${BRANCH}（策略：merge）..."
  if ! git merge --no-edit "$SYNC_REF"; then
    printf '%s[错误]%s 合并失败或存在冲突，已中止后续步骤（不会 push，也不会启动 Docker）。\n' \
      "$RED" "$RESET" >&2

    CONFLICT_FILES="$(git diff --name-only --diff-filter=U 2>/dev/null || true)"
    if [[ -n "$CONFLICT_FILES" ]]; then
      printf '冲突文件：\n%s\n' "$CONFLICT_FILES" >&2
    fi

    if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
      if git merge --abort; then
        warn "已执行 git merge --abort，仓库回滚到合并前状态。"
      else
        warn "git merge --abort 未能完成，请先手动执行：git merge --abort"
      fi
    fi

    POST_MERGE_HEAD="$(git rev-parse HEAD 2>/dev/null || true)"
    if [[ "$POST_MERGE_HEAD" != "$PRE_HEAD" ]]; then
      warn "当前 HEAD 与合并前不一致；如需彻底回退可执行：git reset --hard $PRE_HEAD"
    fi

    printf '%s\n' \
      "手动处理建议：" \
      "  1) 查看状态：git status" \
      "  2) 解决冲突后提交：git add <文件> && git commit" \
      "  3) 或放弃合并：git merge --abort" \
      "  4) 处理完成后重跑：bash \"$SCRIPT_DIR/sync-and-start.sh\"${DEPLOY_ARG}" >&2
    exit 1
  fi
  ok "合并完成（合并前 HEAD：${PRE_HEAD:0:12}）。"
fi

# [FORK] --sync-only 的 push 被拒恢复：远端 fork 有新提交（例如另一台机器先推了）时，
# 先拉取 origin/main，非 HEAD 祖先则合并（冲突立即 abort），然后重试一次 push。
recover_sync_only_push() {
  local attempt ok=0
  for ((attempt=1; attempt<=3; attempt++)); do
    if GIT_TERMINAL_PROMPT=0 git \
        -c "http.lowSpeedLimit=${FETCH_LOW_SPEED_LIMIT}" \
        -c "http.lowSpeedTime=${FETCH_LOW_SPEED_TIME}" \
        fetch --no-tags "$ORIGIN" \
          "+refs/heads/${BRANCH}:refs/remotes/${ORIGIN}/${BRANCH}"; then
      ok=1
      break
    fi
    if ((attempt < 3)); then
      warn "第 ${attempt}/3 次 fetch ${ORIGIN}/${BRANCH} 失败，${FETCH_RETRY_DELAY} 秒后重试..."
      sleep "$FETCH_RETRY_DELAY"
    fi
  done
  if [[ "$ok" -ne 1 ]]; then
    warn "无法从 ${ORIGIN} 拉取最新 ${BRANCH}，放弃 push 恢复。"
    return 1
  fi

  local remote_ref="${ORIGIN}/${BRANCH}"
  if ! git merge-base --is-ancestor "$remote_ref" HEAD; then
    step "远端 ${remote_ref} 不是当前 HEAD 的祖先，先合并再重试 push..."
    if ! git merge --no-edit "$remote_ref"; then
      local conflicts
      conflicts="$(git diff --name-only --diff-filter=U 2>/dev/null || true)"
      if [[ -n "$conflicts" ]]; then
        printf '冲突文件：\n%s\n' "$conflicts" >&2
      fi
      if git rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
        git merge --abort 2>/dev/null || true
      fi
      warn "合并 ${remote_ref} 失败或存在冲突，已中止合并。请在 Mac 上手工解决冲突后再 push。"
      return 1
    fi
    ok "已合并 ${remote_ref}。"
  fi

  if git push "$ORIGIN" "$BRANCH"; then
    return 0
  fi
  return 1
}

# ---- 5. push：仅默认模式推到自己的 fork -----------------------------------
if [[ "$DEPLOY" -eq 1 ]]; then
  step "跳过 push（部署模式：部署机无 Git 写凭据，不向 ${ORIGIN} 推送）。"
else
  step "推送 $BRANCH 到 ${ORIGIN}（唯一允许的 push 目标）..."
  if ! git push "$ORIGIN" "$BRANCH"; then
    if [[ "$SYNC_ONLY" -eq 1 ]]; then
      step "push 被拒绝，尝试 fetch + 合并 ${ORIGIN}/${BRANCH} 后重试一次..."
      if ! recover_sync_only_push; then
        die "推送到 $ORIGIN/$BRANCH 失败（已尝试合并 ${ORIGIN}/${BRANCH} 后重试一次）。合并结果仍保留在本地 HEAD=$(git rev-parse --short HEAD 2>/dev/null || printf 'unknown')；请检查网络/凭据或手工解决冲突后重跑。"
      fi
      ok "推送完成（重试成功）：$ORIGIN/$BRANCH"
    else
      die "推送到 $ORIGIN/$BRANCH 失败。本地代码尚未同步到你的 fork，因此不会启动 Docker（避免版本不一致）。请检查权限/网络后重跑本脚本；合并结果已保留在本地。"
    fi
  else
    ok "推送完成：$ORIGIN/$BRANCH"
  fi
fi

# ---- 6. 通过 compose.sh 启动 Docker；部署模式构建失败立即回滚 HEAD --------
if [[ "$SYNC_ONLY" -eq 1 ]]; then
  step "已跳过 Docker 启动（--sync-only：只做 upstream → fork 的 git 同步）。"
else
  step "通过 ${COMPOSE_SCRIPT} 启动 Docker（up -d --build）..."
  if ! bash "$COMPOSE_SCRIPT" up -d --build; then
    if [[ "$DEPLOY" -eq 1 ]]; then
      warn "Docker 构建/启动失败，回滚 HEAD 到 ${PRE_HEAD:0:12} 以保持与运行中镜像一致。"
      if git reset --hard "$PRE_HEAD"; then
        die "Docker 启动失败，HEAD 已回滚到 ${PRE_HEAD:0:12}；下一轮 cron 将自动重试。"
      fi
      die "Docker 启动失败且 HEAD 回滚失败：请手动执行 git reset --hard $PRE_HEAD"
    else
      die "Docker 启动失败。代码同步已完成，可稍后手动重试：bash \"$COMPOSE_SCRIPT\" up -d --build"
    fi
  fi
  ok "Docker 容器已启动。"
fi

# ---- 7. 输出访问方式 + best-effort 上游滞后探测 ----------------------------
if [[ "$SYNC_ONLY" -eq 1 ]]; then
  POST_HEAD="$(git rev-parse HEAD 2>/dev/null || printf '')"
  printf '\n%s[成功]%s 上游同步完成（--sync-only：upstream → fork，未启动 Docker）！\n' "$GREEN" "$RESET"
  printf '同步前 HEAD：%s\n' "${PRE_HEAD:0:12}"
  printf '同步后 HEAD：%s\n' "${POST_HEAD:0:12}"
  exit 0
fi

ENV_PORT="$(sed -nE 's/^[[:space:]]*PORT[[:space:]]*=[[:space:]]*([^#[:space:]]+).*/\1/p' \
  "$SCRIPT_DIR/.env" 2>/dev/null | tail -n 1 | tr -d '"' || true)"
PORT="${ENV_PORT:-3007}"

if [[ "$DEPLOY" -eq 1 ]]; then
  printf '\n%s[成功]%s 拉取与启动全部完成（部署模式：单一真源 %s，未推送）！\n' \
    "$GREEN" "$RESET" "$SYNC_REF"
  if declare -F au_probe_upstream_lag >/dev/null 2>&1; then
    au_probe_upstream_lag "$SYNC_REF" || true
  fi
else
  printf '\n%s[成功]%s 同步与启动全部完成！\n' "$GREEN" "$RESET"
fi
printf '访问地址：http://localhost:%s\n' "$PORT"
printf '查看日志：bash "%s/compose.sh" logs -f\n' "$SCRIPT_DIR"
printf '容器状态：bash "%s/compose.sh" ps\n' "$SCRIPT_DIR"
