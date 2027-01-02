const test = require('node:test');
const assert = require('node:assert/strict');
const { EventEmitter } = require('node:events');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const { createWxCredentialStore } = require('../dist/services/wx-login/credential-store');
const { createWxKickoutRecoveryService } = require('../dist/runtime/wx-kickout-recovery');
const { createWorkerManager } = require('../dist/runtime/worker-manager');
const {
    DEFAULT_WX_KICKOUT_RELOGIN,
    normalizeWxKickoutRelogin,
    kickoutBackoffMs,
    resolveKickoutDelayMs,
    isCustomDelayActive,
} = require('../dist/services/wx-login/reconnect-config');

const NOW = 1_730_000_000_000;
const MINUTE = 60_000;

function fakeScheduler(nowRef) {
    const tasks = new Map();
    const setCount = new Map();
    return {
        tasks,
        setCount,
        setTimeoutTask(name, delay, fn) {
            setCount.set(name, (setCount.get(name) || 0) + 1);
            tasks.set(name, { name, kind: 'timeout', delay, fn, nextRunAt: nowRef.value + delay });
            return { name };
        },
        setIntervalTask(name, interval, fn, options = {}) {
            const phaseMs = Number(options.phaseMs) || 0;
            setCount.set(name, (setCount.get(name) || 0) + 1);
            tasks.set(name, {
                name,
                kind: 'interval',
                interval,
                phaseMs,
                preventOverlap: options.preventOverlap !== false,
                fn,
                nextRunAt: nowRef.value + phaseMs + interval,
            });
            return { name };
        },
        clear(name) {
            return tasks.delete(name);
        },
        has(name) {
            return tasks.has(name);
        },
        getDelay(name) {
            return tasks.get(name)?.delay;
        },
        getSnapshot() {
            return {
                tasks: [...tasks.values()].map(task => ({
                    name: task.name,
                    delayMs: task.kind === 'interval' ? task.interval : task.delay,
                    nextRunAt: task.nextRunAt,
                })),
            };
        },
        async run(name) {
            const task = tasks.get(name);
            if (!task) return false;
            try {
                await task.fn();
            } finally {
                if (task.kind === 'timeout' && tasks.get(name) === task) tasks.delete(name);
            }
            return true;
        },
    };
}

function createHarness(options = {}) {
    const nowRef = { value: NOW };
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wx-reconnect-patrol-'));
    const credentialStore = createWxCredentialStore({
        filePath: path.join(dir, 'data', 'wx-credentials.json'),
        now: () => nowRef.value,
    });
    const accounts = [{
        id: '1',
        name: '微信一号',
        code: 'old-code',
        platform: 'wx',
        autoStart: options.autoStart !== undefined ? options.autoStart : true,
    }];
    const settings = {
        wxKickoutRelogin: normalizeWxKickoutRelogin({
            ...DEFAULT_WX_KICKOUT_RELOGIN,
            ...(options.settings || {}),
        }),
    };
    const scheduler = fakeScheduler(nowRef);
    const logs = [];
    const issued = [];
    const started = [];
    let running = !!options.running;
    let randomValue = options.randomValue !== undefined ? options.randomValue : 0;
    const store = {
        getAccounts: () => ({ accounts: accounts.map(account => ({ ...account })) }),
        addOrUpdateAccount: patch => {
            const account = accounts.find(item => item.id === String(patch.id));
            if (account) Object.assign(account, patch);
            return { accounts: accounts.map(item => ({ ...item })) };
        },
        getLoginSettings: () => JSON.parse(JSON.stringify(settings)),
    };
    credentialStore.set('1', {
        openid: 'openid-1',
        loginBuffer: 'lb1',
        refreshToken: 'rt1',
        accessToken: 'at1',
        loginType: 'WX',
        expiresAt: nowRef.value + 7200 * MINUTE,
        expiresIn: 7200,
        observedAt: nowRef.value,
    });
    let issueCodeImpl = options.issueCodeImpl || (async () => `new-code-${issued.length}`);
    const service = createWxKickoutRecoveryService({
        store,
        credentialStore,
        scheduler,
        now: () => nowRef.value,
        random: () => randomValue,
        isAccountRunning: () => running,
        startWorker: account => {
            started.push({ ...account });
            return true;
        },
        issueCode: async (loginBuffer, appId) => {
            issued.push({ loginBuffer, appId });
            return issueCodeImpl(loginBuffer, appId);
        },
        refreshLoginBuffer: async credential => ({
            ...credential,
            loginBuffer: 'lb2',
            refreshToken: 'rt2',
            accessToken: 'at2',
            expiresAt: nowRef.value + 7200 * MINUTE,
            observedAt: nowRef.value,
        }),
        log: () => {},
        addAccountLog: (action, msg, accountId, accountName, extra = {}) => {
            logs.push({ action, msg, accountId, accountName, extra });
        },
    });
    service.rescheduleAll();
    return {
        service,
        scheduler,
        store,
        accounts,
        settings,
        credentialStore,
        nowRef,
        logs,
        issued,
        started,
        setRunning: value => { running = !!value; },
        setRandom: value => { randomValue = value; },
        setIssueCodeImpl: fn => { issueCodeImpl = fn; },
        cleanup: () => fs.rmSync(dir, { recursive: true, force: true }),
    };
}

