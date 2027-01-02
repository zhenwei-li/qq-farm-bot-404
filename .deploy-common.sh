#!/bin/sh
# 部署机无人值守自动更新共用库（POSIX sh，兼容 OpenWrt / iStoreOS busybox sh）。
# 由 auto-update.sh 引入，也可由 sync-and-start.sh 引入做上游滞后只读探测。
# 提供：并发锁、日志与轮转、弱网 fetch 重试、.deploy-state 原子状态文件、
#       上游滞后只读探测、执行前脚本快照。

# 允许调用方在引入前覆盖目录；未指定时按调用脚本所在目录推断。
AU_SCRIPT_DIR="${AU_SCRIPT_DIR:-${SCRIPT_DIR:-$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)}}"
AU_LOCK_DIR="$AU_SCRIPT_DIR/.auto-update.lock"
AU_INSTANCE_DIR="$AU_SCRIPT_DIR/.auto-update.lock.$$"
AU_LOG_FILE="${AU_LOG_FILE:-$AU_SCRIPT_DIR/auto-update.log}"
# [FORK] 允许调用方（如 sync-upstream-mac.sh）用同名环境变量覆盖状态文件路径，
# 使「上游 → fork」同步与部署机自动更新各自维护独立状态。
AU_STATE_FILE="${AU_STATE_FILE:-$AU_SCRIPT_DIR/.deploy-state}"
AU_LOCK_HELD=0
AU_STALE_LINK=""
AU_STATE_BUF=""
AU_NL='
'

# ---- 日志与轮转 ------------------------------------------------------------
au_timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

# 逐行追加到统一日志，便于 tail -f auto-update.log 观察进度。
au_log() {
  printf '[%s] %s\n' "$(au_timestamp)" "$*" >> "$AU_LOG_FILE" 2>/dev/null || true
}

# 超过 1MiB 时仅保留尾部 200 行，避免长期运行撑爆软路由闪存。
au_rotate_log() {
  [ -f "$AU_LOG_FILE" ] || return 0
  au_log_size=$(wc -c < "$AU_LOG_FILE" 2>/dev/null | tr -d '[:space:]' || true)
  case "$au_log_size" in
    ''|*[!0-9]*) return 0 ;;
  esac
  if [ "$au_log_size" -gt 1048576 ]; then
    tail -n 200 "$AU_LOG_FILE" > "$AU_LOG_FILE.rotate.$$" 2>/dev/null \
      && mv -f "$AU_LOG_FILE.rotate.$$" "$AU_LOG_FILE" 2>/dev/null || rm -f "$AU_LOG_FILE.rotate.$$"
  fi
  return 0
}

# ---- 并发锁：symlink + 实例目录 + PID 协议 ---------------------------------
au_create_instance_lock() {
  # 先让 PID 在独占目录中立即可见，再用 ln -s 原子发布锁，消除 PID 写入空窗。
  if ! mkdir "$AU_INSTANCE_DIR" 2>/dev/null; then
    return 1
  fi
  if ! printf '%s\n' "$$" > "$AU_INSTANCE_DIR/pid"; then
    rm -rf "$AU_INSTANCE_DIR"
    return 1
  fi
  # -n 禁止把已存在的锁软链接当作目标目录跟随创建（busybox/macOS 均支持）。
  if ln -sn "$AU_INSTANCE_DIR" "$AU_LOCK_DIR" 2>/dev/null; then
    AU_LOCK_HELD=1
    return 0
  fi
  rm -rf "$AU_INSTANCE_DIR"
  return 1
}

au_acquire_lock() {
  if au_create_instance_lock; then
    return 0
  fi

  # 只有数字 PID 且进程已死亡才恢复陈旧锁；空值/非法值保守视为活跃锁。
  au_lock_pid=$(cat "$AU_LOCK_DIR/pid" 2>/dev/null || true)
  case "$au_lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if kill -0 "$au_lock_pid" 2>/dev/null; then
    return 1
  fi

  au_stale_target=$(readlink "$AU_LOCK_DIR" 2>/dev/null || true)
  case "$au_stale_target" in
    "$AU_SCRIPT_DIR"/.auto-update.lock.*) ;;
    *) return 1 ;;
  esac
  [ -d "$au_stale_target" ] || return 1

  au_log "发现陈旧锁（PID=${au_lock_pid}），清理后重试。"
  # 先原子移走旧软链接：多个恢复者只有一个能成功，避免误删其他实例的新锁。
  AU_STALE_LINK="$AU_LOCK_DIR.stale.$$"
  if ! mv "$AU_LOCK_DIR" "$AU_STALE_LINK" 2>/dev/null; then
    AU_STALE_LINK=""
    return 1
  fi
  if [ "$(readlink "$AU_STALE_LINK" 2>/dev/null || true)" = "$au_stale_target" ]; then
    # 仅删除已确认属于本仓库锁目录的目标，绝不跟随外部路径删除。
    rm -rf "$au_stale_target"
  fi
  rm -f "$AU_STALE_LINK"
  AU_STALE_LINK=""
  au_create_instance_lock
}

