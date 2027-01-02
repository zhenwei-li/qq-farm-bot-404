const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

// 被测试与静态契约覆盖的交付文件路径（含未改动的 compose.sh）。
const REPO_ROOT = path.resolve(__dirname, '../..');
const DELIVERABLE_FILES = [
    'sync-and-start.sh',
    'auto-update.sh',
    'compose.sh',
    '.deploy-common.sh',
    '.github/workflows/sync-upstream.yml',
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

function createFixture() {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'auto-update-scripts-'));
    const originBare = path.join(root, 'origin.git');
    const upstreamBare = path.join(root, 'upstream.git');
    const seed = path.join(root, 'seed');
    const work = path.join(root, 'work');
    const bin = path.join(root, 'bin');
    fs.mkdirSync(bin);

    const env = {
        ...process.env,
        PATH: `${bin}:${process.env.PATH}`,
        GIT_AUTHOR_NAME: 'Auto Update Test',
        GIT_AUTHOR_EMAIL: 'auto-update@example.com',
        GIT_COMMITTER_NAME: 'Auto Update Test',
        GIT_COMMITTER_EMAIL: 'auto-update@example.com',
        GIT_TERMINAL_PROMPT: '0',
        FETCH_RETRY_DELAY: '0',
        UPSTREAM_PROBE_ENABLED: '0',
        FAKE_DOCKER_LOG: path.join(root, 'docker.log'),
    };

    // 假 docker：拦截 compose.sh 的 docker compose up -d --build，可通过环境变量注入失败。
    const dockerPath = path.join(bin, 'docker');
    fs.writeFileSync(dockerPath, [
        '#!/bin/sh',
        'if [ "$1" = "compose" ] && [ "$2" = "up" ]; then',
        '  printf \'compose %s\\n\' "$*" >> "$FAKE_DOCKER_LOG"',
        '  if [ "${FAKE_DOCKER_FAIL:-0}" = "1" ]; then exit 1; fi',
        'fi',
        'exit 0',
        '',
    ].join('\n'), { mode: 0o755 });

    // 假 git：透传真实 git，可注入 fetch 瞬时失败或 merge --ff-only 期间的脚本半写。
    const gitPath = path.join(bin, 'git');
    fs.writeFileSync(gitPath, [
        '#!/bin/sh',
        'case " $* " in',
        '  *" fetch "*)',
        '    if [ -n "${FAKE_FETCH_FAIL_FILE:-}" ] && [ -f "$FAKE_FETCH_FAIL_FILE" ]; then',
        '      n=$(cat "$FAKE_FETCH_FAIL_FILE" 2>/dev/null || printf \'0\\n\')',
        '      if [ "$n" -gt 0 ] 2>/dev/null; then',
        '        n=$((n - 1))',
        '        printf \'%s\\n\' "$n" > "$FAKE_FETCH_FAIL_FILE"',
        '        printf \'fatal: SSL EOF / Connection reset by peer\\n\' >&2',
        '        exit 1',
        '      fi',
        '    fi',
        '    ;;',
        '  *" merge "--"ff-only "*)',
        '    if [ -n "${FAKE_MERGE_TRUNCATE_FILE:-}" ]; then',
        '      printf \'#!/usr/bin/env bash\\n# half-written script\' > "$FAKE_MERGE_TRUNCATE_FILE"',
        '    fi',
        '    ;;',
        'esac',
        `exec '${REAL_GIT}' "$@"`,
        '',
    ].join('\n'), { mode: 0o755 });

    git(['init', '--bare', originBare], { env });
    git(['symbolic-ref', 'HEAD', 'refs/heads/main'], { cwd: originBare, env });
    git(['init', '--bare', upstreamBare], { env });
    git(['symbolic-ref', 'HEAD', 'refs/heads/main'], { cwd: upstreamBare, env });
    git(['clone', originBare, seed], { env });

    // 将真实交付脚本迁入种子仓库，并作为干净工作区提交到 main。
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
    git(['config', 'user.name', 'Auto Update Test'], { cwd: work, env });
    git(['config', 'user.email', 'auto-update@example.com'], { cwd: work, env });

    const initialHead = git(['rev-parse', 'HEAD'], { cwd: work, env });

    function pushCommit(repo, filename, content, message, remote) {
        fs.writeFileSync(path.join(repo, filename), content);
        git(['add', filename], { cwd: repo, env });
        git(['commit', '-m', message], { cwd: repo, env });
        return git(['push', remote, 'main'], { cwd: repo, env });
    }

    function head() {
        return git(['rev-parse', 'HEAD'], { cwd: work, env });
    }

    function originHead() {
        return git(['rev-parse', 'origin/main'], { cwd: work, env });
    }

    function dockerBuilds() {
        if (!fs.existsSync(env.FAKE_DOCKER_LOG)) return [];
        return fs.readFileSync(env.FAKE_DOCKER_LOG, 'utf8').split(/\r?\n/).filter(Boolean);
    }

    function autoUpdate(args = [], extraEnv = {}) {
        return run('bash', [path.join(work, 'auto-update.sh'), ...args], {
            cwd: work,
            env: { ...env, ...extraEnv },
        });
    }

    function syncStart(args = [], extraEnv = {}) {
        return run('bash', [path.join(work, 'sync-and-start.sh'), ...args], {
            cwd: work,
            env: { ...env, ...extraEnv },
        });
    }

    function state() {
        const file = path.join(work, '.deploy-state');
        if (!fs.existsSync(file)) return {};
        return Object.fromEntries(
            fs.readFileSync(file, 'utf8')
                .split(/\r?\n/)
                .filter(Boolean)
                .map(line => {
                    const index = line.indexOf('=');
                    return [line.slice(0, index), line.slice(index + 1)];
                }),
        );
    }

    function logText() {
        const file = path.join(work, 'auto-update.log');
        return fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '';
    }

    function cleanup() {
        fs.rmSync(root, { recursive: true, force: true });
    }

    return {
        root,
        seed,
        work,
        bin,
        env,
        initialHead,
        pushCommit,
        head,
        originHead,
        dockerBuilds,
        autoUpdate,
        syncStart,
        state,
        logText,
        cleanup,
    };
}

