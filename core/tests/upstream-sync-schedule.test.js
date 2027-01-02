const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

// 上游同步链路（Mac launchd 同步上游 → fork）与 --sync-only / --doctor 的测试。
// 覆盖的交付文件（供覆盖率元测试引用）：
//   sync-upstream-mac.sh、sync-and-start.sh、auto-update.sh、.deploy-common.sh、
//   .gitignore、README.md、core/src/runtime/wx-kickout-recovery.ts
const REPO_ROOT = path.resolve(__dirname, '../..');
const DELIVERABLE_FILES = [
    'sync-upstream-mac.sh',
    'sync-and-start.sh',
    'auto-update.sh',
    '.deploy-common.sh',
    '.gitignore',
    'README.md',
    'core/src/runtime/wx-kickout-recovery.ts',
];

const REAL_GIT = execFileSync('which', ['git'], { encoding: 'utf8' }).trim();

function run(cmd, args, options = {}) {
    return spawnSync(cmd, args, { encoding: 'utf8', ...options });
}

function git(args, options = {}) {
    const result = run(REAL_GIT, args, options);
    if (result.status !== 0) {
        throw new Error(`git ${args.join(' ')} 失败：${result.stderr || result.stdout}`);
    }
    return result.stdout.trim();
}

function writeStub(dir, name, body) {
    const target = path.join(dir, name);
    fs.writeFileSync(target, `#!/bin/sh\n${body}\n`, { mode: 0o755 });
    return target;
}

/**
 * 本地 git 夹具：origin（fork 裸仓）+ upstream（上游裸仓）+ work（开发机工作副本）。
 * docker / crontab / launchctl 全部用 stub 拦截，避免真实副作用。
 */