au_release_lock() {
  if [ -n "$AU_STALE_LINK" ]; then
    rm -f "$AU_STALE_LINK"
    AU_STALE_LINK=""
  fi
  if [ "$AU_LOCK_HELD" -eq 1 ]; then
    # 只释放仍指向自己的软链接，避免误删其他实例刚抢到的锁。
    if [ "$(readlink "$AU_LOCK_DIR" 2>/dev/null || true)" = "$AU_INSTANCE_DIR" ]; then
      rm -f "$AU_LOCK_DIR"
    fi
    AU_LOCK_HELD=0
  fi
  if [ -d "$AU_INSTANCE_DIR" ]; then
    rm -rf "$AU_INSTANCE_DIR"
  fi
  return 0
}

# ---- 弱网 fetch：单分支、低速超时、匿名只读、有限重试 -----------------------
# 用法：au_fetch_branch <remote> <branch> [最大尝试次数]
au_fetch_branch() {
  au_fetch_remote="$1"
  au_fetch_ref_branch="$2"
  au_fetch_attempts="${3:-${FETCH_MAX_ATTEMPTS:-3}}"
  au_fetch_delay="${FETCH_RETRY_DELAY:-5}"
  au_fetch_low_limit="${FETCH_LOW_SPEED_LIMIT:-1000}"
  au_fetch_low_time="${FETCH_LOW_SPEED_TIME:-30}"
  case "$au_fetch_attempts" in
    ''|*[!0-9]*) au_fetch_attempts=3 ;;
  esac
  [ "$au_fetch_attempts" -ge 1 ] || au_fetch_attempts=1

  au_fetch_try=1
  while [ "$au_fetch_try" -le "$au_fetch_attempts" ]; do
    if GIT_TERMINAL_PROMPT=0 git -C "$AU_SCRIPT_DIR" \
        -c "http.lowSpeedLimit=${au_fetch_low_limit}" \
        -c "http.lowSpeedTime=${au_fetch_low_time}" \
        fetch --no-tags "$au_fetch_remote" \
          "+refs/heads/${au_fetch_ref_branch}:refs/remotes/${au_fetch_remote}/${au_fetch_ref_branch}" \
        2>&1; then
      return 0
    fi
    if [ "$au_fetch_try" -lt "$au_fetch_attempts" ]; then
      au_log "第 ${au_fetch_try}/${au_fetch_attempts} 次 fetch ${au_fetch_remote}/${au_fetch_ref_branch} 失败，${au_fetch_delay} 秒后重试。"
      sleep "$au_fetch_delay" 2>/dev/null || true
    fi
    au_fetch_try=$((au_fetch_try + 1))
  done
  return 1
}

# ---- .deploy-state：KEY=VALUE 状态文件，临时文件 + mv 原子替换 --------------
au_state_init() {
  AU_STATE_BUF=""
  if [ -f "$AU_STATE_FILE" ]; then
    while IFS= read -r au_state_line || [ -n "$au_state_line" ]; do
      case "$au_state_line" in
        *=*) AU_STATE_BUF="${AU_STATE_BUF}${AU_STATE_BUF:+$AU_NL}${au_state_line}" ;;
      esac
    done < "$AU_STATE_FILE"
  fi
  return 0
}

# 用法：au_state_set <KEY> <VALUE>（覆盖同名旧键；值中的换行压成空格）
au_state_set() {
  au_state_key="$1"
  au_state_value=$(printf '%s' "${2:-}" | tr '\r\n' '  ')
  au_state_new=""
  if [ -n "$AU_STATE_BUF" ]; then
    while IFS= read -r au_state_line || [ -n "$au_state_line" ]; do
      [ -n "$au_state_line" ] || continue
      au_state_old_key="${au_state_line%%=*}"
      [ "$au_state_old_key" = "$au_state_key" ] && continue
      au_state_new="${au_state_new}${au_state_new:+$AU_NL}${au_state_line}"
    done <<EOF
$AU_STATE_BUF
EOF
  fi
  AU_STATE_BUF="${au_state_new}${au_state_new:+$AU_NL}${au_state_key}=${au_state_value}"
  return 0
}

au_state_commit() {
  au_state_tmp="$AU_STATE_FILE.tmp.$$"
  if ! printf '%s\n' "$AU_STATE_BUF" > "$au_state_tmp" 2>/dev/null; then
    rm -f "$au_state_tmp"
    return 1
  fi
  if ! mv -f "$au_state_tmp" "$AU_STATE_FILE" 2>/dev/null; then
    rm -f "$au_state_tmp"
    return 1
  fi
  return 0
}

# 用法：au_state_get <KEY>；未找到时输出空串。
au_state_get() {
  [ -f "$AU_STATE_FILE" ] || return 0
  sed -n "s/^$1=//p" "$AU_STATE_FILE" 2>/dev/null | tail -n 1
}

au_state_print() {
  if [ -f "$AU_STATE_FILE" ]; then
    cat "$AU_STATE_FILE"
  else
    printf '[信息] 尚无 .deploy-state，请先执行一次自动更新。\n'
  fi
}