test('旧配置兼容新字段默认值、范围钳制与网络类封顶延迟', () => {
    const cfg = normalizeWxKickoutRelogin({});
    assert.equal(cfg.reconnectOnDisconnect, true);
    assert.equal(cfg.patrolIntervalMinutes, 20);
    // [FORK] 默认值：dailyLimit 10 / cooldownMinutes 5 / patrolIntervalMinutes 20。
    assert.equal(cfg.cooldownMinutes, 5);
    assert.equal(cfg.dailyLimit, 10);
    assert.equal(DEFAULT_WX_KICKOUT_RELOGIN.dailyLimit, 10);
    assert.equal(DEFAULT_WX_KICKOUT_RELOGIN.cooldownMinutes, 5);
    assert.equal(DEFAULT_WX_KICKOUT_RELOGIN.patrolIntervalMinutes, 20);
    assert.equal(normalizeWxKickoutRelogin({
        reconnectOnDisconnect: false,
        patrolIntervalMinutes: 99999,
        cooldownMinutes: -5,
    }).patrolIntervalMinutes, 1440);
    assert.equal(normalizeWxKickoutRelogin({ cooldownMinutes: 999 }).cooldownMinutes, 240);
    assert.equal(normalizeWxKickoutRelogin({ patrolIntervalMinutes: 0, cooldownMinutes: 0 }).patrolIntervalMinutes, 0);
    // 老配置里的显式值原样保留（不做隐式迁移）。
    assert.equal(normalizeWxKickoutRelogin({ dailyLimit: 5, cooldownMinutes: 10 }).dailyLimit, 5);
    assert.equal(normalizeWxKickoutRelogin({ dailyLimit: 5, cooldownMinutes: 10 }).cooldownMinutes, 10);
});

test('网络类来源（disconnect / heartbeat_timeout / patrol）延迟恒在 10–15 分钟区间', () => {
    const cfg = normalizeWxKickoutRelogin({});
    for (const source of ['disconnect', 'heartbeat_timeout', 'patrol']) {
        for (const index of [0, 1, 4, 9]) {
            const low = resolveKickoutDelayMs(cfg, index, NOW, { source, random: () => 0 });
            const high = resolveKickoutDelayMs(cfg, index, NOW, { source, random: () => 0.999999 });
            // index=0：10min + 0–60s 抖动；index>=1：14min + 0–60s 抖动（不再跳到 30/60/180 分钟）。
            assert.equal(low, (index === 0 ? 10 : 14) * MINUTE, `${source}#${index} 下界`);
            assert.ok(high > low && high < 15 * MINUTE, `${source}#${index} 上界：${high}`);
            assert.ok(high >= 10 * MINUTE && high < 15 * MINUTE, `${source}#${index} 必须封顶在 15 分钟内`);
        }
    }
    // 默认抖动落在 [0, 60s) 内，绝不越过 15 分钟上限。
    for (const index of [0, 3, 7]) {
        const value = resolveKickoutDelayMs(cfg, index, NOW, { source: 'heartbeat_timeout' });
        assert.ok(value >= 10 * MINUTE && value <= 15 * MINUTE, `未注入随机数时越界：${value}`);
    }
});

