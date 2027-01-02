import type { WxKickoutReloginConfig } from '../../types/config';
export {};

const MINUTE_MS = 60_000;
const BACKOFF_STEPS_MS = [5 * MINUTE_MS, 30 * MINUTE_MS, 60 * MINUTE_MS, 3 * 60 * MINUTE_MS];
const MAX_DAILY_LIMIT = 999;
const MAX_CONSECUTIVE_FAILURES = 3;
const MAX_PATROL_INTERVAL_MINUTES = 1440;
const MAX_COOLDOWN_MINUTES = 240;

// [FORK] 网络类掉线（disconnect / heartbeat_timeout / patrol）的统一延迟窗口。
// 上游 kickoutBackoffMs 在 attemptIndex>=1 时会跳到 30min/60min/180min，
// 对「家里网络抖动导致心跳超时」这类可自愈场景过于保守（实测出现 3 小时才连回），
// 因此 fork 对网络类来源额外封顶在 10–15 分钟；被踢/ws_400 仍沿用上游退避。
const NETWORK_DELAY_MIN_MS = 10 * MINUTE_MS;
const NETWORK_DELAY_BASE_MAX_MS = 14 * MINUTE_MS;
const NETWORK_DELAY_CAP_MS = 15 * MINUTE_MS;
const NETWORK_DELAY_JITTER_MS = 60_000;
// [FORK] 归入「网络类」的触发来源（不含 kickout / ws_400 等需要长冷却的封禁类来源）。
const NETWORK_SOURCES = ['disconnect', 'heartbeat_timeout', 'patrol'];

const DEFAULT_WX_KICKOUT_RELOGIN: WxKickoutReloginConfig = {
  enabled: true,
  delayMinutes: 0,
  dailyLimit: 10,
  validUntil: '',
  reconnectOnDisconnect: true,
  patrolIntervalMinutes: 20,
  cooldownMinutes: 5,
};

function clampInt(value: unknown, min: number, max: number, fallback: number): number {
  const parsed = Number(value);
  if (!Number.isFinite(parsed)) return fallback;
  return Math.max(min, Math.min(max, Math.floor(parsed)));
}

function normalizeWxKickoutRelogin(input: unknown): WxKickoutReloginConfig {
  const src = input && typeof input === 'object' ? input as Record<string, unknown> : {};
  const enabled = typeof src.enabled === 'boolean' ? src.enabled : DEFAULT_WX_KICKOUT_RELOGIN.enabled;
  const validUntil = typeof src.validUntil === 'string' ? src.validUntil.trim().slice(0, 64) : '';
  const dailyLimit = src.dailyLimit === undefined || src.dailyLimit === null || src.dailyLimit === ''
    ? DEFAULT_WX_KICKOUT_RELOGIN.dailyLimit
    : clampInt(src.dailyLimit, 0, MAX_DAILY_LIMIT, DEFAULT_WX_KICKOUT_RELOGIN.dailyLimit);
  const reconnectOnDisconnect = typeof src.reconnectOnDisconnect === 'boolean'
    ? src.reconnectOnDisconnect
    : DEFAULT_WX_KICKOUT_RELOGIN.reconnectOnDisconnect;
  return {
    enabled,
    delayMinutes: clampInt(src.delayMinutes, 0, 4320, DEFAULT_WX_KICKOUT_RELOGIN.delayMinutes),
    dailyLimit,
    validUntil,
    reconnectOnDisconnect,
    patrolIntervalMinutes: clampInt(
      src.patrolIntervalMinutes,
      0,
      MAX_PATROL_INTERVAL_MINUTES,
      DEFAULT_WX_KICKOUT_RELOGIN.patrolIntervalMinutes,
    ),
    cooldownMinutes: clampInt(
      src.cooldownMinutes,
      0,
      MAX_COOLDOWN_MINUTES,
      DEFAULT_WX_KICKOUT_RELOGIN.cooldownMinutes,
    ),
  };
}

function kickoutBackoffMs(attemptIndex: number): number {
  const index = Math.max(0, Math.floor(Number(attemptIndex) || 0));
  return BACKOFF_STEPS_MS[Math.min(index, BACKOFF_STEPS_MS.length - 1)];
}

/** 自定义延迟必须带明确时区；datetime-local 的裸字符串不按服务器时区猜测。 */
function isCustomDelayActive(cfg: WxKickoutReloginConfig, now = Date.now()): boolean {
  const delayMinutes = Number(cfg?.delayMinutes) || 0;
  if (delayMinutes <= 0) return false;
  const raw = String(cfg?.validUntil || '').trim();
  if (!raw) return true;
  if (!/(?:Z|[+-]\d{2}:\d{2})$/.test(raw)) return false;
  const validUntil = Date.parse(raw);
  return Number.isFinite(validUntil) && validUntil > now;
}

export interface ResolveKickoutDelayOptions {
  /** 触发来源；disconnect / heartbeat_timeout / patrol 走 fork 的网络类 10–15 分钟封顶窗口。 */
  source?: string;
  /** 可注入随机数，便于测试固定抖动。 */
  random?: () => number;
}

function resolveKickoutDelayMs(
  cfg: WxKickoutReloginConfig,
  attemptIndex: number,
  now = Date.now(),
  options: ResolveKickoutDelayOptions = {},
): number {
  // 1) 实名自定义延迟永远优先（上游语义，不受 fork 的网络类封顶影响）。
  if (isCustomDelayActive(cfg, now)) {
    return Math.max(1, Math.floor(Number(cfg.delayMinutes) || 0)) * MINUTE_MS;
  }
  const index = Math.max(0, Math.floor(Number(attemptIndex) || 0));
  const source = String(options?.source || '');
  // 2) 网络类来源：无论第几次重试都封顶在 10–15 分钟。
  //    index=0 → kickoutBackoffMs=5min → 夹到 10min → 10–11 分钟；
  //    index>=1 → 夹到 14min → 14–15 分钟。避免 attemptIndex 累积后跳到 3 小时。
  if (NETWORK_SOURCES.indexOf(source) >= 0) {
    const random = typeof options?.random === 'function' ? options.random : () => Math.random();
    const ratio = Math.max(0, Math.min(1, Number(random()) || 0));
    const base = Math.max(
      NETWORK_DELAY_MIN_MS,
      Math.min(kickoutBackoffMs(index), NETWORK_DELAY_BASE_MAX_MS),
    );
    return Math.min(NETWORK_DELAY_CAP_MS, base + Math.floor(ratio * NETWORK_DELAY_JITTER_MS));
  }
  // 3) 其余来源（kickout / ws_400 / 无 source）沿用上游递增退避，一字不改。
  return kickoutBackoffMs(index);
}

/** 连续失败熔断是安全底线，不随 dailyLimit=0（不限次数）一起关闭。 */
function isReloginBudgetExhausted(cfg: WxKickoutReloginConfig, recovery: { attempts: number; failures: number }): boolean {
  if (Number(recovery?.failures) >= MAX_CONSECUTIVE_FAILURES) return true;
  const limit = Number(cfg?.dailyLimit) || 0;
  if (limit <= 0) return false;
  return Number(recovery?.attempts) >= limit;
}

module.exports = {
  DEFAULT_WX_KICKOUT_RELOGIN,
  MAX_CONSECUTIVE_FAILURES,
  normalizeWxKickoutRelogin,
  kickoutBackoffMs,
  isCustomDelayActive,
  resolveKickoutDelayMs,
  isReloginBudgetExhausted,
};
