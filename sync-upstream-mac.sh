#!/usr/bin/env bash
# [FORK] macOS 端「上游 → fork」定时同步器（launchd LaunchAgent 管理脚本）。
#
# 两段式无人值守链路：
#   1) 本机 launchd 每 30 分钟跑一次 `sync-upstream-mac.sh run`：
#      → sync-and-start.sh --sync-only：fetch upstream/main → merge → push origin/main（只做 git，永不启动 Docker）
#   2) 部署机（iStoreOS/OpenWrt）cron 每 30 分钟跑一次 `auto-update.sh`：
#      → sync-and-start.sh --deploy --if-updated：从 origin/main 快进对齐并重建容器
#
# 子命令：
#   (无参数) / install   幂等安装 LaunchAgent 并加载
#   uninstall [--purge]  卸载 LaunchAgent（--purge 额外删除日志与状态文件）
#   status               只读诊断：plist、加载状态、状态文件、日志尾部
#   run                  launchd 实际执行体（取锁 → --sync-only → 写日志与状态）
#   logs [n]             查看同步日志尾部（默认 50 行）
#   -h, --help           显示帮助
#
# 兼容 bash 3.2（禁用关联数组 / mapfile / readarray），不依赖 jq / docker；
# 文件编码 UTF-8、行尾 LF。运行产物（日志/状态）已被 .gitignore 忽略。
#
# 可测试性开关（仅用于测试，正常使用不要设置）：
#   SYNC_UPSTREAM_MAC_DRY_RUN=1  只做校验与 plist 渲染，不调用 launchctl（install 用）
#   SYNC_UPSTREAM_PLATFORM=<str> 覆盖 `uname -s` 的平台检测结果（install 用）
#   SYNC_INTERVAL_SECONDS=<n>    覆盖 StartInterval（默认 1800，最小 60）

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
PLIST_LABEL="com.qq-farm-bot-404.sync-upstream"
PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$PLIST_DIR/$PLIST_LABEL.plist"
SYNC_LOG_FILE="$SCRIPT_DIR/upstream-sync.log"
STATE_FILE="$SCRIPT_DIR/.upstream-sync-state"
LAUNCHD_LOG_FILE="$SCRIPT_DIR/upstream-sync.launchd.log"
SYNC_SCRIPT="$SCRIPT_DIR/sync-and-start.sh"
UPSTREAM_URL_DEFAULT="https://github.com/muyuewang/qq-farm-bot-404"

if [[ -t 2 ]]; then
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

usage() {
  cat <<'EOF'
用法: bash sync-upstream-mac.sh [子命令]

子命令:
  (无参数), install    幂等安装 LaunchAgent 并加载（校验 → 预检凭据 → 渲染 plist → bootstrap）
  uninstall [--purge]  卸载 LaunchAgent；--purge 额外删除同步日志、状态文件与 launchd 日志
  status               只读诊断：plist 路径与存在性、是否已加载、状态文件内容、日志尾部 15 行
  run                  launchd 执行体：取锁 → sync-and-start.sh --sync-only → 写日志与状态文件
  logs [n]             打印 upstream-sync.log 末尾 n 行（默认 50）
  -h, --help           显示本帮助

说明:
  - 本脚本只负责 macOS 侧「上游 → fork」的 git 同步（fetch upstream → merge → push origin），
    永不启动 Docker、不向 upstream push。
  - LaunchAgent 每 30 分钟（StartInterval=1800，可用 SYNC_INTERVAL_SECONDS 覆盖，最小 60）触发一次。
  - 冲突时自动 git merge --abort 并报错退出；处理方式见 README「自动更新（无人值守）」。
  - 同步日志：upstream-sync.log；launchd 标准输出：upstream-sync.launchd.log；状态：.upstream-sync-state。
EOF
}

# 平台检测（测试可用 SYNC_UPSTREAM_PLATFORM 覆盖，避免依赖 uname 打桩）。
detect_platform() {
  if [[ -n "${SYNC_UPSTREAM_PLATFORM:-}" ]]; then
    printf '%s' "$SYNC_UPSTREAM_PLATFORM"
    return 0
  fi
  uname -s 2>/dev/null || printf 'unknown'
}

