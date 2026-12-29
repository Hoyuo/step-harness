'use strict';
// 프로그램 흐름의 실행기. 모델이 낸 프로그램(.step-harness/program.ts)에서 "다음 한 걸음"을 뽑아 엔진의 액션으로 만든다.
//   h.check  → judge 액션  (하네스가 등록된 명령을 직접 돌려 판정)
//   h.work   → work 액션   (프롬프트를 받은 그 세션이 범위 안에서 직접 작업)
//   h.skill  → call 액션   (그 세션이 그 스킬을 정확히 한 번 호출)
//   h.agent  → call 액션   (그 세션이 그 서브에이전트를 정확히 한 번 시작)
// 한 걸음이 끝나면 결과를 기록(state.trace)하고, 프로그램을 처음부터 되짚어 다음 걸음을 구한다 (program.cjs 의 next).
// 순서·분기·반복은 프로그램과 판정 결과가 정한다. 모델은 그때그때 주어진 한 걸음만 할 수 있다 (hook 이 나머지를 막는다).
const fs = require('fs');
const L = require('./lib.cjs');
const F = require('./flow.cjs');
const P = require('./program.cjs');
const scope = require('./scope.cjs');

const isProgramFlow = (flow) => !!(flow && flow.actions && flow.actions.program && flow.actions.program.program);
const FILE_TOOLS = ['edit', 'write', 'apply_patch', 'notebook_edit'];
const SHELL_TOOLS = ['exec', 'write_to_process', 'kill_shell'];
const CHANGES = new Set(['work', 'skill', 'agent']);   // 파일을 바꿀 수 있는 걸음 → 끝날 때 범위 밖 변경을 확인한다

const label = (step) => (step.op === 'work' ? 'work' : step.op === 'done-check' ? `check:${step.args[0]} (required to finish)` : `${step.op}:${step.args[0]}`);
// 그 세션이 직접 작업하는 걸음에서 쓸 수 있는 도구 (설정: work_shell · work_mcp · exec_allow)
const workLimits = (cfg) => ({ allow: [...FILE_TOOLS, ...(cfg.work_shell === false ? [] : SHELL_TOOLS)], allow_mcp: cfg.work_mcp !== false,
  ...(Array.isArray(cfg.exec_allow) ? { exec_allow: cfg.exec_allow } : {}) });
// 위임한 작업자(스킬 · 서브에이전트)에게 거는 제한: 직접 작업하는 걸음과 같은 설정을 따른다 (그러지 않으면 막아 둔 셸 명령을 위임으로 돌릴 수 있다)
const workerLimits = (cfg) => ({ ...(cfg.work_shell === false ? { no_shell: true } : {}), ...(cfg.work_mcp === false ? { no_mcp: true } : {}),
  ...(Array.isArray(cfg.exec_allow) ? { exec_allow: cfg.exec_allow } : {}) });
// 한 걸음 → 엔진의 액션 (hook 이 그대로 강제할 수 있는 모양)
function actionFor(root, step, id) {
  const cfg = L.config(root);
  const reg = L.registry(root);
  const [a0, a1, a2] = step.args;
  const base = { id, step: { op: step.op, key: step.key || null, n: step.n, name: step.op === 'work' ? null : a0, label: label(step) }, on: { pass: '@program', fail: '@program' } };
  if (step.op === 'check' || step.op === 'done-check') {
    const cmd = Object.prototype.hasOwnProperty.call(reg.gates, a0) ? L.gateCmd(reg.gates[a0]) : '';
    if (!cmd) throw new Error(`게이트 "${a0}" 가 ${L.DIR}/config.json 에 없음 (실행 중에 설정이 바뀜)`);   // 빈 명령은 exit 0 이다 → 통과로 치면 안 된다
    return { ...base, check: cmd };
  }
  if (step.op === 'work') return { ...base, work: a0, write_scope: a1, ...workLimits(cfg) };
  if (step.op === 'skill') return { ...base, tool: 'skill', params: a1 ? { skill: a0, args: a1 } : { skill: a0 }, write_scope: a2, ...workerLimits(cfg) };
  return { ...base, tool: 'run_subagent', params: { profile: a0, task: a1 }, write_scope: a2, ...workerLimits(cfg) };
}

// 마지막으로 파일이 바뀔 수 있었던 걸음 뒤에, 이 게이트가 통과한 기록이 있는가 (있으면 완료 조건으로 다시 돌리지 않는다)
function passedSinceLastChange(state, gate) {
  if ((state.doneChecked || []).includes(gate)) return true;
  const t = state.trace || [];
  let lastChange = -1;
  t.forEach((e, i) => { if (CHANGES.has(e.op)) lastChange = i; });
  // 사람이 proceed 로 통과시킨 기록(proceeded)은 치지 않는다: 그것은 그 걸음을 넘어가도 된다는 결정이지, 완료 조건의 게이트가 통과했다는 사실이 아니다
  return t.some((e, i) => i > lastChange && e.op === 'check' && e.name === gate && e.result && e.result.pass && !e.proceeded);
}
const planAgain = (flow, state, why) => F.handoff(flow, { ...state, action: 'program' }, why);   // 사람이 retry 하면 새 프로그램을 받는다

