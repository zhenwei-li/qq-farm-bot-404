#!/usr/bin/env bash
# 一键同步上游（只读）+ 推送到自己的 fork + 启动 Docker。
# 部署模式（--deploy / -d / --server）：跳过 push，从 origin（公开 fork）拉取最新代码并启动 Docker，
# 适用于没有（也不需要）Git 写凭据的部署机（iStoreOS / OpenWrt / busybox）。
# 公开仓库的 git fetch 是匿名读操作，无需凭据；push 才需要写凭据，而部署模式不 push。
# 仓库根目录存在 .deploy 标记文件时，无参数运行即自动进入部署模式（显式参数 --full 可覆盖）。
#
# 安全原则：
#   1. upstream 永远只是 fetch 来源，任何情况下都不会向 upstream push。
#   2. 默认模式唯一允许的 push 目标是 ${ORIGIN}（用户自己的 fork）；部署模式下不 push。
#   3. 默认模式下，只有 fetch + merge + push 全部成功才会启动容器，避免本地与线上版本不一致；
#      部署模式下，只有 fetch + merge 全部成功才启动容器。
#   4. 合并冲突立即 abort 并停止，不 push、不启动 Docker。

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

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
DEPLOY_ARG=""
PRE_MERGE_HEAD=""

# 拉取源 / 合并来源：默认模式固定 upstream；部署模式默认 origin（公开 fork，匿名可读）。
# NEEDS_UPSTREAM 决定是否配置与校验 upstream 远端，默认模式恒为 1。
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

默认（无参数）：执行完整的一键流程
  1. 校验项目根目录 / 工作区干净 / 当前分支
  2. 幂等配置 upstream remote（只读来源）
  3. git fetch upstream
  4. git merge --no-edit upstream/main（冲突则 abort 并停止）
  5. git push origin main（只推自己的 fork）
  6. bash ./compose.sh up -d --build

部署模式（--deploy / -d / --server）：适用于无 Git 写凭据的部署机，跳过 push
  1. 校验项目根目录 / 工作区干净 / 当前分支
  2. 跳过 upstream remote 配置（不依赖 upstream）
  3. git fetch origin（公开 fork，匿名读，无需凭据）
  4. git merge --no-edit origin/main（冲突则 abort 并停止）
  5. bash ./compose.sh up -d --build
  说明：不执行 git push；默认从 origin(fork) 拉取，可用 SYNC_SOURCE=upstream 切换。
  工作区：已跟踪文件有未提交改动仍会中止；未跟踪文件（临时文件/误建文件）只告警不阻断。

自动部署模式（仓库根目录的 .deploy 标记文件）：存在该文件且无参数运行时，自动进入
  部署模式（等同于 --deploy，从 origin 拉取，不 push），无需每次敲 --deploy。
  显式参数优先于标记文件；--full/--no-deploy 可强制回到完整模式（仍只 push origin）。

选项:
  -h, --help            显示本帮助
  -c, --check, --dry-run 仅做前置检查并打印将要执行的命令，不修改仓库、
                        不 fetch、不 push、不启动容器（安全审查用）
  -d, --deploy, --server 部署机模式：从 origin(fork) 拉取最新代码并启动，不 push
  --full, --no-deploy    强制完整模式：即使存在 .deploy 标记文件也 push origin（标记文件逃生口）
  --if-updated, --auto   fetch 后若 HEAD 与合并来源完全相同，跳过 merge/push/Docker 并退出 0；
                        适合 cron 定时检测，仅在 fork 有新提交时重建容器。
                        --check 不 fetch，因此无法预判是否最新，仍只打印命令。

可用同名环境变量覆盖配置:
  UPSTREAM_URL  上游地址（默认 https://github.com/muyuewang/qq-farm-bot-404）
  UPSTREAM_REF  合并来源（默认 upstream/main；SYNC_SOURCE=upstream 时部署模式也用它）
  BRANCH        目标分支（默认 main）
  ORIGIN        推送目标远端（默认 origin；部署模式下作为拉取来源）
  SYNC_SOURCE   部署模式拉取源：origin（默认）| upstream

安全约束: upstream 仅作为只读来源，脚本中不存在任何向 upstream 的 push。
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
    *)
      printf '%s[错误]%s 未知参数：%s\n' "$RED" "$RESET" "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

