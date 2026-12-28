#!/bin/sh
# 部署机 cron 入口：匿名只读检测上游 muyuewang/main，仅有新提交时合并并重建 Docker。
# 兼容 OpenWrt / busybox sh；SYNC_SOURCE=upstream + --deploy 保证只读上游、绝不 push。

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)" || exit 1
LOCK_DIR="$SCRIPT_DIR/.auto-update.lock"
INSTANCE_DIR="$SCRIPT_DIR/.auto-update.lock.$$"
LOG_FILE="$SCRIPT_DIR/auto-update.log"
OUTPUT_FILE="$SCRIPT_DIR/.auto-update.output.$$"
STATUS_FILE="$SCRIPT_DIR/.auto-update.status.$$"
LOCK_HELD=0
STALE_LINK=""

cleanup() {
  rm -f "$OUTPUT_FILE" "$STATUS_FILE"
  if [ -n "$STALE_LINK" ]; then
    rm -f "$STALE_LINK"
  fi
  if [ "$LOCK_HELD" -eq 1 ]; then
    # 只释放仍指向自己的软链接，避免误删其他实例刚抢到的锁。
    if [ "$(readlink "$LOCK_DIR" 2>/dev/null || true)" = "$INSTANCE_DIR" ]; then
      rm -f "$LOCK_DIR"
    fi
    rm -rf "$INSTANCE_DIR"
  elif [ -d "$INSTANCE_DIR" ]; then
    rm -rf "$INSTANCE_DIR"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

log() {
  printf '[%s] %s\n' "$(timestamp)" "$*" >> "$LOG_FILE"
}

rotate_log() {
  if [ ! -f "$LOG_FILE" ]; then
    return 0
  fi
  log_size=$(wc -c < "$LOG_FILE" 2>/dev/null || printf '0\n')
  case "$log_size" in
    ''|*[!0-9]*) return 0 ;;
  esac
  if [ "$log_size" -gt 1048576 ]; then
    tail -n 200 "$LOG_FILE" > "$LOG_FILE.rotate.$$" 2>/dev/null \
      && mv "$LOG_FILE.rotate.$$" "$LOG_FILE"
  fi
}

create_instance_lock() {
  # 先让 PID 在独占目录中立即可见，再用 ln -s 原子发布锁，消除 PID 写入空窗。
  if ! mkdir "$INSTANCE_DIR" 2>/dev/null; then
    return 1
  fi
  if ! printf '%s\n' "$$" > "$INSTANCE_DIR/pid"; then
    rm -rf "$INSTANCE_DIR"
    return 1
  fi
  # -n 禁止把已存在的锁软链接当作目标目录跟随创建（busybox/macOS 均支持）。
  if ln -sn "$INSTANCE_DIR" "$LOCK_DIR" 2>/dev/null; then
    LOCK_HELD=1
    return 0
  fi
  rm -rf "$INSTANCE_DIR"
  return 1
}

acquire_lock() {
  if create_instance_lock; then
    return 0
  fi

  # 只有数字 PID 且进程已死亡才恢复陈旧锁；空值/非法值保守视为活跃锁。
  lock_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  case "$lock_pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if kill -0 "$lock_pid" 2>/dev/null; then
    return 1
  fi

  stale_target=$(readlink "$LOCK_DIR" 2>/dev/null || true)
  case "$stale_target" in
    "$SCRIPT_DIR"/.auto-update.lock.*) ;;
    *) return 1 ;;
  esac
  [ -d "$stale_target" ] || return 1

  log "发现陈旧锁（PID=${lock_pid}），清理后重试。"
  # 先原子移走旧软链接：多个恢复者只有一个能成功，避免误删其他实例的新锁。
  STALE_LINK="$LOCK_DIR.stale.$$"
  if ! mv "$LOCK_DIR" "$STALE_LINK" 2>/dev/null; then
    STALE_LINK=""
    return 1
  fi
  if [ "$(readlink "$STALE_LINK" 2>/dev/null || true)" = "$stale_target" ]; then
    # 仅删除已确认属于本仓库锁目录的目标，绝不跟随外部路径删除。
    rm -rf "$stale_target"
  fi
  rm -f "$STALE_LINK"
  STALE_LINK=""
  create_instance_lock
}

# 暂停开关优先于锁与日志，安静退出，不触碰仓库。
if [ -e "$SCRIPT_DIR/.no-auto-update" ]; then
  exit 0
fi

if ! acquire_lock; then
  log "已有自动更新任务运行，跳过本次。"
  exit 0
fi

rotate_log
old_head=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')
log "开始自动更新：旧 HEAD=${old_head}。"

status=0
# 实时逐行追加到统一日志（便于 tail -f auto-update.log 观察进度），
# 同时在子 shell 末尾把真实退出码写入状态文件，避免管道吞掉失败码。
(
  SYNC_SOURCE=upstream bash "$SCRIPT_DIR/sync-and-start.sh" --deploy --if-updated
  printf '%s\n' "$?" > "$STATUS_FILE"
) 2>&1 | tee "$OUTPUT_FILE" | while IFS= read -r line || [ -n "$line" ]; do
  log "$line"
done
if [ -r "$STATUS_FILE" ]; then
  status=$(cat "$STATUS_FILE" 2>/dev/null || printf '1\n')
else
  status=1
fi

new_head=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')
if [ "$status" -ne 0 ]; then
  log "自动更新失败：退出码=${status}，旧 HEAD=${old_head}，当前 HEAD=${new_head}。"
elif grep -q '已是最新版本' "$OUTPUT_FILE"; then
  log "自动更新跳过：已是最新版本，旧 HEAD=${old_head}，新 HEAD=${new_head}。"
else
  log "自动更新成功：旧 HEAD=${old_head}，新 HEAD=${new_head}。"
fi

rotate_log
exit "$status"
