'use strict';
// 판정(check 명령) 실행과, 모델 도움 없이 갈 수 있는 데까지 흐름을 진행시키는 settle().
// 판정은 hook·CLI 와 분리된 프로세스로 돈다 → hook 타임아웃(1분)·exec 백그라운드 전환과 무관하고, 같은 판정이 두 번 돌지 않는다.
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawn, spawnSync } = require('child_process');
const L = require('./lib.cjs');
const F = require('./flow.cjs');
const S = require('./steps.cjs');

const SHELL = fs.existsSync('/bin/bash') ? '/bin/bash' : '/bin/sh';   // PATH 에서 찾지 않는다
const PS = ['/bin/ps', '/usr/bin/ps'].find((p) => fs.existsSync(p)) || 'ps';
const jfile = (root) => L.sp(root, 'judge.json');
const readJudge = (root) => L.readJson(jfile(root), null);
const mine = (j, state) => !!j && j.run === state.run && j.seq === state.seq;

// ───────── 기록해 둔 pid 가 지금도 그 프로세스인가
// pid 는 다시 쓰인다: 판정 기록이 '도는 중'인 채로 남았는데(프로세스가 죽음 · 재부팅) 그 번호를 무관한 프로세스가 받았을 수 있다.
//   → pid 가 살아 있다는 것만으로 믿지 않는다. 그 프로세스의 명령줄 · 부모 · 시작 시각을 보고 확인한다 (Linux 는 /proc, 그 밖에는 ps)
// Linux 의 /proc/<pid>/cmdline (인자들이 NUL 로 나뉘어 있다) 과 /proc/<pid>/stat ("pid (이름) 상태 ppid pgid … 22번째 = 시작 시각") 을 읽은 것 → { args, ppid, pgid, start } | null
//   이름에는 괄호와 공백이 들어갈 수 있다 → 마지막 ')' 뒤부터 읽는다
function parseProc(cmdline, stat) {
  const args = String(cmdline).split('\0').filter(Boolean).join(' ');
  const rest = String(stat).slice(String(stat).lastIndexOf(')') + 1).trim().split(/\s+/);
  const num = (x) => (/^\d+$/.test(x || '') ? Number(x) : null);
  const ppid = num(rest[1]);
  return args && ppid != null ? { args, ppid, pgid: num(rest[2]), start: /^\d+$/.test(rest[19] || '') ? rest[19] : null } : null;
}
// `ps -o ppid=,pgid=,lstart=,args=` 의 한 줄 ("  501   777 Tue Dec  1 04:03:37 2026 /usr/bin/node …") → { args, ppid, pgid, start } | null. lstart 없이 부른 것(withStart = false)은 start 가 null
function parsePs(out, withStart) {
  const m = String(out).match(withStart ? /^\s*(\d+)\s+(\d+)\s+(\w{3}\s+\w{3}\s+\d{1,2}\s+\d\d:\d\d:\d\d\s+\d{4})\s+(\S[^\n]*)/ : /^\s*(\d+)\s+(\d+)\s+()(\S[^\n]*)/);
  return m ? { args: m[4].trimEnd(), ppid: Number(m[1]), pgid: Number(m[2]), start: m[3] ? m[3].replace(/\s+/g, ' ') : null } : null;
}
let bootId;   // Linux: 이번 부팅의 식별자. /proc 의 시작 시각은 "부팅 뒤 몇 틱"이라, 재부팅한 뒤의 다른 프로세스가 같은 pid · 같은 값을 가질 수 있다 → 이것을 붙여 구분한다
function boot() {
  if (bootId === undefined) { try { bootId = fs.readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim() || null; } catch { bootId = null; } }
  return bootId;
}
// 프로세스 하나: { args: 명령줄, ppid: 부모, pgid: 프로세스 그룹, start: 시작 시각 } | null (그런 프로세스가 없거나, 알아낼 방법이 없다)
//   start 는 같은 pid 라도 다른 프로세스면 다르다 (알 수 없으면 null)
function procInfo(pid) {
  if (!Number.isInteger(pid) || pid < 2) return null;
  try {
    const p = parseProc(fs.readFileSync(`/proc/${pid}/cmdline`, 'utf8'), fs.readFileSync(`/proc/${pid}/stat`, 'utf8'));
    if (p) return { ...p, start: p.start && boot() ? `${boot()}:${p.start}` : p.start };
  } catch { /* /proc 이 없다 (macOS 등) */ }
  if (!L.alive(pid)) return null;
  // -ww: 명령줄을 잘라 내지 않는다. 받지 않는 ps 에는 없이, lstart 를 모르는 ps 에는 그것 없이 다시 묻는다. 시각은 늘 같은 모양으로 받는다 (기록한 쪽과 견주는 쪽의 시간대 · 언어 설정이 다를 수 있다)
  for (const [opts, withStart] of [[['-ww', '-o', 'ppid=,pgid=,lstart=,args='], true], [['-ww', '-o', 'ppid=,pgid=,args='], false], [['-o', 'ppid=,pgid=,args='], false]]) {
    try {
      const r = spawnSync(PS, [...opts, '-p', String(pid)], { encoding: 'utf8', timeout: 3000, env: { ...process.env, LC_ALL: 'C', TZ: 'UTC' } });
      const p = r.status === 0 ? parsePs(r.stdout, withStart) : null;
      if (p) return p;
    } catch { /* ps 를 쓸 수 없다 */ }
  }
  return null;
}
// 기록의 pid 가 그 판정 프로세스(… harness.cjs _judge <run>:<seq>)인가: 'yes' | 'no'(없거나 다른 프로세스) | 'unknown'(살아는 있는데 확인할 방법이 없는 환경)
function judgeProc(j) {
  if (!j || !j.pid || !L.alive(j.pid)) return 'no';
  const p = procInfo(j.pid);
  if (!p) return L.alive(j.pid) ? 'unknown' : 'no';
  const w = p.args.split(/\s+/);   // 낱말로 견준다 (3 번 걸음의 기록이 31 번 걸음의 판정에 맞지 않도록)
  return w.some((x, i) => x === '_judge' && w[i + 1] === `${j.run}:${j.seq}`) ? 'yes' : 'no';
}
// 기록의 게이트 명령(gatePid)이 지금도 그 프로세스인가. 명령줄로는 알 수 없다 (셸이 명령으로 바뀌어 있을 수 있다) → 띄운 방식과 띄울 때 적어 둔 시작 시각으로 본다:
//   · 그 명령은 자기 프로세스 그룹의 우두머리로 띄운다 (끝낼 때도 그 그룹째로 끝낸다)
//   · 판정 프로세스가 살아 있으면 그 명령은 그 자식이다
//   · 시작 시각이 같으면 같은 프로세스다 — 판정 프로세스가 죽고 혼자 남은 것도 알아볼 수 있다.
//     시작 시각을 알 수 없는 환경에서는 확인된 판정 프로세스의 자식일 때만 그렇다고 본다
function gateProc(j, judgeOk) {
  if (!j || !Number.isInteger(j.gatePid)) return false;
  const g = procInfo(j.gatePid);
  if (!g || g.pgid !== j.gatePid) return false;
  if (judgeOk && g.ppid !== j.pid) return false;
  if (j.gateStart && g.start) return g.start === j.gateStart;
  return !!judgeOk;
}
const seenUp = new Map();   // 이 프로세스에서 이미 확인한 판정 프로세스 (기다리는 동안 80ms 마다 다시 묻는다 → 확인은 한 번만)
function judgeUp(j) {   // 판정 프로세스가 돌고 있는가. 확인할 방법이 없는 환경에서는 살아 있는 pid 를 믿는다
  if (!L.alive(j.pid)) return false;
  const key = `${j.pid}:${j.run}:${j.seq}`;
  if (!seenUp.has(key)) seenUp.set(key, judgeProc(j));
  return seenUp.get(key) !== 'no';
}

