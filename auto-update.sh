#!/bin/sh
# 部署机 cron 入口：fork 单一真源（origin/main），匿名只读 fetch，快进对齐并重建 Docker。
# 兼容 OpenWrt / iStoreOS busybox sh；不依赖 Git 写凭据、不 push、不自动合并 upstream。
# 用法：bash auto-update.sh [--bootstrap | --rollback <rev> | --status | --help]

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)" || exit 1

# 暂停开关优先于锁与日志，安静退出，不触碰仓库。
if [ -e "$SCRIPT_DIR/.no-auto-update" ]; then
  exit 0
fi

AU_SCRIPT_DIR="$SCRIPT_DIR"
if [ ! -f "$SCRIPT_DIR/.deploy-common.sh" ]; then
  printf '[错误] 缺少共用库 %s/.deploy-common.sh，无法执行自动更新。\n' "$SCRIPT_DIR" >&2
  exit 1
fi
# shellcheck disable=SC1091
. "$SCRIPT_DIR/.deploy-common.sh"

OUTPUT_FILE="$SCRIPT_DIR/.auto-update.output.$$"
STATUS_FILE="$SCRIPT_DIR/.auto-update.status.$$"

cleanup() {
  rm -f "$OUTPUT_FILE" "$STATUS_FILE"
  au_release_lock
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
  cat <<'EOF'
用法: bash auto-update.sh [选项]

无参数（cron 默认）：从 origin/main 快进对齐并重建容器；已是最新则跳过。
  cron 行保持不变：*/30 * * * * bash <部署目录>/auto-update.sh >/dev/null 2>&1

选项:
  --bootstrap          一次性对齐已分叉的部署机（透传 sync-and-start.sh --deploy --bootstrap）
  --rollback <rev>     回滚到指定提交并重建容器（git reset --hard <rev>）
  --status             只读打印 .deploy-state 状态文件
  --doctor             只读诊断：.deploy-state、日志尾部、当前 HEAD、crontab 自检
                       （绝不改写 crontab 或任何系统文件；cron 长期不跑时先用它自查）
  -h, --help           显示本帮助

说明：仓库根目录 touch .no-auto-update 可暂停无参自动更新（优先于锁与日志，安静退出 0）。
      退出码：0 成功/跳过，1 失败，2 参数错误。
EOF
}

# ---- 只读诊断（--doctor）：绝不写仓库、不改 crontab 或任何系统文件 -------------
au_doctor_crontab() {
  if ! command -v crontab >/dev/null 2>&1; then
    printf 'crontab: 未找到 crontab 命令，无法自检（OpenWrt 可先安装 busybox cron 或忽略）。\n'
    return 0
  fi
  au_cron_dump=$(crontab -l 2>/dev/null || true)
  if [ -z "$au_cron_dump" ]; then
    printf 'crontab: 当前用户没有 crontab 条目。\n'
    printf '  正确写法：*/30 * * * * bash %s/auto-update.sh >/dev/null 2>&1\n' "$SCRIPT_DIR"
    return 0
  fi

  if printf '%s\n' "$au_cron_dump" | grep -q 'auto-update\.sh'; then
    :
  else
    printf '[警告] crontab 中没有 auto-update.sh 条目，自动更新不会被定时触发。\n'
    printf '  正确写法：*/30 * * * * bash %s/auto-update.sh >/dev/null 2>&1\n' "$SCRIPT_DIR"
  fi

  # 逐行只读校验（管道子 shell 内不写任何文件）。
  printf '%s\n' "$au_cron_dump" | while IFS= read -r au_cron_line; do
    case "$au_cron_line" in
      *auto-update.sh*) ;;
      *) continue ;;
    esac
    case "$au_cron_line" in
      \#*) continue ;;
    esac
    au_cron_nf=$(printf '%s' "$au_cron_line" | awk '{ print NF }')
    au_cron_min=$(printf '%s' "$au_cron_line" | awk '{ print $1 }')
    case "$au_cron_min" in
      '*'|'*/'[0-9]|'*/'[0-9][0-9]|[0-9]|[0-9][0-9]|*,*) au_cron_min_ok=1 ;;
      *) au_cron_min_ok=0 ;;
    esac
    au_cron_ok=1
    if [ "$au_cron_nf" -ne 5 ]; then
      printf '[警告] crontab 行字段数为 %s（应为 5 段：分 时 日 月 周 + 命令），cron 不会正确执行该行：\n' "$au_cron_nf"
      printf '        %s\n' "$au_cron_line"
      au_cron_ok=0
    fi
    if [ "$au_cron_min_ok" -ne 1 ]; then
      printf '[警告] crontab 分钟字段写法非法（%s），cron 不会正确执行该行：\n' "$au_cron_min"
      printf '        %s\n' "$au_cron_line"
      au_cron_ok=0
    fi
    if [ "$au_cron_ok" -ne 1 ]; then
      printf '        正确写法：*/30 * * * * bash %s/auto-update.sh >/dev/null 2>&1\n' "$SCRIPT_DIR"
    else
      printf '[正常] crontab 条目写法正确：%s\n' "$au_cron_line"
    fi
  done
  return 0
}