function createFixture() {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'upstream-sync-'));
    const originBare = path.join(root, 'origin.git');
    const upstreamBare = path.join(root, 'upstream.git');
    const seed = path.join(root, 'seed');
    const work = path.join(root, 'work');
    const bin = path.join(root, 'bin');
    fs.mkdirSync(bin);

    const dockerLog = path.join(root, 'docker.log');
    const cronLog = path.join(root, 'crontab.log');
    const cronFile = path.join(root, 'crontab.txt');

    // 假 docker：任何调用都记录（--sync-only 下必须为空）。
    writeStub(bin, 'docker', [
        `printf '%s\\n' "$*" >> '${dockerLog}'`,
        'exit 0',
    ].join('\n'));
    // 假 crontab：只读打印固定条目，并记录调用参数（--doctor 绝不能改写）。
    writeStub(bin, 'crontab', [
        `printf '%s\\n' "$*" >> '${cronLog}'`,
        `case "$1" in -l) cat '${cronFile}' 2>/dev/null || true ;; esac`,
        'exit 0',
    ].join('\n'));

    const env = {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        GIT_AUTHOR_NAME: 'Upstream Sync Test',
        GIT_AUTHOR_EMAIL: 'upstream-sync@example.com',
        GIT_COMMITTER_NAME: 'Upstream Sync Test',
        GIT_COMMITTER_EMAIL: 'upstream-sync@example.com',
        GIT_TERMINAL_PROMPT: '0',
        FETCH_RETRY_DELAY: '0',
        FETCH_MAX_ATTEMPTS: '2',
        UPSTREAM_PROBE_ENABLED: '0',
        // 用本地裸仓替代真实上游地址，测试绝不访问 GitHub。
        UPSTREAM_URL: upstreamBare,
        FAKE_CRONTAB_FILE: cronFile,
    };

    git(['init', '--bare', originBare], { env });
    git(['symbolic-ref', 'HEAD', 'refs/heads/main'], { cwd: originBare, env });
    git(['init', '--bare', upstreamBare], { env });
    git(['symbolic-ref', 'HEAD', 'refs/heads/main'], { cwd: upstreamBare, env });
    git(['clone', originBare, seed], { env });

    for (const name of ['auto-update.sh', 'sync-and-start.sh', 'compose.sh', '.deploy-common.sh', '.gitignore']) {
        fs.copyFileSync(path.join(REPO_ROOT, name), path.join(seed, name));
    }
    fs.writeFileSync(path.join(seed, 'package.json'), JSON.stringify({ name: 'qq-farm-bot-ui', version: '1.0.0' }, null, 2));
    fs.writeFileSync(path.join(seed, 'version.txt'), 'v1\n');
    git(['add', '-A'], { cwd: seed, env });
    git(['commit', '-m', 'init'], { cwd: seed, env });
    git(['branch', '-M', 'main'], { cwd: seed, env });
    git(['remote', 'add', 'upstream', upstreamBare], { cwd: seed, env });
    git(['push', 'origin', 'main'], { cwd: seed, env });
    git(['push', 'upstream', 'main'], { cwd: seed, env });

    git(['clone', originBare, work], { env });
    git(['remote', 'add', 'upstream', upstreamBare], { cwd: work, env });
    git(['config', 'user.name', 'Upstream Sync Test'], { cwd: work, env });
    git(['config', 'user.email', 'upstream-sync@example.com'], { cwd: work, env });

    function pushCommit(repo, filename, content, message, remote) {
        fs.writeFileSync(path.join(repo, filename), content);
        git(['add', filename], { cwd: repo, env });
        git(['commit', '-m', message], { cwd: repo, env });
        return git(['push', remote, 'main'], { cwd: repo, env });
    }

    return {
        root,
        originBare,
        upstreamBare,
        seed,
        work,
        bin,
        env,
        cronFile,
        dockerLog,
        cronLog,
        pushCommit,
        head: () => git(['rev-parse', 'HEAD'], { cwd: work, env }),
        upstreamHead: () => git(['rev-parse', 'upstream/main'], { cwd: work, env }),
        originHead: () => git(['rev-parse', 'origin/main'], { cwd: work, env }),
        dockerBuilds: () => (fs.existsSync(dockerLog) ? fs.readFileSync(dockerLog, 'utf8').split(/\r?\n/).filter(Boolean) : []),
        cronCalls: () => (fs.existsSync(cronLog) ? fs.readFileSync(cronLog, 'utf8').split(/\r?\n/).filter(Boolean) : []),
        syncOnly: (args = [], extraEnv = {}) => run('bash', [path.join(work, 'sync-and-start.sh'), '--sync-only', ...args], {
            cwd: work,
            env: { ...env, ...extraEnv },
            timeout: 30000,
        }),
        autoUpdate: (args = [], extraEnv = {}) => run('sh', [path.join(work, 'auto-update.sh'), ...args], {
            cwd: work,
            env: { ...env, ...extraEnv },
            timeout: 30000,
        }),
        cleanup: () => {
            // 临时目录清理失败（例如 .git/hooks 的 rmdir 竞态）不应让测试误判为失败。
            try {
                fs.rmSync(root, { recursive: true, force: true, maxRetries: 5, retryDelay: 50 });
            } catch {
                /* 忽略清理失败：仅残留 tmp 目录 */
            }
        },
    };
}

test('脚本语法与 sync-upstream-mac.sh 静态契约', () => {
    for (const file of DELIVERABLE_FILES) {
        assert.equal(fs.existsSync(path.join(REPO_ROOT, file)), true, `缺少交付文件 ${file}`);
    }
    for (const file of ['sync-and-start.sh', 'sync-upstream-mac.sh', 'auto-update.sh', '.deploy-common.sh']) {
        const result = run('bash', ['-n', path.join(REPO_ROOT, file)]);
        assert.equal(result.status, 0, `${file} 语法错误：${result.stderr}`);
    }

    const mac = fs.readFileSync(path.join(REPO_ROOT, 'sync-upstream-mac.sh'), 'utf8');
    for (const required of [
        'com.qq-farm-bot-404.sync-upstream',
        'StartInterval',
        'RunAtLoad',
        'ProcessType',
        'LowPriorityIO',
        'GIT_TERMINAL_PROMPT',
        'StandardOutPath',
        'StandardErrorPath',
        'launchctl bootstrap',
        'launchctl bootout',
        'launchctl load -w',
        'uninstall',
        '--sync-only',
        'SYNC_UPSTREAM_MAC_DRY_RUN',
        'Library/LaunchAgents',
    ]) {
        assert.ok(mac.includes(required), `sync-upstream-mac.sh 缺少关键内容：${required}`);
    }
    // 不依赖 jq：脚本里不得出现 jq 调用。
    assert.equal(/command -v jq|which jq|jq -|\|\s*jq\b/.test(mac), false, 'sync-upstream-mac.sh 不得依赖 jq');
    assert.equal(/push\s+upstream/.test(mac), false, 'sync-upstream-mac.sh 绝不能 push upstream');
    // bash 3.2 兼容：禁用关联数组 / mapfile / readarray。
    for (const forbidden of [/^\s*declare\s+-A\b/m, /^\s*mapfile\b/m, /^\s*readarray\b/m]) {
        assert.equal(forbidden.test(mac), false, `sync-upstream-mac.sh 不得使用 ${forbidden}`);
    }

    const gitignore = fs.readFileSync(path.join(REPO_ROOT, '.gitignore'), 'utf8');
    for (const entry of ['.github/workflows/sync-upstream.yml', '.upstream-sync-state', 'upstream-sync.launchd.log']) {
        assert.ok(gitignore.includes(entry), `.gitignore 必须忽略 ${entry}`);
    }
    const readme = fs.readFileSync(path.join(REPO_ROOT, 'README.md'), 'utf8');
    assert.ok(readme.includes('sync-upstream-mac.sh install'), 'README 应说明 Mac 侧一次性安装');
    assert.ok(readme.includes('--doctor'), 'README 应说明 auto-update.sh --doctor');
});

