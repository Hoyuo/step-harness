'use strict';
// step-harness 공통 모듈 — 경로, 상태 파일, 락, 범위 검사, 모델에게 보여줄 문구.
// hook 은 도구 호출마다 실행된다. 여기 있는 것은 전부 "파일 몇 개 읽고 끝"이어야 한다.
const fs = require('fs');
const path = require('path');
const GLOB = require('./glob.cjs');
const crypto = require('crypto');

const DIR = '.step-harness';
const PLUGIN_DIR = path.resolve(__dirname, '..');
const HARNESS_CLI = path.join(PLUGIN_DIR, 'scripts', 'harness.cjs');

// Devin 내장 도구 이름 (docs: hooks/lifecycle-hooks "Using the Matcher")
const DEVIN_TOOLS = new Set([
  'read', 'write', 'edit', 'apply_patch', 'notebook_read', 'notebook_edit', 'grep', 'glob',
  'exec', 'get_output', 'write_to_process', 'kill_shell', 'webfetch', 'todo_write', 'exit_plan_mode',
  'skill', 'run_subagent', 'read_subagent', 'request_scope', 'ask_user_question',
  'mcp_list_servers', 'mcp_list_tools', 'mcp_call_tool', 'mcp_read_resource',
  'web_search', 'tool_search', 'task_note', 'lsp',   // 다른 호스트에만 있는 읽기·기록용 도구 (아래 ALIASES)
]);
// 다른 호스트(Claude Code)의 도구 이름 → 여기서 쓰는 이름. hook 은 이 이름으로 판단하므로 호스트가 달라도 규칙은 같다
const ALIASES = { Read: 'read', Write: 'write', Edit: 'edit', MultiEdit: 'edit', NotebookEdit: 'notebook_edit', NotebookRead: 'notebook_read', Grep: 'grep', Glob: 'glob',
  Bash: 'exec', BashOutput: 'get_output', TaskOutput: 'get_output', KillShell: 'kill_shell', Task: 'run_subagent', Agent: 'run_subagent', Skill: 'skill',
  WebFetch: 'webfetch', WebSearch: 'web_search', TodoWrite: 'todo_write', AskUserQuestion: 'ask_user_question', ToolSearch: 'tool_search', LSP: 'lsp',
  ExitPlanMode: 'exit_plan_mode', EnterPlanMode: 'exit_plan_mode',
  TaskCreate: 'task_note', TaskUpdate: 'task_note', TaskList: 'task_note', TaskGet: 'task_note',
  ListMcpResourcesTool: 'mcp_list_tools', ReadMcpResourceTool: 'mcp_read_resource' };
const normTool = (t) => ALIASES[t] || t;
const isKnownTool = (t) => DEVIN_TOOLS.has(t) || /^mcp__\w+__[\w-]+$/.test(t);

const FILE_MUTATORS = new Set(['edit', 'write', 'apply_patch', 'notebook_edit']);
const NEVER_PASSIVE = new Set([...FILE_MUTATORS, 'exec', 'write_to_process', 'kill_shell', 'skill', 'run_subagent', 'mcp_call_tool']);
const DEFAULT_PASSIVE = ['read', 'grep', 'glob', 'notebook_read', 'get_output', 'read_subagent', 'todo_write', 'tool_search', 'task_note', 'lsp'];
// plan: 'always' = 이 프로젝트에서는 무엇이든 바꾸려면 먼저 계획(프로그램)을 내야 한다 / 'prefix' = "프로그램: …" 처럼 규칙에 맞는 프롬프트에서만
const DEFAULT_CFG = { subagent_hooks: 'auto', auto_approve_cli: false, assume_done_on_stop: false, check_wait_sec: 30, wait: { prompt: 5, post: 8, stop: 20 }, plan: 'always' };