test('交付文件存在且脚本语法满足 POSIX sh / bash 3.2 约束', () => {
    for (const file of DELIVERABLE_FILES) {
        assert.equal(fs.existsSync(path.join(REPO_ROOT, file)), true, `缺少交付文件 ${file}`);
    }
    for (const file of ['auto-update.sh', '.deploy-common.sh', 'compose.sh']) {
        const result = run('sh', ['-n', path.join(REPO_ROOT, file)]);
        assert.equal(result.status, 0, `${file} 不是 POSIX sh 语法：${result.stderr}`);
    }
    const bashResult = run('bash', ['-n', path.join(REPO_ROOT, 'sync-and-start.sh')]);
    assert.equal(bashResult.status, 0, `sync-and-start.sh 语法错误：${bashResult.stderr}`);
    const syncSource = fs.readFileSync(path.join(REPO_ROOT, 'sync-and-start.sh'), 'utf8');
    for (const forbidden of [/^\s*declare\s+-A\b/m, /^\s*mapfile\b/m, /^\s*readarray\b/m]) {
        assert.equal(forbidden.test(syncSource), false, `sync-and-start.sh 不得使用 ${forbidden}`);
    }
    const gitignore = fs.readFileSync(path.join(REPO_ROOT, '.gitignore'), 'utf8');
    assert.ok(gitignore.includes('.deploy-state'), '.gitignore 必须忽略 .deploy-state');
    const readme = fs.readFileSync(path.join(REPO_ROOT, 'README.md'), 'utf8');
    assert.ok(readme.includes('--bootstrap') && readme.includes('--status') && readme.includes('--rollback'));
    const common = fs.readFileSync(path.join(REPO_ROOT, '.deploy-common.sh'), 'utf8');
    assert.equal(common.includes("$'\\n'"), false, '.deploy-common.sh 不得使用非 POSIX 的 ANSI-C 引号');
});