test('--sync-only：上游有新提交时 merge 并 push origin，且绝不调用 docker', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '上游新提交', 'upstream');

    const result = f.syncOnly();
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(f.head(), git(['rev-parse', 'HEAD'], { cwd: f.seed, env: f.env }), '应合并上游新提交');
    assert.equal(f.originHead(), f.head(), '应把合并结果推送到 origin');
    assert.equal(f.dockerBuilds().length, 0, '--sync-only 绝不能调用 docker');
    const text = result.stdout + result.stderr;
    assert.ok(text.includes('已跳过 Docker 启动'), text);
    assert.ok(text.includes('已是最新版本') === false, text);

    // 第二次运行：已最新 → 输出「已是最新版本」并 exit 0，仍然不碰 docker。
    const second = f.syncOnly();
    assert.equal(second.status, 0, second.stdout + second.stderr);
    assert.ok((second.stdout + second.stderr).includes('已是最新版本'), second.stdout + second.stderr);
    assert.equal(f.dockerBuilds().length, 0);
});

test('--sync-only：冲突时 exit 1 并已 abort，工作区保持干净', t => {
    const f = createFixture();
    t.after(f.cleanup);
    // work 本地提交与上游提交改同一文件 → 合并冲突。
    fs.writeFileSync(path.join(f.work, 'version.txt'), 'v2-fork\n');
    git(['add', 'version.txt'], { cwd: f.work, env: f.env });
    git(['commit', '-m', 'fork 侧改动'], { cwd: f.work, env: f.env });
    f.pushCommit(f.seed, 'version.txt', 'v2-upstream\n', '上游侧改动', 'upstream');

    const before = f.head();
    const result = f.syncOnly();
    assert.equal(result.status, 1, result.stdout + result.stderr);
    const text = result.stdout + result.stderr;
    assert.ok(text.includes('version.txt'), text);
    assert.equal(f.head(), before, '合并失败后 HEAD 不得前进');
    assert.equal(git(['status', '--porcelain'], { cwd: f.work, env: f.env }), '', 'merge --abort 后工作区必须干净');
    assert.equal(fs.existsSync(path.join(f.work, '.git', 'MERGE_HEAD')), false, 'MERGE_HEAD 必须被清理');
    assert.equal(f.dockerBuilds().length, 0);
});

test('--sync-only：未跟踪文件只告警不阻断', t => {
    const f = createFixture();
    t.after(f.cleanup);
    fs.writeFileSync(path.join(f.work, 'local-scratch.txt'), 'scratch\n');
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '上游新提交', 'upstream');

    const result = f.syncOnly();
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(f.originHead(), f.head());
    assert.ok((result.stdout + result.stderr).includes('未跟踪文件'), result.stdout + result.stderr);
    assert.equal(fs.existsSync(path.join(f.work, 'local-scratch.txt')), true, '不得删除未跟踪文件');
});