# ---- .deploy 标记文件自动检测 ----------------------------------------------
# 仅当命令行没有显式指定模式时才看标记文件；显式参数永远优先于标记文件。
# 标记文件只认仓库根目录（$SCRIPT_DIR/.deploy），且由 .gitignore 忽略、不入库。
if [[ "$DEPLOY_EXPLICIT" -eq 0 && -f "$SCRIPT_DIR/.deploy" ]]; then
  DEPLOY=1
  AUTO_DEPLOY_MARKER=1
  printf '[信息] 检测到 .deploy 标记文件，自动进入部署模式（从 origin 拉取，不 push）。\n'
fi

# ---- 按模式确定拉取源（任何仓库操作之前完成） ------------------------------
if [[ "$DEPLOY" -eq 1 ]]; then
  DEPLOY_ARG=" --deploy"
  case "$SYNC_SOURCE" in
    origin)
      SYNC_REMOTE="$ORIGIN"
      SYNC_REF="${ORIGIN}/${BRANCH}"
      NEEDS_UPSTREAM=0
      ;;
    upstream)
      SYNC_REMOTE="upstream"
      SYNC_REF="$UPSTREAM_REF"
      NEEDS_UPSTREAM=1
      ;;
    *)
      die "SYNC_SOURCE 只能是 origin 或 upstream，当前值：$SYNC_SOURCE"
      ;;
  esac
fi

# ---- 前置检查 --------------------------------------------------------------
step "检查运行环境..."

if [[ "$SCRIPT_DIR" == "/" || ! -f "$SCRIPT_DIR/package.json" ]] \
    || ! grep -Eq '"name"[[:space:]]*:[[:space:]]*"qq-farm-bot-ui"' "$SCRIPT_DIR/package.json"; then
  die "$SCRIPT_DIR 不是 qq-farm-bot 项目根目录，拒绝执行。"
fi

command -v git >/dev/null 2>&1 || die "未找到 git 命令，无法继续。"
command -v docker >/dev/null 2>&1 || die "未找到 docker 命令，无法启动容器。"
[[ -f "$SCRIPT_DIR/compose.sh" ]] || die "缺少 $SCRIPT_DIR/compose.sh，无法启动容器。"

cd "$SCRIPT_DIR"

[[ "$(git rev-parse --is-inside-work-tree 2>/dev/null || true)" == "true" ]] \
  || die "当前目录不是 git 工作区。"
WORKTREE_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[[ "$WORKTREE_ROOT" == "$SCRIPT_DIR" ]] \
  || die "git 仓库根目录为 ${WORKTREE_ROOT}，与脚本所在目录 $SCRIPT_DIR 不一致，拒绝执行。"

# 工作区保护：
#   - 已跟踪文件的任何未提交改动（修改/暂存/删除/冲突）一律中止，避免合并覆盖本地修改。
#   - 允许脚本自身处于未跟踪/已修改状态（用户刚拿到脚本时还没 git add），也允许仓库根目录
#     的 .deploy 标记文件（否则首次创建标记文件时会被当成未提交改动而中止，形成死循环）。
#   - 未跟踪文件：完整模式（默认，会 push）下仍然中止，提醒别漏提交新文件；
#     部署模式下只告警不阻断（部署机不产生源码，临时文件/误建文件不该挡住部署）。
#     若未跟踪文件与合入内容重名，git merge 自身会安全报错中止，不会覆盖文件。
# 按 porcelain 逐行解析，避免误伤子目录中同名文件或其他前缀相同的文件。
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
    if [[ "$path" == "$SCRIPT_REL_PATH" || "$path" == ".deploy" ]]; then
      continue
    fi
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
  if [[ "$DEPLOY" -eq 1 ]]; then
    warn "仓库目录存在未跟踪文件，部署模式忽略它们继续执行："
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
  if [[ "$DEPLOY" -eq 1 && "$NEEDS_UPSTREAM" -eq 0 ]]; then
    die "未配置拉取源远端 ${ORIGIN}，无法继续。"
  elif [[ "$DEPLOY" -eq 1 ]]; then
    die "未配置远端 ${ORIGIN}，无法校验 origin 与 upstream 地址不同。"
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

