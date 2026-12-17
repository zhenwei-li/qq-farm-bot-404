#!/bin/sh
set -eu

# Docker 容器无法可靠读取 macOS/Linux 宿主机名，因此在宿主机上获取后传入 Compose。
# 设备名按优先级探测：NAPCAT_DEVICE_NAME > scutil > hostname -s > hostname >
# uname -n > /proc/sys/kernel/hostname > /etc/hostname > 固定默认值。
# 所有探测命令都静默 stderr 并忽略失败，保证本脚本绝不因取不到名字而中断。
resolve_device_name() {
  _candidate=""

  # macOS：scutil 读取 LocalHostName
  if command -v scutil >/dev/null 2>&1; then
    _candidate="$(scutil --get LocalHostName 2>/dev/null || true)"
    if [ -n "$_candidate" ]; then
      printf '%s' "$_candidate"
      return 0
    fi
  fi

  # 短主机名（部分系统不支持 -s，失败则继续下一个候选）
  if command -v hostname >/dev/null 2>&1; then
    _candidate="$(hostname -s 2>/dev/null || true)"
    if [ -n "$_candidate" ]; then
      printf '%s' "$_candidate"
      return 0
    fi
  fi

  # 完整主机名
  if command -v hostname >/dev/null 2>&1; then
    _candidate="$(hostname 2>/dev/null || true)"
    if [ -n "$_candidate" ]; then
      printf '%s' "$_candidate"
      return 0
    fi
  fi

  # uname -n（不依赖 hostname 命令）
  if command -v uname >/dev/null 2>&1; then
    _candidate="$(uname -n 2>/dev/null || true)"
    if [ -n "$_candidate" ]; then
      printf '%s' "$_candidate"
      return 0
    fi
  fi

  # Linux 常见位置：/proc/sys/kernel/hostname
  if [ -r /proc/sys/kernel/hostname ]; then
    _candidate="$(cat /proc/sys/kernel/hostname 2>/dev/null || true)"
    if [ -n "$_candidate" ]; then
      printf '%s' "$_candidate"
      return 0
    fi
  fi

  # Linux 常见位置：/etc/hostname
  if [ -r /etc/hostname ]; then
    _candidate="$(cat /etc/hostname 2>/dev/null || true)"
    if [ -n "$_candidate" ]; then
      printf '%s' "$_candidate"
      return 0
    fi
  fi

  # 全部失败时的安全固定默认值
  printf '%s' 'qq-farm-bot'
}

if [ -z "${NAPCAT_DEVICE_NAME:-}" ]; then
  NAPCAT_DEVICE_NAME="$(resolve_device_name || true)"
fi

# 最后兜底：无论上面发生什么，导出的值一定非空。
if [ -z "${NAPCAT_DEVICE_NAME:-}" ]; then
  NAPCAT_DEVICE_NAME='qq-farm-bot'
fi
export NAPCAT_DEVICE_NAME

exec docker compose "$@"
