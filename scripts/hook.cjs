#!/usr/bin/env node
'use strict';
// 단일 hook 엔트리. hook_event_name 으로 분기한다.
//   PreToolUse       — NEXT_ACTION(도구+params 정확 일치)·읽기 전용 도구·하네스 CLI 만 통과. 나머지 차단
//                      흐름이 없을 때: 읽기는 자유, 무언가를 바꾸려는 호출은 막고 계획(프로그램) 단계를 시작한다 (config.plan = "always")
//   PostToolUse      — receipt 를 hook 이 기록(모델의 자가 보고 없음)하고, 갈 수 있는 데까지 자동 진행
//   PostToolUseFailure — (Claude Code) 실패한 도구 호출. 위임 호출이면 실패한 receipt 로 기록한다
//   SubagentStop     — (Claude Code) 백그라운드로 뜬 위임 작업자가 끝났다 → 그때 그 걸음의 receipt 를 기록한다
//   UserPromptSubmit — 라우터(자연어 → flow, LLM 없음) · 매 턴 NEXT_ACTION 주입 · handoff 답 처리
//   Stop             — 흐름이 끝나기 전에는 종료 불가. 판정이 끝나길 잠깐 기다렸다가 직접 다음 단계로 넘김
//   SessionStart     — 세션 재개 시 NEXT_ACTION 재주입
// 다른 dispatcher 에서 쓰려면: require('./hook.cjs').handle(eventPayload, process.env) → { code, o, err }
const fs = require('fs');
const path = require('path');
const L = require('./lib.cjs');
const F = require('./flow.cjs');
const J = require('./judge.cjs');
const S = require('./steps.cjs');

const { fresh } = L;
const { FOREIGN_NOTE } = L;
const live = (flow, state) => !!(flow && state && (state.status === 'running' || state.status === 'handoff'));
const isForeign = (state, ev) => !!(state.mainSession && ev.session_id && ev.session_id !== state.mainSession);

// ───────── 출력
function ctxOut(C, text) {   // 한 이벤트에서 두 번 부르면 이어 붙인다
  if (!text) return;
  const prev = C.R.o.hookSpecificOutput && C.R.o.hookSpecificOutput.additionalContext;
  C.R.o.hookSpecificOutput = { ...(C.R.o.hookSpecificOutput || {}), hookEventName: C.ev.hook_event_name, additionalContext: prev ? `${prev}\n${text}` : text };
}
function blockTool(C, reason) { Object.assign(C.R.o, { decision: 'block', reason }); C.R.err = reason; C.R.code = 2; }
function blockStop(C, reason) { Object.assign(C.R.o, { decision: 'block', reason }); }
function endTurn(C, reason) {   // 턴을 코드로 끝낸다 (Devin: stop / Claude 형식: continue=false)
  if (C.devin) C.R.o.stop = reason; else Object.assign(C.R.o, { continue: false, stopReason: reason });
}
// handoff 가 생겼으면 사람에게 알리고 턴을 끝낸다 (exit 0 경로에서 한 번만)
function announce(C) {
  if (C.R.code !== 0) return;
  L.withLock(C.root, () => {
    const { flow, state } = L.load(C.root);
    if (!flow || !state || state.status !== 'handoff' || !state.handoff) return;
    if (isForeign(state, C.ev)) return;   // 서브에이전트의 이벤트로는 턴을 끝내지 않는다
    const sameTurn = !C.ev.prompt_id || C.ev.prompt_id === state.handoff.promptId;
    if (!sameTurn) return;                // 다음 턴부터는 사람이 주도한다
    if (!state.handoff.announced) { state.handoff.announced = true; L.saveState(C.root, state); }
    endTurn(C, L.handoffQuestion(flow, state));
  });
}

// ───────── PreToolUse
// 모델은 한 응답에서 도구 호출 여러 개를 나란히 낼 수 있다. 그것들은 첫 차단의 안내를 보기 전에 정해진 것이다 → 잇따라 막힌 호출은 한 번으로 센다
//   (hook 은 어느 호출들이 한 응답의 것인지 모른다. 안내를 읽고 다시 부르는 데에는 이보다 오래 걸린다)
const BURST_MS = /^\d+$/.test(process.env.STEP_HARNESS_BURST_MS || '') ? Number(process.env.STEP_HARNESS_BURST_MS) : 1000;
// 계획 먼저: 무언가를 바꾸려는 호출에서 이 세션의 계획 단계를 시작하고, 그 호출은 막는다. 과제(TASK)는 이 세션의 마지막 프롬프트다.
//   락을 잡은 채로 부른다 (handle). 그래도 상태는 여기서 다시 읽는다: 락을 얻지 못한 채 도는 다른 프로세스(CLI)가 그 사이에 흐름을 시작했다면 그것을 덮어쓰지 않는다
function planFirst(C, base) {
  const { ev, root, tool } = C;
  let res = null, cur = null;
  L.withLock(root, () => {
    cur = L.load(root);
    if (live(cur.flow, cur.state) && !(L.unplanned(cur.flow, cur.state) && isForeign(cur.state, ev))) return;
    if (live(cur.flow, cur.state)) L.log(root, { ev: 'fold', why: 'other-session-change', from: cur.state.mainSession || null });
    res = F.startProgram(root, { task: L.promptFor(root, ev.session_id).prompt, session: ev.session_id, promptId: ev.prompt_id, lazy: true });
    if (!res.error) { res.state.blockAt = Date.now(); L.saveState(root, res.state); }   // 같은 응답에서 나란히 낸 나머지 호출은 따로 세지 않는다 (BURST_MS)
  });
  if (!res) {   // 방금 시작된 흐름이 있다 → 그 흐름의 규칙대로
    L.log(root, { ...base, decision: 'block', why: 'locked' });
    return blockTool(C, `[step-harness] BLOCKED ${tool}: ` + (isForeign(cur.state, ev) ? FOREIGN_NOTE : `a flow has just started; only its NEXT_ACTION is allowed right now.\n${L.renderNext(cur.flow, cur.state)}`));
  }
  L.log(root, { ...base, decision: 'block', why: 'plan-first', started: !res.error });
  if (res.error) return blockTool(C, `[step-harness] BLOCKED ${tool}: this project requires a plan before any change, but the plan step could not start: ${res.error}`);
  return blockTool(C, `[step-harness] BLOCKED ${tool}: in this project nothing may be changed before a plan is accepted.\n${L.renderNext(res.flow, res.state)}`);
}

