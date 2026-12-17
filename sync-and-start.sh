#!/usr/bin/env bash
# 一键同步上游（只读）+ 推送到自己的 fork + 启动 Docker。
#
# 安全原则：
#   1. upstream 永远只是 fetch 来源，任何情况下都不会向 upstream push。
#   2. 唯一允许的 push 目标是 $ORIGIN（用户自己的 fork）。
#   3. 只有 fetch + merge + push 全部成功，才会启动容器，避免本地与线上版本不一致。
#   4. 合并冲突立即 abort 并停止，不 push、不启动 Docker。

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

# ---- 可覆盖配置（同名环境变量优先级更高） --------------------------------
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/muyuewang/qq-farm-bot-404}"
UPSTREAM_REF="${UPSTREAM_REF:-upstream/main}"
BRANCH="${BRANCH:-main}"
ORIGIN="${ORIGIN:-origin}"

DRY_RUN=0
PRE_MERGE_HEAD=""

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

选项:
  -h, --help            显示本帮助
  -c, --check, --dry-run 仅做前置检查并打印将要执行的命令，不修改仓库、
                        不 fetch、不 push、不启动容器（安全审查用）

可用同名环境变量覆盖配置:
  UPSTREAM_URL  上游地址（默认 https://github.com/muyuewang/qq-farm-bot-404）
  UPSTREAM_REF  合并来源（默认 upstream/main）
  BRANCH        目标分支（默认 main）
  ORIGIN        推送目标远端（默认 origin）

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
    *)
      printf '%s[错误]%s 未知参数：%s\n' "$RED" "$RESET" "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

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

# 工作区保护：允许脚本自身处于未跟踪/已修改状态（用户刚拿到脚本时还没
# git add），但任何其他文件的未提交改动都会中止。按 porcelain 精确路径过滤，
# 避免误伤子目录中同名文件或其他前缀相同的文件。
SCRIPT_REL_PATH="${BASH_SOURCE[0]##*/}"
RAW_STATUS="$(git status --porcelain)"
DIRTY_STATUS=""
if [[ -n "$RAW_STATUS" ]]; then
  DIRTY_STATUS="$(printf '%s\n' "$RAW_STATUS" | awk -v self="$SCRIPT_REL_PATH" '
    {
      path = substr($0, 4)
      parts_count = split(path, parts, " -> ")
      if (parts_count > 1) { path = parts[parts_count] }
      if (path != self) { print }
    }')"
fi
if [[ -n "$DIRTY_STATUS" ]]; then
  printf '%s[错误]%s 工作区存在未提交改动，已中止以保护你的本地修改：\n' "$RED" "$RESET" >&2
  git status --short >&2
  exit 1
fi

CURRENT_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[[ "$CURRENT_BRANCH" == "$BRANCH" ]] \
  || die "当前分支为 ${CURRENT_BRANCH}，目标分支为 ${BRANCH}；请先执行 git checkout ${BRANCH}。"

ORIGIN_URL="$(git remote get-url "$ORIGIN" 2>/dev/null || true)"
[[ -n "$ORIGIN_URL" ]] || die "未配置推送目标远端 ${ORIGIN}，无法 push。"

[[ -n "$UPSTREAM_URL" ]] || die "UPSTREAM_URL 不能为空。"
[[ "$UPSTREAM_URL" != "$ORIGIN_URL" ]] \
  || die "UPSTREAM_URL 与 $ORIGIN 地址相同，请检查配置后重试。"

# 只读地探测 upstream 远端当前状态，据此决定 add / set-url / skip。
UPSTREAM_CURRENT_URL="$(git remote get-url upstream 2>/dev/null || true)"
UPSTREAM_ACTION="skip"
if [[ -z "$UPSTREAM_CURRENT_URL" ]]; then
  UPSTREAM_ACTION="add"
elif [[ "$UPSTREAM_CURRENT_URL" != "$UPSTREAM_URL" ]]; then
  UPSTREAM_ACTION="set-url"
fi

UPSTREAM_CMD=()
case "$UPSTREAM_ACTION" in
  add)     UPSTREAM_CMD=(git remote add upstream "$UPSTREAM_URL") ;;
  set-url) UPSTREAM_CMD=(git remote set-url upstream "$UPSTREAM_URL") ;;
esac

info "项目根目录：$SCRIPT_DIR"
info "当前分支：${CURRENT_BRANCH}（工作区干净）"
info "推送目标：$ORIGIN -> $ORIGIN_URL"
info "上游来源：${UPSTREAM_URL}（只读，永不 push）"

