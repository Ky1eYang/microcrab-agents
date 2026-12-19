import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createWireHelpers } from '../../../shared/tools/wasm-wire-helpers.mjs';

const module = new WebAssembly.Module(readFileSync(process.argv[2]));
const imports = {};
for (const { module: ns, name } of WebAssembly.Module.imports(module)) {
    (imports[ns] ??= {})[name] = () => assert.fail(`unexpected Coding import ${ns}/${name}`);
}
const root = '[export]$root';
const framed = 'microcrab:agent/framed-invoke@0.13.3';
const content = 'microcrab:agent/tool-content@0.13.3';
const invocation = 91;
const frameSize = 65536;
const file = Buffer.from('é'.repeat(frameSize + 100));
const path = 'é.txt';
const processId = 0x100000004n;
let guest;
let call;
let result;
let job = false;
const { alloc, bytes, get8, getText, put32, put64, stringAt, writeList } = createWireHelpers(() => guest.memory, () => guest.cabi_realloc);
function ok(at, size, alignment) {
    assert.equal(at % alignment, 0);
    bytes(at, size).fill(0);
    return at + alignment;
}

let invalidHost = false;
let initializing = false;
imports['microcrab:host/host-info@0.2.0']['host-info'] = at => writeList(ok(at, 16, 4), invalidHost ? '{}' : JSON.stringify({
    os_family: 'unix', os: 'linux', arch: 'x86_64', shell: 'bash', path_separator: '/', newline: '\n',
    capabilities: initializing ? [] : ['filesystem.stat', 'filesystem.open', 'filesystem.read', 'filesystem.close', 'process', 'resolve.probes'],
}));
Object.assign(imports['microcrab:host/fs@0.2.0'], {
    stat(ptr, len, at) {
        assert.equal(stringAt(ptr, len), path);
        put64(ok(at, 40, 8) + 8, BigInt(file.length));
    },
    open(ptr, len, flags, at) {
        assert.equal(stringAt(ptr, len), path);
        assert.equal(flags, 1);
        put64(ok(at, 24, 8), 7n);
    },
    read(handle, offset, len, at) {
        assert.deepEqual([handle, offset, len], [7n, 0n, 262144]);
        writeList(ok(at, 16, 4), file);
    },
    close(handle, at) {
        assert.equal(handle, 7n);
        ok(at, 16, 4);
    },
});
imports['microcrab:auxiliary/process@0.12.0'].run = (_spec, at) => {
    const payload = ok(at, 56, 8) + 8;
    if (job) {
        bytes(at + 8, 1)[0] = 1;
        put64(payload, processId);
        put32(payload + 8, 1);
        put32(payload + 12, 247);
        writeList(payload + 16, 'job out');
        writeList(payload + 24, 'job err');
        bytes(payload + 32, 2).set([1, 1]);
    } else {
        put32(payload, 1);
        put32(payload + 4, 7);
        writeList(payload + 20, 'short out');
        writeList(payload + 28, 'short err');
    }
};
imports['microcrab:auxiliary/process@0.12.0'].probe = (_progPtr, _progLen, _argsPtr, _argsLen, _hasCwd, _cwdPtr, _cwdLen, _envPtr, _envLen, _hasPty, _ptyRows, _ptyCols, _capture, _detach, _timeoutMs, at) => {
    const payload = ok(at, 16, 4);
    bytes(payload, 1)[0] = 1;
    put32(payload + 4, 0);
};
Object.assign(imports[content], {
    'read-arguments'(id, limit, at) {
        assert.deepEqual([id, limit, call.dropped], [invocation, frameSize, false]);
        const end = call.offset + limit;
        const frame = call.input.subarray(call.offset, end);
        assert.equal(call.eof, false);
        call.eof = frame.length === 0;
        call.offset += frame.length;
        writeList(ok(at, 12, 4), frame);
    },
    'write-result'(id, tag, ptr, len, unused, at) {
        assert.deepEqual([id, tag, unused, call.dropped, call.eof], [invocation, 0, 0, false, true]);
        assert(len > 0 && len <= frameSize);
        call.frames.push(Buffer.from(bytes(ptr, len)));
        bytes(at, 2).set(call.rejectFrame === call.frames.length ? [1, 2] : [0, 0]);
    },
    '[resource-drop]invocation'(id) {
        assert.deepEqual([id, call.dropped], [invocation, false]);
        call.dropped = true;
    },
});