test('被踢 / ws_400 / 无来源仍沿用上游 kickoutBackoffMs 递增退避', () => {
    const cfg = normalizeWxKickoutRelogin({});
    const indexes = [0, 1, 2, 3, 9];
    const expectedMinutes = [5, 30, 60, 180, 180];
    for (const source of ['kickout', 'ws_400', undefined]) {
        indexes.forEach((index, position) => {
            const options = source === undefined ? { random: () => 0.5 } : { source, random: () => 0.5 };
            const value = resolveKickoutDelayMs(cfg, index, NOW, options);
            assert.equal(value, expectedMinutes[position] * MINUTE, `${source}#${index}`);
            assert.equal(value, kickoutBackoffMs(index), `${source}#${index} 必须与 kickoutBackoffMs 一致`);
        });
    }
});

test('有效期内自定义 delayMinutes 优先于网络类封顶', () => {
    const custom = normalizeWxKickoutRelogin({
        delayMinutes: 17,
        validUntil: new Date(NOW + 60 * MINUTE).toISOString(),
    });
    assert.equal(isCustomDelayActive(custom, NOW), true);
    for (const source of ['disconnect', 'heartbeat_timeout', 'patrol', 'kickout']) {
        for (const index of [0, 1, 9]) {
            assert.equal(
                resolveKickoutDelayMs(custom, index, NOW, { source, random: () => 0.9 }),
                17 * MINUTE,
                `${source}#${index} 自定义延迟必须优先`,
            );
        }
    }
    // 有效期过后回到网络类封顶窗口。
    assert.equal(isCustomDelayActive(custom, NOW + 61 * MINUTE), false);
    assert.equal(
        resolveKickoutDelayMs(custom, 3, NOW + 61 * MINUTE, { source: 'disconnect', random: () => 0 }),
        14 * MINUTE,
    );
});

test('普通断线按网络类封顶延迟排程，到点换新 Code 并启动 Worker；缺失 wasLoginReady 向后兼容', async t => {
    const h = createHarness({ randomValue: 0.5 });
    t.after(h.cleanup);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', { source: 'ws_close' }), true);
    assert.equal(h.service.getStatus('1').lastReason, 'disconnect');
    // 10 分钟基础延迟 + 0–60s 抖动（random=0.5 → +30s）。
    assert.equal(h.scheduler.getDelay('relogin_1'), 10 * MINUTE + 30_000);
    assert.equal(h.issued.length, 0);
    assert.equal(h.started.length, 0);
    assert.equal(h.logs.some(entry => entry.action === 'kickout_relogin_scheduled' && entry.extra.reason === 'disconnect'), true);

    await h.scheduler.run('relogin_1');
    assert.equal(h.issued.length, 1);
    assert.equal(h.started.length, 1);
    assert.equal(h.accounts[0].code, 'new-code-1');
    const status = h.service.getStatus('1');
    assert.equal(status.lastReconnectAt, NOW);
    assert.equal(status.cooldownUntil, NOW + 5 * MINUTE);
    assert.equal(status.attempts, 1);
    assert.equal(status.failures, 0);
});

test('未登录成功即断开（wasLoginReady=false）不排程普通断线，登录态失效仍排程', t => {
    const h = createHarness();
    t.after(h.cleanup);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', { source: 'login_timeout', wasLoginReady: false }), false);
    assert.equal(h.scheduler.has('relogin_1'), false);
    assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_skipped'), true);
    assert.equal(h.service.onTerminalEvent('1', 'ws_400', { code: 400 }), true);
    assert.equal(h.scheduler.has('relogin_1'), true);
});

test('兜底巡检命中只转交 scheduleKickoutRelogin，不直接换码或启动 Worker', async t => {
    const h = createHarness({ settings: { patrolIntervalMinutes: 20 } });
    t.after(h.cleanup);
    const patrol = h.scheduler.tasks.get('wx_patrol_1');
    assert.ok(patrol);
    assert.equal(patrol.kind, 'interval');
    assert.equal(patrol.interval, 20 * MINUTE);
    assert.ok(patrol.phaseMs >= 0 && patrol.phaseMs <= Math.floor(20 * MINUTE / 3));
    assert.equal(patrol.preventOverlap, true);

    // 宽限期内巡检不触发。
    h.nowRef.value += 119_000;
    await h.scheduler.run('wx_patrol_1');
    assert.equal(h.scheduler.has('relogin_1'), false);

    h.nowRef.value += 2_000;
    await h.scheduler.run('wx_patrol_1');
    assert.equal(h.scheduler.has('relogin_1'), true);
    assert.equal(h.scheduler.getDelay('relogin_1'), 10 * MINUTE);
    assert.equal(h.issued.length, 0);
    assert.equal(h.started.length, 0);
    assert.equal(h.logs.some(entry => entry.action === 'patrol_reconnect_scheduled'), true);
    assert.equal(h.service.getStatus('1').lastReason, 'patrol');
    assert.equal(h.service.getStatus('1').patrolEnabled, true);

    await h.scheduler.run('relogin_1');
    assert.equal(h.issued.length, 1);
    assert.equal(h.started.length, 1);
});