# ---- 检查 / dry-run 模式：只看不碰 ----------------------------------------
if [[ "$DRY_RUN" -eq 1 ]]; then
  step "前置检查通过。以下为将要执行的命令（检查模式不会修改仓库、不 fetch、不 push、不启动容器）："
  if ((${#UPSTREAM_CMD[@]} > 0)); then
    print_cmd 1 "${UPSTREAM_CMD[@]}"
  else
    printf '  1) （跳过）upstream 远端已存在且 URL 一致，无需配置。\n'
  fi
  print_cmd 2 git fetch upstream
  print_cmd 3 git merge --no-edit "$UPSTREAM_REF"
  print_cmd 4 git push "$ORIGIN" "$BRANCH"
  print_cmd 5 bash "$SCRIPT_DIR/compose.sh" up -d --build
  printf '\n'
  info "安全约束："
  info "  - upstream 仅作为只读来源，脚本中不存在任何向 upstream 的 push。"
  info "  - 只有 fetch + merge + push 全部成功后才会启动 Docker。"
  info "  - 一旦合并冲突，立即 git merge --abort 并停止，不会 push / 启动容器。"
  printf '\n'
  info "真实执行：bash \"$SCRIPT_DIR/sync-and-start.sh\""
  exit 0
fi

# ---- 1. 幂等配置 upstream 远端 ---------------------------------------------
step "配置 upstream 远端（只读来源）..."
if ((${#UPSTREAM_CMD[@]} > 0)); then
  "${UPSTREAM_CMD[@]}"
  ok "upstream 远端已配置：$UPSTREAM_URL"
else
  ok "upstream 远端已存在且 URL 一致，跳过配置。"
fi

# ---- 2. fetch（上游只读） ---------------------------------------------------
step "从 upstream 获取最新提交..."
if ! git fetch upstream; then
  die "git fetch upstream 失败，请检查网络或上游地址：$UPSTREAM_URL"
fi
ok "fetch 完成。"

if ! git rev-parse --verify --quiet "${UPSTREAM_REF}^{commit}" >/dev/null; then
  die "找不到合并来源 ${UPSTREAM_REF}，请检查 UPSTREAM_REF 或上游分支名。"
fi

# ---- 3. merge（记录合并前 HEAD，冲突即回滚） --------------------------------
PRE_MERGE_HEAD="$(git rev-parse HEAD)"
step "合并 $UPSTREAM_REF 到 ${BRANCH}（策略：merge）..."

if ! git merge --no-edit "$UPSTREAM_REF"; then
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
    "  4) 处理完成后重跑：bash \"$SCRIPT_DIR/sync-and-start.sh\"" >&2
  exit 1
fi
ok "合并完成（合并前 HEAD：${PRE_MERGE_HEAD:0:12}）。"

# ---- 4. push：仅推到自己的 fork，失败则不启动 Docker -------------------------
step "推送 $BRANCH 到 ${ORIGIN}（唯一允许的 push 目标）..."
if ! git push "$ORIGIN" "$BRANCH"; then
  die "推送到 $ORIGIN/$BRANCH 失败。本地代码尚未同步到你的 fork，因此不会启动 Docker（避免版本不一致）。请检查权限/网络后重跑本脚本；合并结果已保留在本地。"
fi
ok "推送完成：$ORIGIN/$BRANCH"

# ---- 5. 通过 compose.sh 启动 Docker ----------------------------------------
step "通过 compose.sh 启动 Docker（up -d --build）..."
if ! bash "$SCRIPT_DIR/compose.sh" up -d --build; then
  die "Docker 启动失败。代码同步已完成，可稍后手动重试：bash \"$SCRIPT_DIR/compose.sh\" up -d --build"
fi
ok "Docker 容器已启动。"

# ---- 6. 输出访问方式 --------------------------------------------------------
ENV_PORT="$(sed -nE 's/^[[:space:]]*PORT[[:space:]]*=[[:space:]]*([^#[:space:]]+).*/\1/p' \
  "$SCRIPT_DIR/.env" 2>/dev/null | tail -n 1 | tr -d '"' || true)"
PORT="${ENV_PORT:-3007}"

printf '\n%s[成功]%s 同步与启动全部完成！\n' "$GREEN" "$RESET"
printf '访问地址：http://localhost:%s\n' "$PORT"
printf '查看日志：bash "%s/compose.sh" logs -f\n' "$SCRIPT_DIR"
printf '容器状态：bash "%s/compose.sh" ps\n' "$SCRIPT_DIR"