au_doctor() {
  printf '== 自动更新只读诊断（--doctor，不会修改任何文件）==\n'
  printf '部署目录 : %s\n' "$SCRIPT_DIR"
  printf '当前 HEAD: %s\n' "$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')"
  printf 'origin/main: %s\n' "$(git -C "$SCRIPT_DIR" rev-parse --short origin/main 2>/dev/null || printf '未获取')"
  printf '暂停开关 : %s\n' "$([ -e "$SCRIPT_DIR/.no-auto-update" ] && printf '存在（.no-auto-update，自动更新已暂停）' || printf '无')"

  printf '\n== 状态文件（.deploy-state）==\n'
  au_state_print

  printf '\n== 自动更新日志尾部（auto-update.log，最近 20 行）==\n'
  if [ -f "$AU_LOG_FILE" ]; then
    tail -n 20 "$AU_LOG_FILE" 2>/dev/null || true
  else
    printf '（尚无 %s）\n' "$AU_LOG_FILE"
  fi

  printf '\n== crontab 自检 ==\n'
  au_doctor_crontab

  printf '\n诊断完成（以上均为只读输出）。\n'
  return 0
}

# [FORK] 排程新鲜度提示：上次 auto-update 距今超过 90 分钟（或从未记录）时，
# 提示 crontab 可能写错。全部为非阻断告警，且 busybox date 不支持 -d 时自动降级为提示。
au_warn_stale_schedule() {
  au_prev_attempt_at="$1"
  au_now_epoch=$(date +%s 2>/dev/null || printf '')
  case "$au_now_epoch" in
    ''|*[!0-9]*) return 0 ;;
  esac
  if [ -z "$au_prev_attempt_at" ]; then
    au_log "[提示] 状态文件中没有 lastAttemptAt（首次运行？）。若 crontab 已配置却长期没有新记录，请执行：bash $SCRIPT_DIR/auto-update.sh --doctor"
    return 0
  fi
  au_prev_epoch=$(date -d "$au_prev_attempt_at" +%s 2>/dev/null || printf '')
  case "$au_prev_epoch" in
    ''|*[!0-9]*)
      au_log "[提示] 本机 date 不支持 -d，跳过 crontab 新鲜度检查；可执行 bash $SCRIPT_DIR/auto-update.sh --doctor 复核。"
      return 0
      ;;
  esac
  if [ "$au_now_epoch" -gt "$au_prev_epoch" ]; then
    au_gap_seconds=$((au_now_epoch - au_prev_epoch))
    if [ "$au_gap_seconds" -gt 5400 ]; then
      au_log "[警告] 上次自动更新距今 $((au_gap_seconds / 60)) 分钟（> 90 分钟），crontab 可能写错；请执行 bash $SCRIPT_DIR/auto-update.sh --doctor 自查。"
    fi
  fi
  return 0
}