info "项目根目录：$SCRIPT_DIR"
info "当前分支：${CURRENT_BRANCH}（已跟踪文件无未提交改动）"
if [[ "$DEPLOY" -eq 1 ]]; then
  info "运行模式：部署模式（--deploy），从 ${SYNC_REMOTE} 拉取，不 push。"
  if [[ "$IF_UPDATED" -eq 1 ]]; then
    info "更新检测：--if-updated（已最新时跳过合并、推送与 Docker 重建）。"
  fi
  if [[ "$NEEDS_UPSTREAM" -eq 0 ]]; then
    info "拉取来源：$SYNC_REMOTE -> ${ORIGIN_URL}（公开 fork，匿名只读）"
  else
    info "拉取来源：$SYNC_REMOTE -> ${UPSTREAM_URL}（只读，永不 push）"
  fi
else
  info "推送目标：$ORIGIN -> $ORIGIN_URL"
  info "上游来源：${UPSTREAM_URL}（只读，永不 push）"
  if [[ "$IF_UPDATED" -eq 1 ]]; then
    info "更新检测：--if-updated（已最新时跳过合并、推送与 Docker 重建）。"
  fi
fi

# ---- 检查 / dry-run 模式：只看不碰 ----------------------------------------
if [[ "$DRY_RUN" -eq 1 ]]; then
  step "前置检查通过。以下为将要执行的命令（检查模式不会修改仓库、不 fetch、不 push、不启动容器）："
  if [[ "$NEEDS_UPSTREAM" -eq 0 ]]; then
    printf '  1) （跳过）upstream 远端配置（部署模式从 %s 拉取，不依赖 upstream）。\n' "$SYNC_REMOTE"
  elif ((${#UPSTREAM_CMD[@]} > 0)); then
    print_cmd 1 "${UPSTREAM_CMD[@]}"
  else
    printf '  1) （跳过）upstream 远端已存在且 URL 一致，无需配置。\n'
  fi
  print_cmd 2 git fetch "$SYNC_REMOTE"
  print_cmd 3 git merge --no-edit "$SYNC_REF"
  if [[ "$DEPLOY" -eq 1 ]]; then
    print_cmd 4 bash "$SCRIPT_DIR/compose.sh" up -d --build
  else
    print_cmd 4 git push "$ORIGIN" "$BRANCH"
    print_cmd 5 bash "$SCRIPT_DIR/compose.sh" up -d --build
  fi
  printf '\n'
  if [[ "$IF_UPDATED" -eq 1 ]]; then
    info "更新检测：--if-updated（检查模式不 fetch，无法预判是否最新）。"
  fi
  info "安全约束："
  info "  - upstream 仅作为只读来源，脚本中不存在任何向 upstream 的 push。"
  if [[ "$DEPLOY" -eq 1 ]]; then
    info "  - 部署模式从 ${SYNC_REMOTE} 拉取（不 push），只有 fetch + merge 成功后才会启动 Docker。"
    if [[ "$AUTO_DEPLOY_MARKER" -eq 1 ]]; then
      info "  - 本次部署模式由仓库根目录的 .deploy 标记文件自动触发（可用 --full 覆盖）。"
    fi
    info "  - 一旦合并冲突，立即 git merge --abort 并停止，不启动容器。"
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

# ---- 1. 幂等配置 upstream 远端（仅使用 upstream 时） -----------------------
if [[ "$NEEDS_UPSTREAM" -eq 0 ]]; then
  step "跳过 upstream 远端配置（部署模式从 ${SYNC_REMOTE} 拉取，不依赖 upstream）。"
else
  step "配置 upstream 远端（只读来源）..."
  if ((${#UPSTREAM_CMD[@]} > 0)); then
    "${UPSTREAM_CMD[@]}"
    ok "upstream 远端已配置：$UPSTREAM_URL"
  else
    ok "upstream 远端已存在且 URL 一致，跳过配置。"
  fi
fi

# ---- 2. fetch（只读远端：默认 upstream；部署模式默认 origin） --------------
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

# ---- 3. 可选：已最新检测（必须在 fetch + ref 校验之后） --------------------
# 用「合并来源是否已是 HEAD 的祖先」判断，而非 HEAD 严格相等：部署机即使带有
# fork 独有提交/合并提交，只要上游没有前进，就不会每 30 分钟重复重建容器。
# 完整模式下若本地还有未推送提交，仍继续走 push，不漏推。
if [[ "$IF_UPDATED" -eq 1 ]]; then
  CURRENT_HEAD="$(git rev-parse HEAD)"
  LATEST_HEAD="$(git rev-parse "${SYNC_REF}^{commit}")"
  if git merge-base --is-ancestor "$LATEST_HEAD" "$CURRENT_HEAD"; then
    if [[ "$DEPLOY" -eq 1 ]]; then
      ok "已是最新版本（${SYNC_REF} 已包含于 ${CURRENT_HEAD:0:12}），跳过合并与 Docker 重建。"
      exit 0
    fi
    ORIGIN_HEAD="$(git rev-parse "${ORIGIN}/${BRANCH}^{commit}" 2>/dev/null || true)"
    if [[ "$CURRENT_HEAD" == "$ORIGIN_HEAD" ]]; then
      ok "已是最新版本（${CURRENT_HEAD:0:12}）且本地已推送，跳过合并、推送与 Docker 重建。"
      exit 0
    fi
  fi
  info "检测到新版本或本地待推送提交（当前 ${CURRENT_HEAD:0:12}，来源 ${LATEST_HEAD:0:12}），继续同步。"
fi

# ---- 4. merge（记录合并前 HEAD，冲突即回滚） -------------------------------
PRE_MERGE_HEAD="$(git rev-parse HEAD)"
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
  if [[ "$POST_MERGE_HEAD" != "$PRE_MERGE_HEAD" ]]; then
    warn "当前 HEAD 与合并前不一致；如需彻底回退可执行：git reset --hard $PRE_MERGE_HEAD"
  fi

  printf '%s\n' \
    "手动处理建议：" \
    "  1) 查看状态：git status" \
    "  2) 解决冲突后提交：git add <文件> && git commit" \
    "  3) 或放弃合并：git merge --abort" \
    "  4) 处理完成后重跑：bash \"$SCRIPT_DIR/sync-and-start.sh\"${DEPLOY_ARG}" >&2
  exit 1
fi
ok "合并完成（合并前 HEAD：${PRE_MERGE_HEAD:0:12}）。"

# ---- 5. push：仅推到自己的 fork，失败则不启动 Docker -----------------------
if [[ "$DEPLOY" -eq 1 ]]; then
  step "跳过 push（部署模式：部署机无 Git 写凭据，不向 ${ORIGIN} 推送）。"
else
  step "推送 $BRANCH 到 ${ORIGIN}（唯一允许的 push 目标）..."
  if ! git push "$ORIGIN" "$BRANCH"; then
    die "推送到 $ORIGIN/$BRANCH 失败。本地代码尚未同步到你的 fork，因此不会启动 Docker（避免版本不一致）。请检查权限/网络后重跑本脚本；合并结果已保留在本地。"
  fi
  ok "推送完成：$ORIGIN/$BRANCH"
fi

# ---- 6. 通过 compose.sh 启动 Docker ----------------------------------------
step "通过 compose.sh 启动 Docker（up -d --build）..."
if ! bash "$SCRIPT_DIR/compose.sh" up -d --build; then
  if [[ "$DEPLOY" -eq 1 ]]; then
    die "Docker 启动失败。代码拉取已完成，可稍后手动重试：bash \"$SCRIPT_DIR/compose.sh\" up -d --build"
  else
    die "Docker 启动失败。代码同步已完成，可稍后手动重试：bash \"$SCRIPT_DIR/compose.sh\" up -d --build"
  fi
fi
ok "Docker 容器已启动。"

# ---- 7. 输出访问方式 --------------------------------------------------------
ENV_PORT="$(sed -nE 's/^[[:space:]]*PORT[[:space:]]*=[[:space:]]*([^#[:space:]]+).*/\1/p' \
  "$SCRIPT_DIR/.env" 2>/dev/null | tail -n 1 | tr -d '"' || true)"
PORT="${ENV_PORT:-3007}"

if [[ "$DEPLOY" -eq 1 ]]; then
  printf '\n%s[成功]%s 拉取与启动全部完成（部署模式：从 %s 拉取，未推送）！\n' \
    "$GREEN" "$RESET" "$SYNC_REMOTE"
else
  printf '\n%s[成功]%s 同步与启动全部完成！\n' "$GREEN" "$RESET"
fi
printf '访问地址：http://localhost:%s\n' "$PORT"
printf '查看日志：bash "%s/compose.sh" logs -f\n' "$SCRIPT_DIR"
printf '容器状态：bash "%s/compose.sh" ps\n' "$SCRIPT_DIR"