test('① 新提交 ff-only 对齐并重建容器，写入 .deploy-state', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');

    const result = f.autoUpdate();
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(f.head(), f.originHead());
    assert.equal(f.dockerBuilds().length, 1);
    assert.ok(result.stdout + result.stderr + f.logText(), '应产生日志');
    const st = f.state();
    assert.equal(st.lastResult, 'success');
    assert.equal(st.lastSuccessHead, f.originHead());
    assert.equal(st.rollbackHead, f.initialHead);
    assert.ok(st.lastAttemptAt && st.lastError === '');
});

test('② 重复运行命中 --if-updated 跳过合并与 Docker 重建', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');
    const first = f.autoUpdate();
    assert.equal(first.status, 0, first.stdout + first.stderr + f.logText());
    assert.equal(f.dockerBuilds().length, 1, first.stdout + first.stderr + f.logText());

    const second = f.autoUpdate();
    assert.equal(second.status, 0, second.stdout + second.stderr);
    assert.ok((second.stdout + second.stderr + f.logText()).includes('已是最新版本'));
    assert.equal(f.dockerBuilds().length, 1);
    assert.equal(f.state().lastResult, 'skipped');
});

test('③ 本地分叉拒绝自动 reset 并提示 --bootstrap；旧 HEAD 可通过 --bootstrap 对齐', t => {
    const f = createFixture();
    t.after(f.cleanup);

    // 场景 A：部署机存在本地独有提交（不推送到 origin），拒绝自动覆盖。
    fs.writeFileSync(path.join(f.work, 'local-only.txt'), 'local\n');
    git(['add', 'local-only.txt'], { cwd: f.work, env: f.env });
    git(['commit', '-m', '本地独有提交'], { cwd: f.work, env: f.env });
    const localHead = f.head();
    // 让 origin/main 也前进，确保有可对齐的新提交。
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');
    const refused = f.autoUpdate();
    assert.equal(refused.status, 1);
    const refusedText = refused.stdout + refused.stderr + f.logText();
    assert.ok(refusedText.includes('--bootstrap'), refusedText);
    assert.ok(refusedText.includes('独有提交'), refusedText);
    assert.equal(f.head(), localHead, '拒绝时不得改动 HEAD');
    assert.equal(f.dockerBuilds().length, 0);
    // 有本地独有提交时 --bootstrap 同样拒绝丢弃。
    const refusedBootstrap = f.autoUpdate(['--bootstrap']);
    assert.equal(refusedBootstrap.status, 1);
    assert.equal(f.head(), localHead);

    // 场景 B：旧部署机停在 origin/main 的祖先提交（无独有提交），一次性 --bootstrap 对齐。
    git(['reset', '--hard', f.initialHead], { cwd: f.work, env: f.env });
    assert.equal(f.head(), f.initialHead);
    const bootstrapped = f.autoUpdate(['--bootstrap']);
    assert.equal(bootstrapped.status, 0, bootstrapped.stdout + bootstrapped.stderr);
    assert.equal(f.head(), f.originHead());
    assert.equal(f.dockerBuilds().length, 1);
    assert.equal(f.state().lastResult, 'bootstrap_success');
});

test('④ 构建失败回滚 HEAD 到运行中版本，下一轮 cron 自动重试', t => {
    const f = createFixture();
    t.after(f.cleanup);
    const preHead = f.head();
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');
    const newHead = git(['rev-parse', 'HEAD'], { cwd: f.seed, env: f.env });

    const failed = f.autoUpdate([], { FAKE_DOCKER_FAIL: '1' });
    assert.equal(failed.status, 1);
    assert.equal(f.head(), preHead, '构建失败必须回滚 HEAD，避免 --if-updated 永久跳过');
    assert.ok((failed.stdout + failed.stderr + f.logText()).includes('回滚'));
    assert.equal(f.state().lastResult, 'failed');

    const retried = f.autoUpdate();
    assert.equal(retried.status, 0, retried.stdout + retried.stderr);
    assert.equal(f.head(), newHead);
    assert.equal(f.dockerBuilds().length, 2);
    assert.equal(f.state().lastResult, 'success');
});