function enterStep(root, flow, state, step) {
  const stepN = (state.stepN || 0) + 1;
  const id = `step${stepN}`;
  let action;
  try { action = actionFor(root, step, id); } catch (e) { return planAgain(flow, state, e.message); }
  flow.actions[id] = action;
  L.writeJson(L.sp(root, 'flow.json'), flow);
  const next = { ...F.enter(flow, { ...state, action: 'program' }, id), stepN, scopeBase: null };
  // 이 걸음 전의 파일 상태를 남겨 둔다. 남겼다는 사실은 상태에 적어 둔다 → 걸음이 끝날 때 그 기록이 사라져 있으면 "검사 안 함"이 아니라 "확인할 수 없음"이다
  if (next.status === 'running' && next.action === id && CHANGES.has(step.op) && scope.begin(root, next.seq)) next.scopeBase = next.seq;
  return next;
}
// 스킬이 서브에이전트에서 돌지 않고 본문만 대화에 실리는 경우(Claude Code 의 보통 스킬): 스킬 도구는 본문을 싣자마자 돌아온다.
//   그때 걸음을 끝난 것으로 치면 스킬이 시킨 일은 시작도 하기 전이다 (바로 다음 게이트가 작업 전에 돈다).
//   → 이 걸음을 "방금 실린 스킬의 지시를 범위 안에서 수행하는 작업"으로 바꾼다. 끝은 작업 걸음과 같이 check 로 알린다.
//   스킬을 실은 것만으로는 "한 일"이 아니다: 다른 작업 걸음과 똑같이, 무언가를 바꿀 수 있는 호출이 한 번은 있어야 끝난다.
//   원래의 호출 액션은 call 에 남겨 둔다: (1) 본문이 대화에서 사라졌을 때(압축 · 새 세션) 같은 스킬을 같은 인자로 다시 싣는 것은 허용한다 (hook.cjs)
//                                        (2) 사람이 이 걸음을 retry 하면 스킬 호출부터 다시 한다 (answer)
function skillLoaded(root, flow, state) {
  const a = flow.actions[state.action];
  const args = a.params && a.params.args ? ` (arguments: ${a.params.args})` : '';
  flow.actions[a.id] = { id: a.id, step: a.step, on: a.on, write_scope: a.write_scope, ...workLimits(L.config(root)), call: a,
    work: `The skill "${a.step.name}" has been loaded into this conversation${args}. Carry out its instructions yourself, now. ` +
      '(If its text is no longer in your context, invoke the same skill again with the same arguments.)' };
  L.writeJson(L.sp(root, 'flow.json'), flow);
  return { ...state, inFlight: null, workDone: false, blocks: 0, idle: 0,
    receipt: { seq: state.seq, ok: true, tool: 'work', mutations: 0, skill: a.step.name, at: new Date().toISOString() } };
}
// 기록(state.trace)까지 진행한 프로그램의 다음 걸음으로 들어간다
function go(root, flow, state) {
  let nx;
  try {
    const { ast, errors } = P.compile(fs.readFileSync(L.sp(root, 'program.ts'), 'utf8'), L.registry(root));
    if (errors.length) throw new Error(errors.join('; '));   // 실행 중에 등록부나 프로그램 파일이 바뀐 경우
    nx = P.next(ast, state.trace || [], flow.max_steps + 1);   // 한도는 걸음에 들어갈 때(F.enter) 센다. 여기의 상한은 그 바로 다음 걸음까지만 구해 주는 뒷받침이다
  } catch (e) { return planAgain(flow, state, `프로그램을 이어서 실행할 수 없음: ${e.message}`); }
  if (nx.step) return enterStep(root, flow, state, nx.step);
  if (nx.end === 'handoff') return planAgain(flow, state, nx.message || '프로그램이 사람의 결정을 요청함');
  // h.done() 은 프로그램의 주장일 뿐이다 → 완료 조건으로 정해 둔 게이트는 하네스가 직접 돌려 확인한다
  const need = (flow.actions.program.program.done_when || []).filter((g) => !passedSinceLastChange(state, g));
  if (need.length) return enterStep(root, flow, state, { op: 'done-check', args: [need[0]], n: (state.trace || []).length + 1 });
  flow.done = nx.message || flow.done;
  L.writeJson(L.sp(root, 'flow.json'), flow);
  return F.enter(flow, { ...state, action: 'program' }, 'done');
}

// 검증을 통과한 프로그램을 처음부터 시작한다 (락을 잡은 상태에서 호출)
function begin(root, flow, state) {
  // 걸음 수 한도(max_steps)는 받아들인 프로그램마다 새로 센다 (완료 조건을 못 넘겨 다시 낸 프로그램이 앞 프로그램이 쓰고 남은 몇 걸음만 받는 일이 없도록)
  return go(root, flow, { ...state, trace: [], doneChecked: [], stepN: 0, steps: 0, planned: true, rejects: 0, rejected: null, notDone: null });
}