test('运行中、手动停止、已排程、换码在途均跳过；冷却中顺延而不丢弃排程', async t => {
    const h = createHarness();
    t.after(h.cleanup);

    // 终端事件瞬间模拟 stopWorker 已发 stop 但 workers 尚未删除：事件先排程；
    // 巡检越过启动宽限期后因运行中直接跳过；等真正停机后再触发排程，完成自动连回。
    h.setRunning(true);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), true);
    h.nowRef.value += 121_000;
    await h.scheduler.run('wx_patrol_1');
    assert.equal(h.scheduler.has('relogin_1'), true);
    h.setRunning(false);
    await h.scheduler.run('relogin_1');
    assert.equal(h.issued.length, 1);
    assert.equal(h.started.length, 1);
    // 跳过冷却期，继续验证后续守卫。
    h.nowRef.value += 11 * MINUTE;

    // 同账号重复断线只保留一个排程。
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), true);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), true);
    assert.equal(h.scheduler.setCount.get('relogin_1'), 2);
    h.accounts[0].autoStart = false;
    h.service.onManualStop('1');
    assert.equal(h.scheduler.has('relogin_1'), false);
    assert.equal(h.scheduler.has('wx_patrol_1'), false);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), false);
    assert.equal(h.service.onTerminalEvent('1', 'kickout', {}), false);
    h.accounts[0].autoStart = true;
    h.service.onManualStart('1');
    assert.equal(h.scheduler.has('wx_patrol_1'), true);

    // 换码在途时不重复排程，且并发只签一次 Code。
    let release;
    const gate = new Promise(resolve => { release = resolve; });
    let entered;
    const enteredPromise = new Promise(resolve => { entered = resolve; });
    h.setIssueCodeImpl(async () => { entered(); await gate; return 'single-code'; });
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), true);
    const reloginTask = h.scheduler.tasks.get('relogin_1');
    const reloginPromise = reloginTask.fn();
    await enteredPromise;
    assert.equal(h.service.onTerminalEvent('1', 'kickout', {}), true);
    assert.equal(h.scheduler.setCount.get('relogin_1'), 3);
    await h.scheduler.run('wx_patrol_1');
    assert.equal(h.issued.length, 2);
    release();
    await reloginPromise;
    assert.equal(h.issued[0].loginBuffer, 'lb1');
    assert.equal(h.service.getStatus('1').lastReconnectAt, h.nowRef.value);
    // [FORK] 冷却期命中不再丢排程：仍然排程（顺延），并记录 auto_relogin_deferred。
    assert.equal(h.service.onTerminalEvent('1', 'kickout', {}), true);
    assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_deferred' && entry.extra.cooldownUntil > 0), true);
    assert.equal(h.scheduler.has('relogin_1'), true);
});