MODE="normal"
ROLLBACK_REV=""
case "${1:-}" in
  '')
    if [ "$#" -ne 0 ]; then
      printf '[错误] 参数错误。\n' >&2
      exit 2
    fi
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  --status)
    if [ "$#" -ne 1 ]; then
      printf '[错误] --status 不接受额外参数。\n' >&2
      exit 2
    fi
    au_state_print
    exit 0
    ;;
  --doctor)
    if [ "$#" -ne 1 ]; then
      printf '[错误] --doctor 不接受额外参数。\n' >&2
      exit 2
    fi
    MODE="doctor"
    ;;
  --bootstrap)
    if [ "$#" -ne 1 ]; then
      printf '[错误] --bootstrap 不接受额外参数。\n' >&2
      exit 2
    fi
    MODE="bootstrap"
    ;;
  --rollback)
    if [ "$#" -ne 2 ]; then
      printf '[错误] --rollback 需要一个提交 rev 参数。\n' >&2
      exit 2
    fi
    ROLLBACK_REV="$2"
    case "$ROLLBACK_REV" in
      ''|-*) printf '[错误] 无效的回滚提交：%s\n' "$ROLLBACK_REV" >&2; exit 2 ;;
    esac
    MODE="rollback"
    ;;
  *)
    printf '[错误] 未知参数：%s\n' "$1" >&2
    usage >&2
    exit 2
    ;;
esac

if [ "$MODE" = "doctor" ]; then
  # 只读诊断：不取锁、不写状态文件、不改 crontab。
  au_doctor
  exit 0
fi

if ! au_acquire_lock; then
  au_log "已有自动更新任务运行，跳过本次。"
  exit 0
fi

au_rotate_log
old_head=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')
old_head_full=$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || printf '')
au_log "开始自动更新（模式=${MODE}）：旧 HEAD=${old_head}。"

# 执行 git 写操作前快照关键脚本，后续从锁实例目录执行，避免脚本执行中被更新覆盖。
if au_snapshot_scripts; then
  RUN_SYNC_SCRIPT="$AU_INSTANCE_DIR/sync-and-start.sh"
  RUN_COMPOSE_SCRIPT="$AU_INSTANCE_DIR/compose.sh"
else
  RUN_SYNC_SCRIPT="$SCRIPT_DIR/sync-and-start.sh"
  RUN_COMPOSE_SCRIPT="$SCRIPT_DIR/compose.sh"
fi

au_state_init
prev_attempt_at=$(au_state_get lastAttemptAt)
au_state_set lastAttemptAt "$(au_timestamp)"
if [ -n "$old_head_full" ]; then
  au_state_set rollbackHead "$old_head_full"
fi
au_state_set lastError ""

status=0
# 实时逐行追加到统一日志（便于 tail -f auto-update.log 观察进度），
# 同时在子 shell 末尾把真实退出码写入状态文件，避免管道吞掉失败码。
if [ "$MODE" = "bootstrap" ]; then
  (
    DEPLOY_REPO_DIR="$SCRIPT_DIR" DEPLOY_COMPOSE_SCRIPT="$RUN_COMPOSE_SCRIPT" \
      bash "$RUN_SYNC_SCRIPT" --deploy --bootstrap
    printf '%s\n' "$?" > "$STATUS_FILE"
  ) 2>&1 | tee "$OUTPUT_FILE" | while IFS= read -r line || [ -n "$line" ]; do
    au_log "$line"
  done