const CLI_FORM = 'the harness command must be written exactly as shown — one command, nothing before or after it (no cd, no pipe, no second line), and a heredoc must end with a line that is only EOF.';
function preToolUse(C) {
  const { ev, root, tool, input } = C;
  const { flow, state } = L.load(root);
  const active = live(flow, state);
  const cliCall = tool === 'exec' ? L.harnessCall(root, input.command) : null;   // 허용 형태의 하네스 CLI 호출 { sub, program }
  const cliSub = cliCall ? cliCall.sub : null;
  const base = { ev: 'PreToolUse', sid: ev.session_id, pid: ev.prompt_id, tool, action: state ? state.action : null };
  const readOnly = tool === 'exec' && !cliSub && L.readOnlyShell(input.command);   // 읽기만 하는 셸 명령: 흐름이 진행 중이어도 읽기 도구처럼 다룬다 ("읽기는 자유")
  const deny = (why, msg) => { L.log(root, { ...base, decision: 'block', why }); blockTool(C, msg); };
  const allow = (why) => { if (active) L.log(root, { ...base, decision: 'allow', why }); };

  // 하네스 명령을 쓰긴 했는데 허용 형태가 아닌 경우(앞에 cd, 뒤에 다른 명령 …): 차단은 같고, 무엇이 틀렸는지를 알려준다
  const nearMiss = !cliSub && tool === 'exec' && /harness\.cjs["']?[ \t]+(next|check|status|plan|search|execute)\b/.test(String(input.command || ''));
  // 하네스 파일을 고치려는 호출. 흐름이 진행 중이면 아래에서, 다른 막힌 호출과 똑같이 횟수를 세며 막는다 (세지 않으면 같은 호출을 끝없이 반복할 수 있다)
  const guarded = !cliSub && L.touchesHarness(root, tool, input, active);
  const guardMsg = nearMiss ? CLI_FORM : `harness files (${L.DIR}/ and the plugin) are read-only for you. To read a report, use the read tool or a plain cat / head / tail / grep.`;
  if (guarded && !active) return deny('protected', `[step-harness] BLOCKED ${tool}: ${guardMsg}`);
  const sub = cliSub || (L.isHarnessMcp(tool) ? String(tool).replace(/^.*__/, '') : null);   // 하네스 명령 (셸의 CLI 또는 MCP 도구)
  // 하네스 명령(plan · execute)은 계획 단계를 스스로 시작한다. 명령은 어느 세션이 불렀는지 모른다 → 통과시키기 직전에 여기서 남겨 둔다 (그 계획 단계는 부른 세션의 것이 된다).
  //   그 명령만 읽을 수 있게 명령의 내용(하위 명령 + 프로그램 본문)으로 구분해 남기고, 명령이 한 번 읽고 지운다 (lib.cjs noteCaller · harness.cjs caller)
  const noteCaller = () => {
    if (sub !== 'plan' && sub !== 'execute') return;
    const code = cliCall ? cliCall.program : input.code != null ? input.code : (input.arguments && input.arguments.code);   // MCP 도구는 프로그램을 code 로 받는다
    L.noteCaller(root, sub, sub === 'execute' ? String(code || '') : '', ev);
  };
  if (!active) {
    // 흐름이 없을 때는 읽고 답하는 것만 자유다. 무언가를 바꾸려는 첫 호출에서 계획 단계를 시작한다
    if (sub) return noteCaller();
    if (L.config(root).plan !== 'always' || !L.needsPlan(root, tool, input)) return;
    return planFirst(C, base);
  }

  let dirty = false;
  const dup = L.isDup(state, ev, C.src); dirty = true;
  if (!state.mainSession && cliSub && ev.session_id) state.mainSession = ev.session_id;
  const foreign = isForeign(state, ev);
  if (!foreign && ev.prompt_id) state.lastPromptId = ev.prompt_id;   // handoff 가 "어느 턴에서 났는지" 판단하는 기준
  const save = () => { if (dirty) L.saveState(root, state); };
  const pass = (why) => { if (!dup) state.lastEvent.allowed = true; save(); allow(why); };
  if (dup && state.lastEvent.allowed === true) return pass('duplicate-hook');   // 다른 설치본이 방금 통과시킨 바로 그 호출

  // 다른 세션은 진행 중인 흐름을 읽을 수만 있다 → 하네스 명령도 상태를 바꾸지 않고 지시를 싣지 않는 것(status · search)만 통과시킨다.
  //   (전부 통과시키면 "읽기 전용"이라고 안내받은 세션이 execute 로 남의 흐름에 프로그램을 넣거나 check 로 걸음을 넘길 수 있다. 그 세션은 그 작업을 할 수도 없다)
  // 예외 — 다른 세션이 시작만 해 둔 계획 단계(받아들여진 프로그램이 없다): 이 세션을 막지 않는다. 이 세션에게는 흐름이 없는 것과 같다.
  //   plan · execute 는 통과시키고(명령이 그 단계를 접고 이 세션의 것으로 새로 시작한다 — harness.cjs), 그 단계의 지시를 보여주거나 진행시키는 next · check 는 막는다
  //   서브에이전트의 호출이 다른 session_id 로 오는 호스트(subagent_hooks: "foreign")에서는 "다른 세션"이 메인이 조사를 맡긴 서브에이전트일 수 있다.
  //   그것이 메인의 계획 단계를 가져가면 안 된다 → 그런 호스트에서는 프롬프트를 보낸 적이 있는 세션(= 사람이 쓰는 세션)만 다른 세션으로 친다
  const others = foreign && L.unplanned(flow, state) && (L.subagentMode(root) !== 'foreign' || L.hasPrompted(root, ev.session_id));
  if (sub && foreign && state.status === 'running' && sub !== 'status' && sub !== 'search' && !(others && (sub === 'plan' || sub === 'execute'))) {
    save();
    return deny('locked', `[step-harness] BLOCKED ${tool}: only the session that owns the running flow may use this harness command. ${FOREIGN_NOTE}`);
  }
  if (sub) noteCaller();
  if (cliSub) return pass('harness-cli');
  if (L.isHarnessMcp(tool)) return pass('harness-mcp');   // search · execute · check — 상태에 맞지 않는 호출은 CLI 가 거절한다
  const passiveBase = new Set(flow.passive || L.DEFAULT_PASSIVE);

  // 사람의 결정을 기다리는 흐름도 진행 중인 흐름이다: 그것을 시작하지 않은 세션은 답하거나(retry · proceed · stop) 이어받을(harness continue) 때까지 읽기만 할 수 있다.
  //   서브에이전트의 호출이 다른 session_id 로 오는 호스트에서는 프롬프트를 보낸 적이 있는 세션만 다른 세션으로 친다 (아래 others 와 같은 이유)
  if (state.status === 'handoff' && foreign && (L.subagentMode(root) !== 'foreign' || L.hasPrompted(root, ev.session_id))) {
    save();
    if (!guarded && (passiveBase.has(tool) || readOnly || !L.needsPlan(root, tool, input))) return allow('handoff-foreign');
    return deny('locked', `[step-harness] BLOCKED ${tool}: ${L.FOREIGN_HANDOFF}`);
  }
  if (state.status === 'handoff') {   // 사람 차례. handoff 가 난 그 턴에는 읽기 외 금지 (넘기는 척하고 계속 고치는 것 방지)
    const sameTurn = !ev.prompt_id || ev.prompt_id === state.handoff.promptId;
    save();
    if (sameTurn && !passiveBase.has(tool) && !readOnly && tool !== 'ask_user_question') {
      endTurn(C, L.handoffQuestion(flow, state));
      return deny('handoff', `[step-harness] BLOCKED ${tool}: the flow is paused for a human decision.\n${L.renderNext(flow, state)}`);
    }
    if (guarded) return deny('protected', `[step-harness] BLOCKED ${tool}: ${guardMsg}`);
    return allow('handoff');
  }

  const a = flow.actions[state.action];
  const k = L.kind(a);
  let inFlight = fresh(state, state.inFlight);
  if (inFlight && (Date.now() - Date.parse(state.inFlight.since)) / 1000 > flow.inflight_ttl_sec) { state.inFlight = null; inFlight = false; }
  const mode = L.subagentMode(root);
  if (foreign && inFlight && mode === 'same' && !(L.readJson(L.sp(root, 'caps.json'), {}) || {}).foreign_seen) {
    L.learn(root, { foreign_seen: new Date().toISOString() });   // 관측만 기록 (doctor 가 알려준다)
  }

  const block = (why, detail, worker, redo) => {
    if (!dup) {
      const burst = Date.now() - (state.blockAt || 0) < BURST_MS;
      state.lastEvent.allowed = false;
      if (!burst) { state.blockAt = Date.now(); state.blocks = (state.blocks || 0) + 1; state.blocksAll = (state.blocksAll || 0) + 1; }
    }
    // 막힌 호출만 반복 → 토큰을 태우지 말고 사람에게. 연달아 막힌 횟수(blocks: 범위 안의 호출이 통과하면 다시 센다)가 한도를 넘거나,
    //   통과하는 호출을 사이에 끼워 가며 계속 막히는 경우를 위해 그 걸음에서 막힌 횟수의 합(blocksAll)이 한도의 4배를 넘으면 넘긴다
    const allMax = flow.max_blocks * 4;
    const over = state.blocks > flow.max_blocks ? `허용되지 않은 호출을 ${flow.max_blocks}회 넘게 반복함` : state.blocksAll > allMax ? `허용되지 않은 호출이 이 걸음에서 모두 ${allMax}회를 넘음` : null;
    if (over) {
      const next = F.handoff(flow, { ...state, lastPromptId: ev.prompt_id || state.lastPromptId }, `${over} (액션 ${state.action})`);
      L.saveState(root, next);
      endTurn(C, L.handoffQuestion(flow, next));
      return deny('block-limit', `[step-harness] BLOCKED ${tool}: too many blocked calls.\n${L.renderNext(flow, next)}`);
    }
    save();
    return deny(why, `[step-harness] BLOCKED ${tool}: ${detail}` + (worker ? ' Stay inside the allowed scope and continue your own task.'
      : `${redo ? '' : ' Do not retry it and do not work around it.'}\n${L.renderNext(flow, state)}`));
  };
  const passive = L.effectivePassive(flow, a);
  const isWorker = foreign && inFlight && !state.inFlight.agentId;   // 작업자가 누구인지 알면(agent_id — 메인과 같은 세션으로 온다) 다른 세션은 작업자가 아니다
  if (guarded) {
    if (!foreign || isWorker) return block('protected', guardMsg, isWorker, nearMiss);
    save();   // 다른 세션의 막힌 호출은 이 흐름의 횟수에 넣지 않는다
    return deny('protected', `[step-harness] BLOCKED ${tool}: ${guardMsg}`);
  }
  const scoped = (why, worker) => {   // 범위(write_scope / exec_allow / 셸 · MCP 허용 여부) 안에서만 허용
    if (worker && (readOnly || passive.has(tool))) return pass(why);   // 읽기는 제한과 상관없이 자유다
    const v = L.scopeViolation(root, a, tool, input);
    if (v) return block(v.why, v.detail, worker);
    state.blocks = 0;   // 막힌 호출만 연달아 반복하는 것을 센다 → 일이 진행되면 다시 센다
    return pass(why);
  };

  if (foreign) {   // 메인이 아닌 세션 = 위임된 작업자(서브에이전트) 또는 같은 폴더의 다른 세션
    if (isWorker) return scoped('worker', true);
    if (passiveBase.has(tool) || readOnly) return pass('foreign-passive');
    if (others) {
      // 받아들여진 프로그램이 없는 계획 단계는 다른 세션을 막지 않는다: 계획이 필요 없는 호출은 흐름이 없을 때처럼 지나가고,
      //   무언가를 바꾸려는 호출은 (흐름이 없을 때와 똑같이) 이 세션의 계획 단계를 시작한다 — 앞의 것은 접힌다
      if (L.config(root).plan !== 'always' || !L.needsPlan(root, tool, input)) return pass('foreign-free');
      save();
      return planFirst(C, base);
    }
    save();   // 다른 세션의 막힌 호출은 이 흐름의 차단 횟수에 넣지 않는다 (남의 세션 때문에 이 흐름이 사람에게 넘어가지 않도록)
    return deny('locked', `[step-harness] BLOCKED ${tool}: ${FOREIGN_NOTE}`);
  }

  if (k === 'call') {
    if (tool === a.tool && !inFlight && !fresh(state, state.receipt)) {
      const bad = L.paramsMismatch(a.params, input, a.rewrite, ev.tool_name);
      if (bad.length) return block('params', `params differ from the NEXT_ACTION (${bad.join(', ')}). Copy the params exactly.`);
      Object.assign(state, { inFlight: { seq: state.seq, since: new Date().toISOString(), tool }, blocks: 0, idle: 0 });
      if (a.rewrite) {   // 이 키들은 모델이 뭐라고 넘겼든 flow 의 값으로 덮어쓴다
        C.R.o.hookSpecificOutput = { hookEventName: 'PreToolUse', updatedInput: Object.fromEntries(a.rewrite.map((key) => [key, a.params[key]])) };
      }
      return pass('next-action');
    }
    // NEXT_ACTION 실행 중. 작업자가 누구인지 알면(백그라운드로 뜬 위임 — 그 작업자의 agent_id) 그 작업자의 호출만 범위 안에서 통과시키고,
    //   메인과 다른 서브에이전트의 호출은 아래의 보통 규칙(읽기만 허용)을 따른다.
    //   모르면: 서브에이전트 호출이 메인과 같은 session_id 로 보이는 환경에서만 구분 없이 통과시킨다
    if (inFlight && state.inFlight.agentId) { if (ev.agent_id && String(ev.agent_id) === state.inFlight.agentId) return scoped('worker', true); }
    else if (inFlight && mode === 'same') return scoped('worker-same-session', true);
  } else if (k === 'work' && !state.workDone && (a.allow || []).includes(tool) && !readOnly) {
    state.idle = 0;
    return scoped('work', false);
  } else if (k === 'work' && !state.workDone && a.call && tool === a.call.tool && !L.paramsMismatch(a.call.params, input, a.call.rewrite, ev.tool_name).length) {
    // 작업으로 바뀐 스킬 걸음(steps.cjs skillLoaded): 같은 스킬을 같은 인자로 다시 싣는 것은 허용한다 (본문이 대화에서 사라졌을 수 있다). "한 일"로 세지는 않는다
    return pass('skill-reload');
  } else if (k === 'work' && !state.workDone && a.allow_mcp && L.isMcp(tool) && !passive.has(tool)) {
    // 작업 걸음의 MCP 도구: 무엇을 하는지는 알 수 없다. 입력에 파일 경로가 보이면 쓰기 범위를 지킨다 (lib.cjs scopeViolation)
    state.idle = 0;
    return scoped('work-mcp', false);
  }

  // 읽기 도구 · 읽기만 하는 셸(그 액션이 셸을 명시적으로 금지하지 않았다면) · 계획 단계에서는 조사용으로 허용해 둔 도구(explore_tools)
  const explore = k === 'program' && [].concat(L.config(root).explore_tools || []).includes(tool);
  if (passive.has(tool) || (readOnly && !(a.deny || []).includes('exec')) || explore) {
    if (!dup) state.idle = (state.idle || 0) + 1;
    if (state.idle > flow.max_idle_calls) return block('idle-limit', `too many read-only calls (${flow.max_idle_calls}) without doing the NEXT_ACTION.`);
    return pass('passive');
  }
  if (tool === 'ask_user_question') return pass('ask-user');
  if (nearMiss) return block('cli-form', CLI_FORM, false, true);
  const why = (a.deny || []).includes(tool) ? 'deny' : 'not-next-action';
  return block(why, k === 'work' && !state.workDone ? 'this tool is not allowed for the current WORK.' : 'only the NEXT_ACTION is allowed right now.');
}

// ───────── PostToolUse: receipt 는 모델이 아니라 hook 이 쓴다
//   failed = 실패한 호출로 온 이벤트 (Claude Code 의 PostToolUseFailure: tool_response 없이 error 가 온다)
//   quiet  = 설정 파일을 읽을 수 없는 동안: 결과는 기록하되(잃으면 같은 위임을 또 시키게 된다) 설정이 필요한 일(진행 · 스킬 걸음 바꾸기)은 하지 않는다
function postToolUse(C, failed, quiet) {
  const { ev, root, tool, input } = C;
  let got = false, tell = false;
  L.withLock(root, () => {
    const { flow, state } = L.load(root);
    if (!flow || !state || state.status !== 'running' || isForeign(state, ev)) return;
    const a = flow.actions[state.action];
    const k = L.kind(a);
    const r = ev.tool_response || {};
    const ok = !failed && r.success !== false && !r.error;
    const error = (failed ? ev.error : r.error) || null;
    // 위임 호출의 결과는 메인이 부른 그 호출의 것만 친다 (서브에이전트 안에서 같은 도구를 부른 것은 agent_id 가 붙어 온다)
    if (k === 'call' && tool === a.tool && !ev.agent_id && fresh(state, state.inFlight) && !fresh(state, state.receipt) && !L.paramsMismatch(a.params, input, a.rewrite, ev.tool_name).length) {
      const worker = r.agentId || r.agent_id;
      const launched = ok && worker && (r.isAsync === true || r.status === 'async_launched');
      // 백그라운드로 뜬 위임: 도구는 작업자를 띄우자마자 돌아온다. 아직 아무 일도 하지 않았다 → 끝난 것으로 치지 않고, 그 작업자가 끝났다는 이벤트(SubagentStop)를 기다린다.
      //   다만 그 이벤트가 이 이벤트보다 먼저 처리됐다면(subagentStop 이 적어 둔다) 이미 끝난 것이다 → 아래의 보통 기록으로 간다
      if (launched && !(state.inFlight.ended || []).includes(String(worker))) {
        state.inFlight = { ...state.inFlight, agentId: String(worker), async: true, sid: ev.session_id || null };
        L.saveState(root, state);
        L.log(root, { ev: 'PostToolUse', tool, action: a.id, background: String(worker) });
        tell = true;
        return;
      }
      // 서브에이전트에서 돌지 않는 스킬인가: 설정(skill_inline: true | false)으로 정했으면 그대로, 아니면 응답의 모양으로 판단한다.
      //   Claude Code 의 스킬 도구는 본문을 싣고 { success, commandName } 만 돌려준다. 서브에이전트에서 돈 스킬에는 status("forked")가 붙는다.
      //   (환경변수가 아니라 응답으로 판단한다: 다른 호스트의 hook 에 그 호스트의 환경변수가 없을 수 있다)
      const inline = quiet ? false : L.config(root).skill_inline;
      if (quiet && a.step && a.step.op === 'skill' && !launched && typeof r.commandName === 'string' && !r.status) return;   // 설정을 고친 뒤 이 걸음이 다시 지시된다
      if (ok && !launched && a.step && a.step.op === 'skill' && (inline === true || (inline !== false && typeof r.commandName === 'string' && !r.status))) {
        // 본문이 대화에 실렸을 뿐이다 → 그 지시를 범위 안에서 수행하는 작업 걸음으로 바꾼다 (steps.cjs)
        L.saveState(root, { ...S.skillLoaded(root, flow, state), lastPromptId: ev.prompt_id || state.lastPromptId });
        L.append(root, 'receipts.jsonl', { flow: flow.flow, run: state.run, action: a.id, tool, ok, loaded: true, sid: ev.session_id, pid: ev.prompt_id, input });
        L.log(root, { ev: 'PostToolUse', tool, action: a.id, skill: 'loaded → work' });
        tell = true;
        return;
      }
      Object.assign(state, { receipt: { seq: state.seq, ok, tool, at: new Date().toISOString() }, inFlight: null, lastPromptId: ev.prompt_id || state.lastPromptId });
      L.saveState(root, state);
      L.append(root, 'receipts.jsonl', { flow: flow.flow, run: state.run, action: a.id, attempt: (state.visits || {})[a.id], tool, ok,
        sid: ev.session_id, pid: ev.prompt_id, input, error, output_tail: String(r.output || '').slice(-400) });
      L.log(root, { ev: ev.hook_event_name, tool, action: a.id, receipt: ok });
      got = true;
    } else if (k === 'work' && !state.workDone && ok && ((a.allow || []).includes(tool) || (a.allow_mcp && L.isMcp(tool))) && L.countsAsWork(root, flow, a, tool, input)) {
      const rc = fresh(state, state.receipt) ? state.receipt : { seq: state.seq, ok: true, tool: 'work', mutations: 0, at: new Date().toISOString() };
      rc.mutations += 1;
      state.receipt = rc;
      L.saveState(root, state);
    }
  });
  if (quiet || (!got && !tell)) return;
  if (got) J.settle(root, { trigger: 'post', waitMs: L.config(root).wait.post * 1000 });
  const { flow, state } = L.load(root);
  ctxOut(C, L.renderNext(flow, state));
}
// 백그라운드로 뜬 위임 작업자가 끝났다 (Claude Code: SubagentStop 에 그 작업자의 agent_id 가 온다) → 이제 그 걸음의 결과를 기록한다.
//   다음 걸음은 메인에게 오는 다음 이벤트(작업 완료 알림 프롬프트 · 다음 도구 호출 · Stop)에서 알려진다.
function subagentStop(C, quiet) {
  const { ev, root } = C;
  let got = false;
  L.withLock(root, () => {
    const { flow, state } = L.load(root);
    if (!flow || !state || state.status !== 'running') return;
    const f = state.inFlight;
    if (!fresh(state, f) || !ev.agent_id || fresh(state, state.receipt)) return;
    if (!f.async) {
      // 위임 도구의 결과 이벤트보다 먼저 온 종료: 누가 끝났는지 적어 둔다. 그 결과 이벤트가 "백그라운드로 떴다"고 알려 오면 이미 끝난 것으로 친다 (postToolUse)
      state.inFlight = { ...f, ended: [...(f.ended || []), String(ev.agent_id)].slice(-8) };
      L.saveState(root, state);
      return;
    }
    if (String(ev.agent_id) !== f.agentId) return;
    const a = flow.actions[state.action];
    Object.assign(state, { receipt: { seq: state.seq, ok: true, tool: f.tool, background: f.agentId, at: new Date().toISOString() }, inFlight: null });
    L.saveState(root, state);
    L.append(root, 'receipts.jsonl', { flow: flow.flow, run: state.run, action: a.id, attempt: (state.visits || {})[a.id], tool: f.tool, ok: true, background: f.agentId, sid: ev.session_id, pid: ev.prompt_id });
    L.log(root, { ev: 'SubagentStop', tool: f.tool, action: a.id, receipt: true });
    got = true;
  });
  if (!got || quiet) return;
  J.settle(root, { trigger: 'post', waitMs: L.config(root).wait.post * 1000 });
  // 이 이벤트의 출력은 메인에게 가지 않는다. 여기서 흐름이 끝났다면 메인은 아직 그 결과를 모른다 → 다음 프롬프트에서 한 번 알린다 (userPromptSubmit)
  L.withLock(root, () => { const s = L.load(root).state; if (s && s.status === 'done') L.saveState(root, { ...s, unreported: true }); });
}

// ───────── UserPromptSubmit
const ANSWERS = [[/^(retry|재시도|다시|다시\s*해|다시\s*시도)$/i, 'retry'], [/^(proceed|진행|진행해|통과|넘어가)$/i, 'proceed'], [/^(stop|중단|그만|취소)$/i, 'stop']];
const HUMAN_CMD = /^\/?(?:harness|하네스)\s+(stop|reset|중단|status|상태|continue|이어서)\s*$/i;
const promptOf = (ev) => String(ev.prompt || ev.user_prompt || '').trim();   // 호스트에 따라 필드 이름이 다르다
// 사람이 채팅에 "harness stop" 이라고 썼다 → 진행 중인 흐름을 끝낸다. 설정을 읽지 않는다 (설정 파일이 깨져 있어도 흐름은 버릴 수 있어야 한다)
function userStop(root) {
  let was = false;
  L.withLock(root, () => {
    const aside = L.setAsideCorrupt(root);   // 상태 파일을 읽을 수 없으면 옆으로 치운다 (그 파일 때문에 버리는 명령까지 실패하면 풀 방법이 없다)
    const { state } = L.load(root);
    if (L.isLive(state)) L.saveState(root, { ...state, status: 'stopped' });
    else if (!aside) return;
    if (aside) L.clearMark(root);
    was = true;
  });
  if (was) { J.killJudge(root); L.log(root, { ev: 'user-stop' }); }
  return was;
}
function userPromptSubmit(C) {
  const { ev, root } = C;
  const prompt = promptOf(ev);
  const word = prompt.replace(/^["'\s]+|["'\s.!~]+$/g, '');
  // 사람용 명령: "harness stop" 은 상태 파일을 읽기 전에 듣는다 (읽을 수 없는 상태도 버릴 수 있어야 한다)
  const cmd = prompt.match(HUMAN_CMD);
  if (cmd && /stop|reset|중단/i.test(cmd[1])) {
    userStop(root);
    return ctxOut(C, '[step-harness] The user stopped the flow. Harness restrictions are lifted. Acknowledge in one sentence.');
  }
  let { flow, state } = L.load(root);
  let active = live(flow, state);
  const wait = L.config(root).wait.prompt * 1000;
  const inject = () => { ({ flow, state } = L.load(root)); ctxOut(C, L.renderNext(flow, state)); };

  if (cmd) {   // "harness status" / "harness continue"
    if (/status|상태/i.test(cmd[1])) return ctxOut(C, active ? L.renderNext(flow, state) : '[step-harness] No flow is active. Tell the user so.');
    if (!active) return ctxOut(C, '[step-harness] No flow is active. Tell the user so.');   // "harness continue" — 아래에서 이 세션이 그 흐름을 이어받는다
  }
  const takeover = !!cmd && /continue|이어서/i.test(cmd[1]);
  // 다른 세션이 계획 단계를 시작만 해 뒀다 (받아들여진 프로그램이 없다 = 바뀐 것도, 이어 갈 것도 없다) → 그 세션이 멈출 때와 똑같이 접고, 이 프롬프트는 흐름이 없을 때처럼 다룬다.
  //   접지 않으면, 멈춤 이벤트 없이 끝난 세션(터미널을 닫음 · Ctrl-C · 강제 종료)이 남긴 계획 단계 때문에 그 뒤의 모든 세션이 사람이 명령을 칠 때까지 읽기 전용이 된다.
  //   그 세션이 죽었는지 계획을 쓰는 중인지는 여기서 알 수 없다. 살아 있었다면: 그 세션이 내는 프로그램은 그 세션의 새 계획 단계로 받아들여진다
  //   (그때 다른 세션의 프로그램이 이미 받아들여져 돌고 있지 않다면 — harness.cjs execute). 즉 프로그램을 먼저 낸 세션이 그 흐름의 주인이 된다
  // 같은 세션의 새 프롬프트도 마찬가지다: 사용자가 계획 단계에서 턴을 끊으면(Esc) 멈춤 이벤트가 오지 않는다 → 접지 않으면 새 요청에 앞의 과제로 계획을 내라는 지시가 붙는다
  if (active && !cmd && L.unplanned(flow, state) && !/^<task-notification>/.test(prompt)) {
    let did = false;
    L.withLock(root, () => { const c = L.load(root); if (L.unplanned(c.flow, c.state)) { L.saveState(root, { ...c.state, status: 'stopped' }); did = true; } });
    if (did) L.log(root, { ev: 'fold', why: isForeign(state, ev) ? 'other-session-prompt' : 'new-prompt', from: state.mainSession || null });
    ({ flow, state } = L.load(root));
    active = live(flow, state);
  }
  if (active && state.status === 'handoff') {
    const hit = ANSWERS.find(([re]) => re.test(word));
    if (!hit && isForeign(state, ev)) {
      if (!takeover) {   // 답이 아니다 → 이 세션은 읽기만 할 수 있다 (preToolUse). 이 프롬프트는 이 세션이 나중에 시작할 계획 단계의 과제다
        if (/^<task-notification>/.test(prompt)) return;
        try { L.notePrompt(root, ev, prompt); } catch { /* 기록 실패로 막지 않는다 */ }
        return ctxOut(C, `[step-harness] flow=${flow.flow} (${state.handoff.reason}): ${L.FOREIGN_HANDOFF} If the user's message needs no changes, answer it.`);
      }
      L.withLock(root, () => { const s = L.load(root).state; if (s && s.status === 'handoff') L.saveState(root, { ...s, mainSession: ev.session_id }); });
      L.log(root, { ev: 'takeover', from: state.mainSession });
      return ctxOut(C, `[step-harness] This session has taken over flow=${flow.flow}, which is paused: ${state.handoff.reason}. Tell the user they can reply "retry", "proceed" or "stop".`);
    }
    if (!hit && /^<task-notification>/.test(prompt)) {
      // 백그라운드 작업이 끝났다는 알림도 이 이벤트로 온다. 그것은 사람의 답이 아니다 → 이 턴도 "넘긴 그 턴"으로 친다 (읽기 외 금지가 이어진다)
      L.withLock(root, () => {
        const s = L.load(root).state;
        if (s && s.status === 'handoff' && s.handoff) L.saveState(root, { ...s, handoff: { ...s.handoff, promptId: ev.prompt_id || s.handoff.promptId }, lastPromptId: ev.prompt_id || s.lastPromptId });
      });
      return inject();
    }
    if (!hit) {
      return ctxOut(C, `[step-harness] flow=${flow.flow} is paused: ${state.handoff.reason}. The user is in control now — follow the user's message. ` +
        'If the user has not been told yet, also tell them they can reply "retry", "proceed" or "stop" to resume the flow.');
    }
    L.withLock(root, () => {
      J.killJudge(root);   // 넘어오기 전에 돌던 판정이 남아 있으면 정리한다 (그 걸음을 다시 하거나 넘어가면 같은 게이트가 또 돌아, 두 판정이 같은 출력 파일에 쓰게 된다)
      const cur = L.load(root);
      const next = S.answer(root, cur.flow, cur.state, hit[1]);
      L.saveState(root, { ...next, mainSession: ev.session_id || next.mainSession, lastPromptId: ev.prompt_id || null });
    });
    L.log(root, { ev: 'handoff-answer', answer: hit[1] });
    if (hit[1] === 'stop') return ctxOut(C, '[step-harness] The user stopped the flow. Harness restrictions are lifted. Acknowledge in one sentence.');
    J.settle(root, { trigger: 'prompt', waitMs: wait });
    return inject();
  }
  if (active) {
    // NEXT_ACTION 실행 중에 다른 session_id 로 온 프롬프트는 서브에이전트의 것일 수 있다 → 끼어들지 않는다.
    // 그 외에 다른 세션에서 온 프롬프트는 사람이 새 세션으로 돌아온 것 → 그 세션을 메인으로 삼는다.
    //   (작업자가 누구인지 아는 경우 — 백그라운드로 뜬 위임 — 는 예외다: 그 작업자는 메인과 같은 session_id 로 온다. 다른 세션의 프롬프트는 사람이다)
    //   사람이 "harness continue" 라고 쓴 것은 서브에이전트의 과제 문장일 수 없다 → 실행 구간 중이어도 듣는다 (앞 세션이 죽어 남은 실행 구간은 아래에서 닫히고, 그 호출부터 다시 한다)
    if (isForeign(state, ev) && fresh(state, state.inFlight) && !state.inFlight.async && !takeover) return;
    // 다른 세션의 프롬프트로는 그 세션을 메인으로 삼지 않는다: 무관한 프롬프트가 남의(또는 오래전에 버려진) 흐름에 끌려 들어가고, 원래 세션은 밀려난다.
    //   알리기만 하고, 사람이 "harness continue" 라고 하면 그때 이어받는다
    if (isForeign(state, ev) && !takeover) {
      if (L.unplanned(flow, state)) return;   // (백그라운드 작업 알림으로 온 턴) 프로그램이 없는 계획 단계는 이 세션을 막지 않는다 → 알릴 것이 없다
      // 이 세션이 나중에(그 흐름이 끝난 뒤) 계획 단계를 시작하게 되면 이 프롬프트가 그 과제다
      if (prompt && !/^<task-notification>/.test(prompt)) { try { L.notePrompt(root, ev, prompt); } catch { /* 기록 실패로 막지 않는다 */ } }
      return ctxOut(C, `[step-harness] flow=${flow.flow}: ${FOREIGN_NOTE} If the user's message needs no changes, answer it.`);
    }
    L.withLock(root, () => {
      const s = L.load(root).state;   // 메인의 새 턴 = 이전 턴의 도구 호출은 끝났다 → PostToolUse 없이 남은 실행 구간을 닫는다
      if (s.status !== 'running') return;
      const turn = { mainSession: ev.session_id || s.mainSession, lastPromptId: ev.prompt_id || s.lastPromptId };
      const bg = fresh(s, s.inFlight) && s.inFlight.async ? s.inFlight : null;   // 백그라운드로 뜬 위임은 턴이 바뀌어도 계속 돈다 → 끝났다는 이벤트가 올 때까지 닫지 않는다
      if (bg && isForeign(s, ev)) {
        // 다른 세션이 이어받았다. 그 작업자는 앞의 세션에서 돌고 있었다 → 끝났는지 여기서는 알 수 없다. 추측해서 다시 시키거나 끝난 것으로 치지 않고 사람에게 묻는다
        L.saveState(root, { ...F.handoff(flow, { ...s, ...turn }, `백그라운드로 띄운 ${bg.tool} 작업이 다른 세션에서 돌고 있었고, 끝났는지 확인할 수 없음`), mainSession: turn.mainSession });
        return;
      }
      if (bg && /^<task-notification>/.test(prompt) && prompt.includes(bg.agentId)) {
        // 그 작업자가 끝났다는 알림이 왔는데 끝났다는 이벤트(SubagentStop)는 받지 못했다 → 알림을 근거로 이 걸음의 결과를 기록한다
        const failed = /<status>\s*(?:failed|error|killed|cancell?ed|stopped)/i.test(prompt);
        L.saveState(root, { ...s, ...turn, inFlight: null, receipt: { seq: s.seq, ok: !failed, tool: bg.tool, background: bg.agentId, via: 'notification', at: new Date().toISOString() } });
        L.log(root, { ev: 'UserPromptSubmit', tool: bg.tool, action: s.action, receipt: !failed, via: 'task-notification' });
        return;
      }
      // 백그라운드 작업 완료 알림은 사람의 새 턴이 아니다 (도구 호출 사이에 끼어 오기도 한다) → 그것으로는 실행 구간을 닫지 않는다
      const note = /^<task-notification>/.test(prompt) && fresh(s, s.inFlight) ? s.inFlight : null;
      L.saveState(root, { ...s, ...turn, inFlight: bg || note });
    });
    J.settle(root, { trigger: 'prompt', waitMs: wait });
    return inject();
  }

  // 메인이 보지 못한 사이(백그라운드 위임이 끝나면서) 흐름이 끝났다 → 그 결과를 이번 프롬프트에서 한 번 알린다
  if (state && state.status === 'done' && state.unreported) {
    L.withLock(root, () => { const s = L.load(root).state; if (s && s.unreported) L.saveState(root, { ...s, unreported: false }); });
    ctxOut(C, L.renderNext(flow, state));
  }
  // 계획 단계를 나중에(무언가를 바꾸려 할 때) 시작하게 되면 이 프롬프트가 그 과제(TASK)다.
  //   백그라운드 작업이 끝났다는 알림도 이 이벤트로 온다 (Claude Code: "<task-notification>…") — 그것은 사람의 과제가 아니므로 남기지 않는다
  if (prompt && !/^<task-notification>/.test(prompt)) { try { L.notePrompt(root, ev, prompt); } catch { /* 기록 실패로 막지 않는다 */ } }

  // 라우터: 자연어 → flow (정규식 규칙. 판단은 코드가 한다)
  // 프로젝트 규칙이 먼저: 프로젝트 규칙에 맞는 게 있으면 플러그인 기본 규칙은 보지 않는다
  let hits = [];
  for (const f of [L.sp(root, 'router.json'), path.join(L.PLUGIN_DIR, 'router.json')]) {
    const rj = L.readJson(f, null);
    for (const r of (rj && Array.isArray(rj.routes) ? rj.routes : [])) {
      let m = null;
      try { m = prompt.match(new RegExp(r.when, 'i')); } catch { /* 잘못된 정규식은 건너뜀 */ }
      if (m) hits.push({ r, m });
    }
    if (hits.length) break;
  }
  if (!hits.length) {
    // 규칙에 걸리지 않은 보통의 프롬프트: 읽고 답하는 것은 자유, 무언가를 바꾸려면 먼저 계획을 내야 한다는 것만 알린다 (흐름은 아직 시작하지 않는다)
    if (L.config(root).plan === 'always') {
      ctxOut(C, '[step-harness] This project is plan-first. You may read files and answer questions freely. To change anything (edit files, run commands that change something, ' +
        `use skills or subagents) you must first submit a plan: run exactly \`${L.cli('plan', root)}\` — it prints the plan API and how to submit. Direct changes are blocked until a plan is accepted.`);
    }
    return;
  }
  if (hits.length > 1) {
    L.log(root, { ev: 'route', ambiguous: hits.map((h) => h.r.name || h.r.flow) });
    return ctxOut(C, `[step-harness] The request matches more than one flow (${hits.map((h) => h.r.name || h.r.flow).join(' / ')}). ` +
      'Do nothing else: ask the user which one they mean, then stop.');
  }
  const { r, m } = hits[0];
  const untrusted = [];
  const args = {};
  for (const [key, v] of Object.entries(r.args || {})) {
    if (/\$\d/.test(String(v))) untrusted.push(key);   // 프롬프트에서 뽑은 값 → 셸로 갈 때 따옴표 처리 대상
    args[key] = String(v).replace(/\$(\d)/g, (_, i) => m[Number(i)] || '');
  }
  const res = r.program
    ? F.startProgram(root, { task: String(r.program.task || prompt).replace(/\$(\d)/g, (_, i) => m[Number(i)] || ''), doneWhen: r.program.done_when, session: ev.session_id, promptId: ev.prompt_id })
    : F.start(root, F.resolveFlowPath(root, r.flow), args, { session: ev.session_id, promptId: ev.prompt_id, untrusted });
  L.log(root, { ev: 'route', flow: r.program ? 'program' : r.flow, args, ok: !res.error });
  if (res.error) return ctxOut(C, `[step-harness] Could not start the flow: ${res.error}\nTell the user this error and stop.`);
  // 하네스를 쓰지 않던 프로젝트에서 플러그인의 기본 규칙으로 시작한 경우: "프로그램: …" 은 그 프로젝트를 켜는 것이고(README), 그 밖의 것(설치 확인 smoke)은 이번 흐름만이다
  try {
    const eph = path.join(root, L.DIR, L.EPHEMERAL);
    if (r.program) fs.rmSync(eph, { force: true });
    else if (C.newProject) fs.writeFileSync(eph, 'created by an install check (harness smoke); this project is not opted in\n');
  } catch { /* 표식을 남기지 못해도 흐름은 진행한다 */ }
  J.settle(root, { trigger: 'prompt', waitMs: wait });
  ({ flow, state } = L.load(root));
  ctxOut(C, `[step-harness] RESOLVED_ACTION: flow=${flow.flow} args=${JSON.stringify(args)}\n${L.renderNext(flow, state)}`);
}

// ───────── Stop
function stop(C) {
  const { ev, root } = C;
  let { flow, state } = L.load(root);
  if (!live(flow, state) || isForeign(state, ev)) return;
  const tellHuman = () => {   // handoff: 아직 알리지 않았다면 한 번만 막고 사람에게 전하게 한다
    let first = false;
    L.withLock(root, () => {
      const s = L.load(root).state;
      if (s.status === 'handoff' && !s.handoff.announced) { s.handoff.announced = true; if (!s.handoff.promptId) s.handoff.promptId = ev.prompt_id || null; L.saveState(root, s); first = true; state = s; }
    });
    if (first) blockStop(C, L.renderNext(flow, state));
  };
  if (state.status === 'handoff') return tellHuman();
  // 계획 단계에서(받아들여진 프로그램이 아직 없는데) 멈추려 한다 = 바뀐 것이 없다 → 막지 않고, 시작만 해 둔 계획 단계는 접는다.
  //   (사용자가 규칙으로 명시해서 시작한 흐름은 접지 않는다: 프로그램을 낼 때까지 멈출 수 없다)
  if (state.lazy && !state.planned && L.kind(flow.actions[state.action]) === 'program') {
    L.withLock(root, () => { const s = L.load(root).state; if (s.status === 'running' && s.lazy && !s.planned) L.saveState(root, { ...s, status: 'stopped' }); });
    L.log(root, { ev: 'Stop', decision: 'allow', why: 'plan-not-submitted' });
    return;
  }

  // 백그라운드 위임을 기다리는 중에 그것을 띄운 세션이 멈추려 한다. 그 작업자가 아직 도는지는 이 이벤트가 알려준다 (Claude Code: background_tasks).
  //   목록에 없는데 끝났다는 이벤트(SubagentStop)도 받지 못했다면 — 작업자가 죽었거나 그 이벤트를 놓쳤다 — 더 기다리지 않는다:
  //   실패한 호출로 기록해서 프로그램이 정한 길(r.ok === false)로 가게 한다. (이것이 없으면 그 걸음은 실행 구간의 시간 한도까지 "백그라운드에서 도는 중"으로 남는다)
  const bg = fresh(state, state.inFlight) && state.inFlight.async ? state.inFlight : null;
  if (bg && Array.isArray(ev.background_tasks) && (!bg.sid || !ev.session_id || bg.sid === ev.session_id)
    && !ev.background_tasks.some((t) => t && String(t.id) === bg.agentId && !/^(?:completed|done|finished|failed|error|killed|cancell?ed|stopped)$/i.test(String(t.status || '')))) {
    const until = Date.now() + 3000;   // 끝났다는 이벤트가 지금 막 처리되는 중일 수 있다 → 잠깐 기다려 본다
    while (Date.now() < until) { const s = L.load(root).state; if (!s || !fresh(s, s.inFlight)) break; L.sleep(100); }
    L.withLock(root, () => {
      const s = L.load(root).state;
      if (!s || s.status !== 'running' || !fresh(s, s.inFlight) || !s.inFlight.async || fresh(s, s.receipt)) return;
      L.saveState(root, { ...s, inFlight: null, receipt: { seq: s.seq, ok: false, tool: bg.tool, background: bg.agentId, lost: true, at: new Date().toISOString() } });
      L.log(root, { ev: 'Stop', tool: bg.tool, action: s.action, receipt: false, why: 'background-worker-gone' });
    });
    ({ flow, state } = L.load(root));
    if (!live(flow, state)) return;
  }
  const cfg = L.config(root);
  let midFlight = false;
  L.withLock(root, () => {
    const s = L.load(root).state;
    if (s.status !== 'running') return;
    if (fresh(s, s.inFlight)) {
      // NEXT_ACTION 실행 구간 중의 Stop. 서브에이전트의 종료일 수도, PostToolUse 없이 끝난(취소 등) 메인의 종료일 수도 있다.
      //   기본: 건드리지 않는다 (종료 허용). 메인이었다면 다음 프롬프트에서 실행 구간을 닫고 NEXT_ACTION 을 다시 준다.
      //   PostToolUse 가 원래 안 오는 환경이면 config.assume_done_on_stop 으로 "호출됨"으로 친다 (성공 여부는 어차피 check 가 판정).
      if (!cfg.assume_done_on_stop || s.inFlight.async) { midFlight = true; return; }   // 백그라운드 위임은 끝났다는 이벤트가 따로 온다 → 멈춤으로 추정하지 않는다
      if (!fresh(s, s.receipt)) s.receipt = { seq: s.seq, ok: true, tool: s.inFlight.tool, assumed: true, at: new Date().toISOString() };
      s.inFlight = null;
    }
    if (ev.prompt_id) s.lastPromptId = ev.prompt_id;
    L.saveState(root, s);
  });
  if (midFlight) { L.log(root, { ev: 'Stop', decision: 'allow', why: 'in-flight' }); return; }
  const settled = J.settle(root, { trigger: 'stop', waitMs: cfg.wait.stop * 1000 });   // 판정이 곧 끝나면 기다렸다가 직접 다음 단계로
  ({ flow, state } = L.load(root));
  if (settled === 'pending' && state.status === 'running') {   // 판정이 아직 도는 중 — 횟수는 세지 않는다 (판정에는 자체 시간 제한이 있다)
    L.log(root, { ev: 'Stop', decision: 'block', why: 'verifying' });
    return blockStop(C, `[step-harness] You cannot stop yet: the verification is still running.\n${L.renderNext(flow, state)}`);
  }
  if (state.status === 'done') {   // 이 Stop 안에서 흐름이 끝났다 → 결과를 사용자에게 전하도록 한 번만 붙잡는다 (다음 Stop 은 통과)
    L.log(root, { ev: 'Stop', decision: 'block', why: 'report-done' });
    return blockStop(C, L.renderNext(flow, state));
  }
  if (state.status === 'handoff') return tellHuman();
  if (state.status !== 'running') return;

  let over = false;
  L.withLock(root, () => {
    const s = L.load(root).state;
    if (s.status !== 'running') { state = s; return; }
    if (!L.isDup(s, ev, C.src)) s.stopBlocks = (s.stopBlocks || 0) + 1;
    if (s.stopBlocks > flow.max_stop_blocks) {
      const next = F.handoff(flow, { ...s, lastPromptId: ev.prompt_id || s.lastPromptId }, `모델이 ${s.action} 을(를) 끝내지 않은 채 ${flow.max_stop_blocks}회 넘게 멈추려 함`);
      next.handoff.announced = true;
      L.saveState(root, next); state = next; over = true;
    } else { L.saveState(root, s); state = s; }
  });
  if (over) {   // 무한 루프 방지: 종료를 허용하고 사유를 화면에 남긴다
    L.log(root, { ev: 'Stop', decision: 'allow', why: 'stop-limit→handoff' });
    return endTurn(C, L.handoffQuestion(flow, state));
  }
  if (state.status !== 'running') return;
  L.log(root, { ev: 'Stop', decision: 'block', n: state.stopBlocks });
  blockStop(C, `[step-harness] You cannot stop yet (${state.stopBlocks}/${flow.max_stop_blocks}).\n${L.renderNext(flow, state)}`);
}

function sessionStart(C) {
  const { flow, state } = L.load(C.root);
  if (!live(flow, state)) return;
  if (isForeign(state, C.ev)) {   // 다른 세션의 흐름: 이 세션에 그 지시를 넣지 않는다. 프로그램을 내지 않은 계획 단계는 알리지도 않는다 (이 세션의 첫 프롬프트에서 접힌다)
    if (!(state.status === 'running' && state.lazy && !state.planned)) ctxOut(C, `[step-harness] flow=${flow.flow}: ${FOREIGN_NOTE}`);
    return;
  }
  if (!fresh(state, state.inFlight)) ctxOut(C, L.renderNext(flow, state));
}
function permissionRequest(C) {   // 선택 기능: 하네스 CLI 호출의 승인 프롬프트 생략 (config.auto_approve_cli)
  if (C.tool === 'exec' && L.harnessCmd(C.root, C.input.command) && L.config(C.root).auto_approve_cli) C.R.o.decision = 'approve';
}

// probe 모드: .step-harness/probe 파일이 있으면 모든 이벤트의 형태를 기록 (실환경 스키마 확인용 → `harness.cjs doctor`)
function probe(C) {
  if (!fs.existsSync(L.sp(C.root, 'probe'))) return;
  const { ev, env } = C;
  const clip = (v) => JSON.parse(JSON.stringify(v || null, (k, x) => (typeof x === 'string' && x.length > 200 ? x.slice(0, 200) + '…' : x)));
  L.append(C.root, 'probe.jsonl', { ev: ev.hook_event_name, sid: ev.session_id || null, pid: ev.prompt_id || null, tool: ev.tool_name || null,
    payload_keys: Object.keys(ev), input: clip(ev.tool_input), response_keys: Object.keys(ev.tool_response || {}), provenance: clip(ev.tool_provenance),
    env: Object.fromEntries(['DEVIN_PLUGIN_ROOT', 'PLUGIN_ROOT', 'PLUGIN_DATA', 'CLAUDE_PLUGIN_ROOT', 'DEVIN_PROJECT_DIR', 'CLAUDE_PROJECT_DIR'].map((key) => [key, env[key] || null])) });
}

// hook 내부 오류: 흐름이 살아 있으면 읽기 전용이 아닌 호출은 막는다 (조용히 풀리는 것 방지)
function failClosed(C, e) {
  const msg = (e && e.message) || String(e);
  C.R.o = {};
  C.R.err = `[step-harness] hook error: ${msg}`;
  C.R.code = 1;
  const corrupt = / is corrupt: /.test(msg);
  if (corrupt && ['UserPromptSubmit', 'SessionStart'].includes(C.ev.hook_event_name)) {   // 사람이 풀 방법을 알 수 있게 전한다
    const what = `[step-harness] The harness state cannot be read (${msg}). Nothing may be changed until the user discards that flow by typing "harness stop".`;
    C.R.code = 0;
    ctxOut(C, `${what}\nTell the user exactly that and stop.`);
    if (!C.devin) C.R.o.systemMessage = what;
    return;
  }
  if (C.ev.hook_event_name !== 'PreToolUse') return;
  let alive = true;   // 상태를 읽지 못하면 살아 있다고 본다
  try { const { flow, state } = L.load(C.root); alive = live(flow, state); } catch { /* 그대로 true */ }
  let planned = true;     // 계획 먼저인 프로젝트에서는 흐름이 없어도 바꾸는 호출을 그냥 통과시키지 않는다
  try { planned = L.config(C.root).plan === 'always'; } catch { /* 그대로 true */ }
  let readable = false;
  try { readable = readOnlyCall(C); } catch { /* false */ }
  if (e && e.lockBusy && C.tool === 'exec') {   // 누구의 흐름인지 확인하지 못했다 → 하네스 명령은 상태를 바꾸지 않는 것만 (다른 세션이 이 틈에 남의 걸음을 넘기지 못하도록)
    const sub = L.harnessCmd(C.root, C.input.command);
    if (sub) readable = sub === 'status' || sub === 'search';
  }
  if (readable || !(alive || planned)) { C.R.code = 0; return; }   // 0 이 아닌 코드는 onFailure: "block" 으로 등록된 hook 에서 차단이 된다 → 읽기는 0 으로 끝낸다 (이유는 stderr 에 남는다)
  if (e && e.lockBusy) return blockTool(C, `[step-harness] BLOCKED ${C.tool}: ${msg}. Nothing was changed. Make the same call again.`);
  blockTool(C, `[step-harness] BLOCKED ${C.tool}: internal harness error (${msg}). Do not continue. Tell the user to type "harness stop", or to run: ${L.cli('reset', C.root)}`);
}

// 상태 폴더가 없는 프로젝트라도, 프롬프트가 플러그인 기본 규칙(예: "프로그램: …")에 맞으면 그 자리에서 시작한다
function optIn(ev) {
  if (ev.hook_event_name !== 'UserPromptSubmit') return false;
  const r = L.readJson(path.join(L.PLUGIN_DIR, 'router.json'), null);
  const prompt = String(ev.prompt || ev.user_prompt || '').trim();
  return !!(r && Array.isArray(r.routes) && r.routes.some((x) => { try { return new RegExp(x.when, 'i').test(prompt); } catch { return false; } }));
}
// 이 프로젝트에 관여하는가: <project>/.step-harness/ 가 있다, 또는 (그 폴더가 지워졌더라도) 진행 중인 흐름이 남아 있다.
//   실행 상태는 작업 트리 밖에 있으므로, 걸음 도중에 `git clean` 등으로 폴더가 지워져도 그 흐름은 끝까지 강제된다.
//   설치 확인(harness smoke)만 해 본 프로젝트는 켜진 것으로 치지 않는다: 그 흐름이 만든 폴더에는 ephemeral 표식이 있다 (userPromptSubmit).
//   사람이 그 폴더에 설정 파일을 두었거나 "프로그램: …" 으로 시작했으면 켜진 것이다
function engaged(root) {
  const dir = path.join(root, L.DIR);
  if (fs.existsSync(dir) && (!fs.existsSync(path.join(dir, L.EPHEMERAL)) || fs.existsSync(path.join(dir, 'config.json')) || fs.existsSync(path.join(dir, 'router.json')))) return true;
  try { const { flow, state } = L.load(root); return live(flow, state); } catch { return true; }   // 상태를 읽지 못하면 관여한다 (fail-closed)
}
// 설정 파일을 읽을 수 없다. 설정이 없는 것으로 치면 게이트 · 완료 조건 · 쓰기 범위가 조용히 사라진다 → 고칠 때까지 읽기 외의 호출을 막고 사람에게 알린다.
//   (진행 중인 흐름을 버리려면 사람이 터미널에서 `harness.cjs reset` 을 쓴다. 그 명령은 설정을 읽지 않는다)
const readOnlyCall = (C) => L.FREE_TOOLS.has(C.tool) ||
  (C.tool === 'exec' && (L.readOnlyShell(C.input.command) || !!L.harnessCmd(C.root, C.input.command)));
function configBroken(C, e) {
  const { ev, root, tool } = C;
  const name = ev.hook_event_name;
  const what = `[step-harness] ${e.message}. Until that file is fixed, nothing may be changed in this project.`;
  // 어느 걸음에서 읽을 수 없게 됐는지 적어 둔다: 사람이 그 파일을 고치는 것은 하네스가 시킨 일이므로, 그 걸음의 범위 검사는 그 수정을 문제 삼지 않는다 (steps.cjs)
  L.withLock(root, () => { try { const s = L.load(root).state; if (s && s.status === 'running' && s.cfgBroken !== s.seq) L.saveState(root, { ...s, cfgBroken: s.seq }); } catch { /* 상태도 읽지 못함 */ } });
  // 이미 시작된 호출의 결과는 설정 없이도 기록한다 (잃으면, 설정을 고친 뒤 같은 위임을 또 시키게 된다). 진행은 설정을 고친 뒤의 다음 이벤트가 한다
  if (name === 'PostToolUse') return postToolUse(C, false, true);
  if (name === 'PostToolUseFailure') return postToolUse(C, true, true);
  if (name === 'SubagentStop') return subagentStop(C, true);
  if (name === 'UserPromptSubmit' || name === 'SessionStart') {
    const cmd = name === 'UserPromptSubmit' && promptOf(ev).match(HUMAN_CMD);
    if (cmd && /stop|reset|중단/i.test(cmd[1])) {   // "harness stop" 은 설정이 깨져 있어도 듣는다
      userStop(root);
      ctxOut(C, `[step-harness] The user stopped the flow. But ${e.message}: changes stay blocked until that file is fixed. Tell the user both things.`);
    } else ctxOut(C, `${what}\nTell the user exactly that and stop. Do not try to fix harness files yourself.`);
    if (!C.devin) C.R.o.systemMessage = what;   // 사람 화면에도 보이게 (Claude Code)
    return;
  }
  if (name !== 'PreToolUse' || readOnlyCall(C)) return;
  L.log(root, { ev: 'PreToolUse', sid: ev.session_id, tool, decision: 'block', why: 'config-unreadable' });
  blockTool(C, `[step-harness] BLOCKED ${tool}: ${e.message}. Do not continue and do not try to fix harness files yourself. Tell the user to fix that file.`);
}
// 흐름을 시작했다는 표식은 있는데 실행 상태가 어디에도 없다 = 상태가 지워졌다 (예: 걸음 도중에 .git 을 지우고 다시 만듦 — lib.cjs stateLost).
//   무엇이 진행 중이었는지 알 수 없다 → 조용히 풀어 주지 않는다. 사람이 "harness stop"(또는 터미널의 reset)으로 정리할 때까지 읽기 외의 호출을 막는다
function stateGone(C) {
  const { ev, root, tool } = C;
  const name = ev.hook_event_name;
  const what = '[step-harness] A flow was started in this project, but its harness state is gone (deleted, for example together with the .git folder). ' +
    'What was in progress cannot be known, so nothing may be changed until the user clears this by typing "harness stop".';
  if (name === 'UserPromptSubmit' || name === 'SessionStart') {
    const cmd = name === 'UserPromptSubmit' && promptOf(ev).match(HUMAN_CMD);
    if (cmd && /stop|reset|중단/i.test(cmd[1])) { L.clearMark(root); return ctxOut(C, '[step-harness] Cleared. Harness restrictions are lifted. Acknowledge in one sentence.'); }
    ctxOut(C, `${what}\nTell the user exactly that and stop.`);
    if (!C.devin) C.R.o.systemMessage = what;
    return;
  }
  if (name !== 'PreToolUse' || readOnlyCall(C)) return;
  blockTool(C, `[step-harness] BLOCKED ${tool}: the harness state of a started flow is gone. Do not continue. Tell the user; they can clear this by typing "harness stop".`);
}
function handle(ev, env = process.env) {
  const R = { code: 0, o: {}, err: '' };
  const root = L.findRoot(env.DEVIN_PROJECT_DIR || env.CLAUDE_PROJECT_DIR || ev.cwd);
  if (!engaged(root) && !optIn(ev)) return R;   // 이 프로젝트는 하네스를 쓰지 않는다
  const C = { ev, env, root, R, newProject: !fs.existsSync(path.join(root, L.DIR)), tool: L.normTool(ev.tool_name || ''), input: ev.tool_input || {}, devin: !!(env.DEVIN_PROJECT_DIR || env.DEVIN_PLUGIN_ROOT),
    src: env.STEP_HARNESS_HOOK ? `hook:${env.STEP_HARNESS_HOOK}` : 'plugin' };   // 어느 등록이 부른 hook 인가 (같은 이벤트가 두 등록에서 두 번 오는 경우의 판별용)
  L.setLockWait(['PreToolUse', 'SessionStart', 'PermissionRequest'].includes(ev.hook_event_name) ? 3000 : 12000);   // hook 의 시간 제한(hooks.json) 안에서 끝나도록. 시간을 넘긴 PreToolUse 는 호출을 통과시킬 수 있다
  try {
    probe(C);
    if (L.stateLost(root)) { stateGone(C); return R; }
    let broken = null;
    try { L.config(root); } catch (e) { if (!e || !e.configError) throw e; broken = e; }
    if (broken) { configBroken(C, broken); return R; }
    switch (ev.hook_event_name) {
      case 'PreToolUse': L.withLock(root, () => preToolUse(C), { strict: true }); announce(C); break;
      case 'PostToolUse': postToolUse(C, false); announce(C); break;
      case 'PostToolUseFailure': postToolUse(C, true); announce(C); break;   // Claude Code: 실패한 도구 호출은 PostToolUse 가 아니라 이 이벤트로 온다
      case 'SubagentStop': subagentStop(C); break;
      case 'UserPromptSubmit': userPromptSubmit(C); break;
      case 'Stop': stop(C); break;
      case 'SessionStart': sessionStart(C); break;
      case 'PermissionRequest': permissionRequest(C); break;
      default: break;
    }
  } catch (e) { failClosed(C, e); }
  return R;
}

if (require.main === module) {
  let ev = null;
  try { ev = JSON.parse(fs.readFileSync(0, 'utf8')); } catch { /* 아래에서 */ }
  let R;
  if (ev && typeof ev === 'object') R = handle(ev);
  else {   // 어떤 이벤트인지 읽지 못했다. 관여하는 프로젝트면 성공(= 통과)으로 끝내지 않는다 (Claude Code: PreToolUse 는 onFailure 로 막힌다)
    const root = L.findRoot(process.env.DEVIN_PROJECT_DIR || process.env.CLAUDE_PROJECT_DIR);
    R = engaged(root) ? { code: 1, o: {}, err: '[step-harness] hook error: the event on stdin is not valid JSON' } : { code: 0, o: {}, err: '' };
  }
  try { if (Object.keys(R.o).length) fs.writeSync(1, JSON.stringify(R.o)); } catch { /* 닫힌 파이프 */ }
  try { if (R.err) fs.writeSync(2, R.err + '\n'); } catch { /* 닫힌 파이프 */ }
  process.exitCode = R.code;
}
module.exports = { handle };