test('⑤ 弱网 fetch 瞬时错误自动重试，并验证重试耗尽后报错', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');
    const failFile = path.join(f.root, 'fetch-fails');
    fs.writeFileSync(failFile, '2\n');

    const ok = f.autoUpdate([], {
        FAKE_FETCH_FAIL_FILE: failFile,
        FETCH_MAX_ATTEMPTS: '3',
        FETCH_RETRY_DELAY: '0',
    });
    assert.equal(ok.status, 0, ok.stdout + ok.stderr);
    assert.equal(f.head(), f.originHead());
    const text = ok.stdout + ok.stderr + f.logText();
    assert.ok(text.includes('第 1/3 次 fetch 失败'), text);
    assert.ok(text.includes('第 2/3 次 fetch 失败'), text);

    f.pushCommit(f.seed, 'version.txt', 'v3\n', '发布 v3', 'origin');
    const before = f.head();
    fs.writeFileSync(failFile, '3\n');
    const exhausted = f.autoUpdate([], {
        FAKE_FETCH_FAIL_FILE: failFile,
        FETCH_MAX_ATTEMPTS: '3',
        FETCH_RETRY_DELAY: '0',
    });
    assert.equal(exhausted.status, 1);
    assert.equal(f.head(), before);
    assert.ok((exhausted.stdout + exhausted.stderr + f.logText()).includes('已重试 3 次'));
});

test('⑥ 锁占用时只写日志安静跳过；陈旧锁可恢复；.no-auto-update 优先', t => {
    const f = createFixture();
    t.after(f.cleanup);

    // 活跃锁：软链接指向仍存活 PID 的本仓库实例目录（用 realpath 对齐脚本的 pwd -P）。
    const workReal = fs.realpathSync(f.work);
    const liveInstance = path.join(workReal, `.auto-update.lock.${process.pid}`);
    fs.mkdirSync(liveInstance);
    fs.writeFileSync(path.join(liveInstance, 'pid'), `${process.pid}\n`);
    fs.symlinkSync(liveInstance, path.join(f.work, '.auto-update.lock'));
    const skipped = f.autoUpdate();
    assert.equal(skipped.status, 0);
    assert.ok(f.logText().includes('已有自动更新任务运行，跳过本次。'));
    assert.equal(f.dockerBuilds().length, 0);
    fs.rmSync(liveInstance, { recursive: true, force: true });

    // .no-auto-update 优先于锁与日志，安静退出 0 且不写日志。
    fs.rmSync(path.join(f.work, '.auto-update.lock'), { force: true });
    const staleInstance = path.join(workReal, '.auto-update.lock.999999');
    fs.mkdirSync(staleInstance);
    fs.writeFileSync(path.join(staleInstance, 'pid'), '999999\n');
    fs.symlinkSync(staleInstance, path.join(f.work, '.auto-update.lock'));
    const logBeforePause = f.logText();
    fs.writeFileSync(path.join(f.work, '.no-auto-update'), '');
    const paused = f.autoUpdate();
    assert.equal(paused.status, 0);
    assert.equal(paused.stdout, '');
    assert.equal(f.logText(), logBeforePause, '.no-auto-update 不得写日志');
    fs.rmSync(path.join(f.work, '.no-auto-update'));
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');

    // 陈旧锁（死 PID + 指向本仓库锁目录）可安全恢复并完成一次对齐重建。
    const recovered = f.autoUpdate();
    assert.equal(recovered.status, 0, recovered.stdout + recovered.stderr);
    assert.ok(f.logText().includes('发现陈旧锁'));
    assert.equal(fs.existsSync(staleInstance), false);
    assert.equal(f.dockerBuilds().length, 1);
});