function launch(root, state, respawns) {
  const j = { run: state.run, seq: state.seq, action: state.action, status: 'running', pid: null, respawns, startedAt: new Date().toISOString() };
  L.writeJson(jfile(root), j);
  const child = spawn(process.execPath, [L.HARNESS_CLI, '_judge', `${state.run}:${state.seq}`],
    { cwd: root, detached: true, stdio: 'ignore', env: { ...process.env, STEP_HARNESS_ROOT: root } });
  child.on('error', () => {});
  child.unref();
  return j;
}
// 현재 액션의 판정이 돌고 있게 한다 (락을 잡은 상태에서 호출)
function ensureJudge(root, state) {
  const j = readJudge(root);
  if (!mine(j, state)) return launch(root, state, 0);
  if (j.status === 'done') return j;
  const young = Date.now() - Date.parse(j.startedAt) < 5000;
  if (j.pid ? judgeUp(j) : young) return j;   // 그 pid 를 다른 프로세스가 쓰고 있으면 죽은 것이다 (살아 있다고 치면 판정이 끝나지 않는 것으로 보여 흐름이 멈춘다)
  // 판정 프로세스가 죽었다. 그 게이트 명령이 혼자 남아 돌고 있으면 끝낸다 (그대로 두고 다시 띄우면 같은 명령 둘이 겹쳐 돈다. 지켜보던 판정 프로세스가 없으니 시간 제한도 없다)
  if (gateProc(j, false)) killGroup(j.gatePid);
  if ((j.respawns || 0) >= 1) {   // 두 번 죽었으면 실패로 확정
    const d = { ...j, status: 'done', exit: 137, died: true, endedAt: new Date().toISOString() };
    L.writeJson(jfile(root), d);
    return d;
  }
  return launch(root, state, (j.respawns || 0) + 1);
}