interval_seconds() {
  local raw="${SYNC_INTERVAL_SECONDS:-1800}"
  case "$raw" in
    ''|*[!0-9]*) raw=1800 ;;
  esac
  if [[ "$raw" -lt 60 ]]; then
    raw=60
  fi
  printf '%s' "$raw"
}

plist_label() {
  printf '%s' "$PLIST_LABEL"
}

# 渲染 plist 到指定路径。
render_plist() {
  local target="$1"
  local interval
  interval="$(interval_seconds)"
  cat > "$target" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${PLIST_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>${SCRIPT_DIR}/sync-upstream-mac.sh</string>
		<string>run</string>
	</array>
	<key>WorkingDirectory</key>
	<string>${SCRIPT_DIR}</string>
	<key>StartInterval</key>
	<integer>${interval}</integer>
	<key>RunAtLoad</key>
	<true/>
	<key>ProcessType</key>
	<string>Background</string>
	<key>LowPriorityIO</key>
	<true/>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>HOME</key>
		<string>${HOME}</string>
		<key>LANG</key>
		<string>en_US.UTF-8</string>
		<key>GIT_TERMINAL_PROMPT</key>
		<string>0</string>
	</dict>
	<key>StandardOutPath</key>
	<string>${LAUNCHD_LOG_FILE}</string>
	<key>StandardErrorPath</key>
	<string>${LAUNCHD_LOG_FILE}</string>
</dict>
</plist>
EOF
}

# ---- install ---------------------------------------------------------------
cmd_install() {
  local platform
  platform="$(detect_platform)"
  step "校验运行环境..."
  if [[ "$platform" != "Darwin" ]]; then
    die "本脚本仅支持 macOS（Darwin + launchd）；当前平台：${platform}。Linux 请改用 cron（auto-update.sh）。"
  fi
  command -v git >/dev/null 2>&1 || die "未找到 git 命令。"
  command -v launchctl >/dev/null 2>&1 || die "未找到 launchctl 命令。"
  if [[ ! -f "$SCRIPT_DIR/package.json" ]] \
      || ! grep -Eq '"name"[[:space:]]*:[[:space:]]*"qq-farm-bot-ui"' "$SCRIPT_DIR/package.json"; then
    die "$SCRIPT_DIR 不是 qq-farm-bot 项目根目录，拒绝安装。"
  fi
  [[ -f "$SYNC_SCRIPT" ]] || die "缺少 ${SYNC_SCRIPT}。"
  if ! grep -q -- '--sync-only' "$SYNC_SCRIPT"; then
    die "$SYNC_SCRIPT 不支持 --sync-only（请先更新该脚本），拒绝安装 LaunchAgent。"
  fi

  local branch
  branch="$(git -C "$SCRIPT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  if [[ "$branch" != "main" ]]; then
    die "当前分支为 ${branch:-unknown}，LaunchAgent 要求仓库停在 main 分支。"
  fi

  local origin_url
  origin_url="$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null || true)"
  if [[ -z "$origin_url" ]]; then
    die "未配置 origin 远端，无法推送 fork。"
  fi
  case "$origin_url" in
    *muyuewang/qq-farm-bot-404*)
      die "origin 指向了上游仓库（${origin_url}），本脚本绝不能向上游推送；请改为自己的 fork。"
      ;;
  esac
  ok "仓库校验通过：${SCRIPT_DIR}（分支 main，origin=${origin_url}）"

  mkdir -p "$PLIST_DIR" || die "无法创建 ${PLIST_DIR}。"
  ok "LaunchAgents 目录就绪：$PLIST_DIR"

  # 凭据预检（仅告警不阻断）：launchd 下 git 不能交互输入密码。
  step "预检 git 推送凭据（只读，仅告警）..."
  if GIT_TERMINAL_PROMPT=0 git -C "$SCRIPT_DIR" ls-remote origin HEAD >/dev/null 2>&1; then
    ok "origin 可匿名只读访问。"
  else
    warn "无法只读访问 origin：$origin_url"
  fi
  if GIT_TERMINAL_PROMPT=0 git -C "$SCRIPT_DIR" push --dry-run origin main >/dev/null 2>&1; then
    ok "origin push 凭据可用。"
  else
    warn "origin push 预检失败：launchd 下 git 不能交互输入密码，请先在终端手工执行一次 'git push origin main' 保存凭据（钥匙串或 token）。"
  fi

  step "渲染并安装 LaunchAgent..."
  local tmp_plist
  tmp_plist="$(mktemp "${TMPDIR:-/tmp}/sync-upstream-plist.XXXXXX")"
  render_plist "$tmp_plist"
  if [[ -f "$PLIST_PATH" ]] && cmp -s "$tmp_plist" "$PLIST_PATH"; then
    rm -f "$tmp_plist"
    ok "plist 内容未变化，跳过重写：$PLIST_PATH"
  else
    mv -f "$tmp_plist" "$PLIST_PATH" || die "写入 $PLIST_PATH 失败。"
    ok "已写入 plist：$PLIST_PATH"
  fi

  local interval
  interval="$(interval_seconds)"
  if [[ "${SYNC_UPSTREAM_MAC_DRY_RUN:-0}" == "1" ]]; then
    warn "SYNC_UPSTREAM_MAC_DRY_RUN=1：已跳过 launchctl bootout/bootstrap。"
    print_install_summary "$interval"
    return 0
  fi

  launchctl bootout "gui/$UID/$PLIST_LABEL" >/dev/null 2>&1 || true
  if launchctl bootstrap "gui/$UID" "$PLIST_PATH" >/dev/null 2>&1; then
    ok "已通过 launchctl bootstrap 加载。"
  elif launchctl load -w "$PLIST_PATH" >/dev/null 2>&1; then
    warn "bootstrap 不可用，已回退 launchctl load -w 加载。"
  else
    printf '%s[错误]%s launchctl 加载失败。请手工执行：\n' "$RED" "$RESET" >&2
    printf '  launchctl bootout gui/%s/%s 2>/dev/null || true\n' "$UID" "$PLIST_LABEL" >&2
    printf '  launchctl bootstrap gui/%s %s\n' "$UID" "$PLIST_PATH" >&2
    exit 1
  fi

  if launchctl print "gui/$UID/$PLIST_LABEL" >/dev/null 2>&1; then
    ok "LaunchAgent 已加载：$PLIST_LABEL"
  else
    printf '%s[错误]%s launchctl print 复核失败，LaunchAgent 未生效。请手工执行：\n' "$RED" "$RESET" >&2
    printf '  launchctl print gui/%s/%s\n' "$UID" "$PLIST_LABEL" >&2
    exit 1
  fi

  print_install_summary "$interval"
}