function failure(kind, cp, cn, mp, mn, retryable) {
    return { kind, code: stringAt(Number(cp), cn), message: stringAt(mp, mn), retryable };
}
function receive(framing, tag, variant, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13) {
    assert.equal(result, undefined, 'one completion per invocation');
    if (framing) assert.equal(call.dropped, true, 'borrow ends before completion');
    if (tag === 1) {
        result = { error: failure(variant, p2, p3, p4, p5, p6) };
    } else if (variant === 1) {
        if (framing) assert.deepEqual(call.frames, []);
        result = { process: p2, pid: p3 ? p4 : null, stdout: stringAt(p5, p6), stderr: stringAt(p7, p8),
            truncated: p9, includeInitial: p10, mediaType: p11 ? stringAt(p12, p13) : null };
    } else if (framing) {
        assert.equal(variant, 0);
        result = { content: Buffer.concat(call.frames).toString('utf8'),
            failure: p2 ? failure(p3, p4, p5, p6, p7, p8) : null };
    } else {
        assert.equal(variant, 0);
        assert.equal(p12, 0, 'legacy tool has no attachments');
        result = { content: stringAt(Number(p2), p3),
            failure: p4 ? failure(p5, p6, p7, p8, p9, p10) : null };
    }
}
imports[root]['[task-return]invoke'] = (...args) => receive(false, ...args);
imports['[export]' + framed]['[task-return]invoke-framed'] = (...args) => receive(true, ...args);
let rejectInit = false;
let truncated = false;
let initialized;
let resolved;
const mutation = 'microcrab:agent/mutation@0.13.3';
const lifecycle = 'microcrab:agent/lifecycle@0.13.3';
const slash = 'microcrab:agent/slash@0.13.3';
imports['microcrab:auxiliary/fs-lister@0.12.0']['list-batch'] = (paths, count, ...args) => {
    assert.deepEqual([count, getText(paths)], [1, '.']);
    const at = args.at(-1);
    ok(at, 16, 4);
    bytes(at + 12, 1)[0] = Number(truncated);
    if (!truncated) {
        const entries = guest.cabi_realloc(0, 0, 4, 32);
        bytes(entries, 32).fill(0);
        writeList(entries + 4, '.git');
        bytes(entries + 12, 1)[0] = 1; // directory
        writeList(entries + 20, 'AGENTS.md');
        put32(at + 4, entries);
        put32(at + 8, 2);
    }
};
let lifecycleOutcome;
let slashCommands;
let slashResult;
let evalGoalResponse = { tag: 0, json: JSON.stringify({ recorded: false }) };
imports['microcrab:session/session@0.6.0']['eval-rhai'] = (sp, sn, tag, ap, an, at) => {
    const script = stringAt(sp, sn);
    if (script === 'mutation::controlled_state()') {
        assert.equal(tag, 0);
        ok(at, 16, 4);
        bytes(at, 1)[0] = 1;
        bytes(at + 4, 1)[0] = 1; // unavailable
        writeList(at + 8, 'no mutation scope');
        return;
    }
    if (script.includes('coding.goal')) {
        ok(at, 16, 4);
        if (evalGoalResponse.tag === 0) {
            writeList(at + 4, evalGoalResponse.json);
        } else {
            bytes(at, 1)[0] = 1;
            bytes(at + 4, 1)[0] = evalGoalResponse.code;
            writeList(at + 8, evalGoalResponse.msg);
        }
        return;
    }
    assert.match(script, /refs::mount_host\(args\.agent_docs\)/);
    assert.match(script, /mutation::init_seed\(\)/);
    assert.match(script, /vars::set_scoped\("glob_ignored"/);
    assert.equal(tag, 1);
    const data = JSON.parse(stringAt(ap, an));
    assert.deepEqual(data.agent_docs, truncated ? [] : ['AGENTS.md']);
    assert.deepEqual(data.glob_ignored, truncated ? { status: 'incomplete', reason: 'limit' } : ['.git/']);
    ok(at, 16, 4);
    if (rejectInit) {
        bytes(at, 1)[0] = 1;
        bytes(at + 4, 1)[0] = 2; // denied
        writeList(at + 8, 'fixture refusal');
    } else writeList(at + 4, 'null');
};
imports[root]['[task-return]on-session-created'] = (tag, cp, cn, mp, mn) => {
    initialized = [tag, stringAt(cp, cn), stringAt(mp, mn)];
};
imports[root]['[task-return]resolve'] = (tag, ptr, len) => {
    resolved = [tag, stringAt(ptr, len)];
};
let travelled;
imports['[export]' + mutation]['[task-return]travel-mutation'] = (tag, cp, cn, mp, mn) => {
    travelled = [tag, stringAt(cp, cn), stringAt(mp, mn)];
};
imports['[export]' + lifecycle]['[task-return]on-event'] = (tag, p1, p2, p3, p4) => {
    lifecycleOutcome = [tag, p1, p2, p3, p4];
};
imports['[export]' + slash]['[task-return]list-commands'] = (tag, ptr, len) => {
    assert.equal(tag, 0);
    const cmds = [];
    for (let i = 0; i < len; i++) {
        const base = ptr + i * 36;
        cmds.push({
            name: getText(base),
            description: getText(base + 8),
            usage: getText(base + 16),
            allowWhileBusy: get8(base + 32),
        });
    }
    slashCommands = cmds;
};
imports['[export]' + slash]['[task-return]execute-slash'] = (tag, inner, p0, p1, p2, p3, p4) => {
    slashResult = { tag, inner, p0, p1, p2, p3, p4, text: (tag === 0 && (inner === 0 || inner === 1 || inner === 2)) ? stringAt(p0, p1) : undefined };
};
guest = new WebAssembly.Instance(module, imports).exports;
function invoke(name, argBytes, framing = false, rejectFrame) {
    result = undefined;
    if (framing) {
        call = { input: Buffer.from(argBytes), offset: 0, eof: false, frames: [], dropped: false, rejectFrame };
        guest['[async-lift-stackful]' + framed + '#invoke-framed'](...alloc(name), invocation);
        assert.equal(call.eof, true);
    } else {
        guest['[async-lift-stackful]invoke'](...alloc(name), ...alloc(argBytes));
    }
    assert(result);
    return result;
}
function checkLifecycle() {
    for (const malformed of [false, true]) {
        invalidHost = malformed;
        resolved = undefined;
        guest['[async-lift-stackful]resolve'](...alloc('coding'), ...alloc('build'), ...alloc('{}'));
        assert(resolved);
        assert.equal(resolved[0], Number(malformed));
        if (malformed) {
            assert.equal(resolved[1], 'MissingField');
            const missing = guest['project-tools']();
            assert.equal(get8(missing), 1);
            guest['cabi_post_project-tools'](missing);
        } else {
            const parsed = JSON.parse(resolved[1]);
            assert.equal(parsed.identity.name, 'coding');
            assert.equal(parsed.mode, 'build');
            const at = guest['project-tools']();
            assert.equal(get8(at), 0);
            const proj = JSON.parse(getText(at + 4));
            assert.equal(proj.agent, 'coding');
            const projectedNames = proj.tools.map(t => t.name);
            assert(projectedNames.includes('git'));
            assert(projectedNames.includes('rg'));
            assert(!projectedNames.includes('grep'));
            guest['cabi_post_project-tools'](at);
            const exhausted = guest['project-tools']();
            assert.equal(get8(exhausted), 1);
            guest['cabi_post_project-tools'](exhausted);
        }
    }
    invalidHost = false;
    initializing = true;
    for (const [limit, rejected] of [[false, false], [true, false], [false, true]]) {
        truncated = limit;
        rejectInit = rejected;
        initialized = undefined;
        guest['[async-lift-stackful]on-session-created'](0);
        assert.deepEqual(initialized, rejected
            ? [1, 'denied', 'could not publish glob_ignored: fixture refusal'] : [0, '', '']);
    }
    initializing = false;
    for (const direction of [0, 1]) {
        const request = guest.cabi_realloc(0, 0, 8, 88);
        bytes(request, 88).fill(0);
        bytes(request, 1)[0] = direction;
        put64(request + 8, 0x100000001n);
        put64(request + 16, 2n);
        put64(request + 24, 3n);
        writeList(request + 32, 'call-🦀');
        writeList(request + 40, 'write');
        writeList(request + 48, JSON.stringify({ path }));
        writeList(request + 56, '{}');
        writeList(request + 64, 'a'.repeat(64));
        writeList(request + 72, 'b'.repeat(64));
        travelled = undefined;
        guest['[async-lift-stackful]' + mutation + '#travel-mutation'](request);
        assert.deepEqual(travelled, [1, 'mutation_unavailable', 'mutation scope or seed is unavailable']);
    }
}
// Warm the Wasm allocator's size classes before measuring steady-state reuse.
for (let i = 0; i < 2; i++) checkLifecycle();
const memoryHighWater = guest.memory.buffer.byteLength;
for (let i = 0; i < 128; i++) checkLifecycle();
assert.equal(guest.memory.buffer.byteLength, memoryHighWater, 'post-return and input ownership reclaim guest memory');

const json = JSON.stringify({ path, max_bytes: file.length });
const argumentsAcrossFrames = ' '.repeat(frameSize - json.indexOf('é') - 1) + json;
assert.equal(Buffer.from(argumentsAcrossFrames)[frameSize - 1], 0xc3, 'input splits a UTF-8 character across frames');
const legacy = invoke('read', argumentsAcrossFrames);
assert(legacy.content.includes(file.toString('utf8')));
assert.deepEqual(invoke('read', argumentsAcrossFrames, true), legacy);
assert.deepEqual(call.frames.map(frame => frame.length), [frameSize, frameSize, Buffer.byteLength(legacy.content) - 2 * frameSize]);
assert.equal(invoke('read', argumentsAcrossFrames, true, 2).error.code, 'limit');
assert.equal(call.frames.length, 2, 'write failure stops further output frames');
evalGoalResponse = { tag: 1, code: 3, msg: 'evidence persistence failed' };
const evErr = invoke('read', argumentsAcrossFrames);
assert(evErr.content.includes(file.toString('utf8')), 'content preserved when evidence persistence fails');
assert.deepEqual(evErr.failure, { kind: 0, code: 'goal_evidence_failed', message: 'evidence persistence failed', retryable: 0 });
evalGoalResponse = { tag: 0, json: JSON.stringify({ recorded: false }) };

const command = JSON.stringify({ command: 'printf local-fixture' });
const short = invoke('bash', command);
assert.deepEqual(short.failure, { kind: 0, code: 'failed', message: 'Process exited with code 7', retryable: 0 });
assert.deepEqual(invoke('bash', command, true), short, 'final tool failure is preserved alongside content');
job = true;
const handoff = invoke('bash', command);
assert.deepEqual(handoff, { process: processId, pid: 247, stdout: 'job out', stderr: 'job err', truncated: 1, includeInitial: 1, mediaType: null });
assert.deepEqual(invoke('bash', command, true), handoff, 'typed process handoff is preserved');

slashCommands = undefined;
guest['[async-lift-stackful]' + slash + '#list-commands']();
assert.deepEqual(slashCommands.map((c) => [c.name, c.allowWhileBusy]), [['goal', 0]]);

slashResult = undefined;
guest['[async-lift-stackful]' + slash + '#execute-slash'](...alloc('goal'), ...alloc('status'), 1n, 1n, 1, 0, 0, 1);
assert.equal(slashResult.inner, 2); // rejected when session_busy == 1

evalGoalResponse = { tag: 0, json: JSON.stringify({ status: 'direct', message: 'No active Coding goal.' }) };
slashResult = undefined;
guest['[async-lift-stackful]' + slash + '#execute-slash'](...alloc('goal'), ...alloc(''), 1n, 1n, 0, 0, 0, 1);
assert.equal(slashResult.inner, 0);
assert.equal(slashResult.text, 'No active Coding goal.');

evalGoalResponse = {
    tag: 0,
    json: JSON.stringify({
        status: 'continue',
        goal: {
            id: 'g_abi',
            status: 'active',
            objective: 'Analyze auth',
            constraints: [],
        },
    }),
};
slashResult = undefined;
guest['[async-lift-stackful]' + slash + '#execute-slash'](...alloc('goal'), ...alloc('Analyze auth'), 1n, 1n, 0, 0, 0, 1);
assert.equal(slashResult.inner, 1);

lifecycleOutcome = undefined;
guest['[async-lift-stackful]' + lifecycle + '#on-event'](4, 1n, 1n, 1, 0, 0, 0, 0, 0, 0);
assert.deepEqual(lifecycleOutcome, [0, 0, 0, 0, 0]);

lifecycleOutcome = undefined;
guest['[async-lift-stackful]' + lifecycle + '#on-event'](6, 1n, 1n, 0, 0, 0, 0, 0, 0, 0);
assert.deepEqual(lifecycleOutcome, [0, 0, 0, 0, 0]);
evalGoalResponse = { tag: 1, code: 3, msg: 'turn ended script failed' };
lifecycleOutcome = undefined;
guest['[async-lift-stackful]' + lifecycle + '#on-event'](4, 1n, 1n, 1, 0, 0, 0, 0, 0, 0);
assert.equal(lifecycleOutcome[0], 1, 'turn-ended failure must propagate through lifecycle result');
evalGoalResponse = { tag: 0, json: JSON.stringify({ recorded: false }) };

console.log('Coding legacy, framed, slash, and lifecycle 0.13.3 Wasm invocations pass ABI checks');