// 게이트 이름 → 리포트 파일 이름. 글자(한글 포함)와 숫자는 그대로 두고, 파일 이름에 쓸 수 없는 글자를 바꿨거나 이름이 길어 잘랐으면 원래 이름의 해시를 붙인다
//   (다른 게이트가 같은 파일에 쓰면, 두 결과를 함께 쓰는 프로그램이 앞의 리포트를 잃는다)
function reportName(gate) {
  const raw = String(gate);
  const safe = raw.replace(/[^\p{L}\p{N}_.-]/gu, '_').slice(0, 60);
  return safe === raw ? raw : `${safe}-${crypto.createHash('sha1').update(raw).digest('hex').slice(0, 8)}`;
}
// 분리된 판정 프로세스 본체: `harness.cjs _judge <run>:<seq>`
function runJudge(root, key) {
  const [run, seqStr] = String(key).split(':');
  const seq = Number(seqStr);
  const current = () => {
    const s = L.load(root).state;
    const j = readJudge(root);
    // 그 걸음이 지금도 판정을 기다리고 있는가. 사람이 멈춘 흐름(상태는 남고 번호도 그대로다)의 판정은 쓸 곳이 없다
    return s && s.status === 'running' && s.run === run && s.seq === seq && j && j.run === run && j.seq === seq && j.status !== 'done' ? { s, j } : null;
  };
  const c = current();
  const flow = L.load(root).flow;
  if (!c || !flow) return;
  const a = flow.actions[c.s.action];
  if (!a || !a.check) return;
  const name = a.step ? reportName(a.step.name) : a.id;   // 프로그램의 걸음이면 게이트 이름으로 (프로그램이 r.report 로 이 경로를 받는다)
  const rel = `${L.DIR}/reports/${name}.txt`;
  const file = path.join(root, rel);
  L.ensureShared(root);   // 판정 출력은 작업 트리 안에 둔다 (모델이 읽는다). 지워졌으면 무시 목록과 함께 다시 만든다
  fs.mkdirSync(path.dirname(file), { recursive: true });
  try { fs.unlinkSync(file); } catch { /* 없음 */ }   // 새 파일로 연다: 앞선 판정의 명령이 아직 살아 있더라도(정리하지 못한 경우) 그 출력이 이 리포트에 섞이지 않는다
  const fd = fs.openSync(file, 'w');
  const t0 = Date.now();
  let timedOut = false, finished = false;
  // 하네스가 자기 프로세스에게 프로젝트를 알려 주던 변수는 게이트에 넘기지 않는다 (게이트가 다른 폴더에서 하네스나 에이전트를 부르면 그것까지 이 프로젝트를 가리키게 된다)
  const { STEP_HARNESS_ROOT: _root, ...gateEnv } = process.env;
  const child = spawn(SHELL, ['-c', a.check], { cwd: root, stdio: ['ignore', fd, fd], detached: true,   // 자체 프로세스 그룹 → 시간 초과 시 자식까지 정리
    env: { ...gateEnv, STEP_HARNESS: '1', STEP_HARNESS_FLOW: flow.flow, STEP_HARNESS_ACTION: a.step ? String(a.step.name) : a.id } });
  const gate = child.pid ? procInfo(child.pid) : null;   // 그 명령의 시작 시각: 나중에 이 번호가 지금도 그 명령인지 확인하는 데 쓴다 (gateProc)
  L.writeJson(jfile(root), { ...c.j, pid: process.pid, gatePid: child.pid || null, gateStart: (gate && gate.start) || null });
  const timer = setTimeout(() => { timedOut = true; killGroup(child.pid); }, flow.check_timeout_sec * 1000);
  // 이 판정이 쓸모없어졌으면(사람이 흐름을 멈춤 · 그 걸음을 다시 하거나 넘어감 — 결과는 어차피 버려진다) 명령을 스스로 끝낸다.
  //   밖에서 pid 로 끝내 주는 것(killJudge)은 그 pid 가 확인될 때만 한다 → 확인할 수 없는 환경에서는 여기가 그 일을 한다.
  //   (자기 자식의 그룹이다: 끝났다는 통지를 받기 전에는 그 번호가 다른 프로세스에 가지 않는다)
  const watch = setInterval(() => {
    let cur = true;
    try { cur = !!current(); } catch { /* 상태를 읽지 못하면 그대로 돈다 */ }
    if (!cur && !finished) killGroup(child.pid);
  }, 1000);
  const finish = (code) => {
    if (finished) return;
    finished = true;
    clearTimeout(timer);
    clearInterval(watch);
    try { fs.closeSync(fd); } catch { /* 무시 */ }
    const exit = timedOut ? 124 : (typeof code === 'number' ? code : 1);
    let route = null;
    try {   // 실패 분기 키: 출력의 마지막 `HARNESS_ROUTE=<키>` 줄
      const size = fs.statSync(file).size;
      const len = Math.min(size, 65536);
      const buf = Buffer.alloc(len);
      const f2 = fs.openSync(file, 'r');
      fs.readSync(f2, buf, 0, len, size - len);
      fs.closeSync(f2);
      const m = [...buf.toString('utf8').matchAll(/^HARNESS_ROUTE=([\w.:\/-]+)[ \t]*$/gm)].pop();
      if (m) route = m[1];
    } catch { /* 리포트를 못 읽으면 route 없이 */ }
    const still = current();
    if (!still) return;   // 그 사이 흐름이 바뀌었다 → 결과 버림
    try { fs.copyFileSync(file, L.sp(root, 'last-report.txt')); } catch { /* 무시 */ }
    L.writeJson(jfile(root), { ...still.j, pid: process.pid, status: 'done', exit, timedOut, route, report: rel, ms: Date.now() - t0, endedAt: new Date().toISOString() });
  };
  child.on('error', () => finish(127));
  child.on('exit', (code) => finish(code));
}
function killGroup(pid) {
  if (!pid) return;
  try { process.kill(-pid, 'SIGKILL'); } catch { try { process.kill(pid, 'SIGKILL'); } catch { /* 이미 끝남 */ } }
}
// 돌고 있는 판정(명령과 그 자식들)을 정리한다: 사람이 흐름을 멈췄을 때 · 사람이 넘겨받은 걸음을 다시 하거나 넘어갈 때.
//   신호를 보내기 전에, 기록의 pid 가 지금도 그 프로세스인지 확인한다 (확인 없이 보내면 그 번호를 받은 무관한 프로세스가 죽는다):
//   판정 프로세스는 명령줄로(judgeProc), 게이트 명령은 시작 시각으로(gateProc — 판정 프로세스가 먼저 죽고 남은 것도 끝낸다).
//   확인되지 않으면 건드리지 않는다: 남은 판정 프로세스는 자기가 쓸모없어진 것을 스스로 알아차리고 끝난다 (runJudge 의 watch)
function killJudge(root) {
  const j = readJudge(root);
  if (!j || j.status === 'done') return;
  const judgeOk = !!j.pid && j.pid !== process.pid && judgeProc(j) === 'yes';
  if (gateProc(j, judgeOk)) killGroup(j.gatePid);
  if (judgeOk) { try { process.kill(j.pid, 'SIGKILL'); } catch { /* 이미 끝남 */ } }
}