print_install_summary() {
  local interval="$1"
  printf '\n'
  info "plist：$PLIST_PATH"
  info "间隔：每 ${interval} 秒（约 $((interval / 60)) 分钟）执行一次 upstream → fork 同步"
  info "常用命令："
  info "  bash \"$SCRIPT_DIR/sync-upstream-mac.sh\" status     查看加载状态与最近同步结果"
  info "  bash \"$SCRIPT_DIR/sync-upstream-mac.sh\" logs 100   查看同步日志"
  info "  bash \"$SCRIPT_DIR/sync-upstream-mac.sh\" run        立即手动同步一次"
  info "  bash \"$SCRIPT_DIR/sync-upstream-mac.sh\" uninstall  卸载 LaunchAgent"
}

# ---- uninstall -------------------------------------------------------------
cmd_uninstall() {
  local purge=0
  while (($# > 0)); do
    case "$1" in
      --purge) purge=1 ;;
      *) die "uninstall 不支持参数：$1" ;;
    esac
    shift
  done

  step "卸载 LaunchAgent：$PLIST_LABEL"
  launchctl bootout "gui/$UID/$PLIST_LABEL" >/dev/null 2>&1 || true
  if [[ -f "$PLIST_PATH" ]]; then
    rm -f "$PLIST_PATH" || die "删除 $PLIST_PATH 失败。"
  fi

  if [[ -f "$PLIST_PATH" ]]; then
    die "卸载复核失败：$PLIST_PATH 仍存在。"
  fi
  if launchctl print "gui/$UID/$PLIST_LABEL" >/dev/null 2>&1; then
    warn "plist 已删除，但 LaunchAgent 在 launchd 中仍可见；可尝试：launchctl bootout gui/$UID/$PLIST_LABEL"
  else
    ok "已卸载并清理 plist：$PLIST_PATH"
  fi

  if [[ "$purge" -eq 1 ]]; then
    step "清理同步日志与状态文件（--purge）..."
    rm -f "$SYNC_LOG_FILE" "$STATE_FILE" "$LAUNCHD_LOG_FILE"
    ok "已删除 upstream-sync.log / .upstream-sync-state / upstream-sync.launchd.log"
  fi
  return 0
}