// 지금의 걸음이 끝났다 → 결과를 기록하고 다음 걸음으로. 반환: { state, outcome? } (outcome = 기록에 남길 판정이 엔진의 것과 다를 때)
function advance(root, flow, state, outcome, report, opts = {}) {
  const a = flow.actions[state.action];
  const st = a.step;
  if (st.op === 'done-check') {
    if (outcome.pass) return { state: go(root, flow, { ...state, doneChecked: [...(state.doneChecked || []), st.name] }) };
    // 완료를 선언했지만 게이트가 실패 → 새 프로그램을 내게 한다 (시도 횟수 +1, 한도를 넘으면 사람에게)
    const next = F.enter(flow, { ...state, trace: [], doneChecked: [] }, 'program');
    if (next.status === 'running') next.notDone = { gate: st.name, report: report || '' };
    else if (next.status === 'handoff') next.handoff.reason = `프로그램은 완료를 선언했지만 게이트 "${st.name}" 가 통과하지 못함 (${flow.max_visits}회 시도)${report ? ` — ${report}` : ''}`;
    return { state: next };
  }
  let result;
  if (st.op === 'check') {
    result = { pass: !!outcome.pass, route: outcome.route || null, report: report || '', exit: typeof outcome.exit === 'number' ? outcome.exit : (outcome.pass ? 0 : 1) };
  } else {
    if (!opts.skipScope) {   // 범위 밖의 파일이 바뀌었으면(셸 명령 등 hook 이 경로를 볼 수 없는 방법으로) 여기서 멈추고 사람에게 넘긴다
      // 이 걸음 도중에 설정 파일을 읽을 수 없게 됐고(hook 이 그렇게 적어 둔다) 사람이 고쳤다면, 그 수정은 하네스가 시킨 일이다 → 범위 밖 변경으로 치지 않는다
      const fixed = state.cfgBroken === state.seq ? [`${L.DIR}/config.json`] : [];
      const v = scope.end(root, state.seq, a.write_scope || [], state.scopeBase === state.seq, fixed);
      const where = (a.write_scope || []).join(', ');
      if (v && v.unknown) {
        return { state: F.handoff(flow, state, `${st.label} 단계 뒤에 git 으로 변경을 확인할 수 없음 — 범위(${where}) 밖을 바꿨는지 알 수 없어 멈춤 (이 폴더에서 "git status" 가 되는지 확인할 것. 이 검사 없이 쓰려면 config.json 에 "scope_check": false)`), outcome: { pass: false, route: 'scope-unknown' } };
      }
      if (v && v.outside.length) {
        const list = v.outside.slice(0, 5).join(', ') + (v.outside.length > 5 ? ` 외 ${v.outside.length - 5}개` : '');
        return { state: F.handoff(flow, state, `${st.label} 단계에서 허용 범위(${where}) 밖의 파일이 바뀜: ${list}`), outcome: { pass: false, route: 'out-of-scope' } };
      }
    }
    result = { ok: !!outcome.pass };
  }
  const trace = [...(state.trace || []), { key: st.key, op: st.op, name: st.name, result, ...(opts.proceeded ? { proceeded: true } : {}) }];
  return { state: go(root, flow, { ...state, trace, doneChecked: [] }) };
}

// handoff 에 대한 사람의 답 (retry / proceed / stop)
function answer(root, flow, state, kind) {
  if (!isProgramFlow(flow) || kind === 'stop') return F.answer(flow, state, kind);
  const from = state.handoff.from;
  const base = { ...state, handoff: null, visits: {}, steps: 0, action: from };
  const a = flow.actions[from];
  if (!a || !a.step) {   // 계획 단계에서, 또는 프로그램 스스로 넘긴 경우: retry = 새 프로그램을 받는다 / proceed = 사람이 끝난 것으로 인정한다
    return kind === 'proceed' ? F.enter(flow, base, 'done') : F.enter(flow, { ...base, trace: [], doneChecked: [] }, 'program');
  }
  if (kind === 'retry') {   // 그 걸음을 다시 (지금의 파일 상태를 새 기준으로 삼는다)
    if (a.call) {   // 작업으로 바뀌어 있던 스킬 걸음: 다시 할 때는 스킬 호출부터 (그 본문이 지금의 대화에 남아 있다는 보장이 없다)
      flow.actions[from] = a.call;
      L.writeJson(L.sp(root, 'flow.json'), flow);
    }
    const next = { ...F.enter(flow, base, from), scopeBase: null };
    if (next.status === 'running' && CHANGES.has(a.step.op) && scope.begin(root, next.seq)) next.scopeBase = next.seq;
    return next;
  }
  return advance(root, flow, base, { pass: true }, null, { skipScope: true, proceeded: true }).state;   // proceed: 그 걸음을 통과한 것으로 치고 계속
}

module.exports = { isProgramFlow, begin, advance, answer, skillLoaded };