test('--check --sync-only 零副作用且声明跳过 Docker；--deploy 组合直接报错', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '上游新提交', 'upstream');
    const before = f.head();

    const dry = f.syncOnly(['--check']);
    assert.equal(dry.status, 0, dry.stdout + dry.stderr);
    const dryText = dry.stdout + dry.stderr;
    assert.ok(dryText.includes('跳过 Docker'), dryText);
    assert.equal(/compose\.sh up -d/.test(dryText), false, `检查模式不得打印 compose 启动步骤：${dryText}`);
    assert.equal(dryText.includes('git merge --no-edit'), true, dryText);
    assert.equal(f.head(), before, '--check 不得改动 HEAD');
    assert.equal(f.dockerBuilds().length, 0);

    for (const combo of [['--deploy'], ['-d'], ['--server'], ['--bootstrap']]) {
        const rejected = f.syncOnly(combo);
        assert.equal(rejected.status, 2, `--sync-only ${combo.join(' ')} 必须报参数错误：${rejected.stdout}${rejected.stderr}`);
    }
    assert.equal(f.head(), before);
});

test('auto-update.sh --doctor 只读诊断并指出 crontab 分钟字段非法写法', t => {
    const f = createFixture();
    t.after(f.cleanup);
    const wrongEntry = '*/30* * * * bash /opt/qq-farm-bot-404/auto-update.sh >/dev/null 2>&1';
    fs.writeFileSync(f.cronFile, `${wrongEntry}\n`);

    const result = f.autoUpdate(['--doctor']);
    assert.equal(result.status, 0, result.stdout + result.stderr);
    const text = result.stdout + result.stderr;
    assert.ok(text.includes('crontab'), text);
    assert.ok(text.includes('*/30*'), text);
    assert.ok(text.includes('*/30 * * * * bash'), text);
    assert.ok(text.includes('HEAD'), text);
    // 绝不能改写 crontab：只允许 `-l` 读取。
    for (const call of f.cronCalls()) {
        assert.equal(call.trim(), '-l', `--doctor 只能读取 crontab，实际调用：${call}`);
    }
    assert.equal(fs.readFileSync(f.cronFile, 'utf8'), `${wrongEntry}\n`, 'crontab 文件不得被修改');
    assert.equal(f.dockerBuilds().length, 0, '--doctor 不得触发 docker');
});