# ---- status ----------------------------------------------------------------
file_size() {
  local target="$1"
  [[ -f "$target" ]] || { printf '0'; return 0; }
  stat -f%z "$target" 2>/dev/null || wc -c < "$target" 2>/dev/null | tr -d '[:space:]' || printf '0'
}

cmd_status() {
  local loaded=0
  printf '== LaunchAgent ==\n'
  printf 'label      : %s\n' "$PLIST_LABEL"
  printf 'plist      : %s\n' "$PLIST_PATH"
  if [[ -f "$PLIST_PATH" ]]; then
    printf 'plist 状态 : 存在\n'
  else
    printf 'plist 状态 : 不存在（未安装，可执行 install）\n'
  fi
  if launchctl print "gui/$UID/$PLIST_LABEL" >/dev/null 2>&1; then
    loaded=1
    printf 'launchd    : 已加载\n'
    printf '%s\n' "--- launchctl 摘要（state / last exit code）---"
    launchctl print "gui/$UID/$PLIST_LABEL" 2>/dev/null \
      | grep -E 'state|last exit code|runs|program|path' 2>/dev/null | sed -n '1,12p' || true
  else
    printf 'launchd    : 未加载\n'
  fi

  printf '\n== 状态文件 %s ==\n' "$STATE_FILE"
  if [[ -f "$STATE_FILE" ]]; then
    cat "$STATE_FILE"
  else
    printf '（尚无状态文件，说明还没有成功执行过 run）\n'
  fi

  printf '\n== 同步日志尾部（%s，最近 15 行）==\n' "$SYNC_LOG_FILE"
  if [[ -f "$SYNC_LOG_FILE" ]]; then
    tail -n 15 "$SYNC_LOG_FILE"
  else
    printf '（尚无 %s）\n' "$SYNC_LOG_FILE"
  fi

  printf '\n== launchd 标准输出日志 ==\n'
  printf '%s：%s 字节\n' "$LAUNCHD_LOG_FILE" "$(file_size "$LAUNCHD_LOG_FILE")"
  printf '已加载状态：%s\n' "$([[ "$loaded" -eq 1 ]] && printf '是' || printf '否')"
  return 0
}