# ---- 执行前脚本快照 --------------------------------------------------------
# 把关键脚本复制到锁实例目录，避免 git 更新过程中 bash 读到被覆盖的文件。
# 用法：au_snapshot_scripts；成功返回 0，失败返回 1（调用方自行降级）。
au_snapshot_scripts() {
  [ -d "$AU_INSTANCE_DIR" ] || return 1
  au_snap_ok=1
  for au_snap_name in sync-and-start.sh compose.sh .deploy-common.sh; do
    if [ -f "$AU_SCRIPT_DIR/$au_snap_name" ]; then
      cp "$AU_SCRIPT_DIR/$au_snap_name" "$AU_INSTANCE_DIR/$au_snap_name" 2>/dev/null \
        || au_snap_ok=0
    fi
  done
  if [ "$au_snap_ok" -eq 1 ]; then
    return 0
  fi
  au_log "脚本快照不完整，将直接从仓库目录执行。"
  return 1
}

# ---- 上游滞后只读探测（best-effort，失败不影响主流程） ----------------------
# fork 单一真源为 origin/main；此处只读比较 upstream/main 与 origin/main，
# 仅告警、绝不自动合并、绝不向 upstream push。
# 用法：au_probe_upstream_lag <origin_ref>
au_probe_upstream_lag() {
  au_origin_ref="${1:-origin/main}"
  au_probe_enabled="${UPSTREAM_PROBE_ENABLED:-1}"
  if [ "$au_probe_enabled" = "0" ]; then
    return 0
  fi
  au_stale_warn_minutes="${UPSTREAM_STALE_WARN_MINUTES:-60}"
  case "$au_stale_warn_minutes" in
    ''|*[!0-9]*) au_stale_warn_minutes=60 ;;
  esac

  au_origin_head=$(git -C "$AU_SCRIPT_DIR" rev-parse --short "$au_origin_ref" 2>/dev/null || true)
  au_state_init
  [ -n "$au_origin_head" ] && au_state_set originHead "$au_origin_head"
  au_state_set upstreamHead ""
  au_state_set upstreamLagCommits "0"
  au_state_set staleMinutes "0"

  # upstream 远端不存在或网络异常都只记日志，不阻断部署。
  au_upstream_url=$(git -C "$AU_SCRIPT_DIR" remote get-url upstream 2>/dev/null || true)
  if [ -z "$au_upstream_url" ]; then
    au_state_commit || true
    return 0
  fi
  if ! au_fetch_branch upstream main 1 >/dev/null 2>&1; then
    au_log "[警告] 上游滞后探测失败（不影响自动更新）：fetch upstream/main 失败。"
    au_state_commit || true
    return 0
  fi
  au_upstream_commit=$(git -C "$AU_SCRIPT_DIR" rev-parse --verify --quiet "upstream/main^{commit}" 2>/dev/null || true)
  au_origin_commit=$(git -C "$AU_SCRIPT_DIR" rev-parse --verify --quiet "${au_origin_ref}^{commit}" 2>/dev/null || true)
  if [ -z "$au_upstream_commit" ] || [ -z "$au_origin_commit" ]; then
    au_state_commit || true
    return 0
  fi

  au_upstream_head=$(git -C "$AU_SCRIPT_DIR" rev-parse --short "$au_upstream_commit" 2>/dev/null || true)
  au_state_set upstreamHead "$au_upstream_head"
  if git -C "$AU_SCRIPT_DIR" merge-base --is-ancestor "$au_upstream_commit" "$au_origin_commit" 2>/dev/null; then
    au_state_set upstreamLagCommits "0"
    au_state_set staleMinutes "0"
    au_state_commit || true
    return 0
  fi

  au_lag=$(git -C "$AU_SCRIPT_DIR" rev-list --count "${au_origin_commit}..${au_upstream_commit}" 2>/dev/null || printf '0\n')
  au_upstream_ts=$(git -C "$AU_SCRIPT_DIR" log -1 --format=%ct "$au_upstream_commit" 2>/dev/null || printf '0\n')
  au_now_ts=$(date +%s 2>/dev/null || printf '0\n')
  au_stale_minutes=0
  case "$au_upstream_ts:$au_now_ts" in
    *[!0-9]*:*[!0-9]*|*:*[!0-9]*|*[!0-9]*:*) au_stale_minutes=0 ;;
    *)
      if [ "$au_now_ts" -gt "$au_upstream_ts" ]; then
        au_stale_minutes=$(( (au_now_ts - au_upstream_ts) / 60 ))
      fi
      ;;
  esac
  au_state_set upstreamLagCommits "$au_lag"
  au_state_set staleMinutes "$au_stale_minutes"
  au_state_commit || true

  au_log "[警告] fork 落后上游 ${au_lag} 个提交（不会自动合并，请同步 fork）"
  if [ "$au_stale_minutes" -ge "$au_stale_warn_minutes" ]; then
    au_log "[警告] fork 落后上游已超过 ${au_stale_warn_minutes} 分钟（${au_lag} 个提交），请尽快在开发机执行 bash sync-and-start.sh 同步 fork。"
  fi
  return 0
}