test('冷却期命中不再丢弃排程：顺延到冷却结束或常规延迟（取较晚者）', async t => {
    const h = createHarness({ settings: { patrolIntervalMinutes: 20, cooldownMinutes: 10 } });
    t.after(h.cleanup);
    assert.equal(await h.service.refreshAccountCode('1', 'disconnect'), true);
    assert.equal(h.service.getStatus('1').lastReconnectAt, NOW);

    // 越过启动宽限期（120s）但仍在冷却期（10min）内：巡检命中必须顺延而不是丢排程。
    h.nowRef.value += 121_000;
    await h.scheduler.run('wx_patrol_1');
    assert.equal(h.scheduler.has('relogin_1'), true);
    // 常规延迟（attempts=1 → 网络类 14 分钟）晚于冷却剩余（约 8 分钟）→ 取 14 分钟。
    assert.equal(h.scheduler.getDelay('relogin_1'), 14 * MINUTE);
    const deferred = h.logs.find(entry => entry.action === 'auto_relogin_deferred');
    assert.ok(deferred, '冷却命中应记录 auto_relogin_deferred');
    assert.equal(deferred.extra.reason, 'patrol');
    assert.equal(deferred.extra.delayMs, 14 * MINUTE);
    assert.equal(deferred.extra.cooldownUntil, NOW + 10 * MINUTE);
    assert.equal(deferred.extra.attempts, 1);
    assert.ok(deferred.msg.includes('冷却期'), deferred.msg);
    assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_skipped' && entry.extra.cooldownUntil > 0), false);

    // 排程日志带上预计连回时刻（本地 HH:mm）与顺延标记。
    const scheduled = h.logs.filter(entry => entry.action === 'kickout_relogin_scheduled').pop();
    assert.ok(scheduled, '应记录 kickout_relogin_scheduled');
    assert.ok(/预计 \d{2}:\d{2}/.test(scheduled.msg), scheduled.msg);
    assert.equal(scheduled.extra.deferredByCooldown, true);
    assert.equal(scheduled.extra.scheduledAt, h.nowRef.value + 14 * MINUTE);
    assert.equal(scheduled.extra.cooldownUntil, NOW + 10 * MINUTE);
    h.service.onManualStop('1');
});

test('冷却剩余晚于常规延迟时，延迟取冷却剩余', async t => {
    const h = createHarness({ settings: { patrolIntervalMinutes: 20, cooldownMinutes: 60 } });
    t.after(h.cleanup);
    assert.equal(await h.service.refreshAccountCode('1', 'heartbeat_timeout'), true);
    h.nowRef.value += 121_000;
    // 心跳超时同样是网络类：常规 14 分钟 < 冷却剩余（60min - 121s）→ 取冷却剩余。
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', { source: 'heartbeat_timeout' }), true);
    assert.equal(h.scheduler.has('relogin_1'), true);
    assert.equal(h.scheduler.getDelay('relogin_1'), 60 * MINUTE - 121_000);
    const deferred = h.logs.filter(entry => entry.action === 'auto_relogin_deferred').pop();
    assert.ok(deferred);
    assert.equal(deferred.extra.reason, 'heartbeat_timeout');
    assert.equal(deferred.extra.delayMs, 60 * MINUTE - 121_000);
    assert.equal(deferred.extra.cooldownUntil, NOW + 60 * MINUTE);
    const scheduled = h.logs.filter(entry => entry.action === 'kickout_relogin_scheduled').pop();
    assert.ok(scheduled.msg.includes('心跳超时断线'), scheduled.msg);
    assert.ok(/预计 \d{2}:\d{2}/.test(scheduled.msg), scheduled.msg);
    assert.equal(scheduled.extra.deferredByCooldown, true);
});

test('冷却期结束后正常排程；关闭巡检或开关后不再触发', async t => {
    const h = createHarness({ settings: { patrolIntervalMinutes: 20, cooldownMinutes: 10 } });
    t.after(h.cleanup);
    assert.equal(await h.service.refreshAccountCode('1', 'disconnect'), true);
    // 宽限期内巡检不触发（既不排程也不顺延）。
    await h.scheduler.run('wx_patrol_1');
    assert.equal(h.scheduler.has('relogin_1'), false);

    h.nowRef.value += 11 * MINUTE;
    await h.scheduler.run('wx_patrol_1');
    assert.equal(h.scheduler.has('relogin_1'), true);
    // 当天已有一次成功尝试（attempts=1），网络类延迟仍是 14 分钟封顶，不再跳到 30 分钟。
    assert.equal(h.scheduler.getDelay('relogin_1'), 14 * MINUTE);
    assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_deferred'), false, '冷却已结束，不应再顺延');
    h.service.onManualStop('1');

    h.settings.wxKickoutRelogin.patrolIntervalMinutes = 0;
    h.accounts[0].autoStart = true;
    h.service.onManualStart('1');
    assert.equal(h.scheduler.has('wx_patrol_1'), false);
    assert.equal(h.service.getStatus('1').patrolEnabled, false);

    h.settings.wxKickoutRelogin.patrolIntervalMinutes = 20;
    h.service.rescheduleAll();
    assert.equal(h.scheduler.has('wx_patrol_1'), true);
    h.settings.wxKickoutRelogin.enabled = false;
    assert.equal(h.service.rescheduleAll(), 0);
    assert.equal(h.scheduler.has('wx_patrol_1'), false);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), false);
});

