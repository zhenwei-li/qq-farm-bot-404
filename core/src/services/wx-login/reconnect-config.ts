import type { WxKickoutReloginConfig } from '../../types/config';
export {};

const MINUTE_MS = 60_000;
const BACKOFF_STEPS_MS = [5 * MINUTE_MS, 30 * MINUTE_MS, 60 * MINUTE_MS, 3 * 60 * MINUTE_MS];
const MAX_DAILY_LIMIT = 999;
const MAX_CONSECUTIVE_FAILURES = 3;
const MAX_PATROL_INTERVAL_MINUTES = 1440;
const MAX_COOLDOWN_MINUTES = 240;

const DEFAULT_WX_KICKOUT_RELOGIN: WxKickoutReloginConfig = {
  enabled: true,
  delayMinutes: 0,
  dailyLimit: 5,
  validUntil: '',
  reconnectOnDisconnect: true,
  patrolIntervalMinutes: 20,
  cooldownMinutes: 10,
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
  /** 触发来源；disconnect / patrol 首次使用保守延迟，避免网络抖动反复顶号。 */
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
  if (isCustomDelayActive(cfg, now)) {
    return Math.max(1, Math.floor(Number(cfg.delayMinutes) || 0)) * MINUTE_MS;
  }
  const source = String(options?.source || '');
  const conservative = source === 'disconnect' || source === 'patrol';
  const index = Math.max(0, Math.floor(Number(attemptIndex) || 0));
  if (conservative && index === 0) {
    const random = typeof options?.random === 'function' ? options.random : () => Math.random();
    const ratioA = Math.max(0, Math.min(1, Number(random()) || 0));
    const ratioB = Math.max(0, Math.min(1, Number(random()) || 0));
    // 10–15 分钟基础延迟 + 0–60s 抖动，明显长于被踢路径的 5 分钟。
    return 10 * MINUTE_MS + Math.floor(ratioA * 5 * MINUTE_MS) + Math.floor(ratioB * MINUTE_MS);
  }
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