elif [ "$MODE" = "rollback" ]; then
  if git -C "$SCRIPT_DIR" rev-parse --verify --quiet "${ROLLBACK_REV}^{commit}" >/dev/null 2>&1; then
    (
      git -C "$SCRIPT_DIR" reset --hard "$ROLLBACK_REV" \
        && DEPLOY_REPO_DIR="$SCRIPT_DIR" DEPLOY_COMPOSE_SCRIPT="$RUN_COMPOSE_SCRIPT" \
          bash "$RUN_COMPOSE_SCRIPT" up -d --build
      printf '%s\n' "$?" > "$STATUS_FILE"
    ) 2>&1 | tee "$OUTPUT_FILE" | while IFS= read -r line || [ -n "$line" ]; do
      au_log "$line"
    done
  else
    printf '[错误] 无法解析回滚提交：%s\n' "$ROLLBACK_REV" > "$OUTPUT_FILE"
    au_log "回滚失败：无法解析提交 ${ROLLBACK_REV}。"
    status=1
  fi
else
  (
    # fork 单一真源：不再传 SYNC_SOURCE=upstream；sync-and-start.sh --deploy 固定使用 origin/main。
    DEPLOY_REPO_DIR="$SCRIPT_DIR" DEPLOY_COMPOSE_SCRIPT="$RUN_COMPOSE_SCRIPT" \
      bash "$RUN_SYNC_SCRIPT" --deploy --if-updated
    printf '%s\n' "$?" > "$STATUS_FILE"
  ) 2>&1 | tee "$OUTPUT_FILE" | while IFS= read -r line || [ -n "$line" ]; do
    au_log "$line"
  done
fi

if [ -r "$STATUS_FILE" ]; then
  status=$(cat "$STATUS_FILE" 2>/dev/null || printf '1\n')
else
  status=1
fi

new_head=$(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || printf 'unknown')
new_head_full=$(git -C "$SCRIPT_DIR" rev-parse HEAD 2>/dev/null || printf '')
if [ "$status" -ne 0 ]; then
  au_log "自动更新失败：退出码=${status}，旧 HEAD=${old_head}，当前 HEAD=${new_head}。"
  au_state_set lastResult "failed"
  au_state_set lastError "退出码=${status}（详见 auto-update.log）"
elif [ "$MODE" = "rollback" ]; then
  au_log "回滚成功：旧 HEAD=${old_head}，当前 HEAD=${new_head}。"
  au_state_set lastResult "rollback_success"
  if [ -n "$new_head_full" ]; then
    au_state_set lastSuccessHead "$new_head_full"
    au_state_set rollbackHead "$new_head_full"
  fi
elif [ "$MODE" = "bootstrap" ]; then
  au_log "一次性对齐成功：旧 HEAD=${old_head}，新 HEAD=${new_head}。"
  au_state_set lastResult "bootstrap_success"
  if [ -n "$new_head_full" ]; then
    au_state_set lastSuccessHead "$new_head_full"
  fi
elif grep -q '已是最新版本' "$OUTPUT_FILE"; then
  au_log "自动更新跳过：已是最新版本，旧 HEAD=${old_head}，新 HEAD=${new_head}。"
  au_state_set lastResult "skipped"
  if [ -n "$new_head_full" ]; then
    au_state_set lastSuccessHead "$new_head_full"
  fi
else
  au_log "自动更新成功：旧 HEAD=${old_head}，新 HEAD=${new_head}。"
  au_state_set lastResult "success"
  if [ -n "$new_head_full" ]; then
    au_state_set lastSuccessHead "$new_head_full"
  fi
fi
au_state_commit || au_log "[警告] 写入 .deploy-state 失败（不影响本次结果）。"

# 非阻断的排程新鲜度提示（上次尝试距今 > 90 分钟 → 提示 crontab 可能有误）。
au_warn_stale_schedule "${prev_attempt_at:-}" || true

# best-effort 上游滞后只读探测，仅告警不合并；结果写回 .deploy-state。
if [ "$status" -eq 0 ]; then
  au_probe_upstream_lag "${ORIGIN:-origin}/${BRANCH:-main}" || true
fi

au_rotate_log
exit "$status"