test('⑦ 部署模式拒绝 SYNC_SOURCE=upstream；--check 零副作用', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');

    const rejected = f.syncStart(['--deploy'], { SYNC_SOURCE: 'upstream' });
    assert.equal(rejected.status, 1);
    const text = rejected.stdout + rejected.stderr;
    assert.ok(text.includes('拒绝 SYNC_SOURCE=upstream'), text);
    assert.ok(text.includes('单一真源'), text);
    assert.equal(f.head(), f.initialHead);
    assert.equal(f.dockerBuilds().length, 0);

    const dry = f.syncStart(['--deploy', '--check', '--if-updated']);
    assert.equal(dry.status, 0, dry.stdout + dry.stderr);
    assert.ok(dry.stdout.includes('git merge --ff-only'), dry.stdout);
    assert.ok(dry.stdout.includes('先备份/手动处理本地提交'), dry.stdout);
    assert.equal(f.head(), f.initialHead, '--check 不得改动 HEAD');
    assert.equal(f.dockerBuilds().length, 0);
});

test('⑧ 上游领先 fork 时仅告警不合并，记录上游滞后状态', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'upstream-only.txt', 'upstream\n', '上游新提交', 'upstream');

    const result = f.autoUpdate([], { UPSTREAM_PROBE_ENABLED: '1' });
    assert.equal(result.status, 0, result.stdout + result.stderr);
    assert.equal(f.head(), f.originHead(), '部署机绝不能自动合并 upstream');
    assert.ok(f.logText().includes('fork 落后上游 1 个提交（不会自动合并，请同步 fork）'), f.logText());
    const st = f.state();
    assert.equal(st.upstreamLagCommits, '1', JSON.stringify(st) + f.logText());
    assert.ok(st.upstreamHead);
    assert.equal(st.originHead, f.originHead().slice(0, 7));
    // fork 没有新提交，因此 --if-updated 跳过 Docker 重建；仅记录上游滞后告警。
    assert.equal(f.dockerBuilds().length, 0);
});

test('⑨ --status / --rollback / 参数错误语义', t => {
    const f = createFixture();
    t.after(f.cleanup);
    const first = f.autoUpdate();
    assert.equal(first.status, 0, first.stdout + first.stderr);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');
    assert.equal(f.autoUpdate().status, 0);
    const headV2 = f.head();

    const statusResult = f.autoUpdate(['--status']);
    assert.equal(statusResult.status, 0);
    assert.ok(statusResult.stdout.includes('lastSuccessHead=') && statusResult.stdout.includes('rollbackHead='));

    const rolled = f.autoUpdate(['--rollback', f.initialHead]);
    assert.equal(rolled.status, 0, rolled.stdout + rolled.stderr);
    assert.equal(f.head(), f.initialHead);
    assert.notEqual(f.head(), headV2);
    assert.equal(f.state().lastResult, 'rollback_success');

    assert.equal(f.autoUpdate(['--rollback']).status, 2);
    assert.equal(f.autoUpdate(['--unknown-flag']).status, 2);
    assert.equal(f.autoUpdate([], { FAKE_DOCKER_FAIL: '0' }).status, 0);
});

test('⑨-b workflow YAML 存在且满足只 push origin、冲突 abort 的约束', () => {
    const yamlPath = path.join(REPO_ROOT, '.github/workflows/sync-upstream.yml');
    assert.equal(fs.existsSync(yamlPath), true, '缺少 .github/workflows/sync-upstream.yml');
    const yaml = fs.readFileSync(yamlPath, 'utf8');
    for (const required of [
        "cron: '*/30 * * * *'",
        'workflow_dispatch:',
        'contents: write',
        'group: sync-upstream',
        'cancel-in-progress: false',
        'actions/checkout@v4',
        'fetch-depth: 0',
        'secrets.GITHUB_TOKEN',
        'https://github.com/muyuewang/qq-farm-bot-404',
        'git fetch --no-tags upstream main',
        'git merge-base --is-ancestor upstream/main HEAD',
        'git merge --no-edit upstream/main',
        'git merge --abort',
        '::warning::',
        'git push origin main',
    ]) {
        assert.ok(yaml.includes(required), `workflow 缺少关键约束：${required}`);
    }
    assert.equal(/git\s+push\s+upstream/.test(yaml), false, 'workflow 绝不能 push upstream');
    assert.ok(yaml.includes('PAT') && yaml.includes('workflow'), '应说明 PAT 无 workflow scope 时的网页创建方式');
});