test('每日预算与连续失败熔断对普通断线和巡检同样生效', async t => {
    const limited = createHarness({
        settings: { dailyLimit: 1 },
        issueCodeImpl: async () => { throw new Error('socket read timeout'); },
    });
    t.after(limited.cleanup);
    assert.equal(limited.service.onTerminalEvent('1', 'disconnect', {}), true);
    await limited.scheduler.run('relogin_1');
    assert.equal(limited.logs.some(entry => entry.action === 'auto_relogin_blocked'), true);
    assert.equal(limited.service.onTerminalEvent('1', 'disconnect', {}), false);
    limited.nowRef.value += 121_000;
    await limited.scheduler.run('wx_patrol_1');
    assert.equal(limited.scheduler.has('relogin_1'), false);
    assert.equal(limited.issued.length, 1);

    const circuit = createHarness({
        settings: { dailyLimit: 5 },
        issueCodeImpl: async () => { throw new Error('socket read timeout'); },
    });
    t.after(circuit.cleanup);
    for (let i = 0; i < 3; i += 1) {
        assert.equal(circuit.service.onTerminalEvent('1', 'disconnect', {}), true);
        await circuit.scheduler.run('relogin_1');
    }
    assert.equal(circuit.service.getStatus('1').failures, 3);
    assert.equal(circuit.service.onTerminalEvent('1', 'disconnect', {}), false);
    assert.equal(circuit.logs.some(entry => entry.action === 'auto_relogin_blocked'), true);
});

test('手动停止与关闭开关取消在途恢复，巡检与信用代码不会错乱写入', async t => {
    let release;
    const gate = new Promise(resolve => { release = resolve; });
    let entered;
    const enteredPromise = new Promise(resolve => { entered = resolve; });
    const h = createHarness({
        issueCodeImpl: async () => { entered(); await gate; return 'late-code'; },
    });
    t.after(h.cleanup);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), true);
    const reloginTask = h.scheduler.tasks.get('relogin_1');
    const reloginPromise = reloginTask.fn();
    await enteredPromise;
    h.service.onManualStop('1');
    release();
    await reloginPromise;
    assert.equal(h.accounts[0].code, 'old-code');
    assert.equal(h.started.length, 0);
    assert.equal(h.scheduler.has('relogin_1'), false);
    assert.equal(h.scheduler.has('wx_patrol_1'), false);
    assert.equal(h.service.getStatus('1').lastReconnectAt, 0);
});

test('worker-manager 透传 account_disconnected 的 wasLoginReady 字段', t => {
    const workers = {};
    const emitted = [];
    class FakeWorker extends EventEmitter {
        constructor() {
            super();
            this.exitCode = null;
            this.signalCode = null;
        }
        send() {}
        postMessage() {}
        kill() {}
    }
    const manager = createWorkerManager({
        fork: () => { throw new Error('not used'); },
        WorkerThread: FakeWorker,
        runtimeMode: 'thread',
        processRef: { pkg: undefined, env: {}, execPath: process.execPath },
        mainEntryPath: '/tmp/main.js',
        workerScriptPath: '/tmp/worker.js',
        workers,
        globalLogs: [],
        log: () => {},
        addAccountLog: () => {},
        normalizeStatusForPanel: data => data,
        buildConfigSnapshotForAccount: () => ({}),
        getOfflineAutoDeleteMs: () => Infinity,
        triggerOfflineReminder: () => {},
        addOrUpdateAccount: () => {},
        deleteAccount: () => {},
        onTerminalEvent: (accountId, kind, payload) => {
            emitted.push({ accountId, kind, payload });
            return true;
        },
    });
    assert.equal(manager.startWorker({ id: '1', name: '微信一号', code: 'c', platform: 'wx' }), true);
    assert.equal(manager.startWorker({ id: '2', name: '微信二号', code: 'c2', platform: 'wx' }), true);
    workers['1'].process.emit('message', { type: 'account_disconnected', source: 'heartbeat_timeout', wasLoginReady: false });
    workers['2'].process.emit('message', { type: 'account_disconnected', source: 'ws_close' });
    assert.equal(emitted.length, 2);
    assert.equal(emitted[0].kind, 'disconnect');
    assert.equal(emitted[0].payload.wasLoginReady, false);
    assert.equal(emitted[1].kind, 'disconnect');
    assert.equal(emitted[1].payload.wasLoginReady, true);
    manager.stopWorker('1');
});