# ---- run -------------------------------------------------------------------
cmd_run() {
  if [[ ! -f "$SCRIPT_DIR/.deploy-common.sh" ]]; then
    printf '[错误] 缺少共用库 %s/.deploy-common.sh，无法执行上游同步。\n' "$SCRIPT_DIR" >&2
    exit 1
  fi

  # 与 auto-update.sh 共用同一把锁实现（symlink + PID 协议），但日志/状态各自独立。
  AU_SCRIPT_DIR="$SCRIPT_DIR"
  AU_LOG_FILE="$SYNC_LOG_FILE"
  AU_STATE_FILE="$STATE_FILE"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/.deploy-common.sh"

  # 临时文件与清理函数用全局变量：EXIT trap 在函数栈退出后仍会执行。
  RUN_OUT_FILE="$SCRIPT_DIR/.upstream-sync.output.$$"
  RUN_STATUS_FILE="$SCRIPT_DIR/.upstream-sync.status.$$"
  local out_file="$RUN_OUT_FILE"
  local status_file="$RUN_STATUS_FILE"
  cleanup_run() {
    rm -f "$RUN_OUT_FILE" "$RUN_STATUS_FILE"
    au_release_lock
  }
  trap cleanup_run EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  if ! au_acquire_lock; then
    au_log "已有上游同步任务在运行，跳过本次。"
    exit 0
  fi

  local old_head old_head_full
  old_head="$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
  old_head_full="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || printf '')"

  au_state_init
  au_state_set lastAttemptAt "$(au_timestamp)"
  au_state_set lastError ""

  au_log "开始同步上游（upstream → fork）：旧 HEAD=${old_head}。"

  local status=0
  (
    bash "$SCRIPT_DIR/sync-and-start.sh" --sync-only
    printf '%s\n' "$?" > "$status_file"
  ) 2>&1 | tee "$out_file" | while IFS= read -r line || [ -n "$line" ]; do
    au_log "$line"
  done

  if [[ -r "$status_file" ]]; then
    status="$(cat "$status_file" 2>/dev/null || printf '1\n')"
  else
    status=1
  fi
  case "$status" in
    ''|*[!0-9]*) status=1 ;;
  esac

  local new_head new_head_full upstream_head pushed="no"
  new_head="$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
  new_head_full="$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || printf '')"
  upstream_head="$(git -C "$SCRIPT_DIR" rev-parse --short upstream/main 2>/dev/null || printf '')"
  if [[ -f "$out_file" ]] && grep -q '推送完成' "$out_file" 2>/dev/null; then
    pushed="yes"
  fi

  au_state_set upstreamHead "$upstream_head"
  au_state_set head "$new_head_full"
  au_state_set pushed "$pushed"

  if [[ "$status" -ne 0 ]]; then
    au_log "上游同步失败：退出码=${status}，旧 HEAD=${old_head}，当前 HEAD=${new_head}。"
    au_state_set lastResult "failed"
    au_state_set lastError "退出码=${status}（详见 upstream-sync.log）"
  elif [[ -f "$out_file" ]] && grep -q '已是最新版本' "$out_file" 2>/dev/null; then
    au_log "上游同步跳过：已是最新版本，HEAD=${new_head}。"
    au_state_set lastResult "skipped"
    au_state_set lastSuccessAt "$(au_timestamp)"
  else
    au_log "上游同步成功：旧 HEAD=${old_head}，新 HEAD=${new_head}。"
    au_state_set lastResult "success"
    au_state_set lastSuccessAt "$(au_timestamp)"
  fi
  au_state_commit || au_log "[警告] 写入 ${STATE_FILE} 失败（不影响本次结果）。"

  au_rotate_log
  exit "$status"
}

# ---- logs ------------------------------------------------------------------
cmd_logs() {
  local lines="${1:-50}"
  case "$lines" in
    ''|*[!0-9]*) lines=50 ;;
  esac
  if [[ ! -f "$SYNC_LOG_FILE" ]]; then
    printf '[信息] 尚无 %s，请先执行一次 run。\n' "$SYNC_LOG_FILE"
    return 0
  fi
  tail -n "$lines" "$SYNC_LOG_FILE"
  return 0
}

# ---- 入口 ------------------------------------------------------------------
case "${1:-}" in
  '')
    cmd_install
    ;;
  install)
    shift
    if (($# > 0)); then
      die "install 不接受额外参数：$1"
    fi
    cmd_install
    ;;
  uninstall)
    shift
    cmd_uninstall "$@"
    ;;
  status)
    shift
    cmd_status
    ;;
  run)
    shift
    cmd_run
    ;;
  logs)
    shift
    cmd_logs "${1:-50}"
    ;;
  -h|--help|help)
    usage
    exit 0
    ;;
  *)
    printf '%s[错误]%s 未知参数：%s\n' "$RED" "$RESET" "$1" >&2
    usage >&2
    exit 2
    ;;
esac