// ───────── 파일
function findRoot(hint) {
  if (process.env.STEP_HARNESS_ROOT) return path.resolve(process.env.STEP_HARNESS_ROOT);
  const base = path.resolve(hint || process.cwd());
  for (let d = base; ; d = path.dirname(d)) {
    if (fs.existsSync(path.join(d, DIR))) return d;
    if (fs.existsSync(path.join(d, '.git')) || path.dirname(d) === d) {   // 저장소 루트 위의 상태 폴더는 쓰지 않는다
      // 작업 트리의 .step-harness 가 지워졌더라도, 저장소 맨 위에 실행 상태가 남아 있으면 그곳이 프로젝트다 (하위 폴더에서 CLI 를 불러도 같은 흐름을 본다)
      return d !== base && fs.existsSync(path.join(stateDir(d), 'state.json')) ? d : base;
    }
  }
}
// 실행 상태(state.json · flow.json · program.ts · 락 · 기록 …)는 작업 트리 밖에 둔다: git 저장소면 <git 폴더>/.step-harness/ 아래.
//   작업 트리 안에 두면 `git clean -fdx` · `git stash -u` 같은 평범한 명령에 지워져, 진행 중인 흐름이 조용히 사라진다.
//   사람이 고치는 파일(config.json · router.json)과 모델이 읽는 판정 출력(reports/ · last-report.txt)만 <project>/.step-harness/ 에 남는다.
//   git 저장소가 아니면 전부 <project>/.step-harness/ 에 둔다.
//   hook 과 CLI 는 호출마다 다른 프로세스다 → 같은 답을 내도록 git 을 실행하지 않고 파일만 보고 정한다.
const SHARED = new Set(['config.json', 'router.json', '.gitignore', 'reports', 'last-report.txt']);
function gitDir(from) {   // 위로 올라가며 .git 을 찾는다 → { dir: git 폴더, top: 작업 트리 맨 위 } | null
  for (let d = from; ; d = path.dirname(d)) {
    const g = path.join(d, '.git');
    let st = null;
    try { st = fs.statSync(g); } catch { /* 없음 */ }
    if (st && st.isDirectory()) return { dir: g, top: d };
    if (st && st.isFile()) {   // 워크트리 · 하위 모듈: 파일 안에 "gitdir: <경로>"
      try { const m = /^gitdir:[ \t]*(.+?)[ \t]*$/m.exec(fs.readFileSync(g, 'utf8')); if (m) return { dir: path.resolve(d, m[1]), top: d }; } catch { /* 읽지 못함 */ }
      return null;
    }
    if (path.dirname(d) === d) return null;
  }
}
// 그 폴더에 진행 중인 흐름의 상태가 있는가 (읽을 수 없는 상태 파일은 있는 것으로 본다 — 그 뒤의 읽기가 fail-closed 로 막는다)
function liveAt(dir) {
  let text;
  try { text = fs.readFileSync(path.join(dir, 'state.json'), 'utf8'); } catch { return false; }
  try { const s = JSON.parse(text); return !!s && (s.status === 'running' || s.status === 'handoff'); } catch { return true; }
}
const stateDirs = new Map();
function stateDir(root) {
  const key = path.resolve(root);
  if (stateDirs.has(key)) return stateDirs.get(key);
  const tree = path.join(key, DIR);
  const g = gitDir(key);
  let dir = tree;
  if (g) {   // 저장소의 하위 폴더가 프로젝트면 폴더마다 따로 둔다
    const rel = path.relative(g.top, key);
    const inGit = rel ? path.join(g.dir, DIR, 'sub', crypto.createHash('sha1').update(rel).digest('hex').slice(0, 12)) : path.join(g.dir, DIR);
    // 위치는 ".git 이 있는가"만으로 정하지 않는다: 흐름이 도는 중에 저장소가 생기면(`git init`) 그 흐름의 상태는 작업 트리 쪽에 있다.
    //   → 진행 중인 흐름이 작업 트리 쪽에만 있으면 그 흐름이 끝날 때까지 그쪽을 쓴다 (위치가 바뀌어 흐름이 사라지는 일이 없도록)
    dir = liveAt(tree) && !liveAt(inGit) ? tree : inGit;
  }
  stateDirs.set(key, dir);
  return dir;
}
// 흐름이 진행 중인 동안 작업 트리에 표식을 둔다. 표식은 있는데 실행 상태가 어디에도 없으면, 진행 중에 상태가 지워진 것이다 (예: 걸음 도중에 .git 을 지우고 다시 만듦).
//   그때는 무엇이 진행 중이었는지 알 수 없다 → hook 은 조용히 풀어 주지 않고, 사람이 정리할 때까지 읽기 외의 호출을 막는다.
//   (표식과 상태가 서로 다른 곳에 있으므로, 평범한 명령 하나로 둘이 함께 사라지지는 않는다: git clean 은 표식만, .git 삭제는 상태만 지운다)
const MARK = 'flow-started';
function markStarted(root, run) {
  ensureShared(root);
  try { fs.writeFileSync(path.join(root, DIR, MARK), `${run} ${new Date().toISOString()}\n`); } catch { /* 표식이 없어도 흐름은 진행한다 */ }
}
function clearMark(root) { try { fs.unlinkSync(path.join(root, DIR, MARK)); } catch { /* 없음 */ } }
// 표식은 "진행 중인 흐름이 있다"는 뜻이다 → 상태를 쓸 때마다 맞춘다: 진행 중(running · handoff)이면 있고, 끝났으면 없다.
//   (끝난 흐름의 표식이 남아 있으면, 나중에 .git 을 새로 만든 것만으로 "상태가 지워졌다"며 모든 변경을 막게 된다)
//   작업 트리의 폴더가 없으면 만들지 않는다 (그 폴더가 지워진 프로젝트를, 흐름이 끝난 뒤에도 켜 두지 않는다)
function syncMark(root, s) {
  const f = path.join(root, DIR, MARK);
  try {
    if (!isLive(s)) { fs.rmSync(f, { force: true }); sweepEphemeral(root); return; }
    if (!fs.existsSync(f) && fs.existsSync(path.join(root, DIR))) fs.writeFileSync(f, `${s.run || ''} ${new Date().toISOString()}\n`);
  } catch { /* 표식을 맞추지 못해도 흐름은 진행한다 */ }
}
// 하네스를 쓰지 않던 프로젝트에서 설치 확인(harness smoke)만 한 경우, 그 흐름이 만든 폴더에는 이 표식이 있다 (hook.cjs). 그 흐름이 끝나면 폴더째 치운다:
//   설치 확인이 프로젝트에 흔적을 남기지 않고, "폴더가 있으면 켜진 프로젝트"라는 규칙이 그대로 성립한다.
//   하네스가 만든 것만 지운다. 다른 것이 남으면 폴더와 표식을 그대로 둔다 (표식 = 켜지지 않음). 사람이 설정 파일을 두었으면 켜진 프로젝트다 → 표식만 지운다.
//   실행 상태가 그 폴더 안에 있으면(git 저장소가 아님) 치우지 않는다 → 표식이 남는다
const EPHEMERAL = 'ephemeral';
const GITIGNORE = '*\n!.gitignore\n!router.json\n!config.json\n';
function sweepEphemeral(root) {
  const dir = path.join(root, DIR);
  try {
    if (!fs.existsSync(path.join(dir, EPHEMERAL))) return;
    if (fs.existsSync(path.join(dir, 'config.json')) || fs.existsSync(path.join(dir, 'router.json'))) { fs.rmSync(path.join(dir, EPHEMERAL), { force: true }); return; }
    if (path.resolve(stateDir(root)) === path.resolve(dir)) return;
    for (const n of ['last-report.txt', MARK]) fs.rmSync(path.join(dir, n), { force: true });
    fs.rmSync(path.join(dir, 'reports'), { recursive: true, force: true });
    const gi = path.join(dir, '.gitignore');
    if (fs.existsSync(gi) && fs.readFileSync(gi, 'utf8') === GITIGNORE) fs.rmSync(gi, { force: true });
    if (fs.readdirSync(dir).every((n) => n === EPHEMERAL)) { fs.rmSync(path.join(dir, EPHEMERAL), { force: true }); fs.rmdirSync(dir); }
  } catch { /* 치우지 못하면 표식이 남는다: 그 프로젝트는 켜지지 않은 그대로다 */ }
}
function stateLost(root) {
  if (!fs.existsSync(path.join(root, DIR, MARK))) return false;
  // 파일이 있는지가 아니라 진행 중인 상태가 있는지를 본다: 끝난 흐름의 상태 파일(예: 예전 버전이 작업 트리에 남긴 것)이 남아 있어도, 진행 중이던 흐름의 상태가 사라진 것은 사라진 것이다
  return !liveAt(stateDir(root)) && !liveAt(path.join(path.resolve(root), DIR));
}
const sp = (root, ...f) => path.join(f.length && !SHARED.has(f[0]) ? stateDir(root) : path.join(root, DIR), ...f);
// <project>/.step-harness/ 를 만들고(이 폴더가 있어야 hook 이 이 프로젝트에 관여한다), 그 안에 생기는 판정 출력이 커밋되지 않게 한다
function ensureShared(root) {
  try {
    fs.mkdirSync(path.join(root, DIR), { recursive: true });
    const gi = path.join(root, DIR, '.gitignore');
    if (!fs.existsSync(gi)) fs.writeFileSync(gi, GITIGNORE);
  } catch { /* 만들지 못해도 흐름은 진행한다 */ }
}
function readJson(file, fallback) { try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return fallback; } }
function readStrict(file) {   // 없으면 null, 깨졌으면 예외 (→ hook 은 fail-closed)
  let text;
  try { text = fs.readFileSync(file, 'utf8'); } catch (e) { if (e.code === 'ENOENT') return null; throw e; }
  try { return JSON.parse(text); } catch (e) { throw new Error(`${path.basename(file)} is corrupt: ${e.message}`); }
}
// 읽을 수 없는 상태 파일을 옆으로 치운다 (<이름>.corrupt). 사람이 흐름을 버릴 때(harness stop · reset)만 부른다 — 그러지 않으면 버리는 명령까지 같은 파일에서 실패해 풀 방법이 없다
function setAsideCorrupt(root) {
  let did = false;
  for (const dir of new Set([stateDir(root), path.join(path.resolve(root), DIR)])) for (const n of ['state.json', 'flow.json']) {
    const f = path.join(dir, n);
    try { readStrict(f); } catch { try { fs.renameSync(f, `${f}.corrupt`); did = true; } catch { /* 옮기지 못함 */ } }
  }
  return did;
}
function writeJson(file, data) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${Date.now() % 100000}.tmp`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2));
  fs.renameSync(tmp, file);
}
function append(root, file, entry) {
  try {
    const f = sp(root, file);
    fs.mkdirSync(path.dirname(f), { recursive: true });
    fs.appendFileSync(f, JSON.stringify({ t: new Date().toISOString(), ...entry }) + '\n');
  } catch { /* 기록 실패로 세션을 막지 않는다 */ }
}
const log = (root, e) => append(root, 'log.jsonl', e);
function load(root) {
  const flow = readStrict(sp(root, 'flow.json'));
  if (flow) flow.root = path.resolve(root);   // 적어 둔 경로가 아니라 지금의 자리: 흐름이 도는 중에 프로젝트 폴더가 옮겨질 수 있다 (안내하는 명령에 들어간다)
  return { flow, state: readStrict(sp(root, 'state.json')) };
}
const isLive = (s) => !!s && (s.status === 'running' || s.status === 'handoff');
// 표식(진행 중인 흐름이 있다)과 상태를 쓰는 순서: 끝날 때는 표식을 먼저 지우고, 시작할 때는 상태를 먼저 쓴다.
//   → 다른 프로세스가 그 사이를 보더라도 "표식은 있는데 진행 중인 상태가 없다"(= 상태가 지워졌다)로 보이는 순간이 없다
const saveState = (root, s) => { if (!isLive(s)) syncMark(root, s); writeJson(sp(root, 'state.json'), s); if (isLive(s)) syncMark(root, s); };

// 마지막 프롬프트 = 그 뒤에 저절로 시작되는 계획 단계의 과제(TASK). 세션마다 남긴다: 다른 세션의 문장은 이 세션의 과제가 아니다.
//   맨 위의 것은 가장 최근 것 하나 (세션을 알려주지 않는 호스트는 이것만 쓴다). by 에는 최근 세션 8개까지
function notePrompt(root, ev, prompt) {
  const f = sp(root, 'last-prompt.json');
  const old = readJson(f, null) || {};
  const rec = { prompt: String(prompt).slice(0, 4000), pid: ev.prompt_id || null, at: new Date().toISOString() };
  const by = { ...(old.by && typeof old.by === 'object' && !Array.isArray(old.by) ? old.by : {}) };
  if (ev.session_id) by[ev.session_id] = rec;
  const recent = Object.entries(by).sort((a, b) => String((b[1] || {}).at).localeCompare(String((a[1] || {}).at))).slice(0, 8);
  writeJson(f, { ...rec, sid: ev.session_id || null, by: Object.fromEntries(recent) });
}
// 그 세션의 마지막 프롬프트 { prompt, pid, sid }. 그 세션의 것이 없으면 빈 문장 (세션을 모르면 가장 최근 것)
function promptFor(root, sid) {
  const p = readJson(sp(root, 'last-prompt.json'), null) || {};
  const mine = sid && p.by && typeof p.by === 'object' ? p.by[sid] : null;
  if (mine && typeof mine === 'object') return { prompt: String(mine.prompt || ''), pid: mine.pid || null, sid };
  if (!sid || !p.sid || p.sid === sid) return { prompt: String(p.prompt || ''), pid: p.pid || null, sid: p.sid || null };
  return { prompt: '', pid: null, sid };
}
// 다른 세션의 흐름이 진행 중일 때 그 세션이 아닌 쪽에 주는 안내 (hook 과 CLI 가 같이 쓴다)
const FOREIGN_NOTE = 'a flow that was started in another session is still running in this project, so this session is read-only for now. ' +
  'Tell the user: typing "harness continue" takes that flow over in this session, and "harness stop" discards it.';
const FOREIGN_HANDOFF = 'a flow that was started in another session is paused for a human decision, so this session is read-only for now. ' +
  'Tell the user: "retry", "proceed" or "stop" answers it from here, and "harness continue" takes the paused flow over in this session.';
// 그 세션이 프롬프트를 보낸 적이 있는가 (= 사람이 쓰는 세션이다. 메인이 띄운 서브에이전트는 프롬프트를 보내지 않는다)
const hasPrompted = (root, sid) => { const p = readJson(sp(root, 'last-prompt.json'), null) || {}; return !!(sid && p.by && typeof p.by === 'object' && p.by[sid]); };
// 프로그램이 아직 받아들여지지 않은 계획 단계인가 (무언가를 바꾸려는 호출이나 하네스 명령으로 저절로 시작된 것).
//   바뀐 것도 이어 갈 것도 없다 → 다른 세션을 막지 않는다 (그 세션이 프롬프트를 받거나, 무언가를 바꾸려 하거나, 프로그램을 내면 그 세션의 계획 단계로 다시 시작된다)
function unplanned(flow, state) {
  if (!flow || !state || state.status !== 'running' || !state.lazy || state.planned) return false;
  const a = flow.actions && flow.actions[state.action];
  return !!a && kind(a) === 'program';
}

// 설정 파일은 사람이 손으로 쓴다. 읽지 못하면(문법 오류 등) 빈 설정으로 치지 않고 예외를 던진다 (e.configError):
//   빈 설정으로 치면 gates · done_when · writable · work_shell 이 조용히 사라져 강제가 풀린다. hook 은 이 예외를 받아 변경을 막고 사람에게 알린다.
function config(root) {
  let c;
  try { c = readStrict(sp(root, 'config.json')); } catch (e) {
    throw Object.assign(new Error(`${DIR}/config.json cannot be read (${String(e.message).replace(/^config\.json is corrupt: /, 'not valid JSON: ')})`), { configError: true });
  }
  if (c == null) c = {};
  if (typeof c !== 'object' || Array.isArray(c)) throw Object.assign(new Error(`${DIR}/config.json must contain one JSON object`), { configError: true });
  // 허용 목록이 잘못됐으면 여기서 알린다: 목록이 아니면 제한 없이 도는 셈이 되고, 정규식이 틀리면 셸을 부를 때마다 내부 오류로 막힌다
  if (c.exec_allow != null) {
    const bad = !Array.isArray(c.exec_allow) ? 'it must be a list of regular expressions' : c.exec_allow.map((re) => { try { if (typeof re !== 'string') return `${JSON.stringify(re)} is not a string`; new RegExp(`^(?:${re})`); return null; } catch (e) { return e.message; } }).find(Boolean);
    if (bad) throw Object.assign(new Error(`${DIR}/config.json has an invalid "exec_allow" (${bad})`), { configError: true });
  }
  // 기다리는 시간은 0 이상의 수만 받는다. 아니면 기본값 (숫자가 아닌 값이 그대로 가면 기다림이 NaN 이 되어, 기다리지 않고 헛돈다). doctor 가 알려준다
  const sec = (v, d) => (typeof v === 'number' && Number.isFinite(v) && v >= 0 ? v : d);
  const wait = { ...DEFAULT_CFG.wait, ...(c.wait && typeof c.wait === 'object' && !Array.isArray(c.wait) ? c.wait : {}) };
  for (const k of Object.keys(DEFAULT_CFG.wait)) wait[k] = sec(wait[k], DEFAULT_CFG.wait[k]);
  return { ...DEFAULT_CFG, ...c, check_wait_sec: sec(c.check_wait_sec, DEFAULT_CFG.check_wait_sec), wait };
}
// 서브에이전트 안의 도구 호출이 hook 에 어떻게 보이는가: foreign(다른 session_id) | same(같은 id) | none(hook 이 안 돎)
// 자동으로 추측하지 않는다 (같은 폴더의 다른 세션과 구분할 수 없다). `harness.cjs doctor --apply` 로 확인해서 정한다. 기본은 same.
function subagentMode(root) {
  const c = config(root).subagent_hooks;
  return c === 'foreign' || c === 'none' ? c : 'same';
}
function learn(root, patch) { writeJson(sp(root, 'caps.json'), { ...(readJson(sp(root, 'caps.json'), {}) || {}), ...patch }); }

// ───────── 락 (hook 여러 개 + CLI 가 동시에 상태를 고치지 않게)
function sleep(ms) { if (ms > 0) Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms); }
function alive(pid) { if (!pid) return false; try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } }
// 락 파일을 내용까지 갖춘 채로 한 번에 만든다 (이미 있으면 EEXIST). 만든 뒤에 내용을 쓰면, 그 사이에 읽은 프로세스가 빈 파일을 죽은 락으로 보고 치워서 둘이 함께 들어간다
function createLock(f, content) {
  const tmp = `${f}.${process.pid}.${Math.random().toString(36).slice(2, 8)}.new`;
  fs.writeFileSync(tmp, content);
  try { fs.linkSync(tmp, f); } catch (e) {
    if (e.code === 'EEXIST') throw e;
    // 하드 링크를 못 만드는 파일 시스템(FAT · exFAT · 일부 네트워크 마운트): 배타적 생성으로 만든다 (이미 있으면 EEXIST).
    //   만들고 내용을 쓰는 사이에는 빈 파일로 보일 수 있다 → 빈 락은 "쓰는 중"으로 보고 기다린다 (withLock 의 죽은 락 판정)
    fs.writeFileSync(f, content, { flag: 'wx' });
  } finally { try { fs.unlinkSync(tmp); } catch { /* 없음 */ } }
}
// 같은 프로세스가 이미 잡은 락을 또 잡으면 기다리지 않고 그대로 실행한다 (자기 자신을 기다리면 시간 한도까지 멈춰 있게 된다).
// 기다려도 얻지 못하면: strict 면 예외(e.lockBusy) — PreToolUse 는 상태를 모르는 채로 통과시키지 않는다. 아니면 락 없이 진행한다 (이미 일어난 일의 기록을 잃지 않도록)
//   기다리는 시간은 부르는 쪽이 정한다 (setLockWait: hook 은 이벤트의 시간 제한 안에서 끝나야 한다)
const LOCK_STALE_MS = 60000;   // 살아 있는 프로세스의 락이라도 이보다 오래됐으면 치운다 (pid 가 다른 프로세스에 다시 쓰인 경우). 큰 저장소의 git 비교는 몇 초씩 걸릴 수 있다
let lockWaitMs = 12000;
const setLockWait = (ms) => { lockWaitMs = ms; };
const holding = new Set();
function withLock(root, fn, { strict = false } = {}) {
  const f = sp(root, 'lock');
  if (holding.has(f)) return fn();
  const me = `${process.pid}:${Date.now()}:${Math.random().toString(36).slice(2, 8)}`;   // 내 락임을 확인할 표식 (맨 앞은 pid)
  let held = false, busy = false;
  try { fs.mkdirSync(path.dirname(f), { recursive: true }); } catch { /* 아래에서 락 없이 진행 */ }
  const deadline = Date.now() + lockWaitMs;
  for (;;) {
    if (Date.now() >= deadline) { busy = true; break; }
    try { createLock(f, me); held = true; break; } catch (e) {
      if (e.code !== 'EEXIST') break;
      try {
        const seen = fs.readFileSync(f, 'utf8');
        if (Date.now() - fs.statSync(f).mtimeMs > LOCK_STALE_MS || (seen !== '' && !alive(parseInt(seen, 10)))) {
          // 죽은 락을 치운다. 여러 프로세스가 동시에 치우려 할 수 있다 → 이름을 바꿔 가져온 뒤, 방금 본 바로 그 락일 때만 버린다
          const grave = `${f}.${process.pid}.stale`;
          fs.renameSync(f, grave);
          if (fs.readFileSync(grave, 'utf8') !== seen) {   // 남의 새 락을 집었다 → 되돌린다 (그 사이 또 새 락이 생겼으면 그대로 둔다)
            try { fs.linkSync(grave, f); } catch (e2) { if (e2.code !== 'EEXIST') { try { fs.copyFileSync(grave, f, fs.constants.COPYFILE_EXCL); } catch { /* 새 락이 있다 */ } } }
          }
          try { fs.unlinkSync(grave); } catch { /* 무시 */ }
          continue;
        }
      } catch { continue; }
      sleep(12);
    }
  }
  if (busy) lockWaitMs = Math.min(lockWaitMs, 200);   // 한 번 끝까지 기다려 봤다 → 같은 이벤트 안에서 또 그만큼씩 기다리지 않는다 (hook 의 시간 제한)
  if (busy && strict) throw Object.assign(new Error('another harness process is still working on the state of this project'), { lockBusy: true });
  holding.add(f);
  try { return fn(); } finally {
    holding.delete(f);
    if (held) { try { if (fs.readFileSync(f, 'utf8') === me) fs.unlinkSync(f); } catch { /* 무시 */ } }   // 내 락일 때만 푼다 (너무 오래 걸려 빼앗겼다면 남의 락이다)
  }
}

// ───────── 경로·범위
// 심볼릭 링크를 풀고, 디스크에 저장된 실제 대소문자로 맞춰 비교한다 (없는 경로는 존재하는 부모까지만).
// macOS·Windows 는 대소문자를 구분하지 않는다: ".STEP-HARNESS/state.json" 은 ".step-harness/state.json" 과 같은 파일이다.
// (JS 구현인 fs.realpathSync 는 입력한 대소문자를 그대로 돌려준다 → native 를 쓴다)
const realpath = fs.realpathSync.native || fs.realpathSync;
function canon(p) {
  let cur = path.resolve(p);
  const rest = [];
  for (;;) {
    try { return path.join(realpath(cur), ...rest); } catch { /* 부모로 */ }
    const up = path.dirname(cur);
    if (up === cur) return path.resolve(p);
    rest.unshift(path.basename(cur));
    cur = up;
  }
}
function inside(root, dir, p) {
  const r = path.relative(canon(dir), canon(path.resolve(root, p)));
  return r === '' || (!r.startsWith('..') && !path.isAbsolute(r));
}
// 범위(scope)의 글로브 하나에 대한 판별기 { test(상대경로) } — 문법과 맞춤은 glob.cjs
const globMatcher = (glob) => GLOB.matcher(glob);
function inScope(root, globs, p) {
  const rel = path.relative(canon(root), canon(path.resolve(root, p))).split(path.sep).join('/');
  if (rel.startsWith('..') || path.isAbsolute(rel)) return false;
  return globs.some((g) => globMatcher(g).test(rel));
}
function strings(v, out = []) {
  if (typeof v === 'string') out.push(v);
  else if (v && typeof v === 'object') for (const x of Object.values(v)) strings(x, out);
  return out;
}
const PATH_KEYS = ['file_path', 'path', 'filePath', 'target_file', 'filename', 'file', 'notebook_path', 'absolute_path'];
function targetPaths(tool, input) {   // 파일 변경 도구가 건드리는 경로. 알 수 없으면 null
  if (tool === 'apply_patch') {
    const out = [];
    for (const s of strings(input)) {
      for (const m of s.matchAll(/^\*\*\* (?:Add|Update|Delete) File: (.+)$/gm)) out.push(m[1].trim());
      for (const m of s.matchAll(/^\*\*\* Move to: (.+)$/gm)) out.push(m[1].trim());
      for (const m of s.matchAll(/^\+\+\+ (?:b\/)?(\S+)/gm)) if (m[1] !== '/dev/null') out.push(m[1]);
    }
    return out.length ? out : null;
  }
  for (const k of PATH_KEYS) if (input && typeof input[k] === 'string' && input[k]) return [input[k]];
  return null;
}
// MCP 도구의 입력에서 그 도구가 건드리는 파일로 보이는 경로들. 무엇을 하는 도구인지는 모른다 → 이름이 경로가 분명한 키는 그대로, 그 밖의 뜻으로도 쓰이는 키는 값이 경로로 보일 때만
//   source 는 옮기는 도구일 때만 본다 (복사하는 도구는 읽기만 한다)
const isMcp = (tool) => tool === 'mcp_call_tool' || /^mcp__/.test(String(tool));
const MAYBE_PATH_KEYS = ['destination', 'dest', 'dst', 'target_path', 'new_path', 'newPath', 'output_path', 'outputPath', 'paths', 'files'];
const MOVED_KEYS = ['source', 'src', 'source_path', 'old_path', 'oldPath'];
function mcpTargets(root, tool, input) {
  const inp = input && input.arguments && typeof input.arguments === 'object' ? input.arguments : input || {};
  const name = String((tool === 'mcp_call_tool' && input && (input.tool_name || input.tool)) || tool).replace(/^.*__/, '');
  // 이름으로 보아 읽기만 하는 도구: 경로는 읽을 자리다 → 쓰기 범위와 상관없다 (이름과 달리 무언가를 바꿨다면 걸음이 끝날 때의 git 비교가 잡는다)
  if (/^(?:read|get|list|search|find|fetch|view|stat|directory_tree)|upload/i.test(name) && !/write|edit|replace|create|delete|remove|update|move|rename|save|patch/i.test(name)) return [];
  const looks = (v) => !/^[a-z][\w+.-]*:\/\//i.test(v) && (v.includes('/') || fs.existsSync(path.resolve(root, v)));
  const out = [];
  const add = (v, sure) => { for (const x of [].concat(v)) { const s = x && typeof x === 'object' ? x.path || x.file_path : x; if (typeof s === 'string' && s && (sure || looks(s))) out.push(s); } };
  for (const k of PATH_KEYS) if (typeof inp[k] === 'string') add(inp[k], true);
  for (const k of [...MAYBE_PATH_KEYS, ...(/(?:^|[^A-Za-z])(?:[Mm]ove|[Rr]ename)(?![a-z])/.test(name) ? MOVED_KEYS : [])]) if (inp[k] != null) add(inp[k], false);
  return out;
}
// ───────── 읽기만 하는 셸 명령인가 (계획 없이 해도 되는 것 · 하네스 파일을 읽기만 하는 것)
// 셸이 읽는 대로 낱말을 나눈다: 따옴표와 백슬래시를 벗긴 뒤의 낱말로 판단해야 한다 (`find . "-exec" …` 는 셸에게 -exec 다).
// 읽기 전용으로 볼 수 없는 문법이 하나라도 있으면 null: 따옴표 밖의 ; & < > ( ) { } · 작은따옴표 밖의 $ 와 ` · 줄바꿈 · 닫히지 않은 따옴표.
// 반환: 파이프로 나뉜 명령들 [[낱말, …], …]
function shellWords(cmd) {
  const cmds = [[]];
  let cur = '', has = false, q = null;
  const push = () => { if (has) cmds[cmds.length - 1].push(cur); cur = ''; has = false; };
  for (let i = 0; i < cmd.length; i++) {
    const c = cmd[i];
    if (c === '\n' || c === '\r') return null;
    if (q === "'") { if (c === "'") q = null; else cur += c; continue; }
    if (c === '\\') {
      if (i + 1 >= cmd.length) return null;
      if (q === '"' && !'"\\$`'.includes(cmd[i + 1])) { cur += c; continue; }   // 큰따옴표 안에서는 이 넷 앞에서만 지워진다
      if (cmd[i + 1] === '\n' || cmd[i + 1] === '\r') return null;   // 줄 이어쓰기: 셸은 이 둘을 지우고 앞뒤를 붙인다 (`-\<줄바꿈>delete` 는 -delete 다) → 낱말을 믿을 수 없다
      cur += cmd[++i]; has = true; continue;
    }
    if (c === '$' || c === '`') return null;
    if (q === '"') { if (c === '"') q = null; else cur += c; continue; }
    if (c === "'" || c === '"') { q = c; has = true; continue; }
    if (';&<>(){}'.includes(c)) return null;
    if (c === '|') { push(); if (!cmds[cmds.length - 1].length) return null; cmds.push([]); continue; }
    if (c === ' ' || c === '\t') { push(); continue; }
    if ('*?['.includes(c)) cmds[cmds.length - 1].glob = true;   // 따옴표 밖의 와일드카드: 셸이 파일 이름으로 바꿔 넣는다 (이름이 "-delete" 인 파일이면 옵션이 된다)
    cur += c; has = true;
  }
  if (q) return null;
  push();
  return cmds.every((w) => w.length) ? cmds : null;
}
// 목록에 없는 명령은 전부 "바꿀 수 있는 것"으로 본다 (모르는 것을 읽기 전용으로 치지 않는다).
// 옵션은 "그 글자들로 시작하는가"로 본다: 줄여 쓴 옵션(git 은 --outpu 도 --output 으로 받는다)을 놓치지 않도록.
const READ_PLAIN = new Set(['cat', 'head', 'tail', 'wc', 'ls', 'grep', 'jq', 'stat', 'pwd', 'which', 'cut', 'nl', 'diff', 'basename', 'dirname', 'realpath', 'echo']);
const GIT_READ = new Set(['status', 'log', 'diff', 'show', 'rev-parse', 'ls-files', 'blame', 'describe']);
const GIT_BRANCH_FLAGS = new Set(['-a', '-r', '-v', '-vv', '--list', '--show-current']);
function readOnlyCmd(w) {
  const args = w.slice(1);
  const any = (re) => args.some((x) => re.test(x));
  if (w.glob && !READ_PLAIN.has(w[0])) return false;   // 위험한 옵션이 있는 명령에는 와일드카드를 받지 않는다 (파일 이름이 그 옵션이 될 수 있다)
  switch (w[0]) {
    case 'sort': case 'uniq': return args.every((x) => /^-[a-np-zA-Z0-9]+$/.test(x));   // 입력을 걸러 내기만 (파일 인자나 -o 가 있으면 아니다)
    case 'sed': return args.length >= 2 && args[0] === '-n' && /^(?:\d+|\$)(?:,(?:\d+|\$))?p$/.test(args[1]) && args.slice(2).every((x) => !x.startsWith('-'));   // 줄 범위를 찍기만 (다른 식은 파일을 쓰거나 명령을 실행할 수 있다)
    case 'date': return !any(/^(-s|--set)/);
    case 'file': return !any(/^(-[A-Za-z]*C|--comp)/);                  // -C 는 파일을 만든다
    case 'rg': return !any(/^--(pre|hostname-bin)/);                    // 다른 명령을 실행한다
    case 'find': return !any(/^-(exec|ok|delete|fprint|fls)/);          // 명령을 실행하거나 파일을 지우고 쓴다
    case 'git':
      if (any(/^--ou/)) return false;                                    // --output: 결과를 파일에 쓴다
      if (GIT_READ.has(w[1])) return true;
      if (w[1] === 'branch') return w.slice(2).every((x) => GIT_BRANCH_FLAGS.has(x));   // 이름을 주면 브랜치를 만든다
      if (w[1] === 'remote') return w.length === 2 || (w.length === 3 && w[2] === '-v');
      return false;
    default: return READ_PLAIN.has(w[0]);
  }
}
function readOnlyShell(cmd) {
  if (typeof cmd !== 'string') return false;
  const cmds = shellWords(cmd);
  return !!cmds && cmds.every(readOnlyCmd);
}
// 흐름이 없을 때("질문에는 그냥 답한다") 이 호출은 계획 없이 해도 되는가. 읽기만 한다고 아는 도구만 그렇다.
// 그 밖의 도구(파일 수정 · 셸 · 스킬 · 서브에이전트 · MCP 도구 · 모르는 도구)는 무언가를 바꿀 수 있다고 보고 계획을 요구한다.
const FREE_TOOLS = new Set([...DEFAULT_PASSIVE, 'webfetch', 'web_search', 'mcp_list_servers', 'mcp_list_tools', 'mcp_read_resource', 'ask_user_question', 'exit_plan_mode']);
function needsPlan(root, tool, input) {
  if (tool === 'exec') return !readOnlyShell(input && input.command);
  if (FREE_TOOLS.has(tool)) return false;
  const c = config(root);
  return ![].concat(c.explore_tools || [], c.passive_tools || []).includes(tool);
}
// 작업 걸음에서 "무언가를 했다"로 셀 호출인가. 끝났다고 알리는 하네스 명령 · 읽기만 하는 셸 · 읽기 전용 도구는 세지 않는다
//   (이것들까지 세면, 아무것도 하지 않고 check 를 두 번 부르는 것만으로 걸음이 끝난다)
function countsAsWork(root, flow, a, tool, input) {
  if (isHarnessMcp(tool) || effectivePassive(flow, a).has(tool)) return false;
  if (tool === 'exec') { const c = input && input.command; return !harnessCmd(root, c) && !readOnlyShell(c); }
  return true;
}
// 하네스 자신의 파일(.step-harness/ 와 실행 상태 폴더, 흐름 진행 중에는 플러그인 폴더도)을 고치려는 호출인가
function touchesHarness(root, tool, input, active) {
  const dirs = [path.join(root, DIR), stateDir(root)].concat(active ? [PLUGIN_DIR] : []);
  if (FILE_MUTATORS.has(tool)) {
    const t = targetPaths(tool, input);
    if (t) return t.some((p) => dirs.some((d) => inside(root, d, p)));
    return strings(input).some((s) => s.length < 4096 && s.toLowerCase().includes(DIR));
  }
  if (tool === 'exec' || tool === 'write_to_process') {   // 문자열 검사는 대소문자를 가리지 않는다 (위와 같은 이유)
    const s = strings(input).join('\n');
    const low = s.toLowerCase();
    return (low.includes(DIR) || (active && low.includes(PLUGIN_DIR.toLowerCase()))) && !(tool === 'exec' && readOnlyShell(input && input.command));
  }
  return false;
}
// 모델이 부를 수 있는 하네스 CLI 인가. 허용 형태 (그 외 셸 문법은 전부 거부):
//   node <이 플러그인의 harness.cjs> next|check|status|plan [--wait N]
//   (어느 것이나 하위 명령 바로 뒤에 --root "<프로젝트>" 를 받는다. 이 프로젝트가 아니면 거부한다)
//   node <…harness.cjs> search ['검색어']
//   node <…harness.cjs> execute '<프로그램>'          (작은따옴표 안은 셸이 해석하지 않는다)
//   node <…harness.cjs> execute <<'EOF' … EOF          (따옴표 친 heredoc. 본문에 종료 줄이 또 있으면 거부)
// 낱말 사이는 공백·탭만 받는다. 줄바꿈을 받으면 셸에서는 다음 줄이 별개의 명령이 된다 (`… search\nmake` → make 실행).
let cliReal = null;
const SP = '[ \\t]+';
const CLI_PATH = String.raw`node${SP}(?:"([^"\`$;&|<>\\\n]*harness\.cjs)"|'([^'\`$;&|<>\n]*harness\.cjs)'|([^\s"'\`$;&|<>\\*?~(){}\[\]#!]*harness\.cjs))`;
const ROOT_OPT = String.raw`(?:${SP}--root${SP}"(?<root>[^"\`$\\\n]+)")?`;
const PAD = '[ \\t\\n]*';   // 명령 앞뒤: 공백·탭·빈 줄만
const RE_SIMPLE = new RegExp(String.raw`^${PAD}${CLI_PATH}${SP}(?<sub>next|check|status|plan)${ROOT_OPT}(?:${SP}--wait${SP}\d{1,3})?${PAD}$`);
const RE_SEARCH = new RegExp(String.raw`^${PAD}${CLI_PATH}${SP}(?<sub>search)${ROOT_OPT}(?:${SP}'[^'\n]*'|${SP}[\w.-]+)?${PAD}$`);
const RE_EXEC_ARG = new RegExp(String.raw`^${PAD}${CLI_PATH}${SP}(?<sub>execute)${ROOT_OPT}${SP}'(?<program>[^']*)'${PAD}$`);
// heredoc 종료 줄은 종료어만 있어야 한다 (뒤에 공백이 붙으면 셸은 그 줄에서 끝내지 않는다 → 본문에 섞여 들어간다)
const RE_EXEC_DOC = new RegExp(String.raw`^${PAD}${CLI_PATH}${SP}(?<sub>execute)${ROOT_OPT}[ \t]*<<[ \t]*'(?<eof>\w+)'[ \t]*\n(?<program>[\s\S]*)\n\k<eof>\n*$`);
function harnessCall(root, cmd) {   // { sub: 하위 명령, program: execute 로 낸 프로그램 본문(그 밖에는 '') } | null
  if (typeof cmd !== 'string') return null;
  let m = cmd.match(RE_SIMPLE) || cmd.match(RE_SEARCH) || cmd.match(RE_EXEC_ARG);
  if (!m) {
    m = cmd.match(RE_EXEC_DOC);
    if (m && m.groups.program.split('\n').some((l) => l === m.groups.eof)) m = null;   // 본문 중간의 종료 줄 = heredoc 뒤에 다른 명령이 붙는다
  }
  if (!m) return null;
  if (m.groups.root && (!path.isAbsolute(m.groups.root) || canon(m.groups.root) !== canon(root))) return null;   // 다른 프로젝트를 가리키는 명령
  const file = m[1] || m[2] || m[3];
  if (!path.isAbsolute(file)) return null;   // 상대 경로: hook 은 프로젝트 루트 기준으로, 셸은 그때의 작업 폴더 기준으로 푼다 → 다른 파일이 실행될 수 있다
  try {
    cliReal = cliReal || fs.realpathSync(HARNESS_CLI);
    if (fs.realpathSync(file) !== cliReal) return null;
  } catch { return null; }
  return { sub: m.groups.sub, program: m.groups.program || '' };
}
const harnessCmd = (root, cmd) => { const c = harnessCall(root, cmd); return c ? c.sub : null; };