test('sync-upstream-mac.sh install 校验分支与 plist 渲染（不注册 launchd）', t => {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'mac-sync-install-'));
    t.after(() => fs.rmSync(root, { recursive: true, force: true }));
    const home = path.join(root, 'home');
    const repo = path.join(root, 'repo');
    const bin = path.join(root, 'bin');
    fs.mkdirSync(home);
    fs.mkdirSync(bin);
    fs.mkdirSync(repo);
    // 假 launchctl：仅满足 `command -v launchctl`。
    writeStub(bin, 'launchctl', 'exit 0');

    const env = {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        HOME: home,
        GIT_AUTHOR_NAME: 'Mac Sync Test',
        GIT_AUTHOR_EMAIL: 'mac-sync@example.com',
        GIT_COMMITTER_NAME: 'Mac Sync Test',
        GIT_COMMITTER_EMAIL: 'mac-sync@example.com',
        GIT_TERMINAL_PROMPT: '0',
        SYNC_UPSTREAM_PLATFORM: 'Darwin',
        SYNC_UPSTREAM_MAC_DRY_RUN: '1',
    };

    for (const name of ['sync-upstream-mac.sh', 'sync-and-start.sh', '.deploy-common.sh']) {
        fs.copyFileSync(path.join(REPO_ROOT, name), path.join(repo, name));
    }
    fs.writeFileSync(path.join(repo, 'package.json'), JSON.stringify({ name: 'qq-farm-bot-ui' }, null, 2));

    const originBare = path.join(root, 'origin.git');
    git(['init', '--bare', originBare], { env });
    git(['symbolic-ref', 'HEAD', 'refs/heads/main'], { cwd: originBare, env });
    git(['init'], { cwd: repo, env });
    git(['add', '-A'], { cwd: repo, env });
    git(['commit', '-m', 'init'], { cwd: repo, env });
    git(['branch', '-M', 'main'], { cwd: repo, env });
    git(['remote', 'add', 'origin', originBare], { cwd: repo, env });
    git(['push', 'origin', 'main'], { cwd: repo, env });

    const install = (extraEnv = {}, args = ['install']) => run('bash', [path.join(repo, 'sync-upstream-mac.sh'), ...args], {
        cwd: repo,
        env: { ...env, ...extraEnv },
    });

    // 非 macOS 平台拒绝安装。
    const wrongPlatform = install({ SYNC_UPSTREAM_PLATFORM: 'Linux' });
    assert.equal(wrongPlatform.status, 1, wrongPlatform.stdout + wrongPlatform.stderr);
    assert.ok((wrongPlatform.stdout + wrongPlatform.stderr).includes('Darwin'));

    // 正常安装（dry-run）：plist 落到 $HOME/Library/LaunchAgents，包含关键字段。
    const installed = install();
    assert.equal(installed.status, 0, installed.stdout + installed.stderr);
    const plistPath = path.join(home, 'Library', 'LaunchAgents', 'com.qq-farm-bot-404.sync-upstream.plist');
    assert.equal(fs.existsSync(plistPath), true, installed.stdout + installed.stderr);
    const plist = fs.readFileSync(plistPath, 'utf8');
    for (const required of [
        '<string>com.qq-farm-bot-404.sync-upstream</string>',
        '<key>StartInterval</key>',
        '<integer>1800</integer>',
        '<key>RunAtLoad</key>',
        '<string>/bin/bash</string>',
        '<string>run</string>',
        'GIT_TERMINAL_PROMPT',
        'upstream-sync.launchd.log',
        '<key>LowPriorityIO</key>',
    ]) {
        assert.ok(plist.includes(required), `plist 缺少 ${required}`);
    }
    assert.ok(plist.includes(path.join(repo, 'sync-upstream-mac.sh')), 'plist 必须指向仓库内的 sync-upstream-mac.sh');
    assert.ok((installed.stdout + installed.stderr).includes('跳过 Docker') === false);

    // 幂等：再次安装应识别 plist 未变化。
    const again = install();
    assert.equal(again.status, 0, again.stdout + again.stderr);
    assert.ok((again.stdout + again.stderr).includes('plist 内容未变化'), again.stdout + again.stderr);

    // StartInterval 可覆盖且有下限。
    const custom = install({ SYNC_INTERVAL_SECONDS: '30' });
    assert.equal(custom.status, 0, custom.stdout + custom.stderr);
    assert.ok(fs.readFileSync(plistPath, 'utf8').includes('<integer>60</integer>'));

    // 脚本不支持 --sync-only 时拒绝安装。
    fs.writeFileSync(path.join(repo, 'sync-and-start.sh'), '#!/usr/bin/env bash\n# 旧版：没有同步模式\n');
    const unsupported = install();
    assert.equal(unsupported.status, 1, unsupported.stdout + unsupported.stderr);
    assert.ok((unsupported.stdout + unsupported.stderr).includes('--sync-only'), unsupported.stdout + unsupported.stderr);

    // origin 指向上游仓库时拒绝安装（绝不能向上游推送）。
    fs.copyFileSync(path.join(REPO_ROOT, 'sync-and-start.sh'), path.join(repo, 'sync-and-start.sh'));
    git(['remote', 'set-url', 'origin', 'https://github.com/muyuewang/qq-farm-bot-404.git'], { cwd: repo, env });
    const upstreamOrigin = install();
    assert.equal(upstreamOrigin.status, 1, upstreamOrigin.stdout + upstreamOrigin.stderr);
    assert.ok((upstreamOrigin.stdout + upstreamOrigin.stderr).includes('绝不能向上游推送'));

    // status / logs / help 均为只读且 exit 0。
    git(['remote', 'set-url', 'origin', originBare], { cwd: repo, env });
    for (const args of [['status'], ['logs', '5'], ['--help']]) {
        const result = run('bash', [path.join(repo, 'sync-upstream-mac.sh'), ...args], { cwd: repo, env });
        assert.equal(result.status, 0, `${args.join(' ')} 应 exit 0：${result.stdout}${result.stderr}`);
    }
});