test('⑩ .deploy-common.sh au_snapshot_scripts 成功返回 0、快照不完整返回 1', t => {
    const f = createFixture();
    t.after(f.cleanup);
    const lib = path.join(f.work, '.deploy-common.sh');

    // 成功路径：必须返回 0，并把 3 个脚本复制到锁实例目录。
    const okResult = run('sh', ['-c', [
        '. "$1/.deploy-common.sh"',
        'mkdir "$AU_INSTANCE_DIR"',
        'au_snapshot_scripts',
        'printf "rc=%s\\n" "$?"',
        'printf "instance=%s\\n" "$AU_INSTANCE_DIR"',
    ].join('; '), '_', f.work], { cwd: f.work, env: f.env });
    assert.equal(okResult.status, 0, okResult.stderr);
    assert.ok(okResult.stdout.includes('rc=0'), okResult.stdout);
    const instanceMatch = okResult.stdout.match(/^instance=(.*)$/m);
    assert.ok(instanceMatch, okResult.stdout);
    const instance = instanceMatch[1];
    for (const name of ['sync-and-start.sh', 'compose.sh', '.deploy-common.sh']) {
        assert.equal(fs.existsSync(path.join(instance, name)), true, `缺少快照 ${name}`);
    }
    assert.ok(fs.statSync(path.join(instance, 'sync-and-start.sh')).size > 1000);
    assert.equal(fs.existsSync(lib), true);

    // 失败路径：目标被目录占用导致 cp 失败，必须返回 1 并记录告警。
    const badResult = run('sh', ['-c', [
        '. "$1/.deploy-common.sh"',
        'mkdir "$AU_INSTANCE_DIR"',
        'chmod 500 "$AU_INSTANCE_DIR"',
        'au_snapshot_scripts',
        'rc=$?',
        'chmod 700 "$AU_INSTANCE_DIR"',
        'printf "rc=%s\\n" "$rc"',
    ].join('; '), '_', f.work], {
        cwd: f.work,
        env: { ...f.env, AU_LOG_FILE: path.join(f.root, 'snapshot-fail.log') },
    });
    assert.equal(badResult.status, 0, badResult.stderr);
    assert.ok(badResult.stdout.includes('rc=1'), badResult.stdout);
    assert.ok(fs.readFileSync(path.join(f.root, 'snapshot-fail.log'), 'utf8').includes('脚本快照不完整'));
});

test('⑪ 工作区 sync-and-start.sh 在 merge --ff-only 期间被截断仍从快照成功执行并重建', t => {
    const f = createFixture();
    t.after(f.cleanup);
    f.pushCommit(f.seed, 'version.txt', 'v2\n', '发布 v2', 'origin');
    const newHead = git(['rev-parse', 'HEAD'], { cwd: f.seed, env: f.env });
    const scriptPath = path.join(f.work, 'sync-and-start.sh');
    const original = fs.readFileSync(scriptPath, 'utf8');

    const result = f.autoUpdate([], { FAKE_MERGE_TRUNCATE_FILE: scriptPath });
    assert.equal(result.status, 0, result.stdout + result.stderr + f.logText());
    assert.equal(f.head(), newHead, 'HEAD 应对齐 origin/main');
    assert.equal(f.dockerBuilds().length, 1, '必须基于快照完成一次 Docker 重建，不能出现 HEAD 前进但容器未更新');
    assert.equal(
        fs.statSync(scriptPath).size,
        Buffer.byteLength('#!/usr/bin/env bash\n# half-written script'),
        '工作区脚本确实被截断为半写文件',
    );
    assert.equal(f.state().lastResult, 'success');
    assert.ok(original.length > 1000);
});