function commit(root, flow, state, outcome, report) {
  const a = flow.actions[state.action];
  let next;
  let shown = outcome;
  if (a.step) {   // 프로그램의 한 걸음: 결과를 기록하고, 프로그램이 정한 다음 걸음으로
    const r = S.advance(root, flow, state, outcome, report);
    next = r.state;
    if (r.outcome) shown = r.outcome;
  } else next = F.advance(flow, state, outcome);
  next.history = [...(state.history || []), { seq: state.seq, action: (a.step && a.step.label) || state.action, pass: !!shown.pass, route: shown.route || null,
    report: report || null, at: new Date().toISOString() }].slice(-30);
  L.saveState(root, next);
  L.log(root, { ev: 'advance', from: (a.step && a.step.label) || state.action, pass: !!shown.pass, route: shown.route || null, why: outcome.why || null,
    to: next.status === 'running' ? next.action : next.status });
  return 'again';
}
// 한 걸음. 'again' = 진행했음(다시 호출) / 'pending' = 판정 중 / 그 외 = 모델이나 사람이 할 차례
function step(root, trigger) {
  const { flow, state } = L.load(root);
  if (!flow || !state) return 'idle';
  if (state.status !== 'running') return state.status;
  const a = flow.actions[state.action];
  const k = L.kind(a);
  const fresh = (x) => L.fresh(state, x);
  if (k === 'program') return 'need-program';   // 계획 단계: 모델이 프로그램을 내야 한다
  if (k === 'call') {
    if (!fresh(state.receipt)) return fresh(state.inFlight) ? 'in-flight' : 'need-action';
    if (!state.receipt.ok) return commit(root, flow, state, { pass: false, why: `${a.tool} 호출이 실패함` });
    if (!a.check) return commit(root, flow, state, { pass: true });
  } else if (k === 'work') {
    if (!state.workDone) {
      if (trigger !== 'check' && trigger !== 'stop') return 'working';
      if (!fresh(state.receipt) || !state.receipt.mutations) return 'need-work';
      state.workDone = true;
      L.saveState(root, state);
    }
    if (!a.check) return commit(root, flow, state, { pass: true });
  }
  const j = ensureJudge(root, state);
  if (j.status !== 'done') return 'pending';
  const why = j.died ? '판정 프로세스가 죽음' : j.timedOut ? `판정 시간 초과(${flow.check_timeout_sec}s)` : null;
  return commit(root, flow, state, { pass: j.exit === 0, route: j.route, why, exit: j.exit }, j.report);
}
// 모델 도움 없이 갈 수 있는 데까지 진행. waitMs 동안은 판정이 끝나길 기다린다.
function settle(root, { trigger = 'auto', waitMs = 0 } = {}) {
  const deadline = Date.now() + (Number.isFinite(waitMs) && waitMs > 0 ? waitMs : 0);   // 수가 아닌 값으로는 기다리지 않는다 (NaN 과의 비교는 늘 거짓이라 끝없이 헛돈다)
  let trig = trigger;
  for (let guard = 0; guard < 100000; guard++) {
    const r = L.withLock(root, () => step(root, trig));
    if (r === 'again') { trig = 'auto'; continue; }   // "끝났다"는 신호(check/stop)는 그때의 액션에만 해당한다
    if (r !== 'pending' || Date.now() >= deadline) return r;
    L.sleep(Math.min(80, Math.max(5, deadline - Date.now())));
  }
  return 'pending';
}

module.exports = { reportName, readJudge, ensureJudge, runJudge, killJudge, killGroup, settle, SHELL, parseProc, parsePs, procInfo, judgeProc, gateProc };