// ───────── 하네스 명령(plan · execute)을 부른 세션
// 명령은 어느 세션이 불렀는지 모른다 → hook 이 그 호출을 통과시키기 직전에 남기고, 명령이 읽고 지운다 (그 명령으로 시작되는 계획 단계는 부른 세션의 것이 된다).
//   기록은 명령마다 따로 둔다 (하위 명령 + 프로그램 본문의 해시). 한 파일에 두면 hook 과 명령 사이 — 사람이 그 호출을 승인하는 동안일 수도 있다 — 에
//   다른 세션이 부른 명령의 기록이 그것을 덮어써서, 프로그램이 엉뚱한 세션의 것으로 받아들여진다.
//   한 시간이 지난 기록은 쓰지 않는다 (승인이 거절되어 명령이 돌지 않은 호출의 기록이 남는다 → 다음에 남길 때 치운다)
const CALLER_TTL_MS = 3600 * 1000;
const callerFile = (root, sub, program) => sp(root, 'callers', `${crypto.createHash('sha1').update(`${sub}\n${String(program || '').trim()}`).digest('hex').slice(0, 24)}.json`);
function noteCaller(root, sub, program, ev) {
  if (!ev || !ev.session_id) return;
  try {
    const f = callerFile(root, sub, program);
    writeJson(f, { sid: ev.session_id, pid: ev.prompt_id || null, sub, at: new Date().toISOString() });
    for (const n of fs.readdirSync(path.dirname(f))) {
      const p = path.join(path.dirname(f), n);
      try { if (Date.now() - fs.statSync(p).mtimeMs > CALLER_TTL_MS) fs.unlinkSync(p); } catch { /* 그 사이 없어짐 */ }
    }
  } catch { /* 남기지 못하면 부른 세션을 모르는 것으로 친다 */ }
}
function takeCaller(root, sub, program) {   // { sid, pid } | null (기록이 없다 = hook 없이 터미널에서 불렀다)
  const f = callerFile(root, sub, program);
  const c = readJson(f, null);
  try { fs.unlinkSync(f); } catch { /* 없음 */ }
  return c && typeof c === 'object' && c.sid && Date.now() - Date.parse(c.at) < CALLER_TTL_MS ? c : null;
}
// 이 플러그인의 MCP 서버 도구인가 (scripts/mcp.cjs — 서버 이름 step-harness / step_harness. Devin 의 도구 이름은 mcp__<서버>__<도구>.
// 플러그인이 띄운 서버에 접두사를 붙이는 클라이언트(mcp__plugin_<플러그인>_<서버>__<도구>)도 받는다)
const isHarnessMcp = (tool) => /^mcp__(?:plugin_[\w-]+?_)?step[-_]?harness__(plan|search|execute|check)$/.test(String(tool));
const SHELL_META = /[;&|<>`\n]|\$\(/;
function execAllowed(a, cmd) {
  if (!Array.isArray(a.exec_allow)) return true;
  if (typeof cmd !== 'string' || SHELL_META.test(cmd)) return false;
  return a.exec_allow.some((re) => new RegExp(`^(?:${re})`).test(cmd.trim()));   // 명령의 처음부터 맞아야 한다 ("rm -rf x #허용된 명령" 같은 꼬리로는 통과하지 못한다)
}
// 쓰기 범위·명령 범위 위반 여부. 위반이면 { why, detail }
function scopeViolation(root, a, tool, input) {
  if (FILE_MUTATORS.has(tool) && Array.isArray(a.write_scope)) {
    const t = targetPaths(tool, input);
    if (!t) return { why: 'scope-unknown', detail: `cannot determine which file ${tool} writes; writes are limited to ${a.write_scope.join(', ')}.` };
    const bad = t.find((p) => !inScope(root, a.write_scope, p));
    if (bad) return { why: 'write-scope', detail: `${bad} is outside the writable paths (${a.write_scope.join(', ')}).` };
  }
  if (isMcp(tool)) {
    if (a.no_mcp) return { why: 'not-next-action', detail: 'MCP tools are not allowed in this step.' };
    const bad = Array.isArray(a.write_scope) ? mcpTargets(root, tool, input).find((p) => !inScope(root, a.write_scope, p)) : null;
    if (bad) return { why: 'write-scope', detail: `${bad} is outside the writable paths (${a.write_scope.join(', ')}).` };
  }
  if (a.no_shell && ['exec', 'write_to_process', 'kill_shell'].includes(tool)) return { why: 'exec-scope', detail: 'shell commands that may change something are not allowed in this step.' };
  if (tool === 'exec' && !execAllowed(a, input && input.command)) {
    return { why: 'exec-scope', detail: `this command is not in the allowed list (${a.exec_allow.join(' | ')}); run one plain command without ; & | > $( ).` };
  }
  return null;
}

// 입력 이름을 아는 도구(Claude Code)는 바로 그 필드와 대조한다. 아무 필드나 보면, 서브에이전트의 종류는 틀리고 설명(description)에 그 이름만 적힌 호출이 통과한다.
//   서브에이전트의 종류를 생략하면 Claude Code 는 general-purpose 를 띄운다
const FIELD_OF = { Agent: { profile: 'subagent_type', task: 'prompt' }, Task: { profile: 'subagent_type', task: 'prompt' } };
const FIELD_DEFAULT = { subagent_type: 'general-purpose' };
// ───────── 파라미터 대조: 키가 있으면 그 값끼리, 없으면(실제 스키마의 키 이름이 다를 때) 아무 필드 값이라도 같으면 일치
function same(a, b) {
  if (typeof a === 'string' && typeof b === 'string') return a.trim() === b.trim();
  return JSON.stringify(a) === JSON.stringify(b);
}
function anyValue(obj, v) {
  if (same(obj, v)) return true;
  if (obj && typeof obj === 'object') return Object.values(obj).some((x) => anyValue(x, v));
  return false;
}
function paramsMismatch(expected, input, skip, rawTool) {
  const bad = [];
  const fields = FIELD_OF[rawTool] || {};
  for (const [k, v] of Object.entries(expected || {})) {
    if (skip && skip.includes(k)) continue;
    if (fields[k]) { const f = fields[k]; if (!same(input && input[f] != null ? input[f] : FIELD_DEFAULT[f], v)) bad.push(k); continue; }
    const has = input && Object.prototype.hasOwnProperty.call(input, k);
    if (!(has ? same(input[k], v) : anyValue(input, v))) bad.push(k);
  }
  return bad;
}

const fresh = (state, x) => !!x && x.seq === state.seq;   // 지금의 걸음에 대한 기록인가
const kind = (a) => (a.program ? 'program' : a.tool ? 'call' : a.work ? 'work' : 'judge');
function effectivePassive(flow, a) {
  const s = new Set(flow.passive || DEFAULT_PASSIVE);
  for (const t of a.deny || []) s.delete(t);
  return s;
}
function fingerprint(ev) {
  return crypto.createHash('sha1').update([ev.hook_event_name, ev.session_id, ev.prompt_id, ev.tool_name, JSON.stringify(ev.tool_input || null)].join('|')).digest('hex').slice(0, 16);
}
// hook 이 플러그인과 프로젝트 양쪽에 설치돼 있으면 같은 이벤트가 두 번 온다 (src 가 다른 두 벌).
// 그때만 "중복"으로 보고 직전 판정을 그대로 돌려준다. 같은 설치본이 같은 호출을 또 받은 것은 진짜 반복 호출이므로 새로 판정한다.
function isDup(state, ev, src) {
  const fp = fingerprint(ev);
  const prev = state.lastEvent;
  const dup = !!prev && prev.fp === fp && prev.seq === state.seq && prev.src !== src && Date.now() - prev.t < 1500;
  if (!dup) state.lastEvent = { fp, seq: state.seq, src, t: Date.now(), allowed: undefined };
  return dup;
}
const shq = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;

// ───────── 모델에게 보여줄 문구 (짧게, 매번 같은 형식, 할 일은 하나)
// 프로젝트를 함께 적는다: 명령은 그때의 작업 폴더에서 돈다. 그 폴더가 프로젝트 안의 다른 저장소(하위 모듈)면, 적지 않은 명령은 그 저장소를 프로젝트로 안다
const rootArg = (root) => (root && path.isAbsolute(root) && !/["`$\\\n!]/.test(root) ? ` --root "${root}"` : '');
const cli = (sub, root) => `node "${HARNESS_CLI}" ${sub}${rootArg(root)}`;
function handoffQuestion(flow, state) {
  const tpl = flow.handoff_question || '[{flow}] {reason}. 어떻게 할까요? "retry"(다시 시도) / "proceed"(통과로 처리하고 계속) / "stop"(중단) 중 하나로 답해 주세요.';
  return tpl.replace('{flow}', flow.flow).replace('{reason}', (state.handoff && state.handoff.reason) || '사람의 결정이 필요함');
}
// 도구 이름은 호스트마다 다르다 (Devin: exec · skill · run_subagent / Claude Code: Bash · Skill · Agent). 지시문에는 둘 다 적는다
const OTHER_NAMES = Object.entries(ALIASES).reduce((m, [alias, t]) => { (m[t] = m[t] || []).push(alias); return m; }, {});
const toolName = (t) => (OTHER_NAMES[t] ? `${t} (${OTHER_NAMES[t].join(' / ')} on some hosts)` : t);
const runCheck = (root) => ['NEXT_ACTION — run exactly this shell command, now (one command, nothing before or after it):', `  ${cli('check', root)}`];
// 계획 단계의 프롬프트: 자연어 지시 대신 "타입이 있는 API + 제출 형식" (Code Mode)
function renderProgram(flow, state, tag, why) {
  const P = require('./program.cjs');
  const a = flow.actions[state.action];
  const reg = registry(flow.root || process.cwd());
  const doneWhen = a.program.done_when || [];
  const has = (o) => Object.keys(o || {}).length > 0;
  const rej = state.rejected ? [`Your last program was REJECTED (${state.rejects}/${flow.max_visits}):`, ...state.rejected.map((e) => `  - ${e}`), 'Fix these and submit the whole program again.'] : [];
  const nd = state.notDone ? [`Your last program returned h.done(), but the required check "${state.notDone.gate}" FAILED (details: ${state.notDone.report}). The task is not finished — submit a new program that fixes it.`] : [];
  return [tag, ...(nd.length ? nd : why), ...rej,
    `TASK: ${a.program.task || '(see the user message)'}`,
    'PLAN FIRST — do not change anything yet. Write ONE program against this API. The harness checks it, then takes you through it one step at a time (each step arrives as a NEXT_ACTION; nothing else is allowed while it runs):',
    '```ts', P.declaration(reg, doneWhen), '```',
    'h.work(task, { scope }) = a piece of work you do yourself when its step comes. Split the task into a few steps and write each one as a full instruction. scope = the files that step may write' +
      (Array.isArray(reg.writable) ? '.' : ' (relative globs that start with a real directory or file name of this project, e.g. "lib/**").'),
    ...(has(reg.gates) ? ['h.check(gate) = the harness runs that registered check and returns r.pass · r.route · r.report (path of its output file). Use it to verify your work.'] : []),
    ...(has(reg.skills) || has(reg.agents) ? ['h.skill / h.agent = when the step comes you invoke that skill / start that subagent exactly once; it may write only inside scope. It cannot see this conversation: put everything it needs into its args/task.'] : []),
    'Grammar: exactly one `async (h) => { … }`. Only const · if/else · for (const i of h.retries(N)) · break/continue · return · await h.<method>(…) · === !== && || ! · template literals.',
    'Every path must end with `return h.done("…")` or `return h.handoff("…")`. No let/while/functions/imports/other calls, no ternary, no + or < >.',
    'Shape (adapt it; names and scopes must fit the API above):',
    '```ts', P.example(reg, doneWhen), '```',
    'NEXT_ACTION — submit it by running exactly this shell command, now (the program goes between the EOF lines; one command, nothing before or after it):',
    `  ${cli('execute', flow.root)} <<'EOF'`, '  <program>', '  EOF',
    ...(has(reg.gates) || has(reg.skills) || has(reg.agents) ? [`Optional, before that: ${cli('search', flow.root)} lists what is registered, with descriptions.`] : []),
    'Until a program is accepted, everything except read-only tools is blocked.',
  ].join('\n');
}
// 프로그램 API 에 노출할 등록부 (.step-harness/config.json): gates · skills · agents · writable
function registry(root) {
  const c = config(root);
  return { gates: c.gates || {}, skills: c.skills, agents: c.agents, writable: c.writable };
}
const gateCmd = (g) => (typeof g === 'string' ? g : (g && typeof g.cmd === 'string' ? g.cmd : '')).trim();
function renderNext(flow, state) {
  if (!flow || !state) return '';
  const head = `[step-harness] flow=${flow.flow}`;
  if (state.status === 'done') return `${head} DONE: ${String(flow.done || 'all checks passed').replace(/[\s.。]+$/, '')}. Tell the user this result in one or two sentences, then stop.`;
  if (state.status === 'handoff') {
    return [`${head} PAUSED — a human decision is required.`,
      'Do not modify anything and do not run commands. Reply to the user with exactly this message, then stop:',
      `  ${handoffQuestion(flow, state)}`].join('\n');
  }
  if (state.status !== 'running') return '';
  const a = flow.actions[state.action];
  const k = kind(a);
  const tag = a.step ? `${head} step ${a.step.n}: ${a.step.label}`
    : `${head} action=${a.id}` + (k === 'judge' ? '' : ` (attempt ${(state.visits || {})[a.id] || 1}/${flow.max_visits})`);
  const last = (state.history || []).slice(-1)[0];   // 왜 다시 하라는지 한 줄 (같은 지시가 반복돼 보이지 않게)
  const why = last && !last.pass ? [`The last verification FAILED (${last.action}${last.route ? `, route=${last.route}` : ''})${last.report ? `; details: ${last.report}` : ''}. So:`] : [];
  if (k === 'program') return renderProgram(flow, state, tag, why);
  if (k === 'judge' || (k === 'call' && fresh(state, state.receipt)) || (k === 'work' && state.workDone)) {
    return [tag, ...runCheck(flow.root), 'It prints the verdict and the next action. If it prints STILL RUNNING, run it again. Everything else is blocked.'].join('\n');
  }
  if (k === 'call') {
    if (fresh(state, state.inFlight) && state.inFlight.async) {
      return `${tag}\nThe NEXT_ACTION (${a.tool}) is running in the background. Do not do its work yourself and do not start it again. ` +
        'End your turn now; when it finishes, the harness records the result and gives you the next step.';
    }
    if (fresh(state, state.inFlight)) return `${tag}\nThe NEXT_ACTION (${a.tool}) is in progress. Wait for it to return. Do not do its work yourself.`;
    return [tag, ...why, 'NEXT_ACTION — call exactly this tool with exactly these values, exactly once, now:',
      `  tool: ${toolName(a.tool)}`, `  params: ${JSON.stringify(a.params || {})}`,
      'If your tool names these parameters differently, pass the same values under its own names.',
      'Everything else is blocked (read-only tools excepted). Do not edit files or run commands yourself. Do not judge the result yourself; the harness verifies it.'].join('\n');
  }
  // 프로그램의 작업 걸음은 도구 이름 대신 할 수 있는 일로 적는다 (도구 이름은 호스트마다 다르다)
  const can = a.allow || [];
  const lim = [a.step ? `You may edit files${can.includes('exec') ? ' and run shell commands' : ' (shell commands are not allowed in this step)'}; read-only tools are always allowed.`
    : `Allowed tools: ${can.join(', ') || '(none)'} (+ read-only tools).`];
  if (a.write_scope) lim.push(`Writable paths: ${a.write_scope.join(', ')}${a.step ? ' — changes anywhere else stop the run' : ''}.`);
  if (a.exec_allow) lim.push(`Allowed commands (regex): ${a.exec_allow.join(' | ')}.`);
  return [tag, ...why, 'WORK — do this yourself, now:', `  ${a.work}`, lim.join(' '),
    'When you are finished, run exactly this shell command (one command, nothing before or after it):', `  ${cli('check', flow.root)}`,
    'Do not judge the result yourself; the harness verifies it.'].join('\n');
}

module.exports = {
  DIR, PLUGIN_DIR, HARNESS_CLI, DEVIN_TOOLS, FILE_MUTATORS, NEVER_PASSIVE, DEFAULT_PASSIVE,
  normTool, isKnownTool, findRoot, sp, stateDir, gitDir, ensureShared, markStarted, clearMark, stateLost, EPHEMERAL, DEFAULT_CFG, readJson, readStrict, writeJson, append, log, load, saveState, config, subagentMode, learn, countsAsWork,
  sleep, alive, withLock, inside, inScope, globMatcher, targetPaths, touchesHarness, harnessCmd, scopeViolation,
  paramsMismatch, kind, effectivePassive, isDup, shq, cli, handoffQuestion, renderNext, isHarnessMcp, registry, gateCmd, readOnlyShell, needsPlan,
  fresh, isMcp, FREE_TOOLS, setLockWait, setAsideCorrupt, FOREIGN_HANDOFF,
  isLive, notePrompt, promptFor, hasPrompted, unplanned, harnessCall, noteCaller, takeCaller, FOREIGN_NOTE,
};