test('shutdown 后普通断线不排程，在途任务也不换码或启动 Worker', async t => {
    const h = createHarness();
    t.after(h.cleanup);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', { wasLoginReady: true }), true);
    const reloginTask = h.scheduler.tasks.get('relogin_1');
    assert.ok(reloginTask);
    h.service.shutdown();
    assert.equal(h.scheduler.has('relogin_1'), false);
    assert.equal(h.scheduler.has('wx_patrol_1'), false);
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', { wasLoginReady: true }), false);
    assert.equal(h.scheduler.has('relogin_1'), false);
    await reloginTask.fn();
    assert.equal(h.issued.length, 0);
    assert.equal(h.started.length, 0);
});

// 真实 stopWorker 时序：account_disconnected 事件先到达（workers[id] 仍在），
// 定时器触发前才真正移除 workers[id]。两条断线路径都必须先排程，再由定时器判断运行状态。
const REAL_STOP_CASES = [
    { label: '普通断线', reason: 'disconnect', payload: { source: 'ws_close', wasLoginReady: true } },
    { label: '心跳超时', reason: 'heartbeat_timeout', payload: { source: 'heartbeat_timeout', wasLoginReady: true } },
];

for (const item of REAL_STOP_CASES) {
    test(`${item.label}：事件时运行中、定时器触发时仍运行中 → 跳过且不消耗每日预算`, async t => {
        const h = createHarness();
        t.after(h.cleanup);
        h.setRunning(true);
        assert.equal(h.service.onTerminalEvent('1', 'disconnect', item.payload), true);
        assert.equal(h.service.getStatus('1').lastReason, item.reason);
        assert.equal(h.scheduler.has('relogin_1'), true);
        await h.scheduler.run('relogin_1');
        assert.equal(h.issued.length, 0);
        assert.equal(h.started.length, 0);
        assert.equal(h.scheduler.has('relogin_1'), false);
        assert.equal(h.service.getStatus('1').attempts, 0);
        assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_skipped'), true);
    });

    test(`${item.label}：事件时运行中、定时器触发前已停机 → 自动连回成功`, async t => {
        const h = createHarness();
        t.after(h.cleanup);
        h.setRunning(true);
        assert.equal(h.service.onTerminalEvent('1', 'disconnect', item.payload), true);
        assert.equal(h.service.getStatus('1').lastReason, item.reason);
        h.setRunning(false);
        await h.scheduler.run('relogin_1');
        assert.equal(h.issued.length, 1);
        assert.equal(h.started.length, 1);
        assert.equal(h.accounts[0].code, 'new-code-1');
        assert.equal(h.service.getStatus('1').attempts, 1);
    });
}

test('连续失败 3 次熔断与预算耗尽仍在冷却判断之前拦截（上游硬底线不变）', async t => {
    const h = createHarness({
        settings: { dailyLimit: 10, cooldownMinutes: 60 },
        issueCodeImpl: async () => { throw new Error('socket read timeout'); },
    });
    t.after(h.cleanup);
    for (let i = 0; i < 3; i += 1) {
        assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), true);
        await h.scheduler.run('relogin_1');
    }
    assert.equal(h.service.getStatus('1').failures, 3);
    // 熔断后即使仍处冷却期也不得再排程，且必须走 auto_relogin_blocked 而非顺延。
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), false);
    assert.equal(h.scheduler.has('relogin_1'), false);
    assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_blocked'), true);
    assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_deferred'), false);
});

test('每日上限耗尽后不再排程也不顺延（dailyLimit 生效）', async t => {
    const h = createHarness({ settings: { dailyLimit: 1, cooldownMinutes: 60 } });
    t.after(h.cleanup);
    assert.equal(await h.service.refreshAccountCode('1', 'disconnect'), true);
    // attempts=1 → 已达 dailyLimit=1；冷却期内再次触发应被预算拦截。
    assert.equal(h.service.onTerminalEvent('1', 'disconnect', {}), false);
    assert.equal(h.scheduler.has('relogin_1'), false);
    assert.equal(h.logs.some(entry => entry.action === 'auto_relogin_blocked'), true);
});
