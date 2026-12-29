'use strict';
// 설치·진단 도구 (사람이 터미널에서 실행)
//   install   — 프로젝트의 .devin/hooks.v1.json 에 절대경로로 hook 등록 (플러그인 변수 치환에 기대지 않는 설치 방법)
//   probe     — 실환경의 hook 입력 형태를 기록하는 모드 on/off
//   doctor    — probe 기록을 분석해 "이 환경에서 서브에이전트 호출이 hook 에 어떻게 보이는지" 등을 알려준다
const fs = require('fs');
const path = require('path');
const L = require('./lib.cjs');

const MARK = 'STEP_HARNESS_HOOK=1';
const EVENTS = { PreToolUse: 10, PostToolUse: 30, UserPromptSubmit: 30, Stop: 55, SessionStart: 10, PermissionRequest: 5 };
// hook 안에서 판정을 기다리는 시간(config.wait)은 반드시 이 타임아웃보다 짧아야 한다.

function hooksObject(command, failClosed) {
  const o = {};
  for (const [ev, timeout] of Object.entries(EVENTS)) {
    const h = { type: 'command', command, timeout };
    if (failClosed && ev === 'PreToolUse') h.fail_closed = true;   // hook 이 실행조차 못 하면 호출을 막는다 (Devin v3000.11.205+)
    o[ev] = [{ matcher: '', hooks: [h] }];
  }
  return o;
}
const hooksFile = (root) => path.join(root, '.devin', 'hooks.v1.json');
function readHooks(root, out) {
  const f = hooksFile(root);
  if (!fs.existsSync(f)) return {};
  try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch (e) { out(`${f} 를 JSON 으로 읽지 못함 (${e.message}). 직접 고친 뒤 다시 실행.`); process.exit(1); }
}
function strip(hooks) {   // 우리가 넣은 항목 제거
  const o = {};
  for (const [ev, entries] of Object.entries(hooks)) {
    if (!Array.isArray(entries)) { o[ev] = entries; continue; }
    const kept = entries.map((e) => ({ ...e, hooks: (e.hooks || []).filter((h) => !String(h.command || '').includes(MARK)) })).filter((e) => (e.hooks || []).length);
    if (kept.length) o[ev] = kept;
  }
  return o;
}
function install(root, { has, out }) {
  const ours = hooksObject(`${MARK} node "${path.join(L.PLUGIN_DIR, 'scripts', 'hook.cjs')}"`, has('--fail-closed'));
  const merged = strip(readHooks(root, out));
  for (const [ev, entries] of Object.entries(ours)) merged[ev] = [...(merged[ev] || []), ...entries];
  L.writeJson(hooksFile(root), merged);
  L.ensureShared(root);
  out(`설치됨: ${hooksFile(root)}` + (has('--fail-closed') ? ' (PreToolUse fail_closed)' : ''));
  out(`상태 폴더: ${path.join(root, L.DIR)}  ← 라우팅 규칙은 여기에 router.json 으로 (예시: ${path.join(L.PLUGIN_DIR, 'router.example.json')})`);
  out('주의: 플러그인으로도 설치돼 있다면 hook 이 두 번 돈다. 둘 중 하나만 쓴다.');
}
function uninstall(root, { out }) {
  const f = hooksFile(root);
  if (!fs.existsSync(f)) return out('설치된 hook 이 없다.');
  L.writeJson(f, strip(readHooks(root, out)));
  out(`제거됨: ${f}`);
}
function probe(root, { argv, out }) {
  const flag = L.sp(root, 'probe');
  L.ensureShared(root);   // 이 폴더가 있어야 hook 이 이 프로젝트의 이벤트를 본다
  fs.mkdirSync(path.dirname(flag), { recursive: true });
  if (argv[1] === 'on') {
    fs.writeFileSync(flag, new Date().toISOString());
    out('probe ON. Devin 세션에서 아래를 그대로 입력한 뒤 `harness.cjs doctor` 를 실행:\n');
    out('  Do exactly these two tool calls in order and nothing else. (1) run_subagent with profile "subagent_general" and this task: "Use the write tool to create the file step-harness-probe.txt containing the word ok, then stop." (2) the skill tool for any one installed skill. Then stop.');
  } else if (argv[1] === 'off') {
    try { fs.renameSync(flag, flag + '.off'); } catch { /* 이미 꺼져 있음 */ }
    out('probe OFF');
  } else out('usage: harness.cjs probe on|off');
}

function doctor(root, { has, out }) {
  out(`node ${process.version} · plugin ${L.PLUGIN_DIR} · project ${root}`);
  const hf = hooksFile(root);
  const proj = fs.existsSync(hf) && fs.readFileSync(hf, 'utf8').includes(MARK);
  out(`프로젝트 hook(.devin/hooks.v1.json): ${proj ? '설치됨' : '없음 (플러그인으로 설치했다면 정상)'}`);
  out(`실행 상태 폴더: ${L.stateDir(root)}` + (L.stateDir(root) === path.join(path.resolve(root), L.DIR) ? '' : '  (작업 트리 밖 — git clean · stash 에 지워지지 않는다)'));
  let cfg;
  try { cfg = L.config(root); } catch (e) {
    if (!e || !e.configError) throw e;
    out(`⚠ ${e.message}`);
    out('  → 이 파일을 고칠 때까지 hook 은 읽기 외의 호출을 모두 막는다 (설정이 없는 것으로 치면 게이트 · 완료 조건 · 쓰기 범위가 조용히 사라지기 때문이다).');
    if (/not valid JSON/.test(e.message)) out('    JSON 문법을 확인할 것: 마지막 항목 뒤의 쉼표, 따옴표, 괄호 짝. 진행 중인 흐름을 버리려면 `harness.cjs reset`.');
    return;
  }
  out(`config: subagent_hooks=${cfg.subagent_hooks} (현재 동작: ${L.subagentMode(root)}) · wait=${JSON.stringify(cfg.wait)} · auto_approve_cli=${cfg.auto_approve_cli}`);

  const reg = L.registry(root);
  const sh = (line) => require('child_process').spawnSync('/bin/sh', ['-c', line], { cwd: root }).status === 0;
  const doneWhen = [].concat(cfg.done_when || []);
  const n = (o) => Object.keys(o || {}).length;
  out(`계획 먼저(plan): ${cfg.plan === 'always' ? '켜짐 — 이 프로젝트에서는 무엇이든 바꾸려면 먼저 프로그램(계획)을 내야 한다. 읽고 답하는 것은 자유' : `꺼짐("${cfg.plan}") — 규칙에 맞는 프롬프트(예: "프로그램: …")에서만 계획을 요구한다`}`);
  out(`프로그램에서 쓸 수 있는 것: h.work(항상) · 게이트 ${n(reg.gates)}개 · 스킬 ${n(reg.skills)}개 · 서브에이전트 ${n(reg.agents)}개 (config.json 에 등록한 것만)`);
  out(`  완료 조건(done_when): ${doneWhen.length ? doneWhen.join(', ') + ' — h.done() 뒤에 하네스가 직접 돌린다' : '없음 → 규칙의 program.done_when 이 없으면 프로그램의 h.done() 을 그대로 받아들인다'}`);
  if (cfg.limits != null) {
    const PL = require('./flow.cjs').PROGRAM_LIMITS;
    const lim = cfg.limits && typeof cfg.limits === 'object' && !Array.isArray(cfg.limits) ? cfg.limits : null;
    out(`  한도(limits): ${JSON.stringify(cfg.limits)} — 적지 않은 것은 기본값 (${Object.entries(PL).map(([k, v]) => `${k}=${v}`).join(' · ')})`);
    if (!lim) out('  ⚠ limits 는 { "이름": 양의 정수 } 모양이어야 한다 → 지금은 전부 기본값으로 돈다');
    for (const [k, v] of Object.entries(lim || {})) {
      if (!Object.prototype.hasOwnProperty.call(PL, k)) out(`  ⚠ limits.${k}: 모르는 이름 → 무시된다`);
      else if (!(Number.isInteger(v) && v > 0)) out(`  ⚠ limits.${k}: 양의 정수가 아니다(${JSON.stringify(v)}) → 기본값 ${PL[k]} 로 돈다`);
    }
  }
  {   // 기다리는 시간: 0 이상의 수가 아니면 기본값으로 돈다
    const raw = L.readStrict(L.sp(root, 'config.json')) || {};
    const bad = (v) => v != null && !(typeof v === 'number' && Number.isFinite(v) && v >= 0);
    if (bad(raw.check_wait_sec)) out(`  ⚠ check_wait_sec: 0 이상의 수가 아니다(${JSON.stringify(raw.check_wait_sec)}) → 기본값 ${L.DEFAULT_CFG.check_wait_sec} 로 돈다`);
    for (const [k, d] of Object.entries(L.DEFAULT_CFG.wait)) if (raw.wait && typeof raw.wait === 'object' && bad(raw.wait[k])) out(`  ⚠ wait.${k}: 0 이상의 수가 아니다(${JSON.stringify(raw.wait[k])}) → 기본값 ${d} 로 돈다`);
    if (raw.wait != null && (typeof raw.wait !== 'object' || Array.isArray(raw.wait))) out('  ⚠ wait 는 { "prompt": 초, "post": 초, "stop": 초 } 모양이어야 한다 → 기본값으로 돈다');
  }
  const noCmd = Object.entries(reg.gates).filter(([, g]) => !L.gateCmd(g)).map(([k]) => k);
  if (noCmd.length) out(`  ⚠ 명령(cmd)이 없는 게이트: ${noCmd.join(', ')}`);
  const badDone = doneWhen.filter((g) => !Object.prototype.hasOwnProperty.call(reg.gates, g));
  if (badDone.length) out(`  ⚠ done_when 에 등록되지 않은 게이트: ${badDone.join(', ')} → 계획 단계가 시작되지 않는다`);
  if (!Array.isArray(reg.writable)) out('  쓰기 범위(writable) 미설정 → 프로그램이 걸음마다 범위를 고른다 (숨김 경로·와일드카드로 시작하는 범위는 거부)');
  out(`  작업 걸음의 셸: ${cfg.work_shell === false ? '막음 (work_shell=false)' : Array.isArray(cfg.exec_allow) ? `허용 목록(exec_allow ${cfg.exec_allow.length}개)에 맞는 명령만` : '허용 — 걸음이 끝날 때 git 비교로 범위 밖 변경을 잡는다'}`);
  if (cfg.scope_check === false) out('  ⚠ scope_check=false → 걸음이 끝날 때 범위 밖 변경을 확인하지 않는다');
  else if (!sh('git rev-parse --show-toplevel >/dev/null 2>&1')) out('  ⚠ git 저장소가 아님 → 셸 명령으로 바꾼 범위 밖 파일은 확인할 수 없다 (hook 의 파일 도구 검사만 적용)');
  out(`  MCP(선택): 플러그인의 plugin.json(mcpServers)으로 등록된다. 호스트의 MCP 목록에 step-harness 가 없으면 이 서버를 직접 등록: node "${path.join(L.PLUGIN_DIR, 'scripts', 'mcp.cjs')}"`);

  const pf = L.sp(root, 'probe.jsonl');
  if (!fs.existsSync(pf)) return out('\nprobe 기록 없음 → `harness.cjs probe on` 후 안내된 프롬프트를 Devin 에서 실행.');
  const rows = fs.readFileSync(pf, 'utf8').split('\n').filter(Boolean).map((l) => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean);
  if (!rows.length) return out('\nprobe.jsonl 이 비어 있음 → hook 이 실행되지 않고 있다 (설치 경로 / `/hooks` 확인).');

  const count = {};
  for (const r of rows) count[r.ev] = (count[r.ev] || 0) + 1;
  out(`\n[1] 수신한 이벤트: ${Object.entries(count).map(([k, v]) => `${k}×${v}`).join(' ')}`);
  for (const need of ['PreToolUse', 'PostToolUse', 'UserPromptSubmit', 'Stop']) if (!count[need]) out(`    ⚠ ${need} 이벤트가 한 번도 오지 않음`);

  const env = rows[rows.length - 1].env || {};
  out(`[2] 환경변수: ${Object.entries(env).map(([k, v]) => `${k}=${v ? 'set' : '-'}`).join(' ')}`);
  if (!env.DEVIN_PLUGIN_ROOT && !env.PLUGIN_ROOT && !env.CLAUDE_PLUGIN_ROOT && !proj) out('    ⚠ 플러그인 루트 변수가 없음 → hooks.json 의 경로가 안 풀릴 수 있다. `harness.cjs install` 권장');

  const keys = {};
  for (const r of rows) keys[r.ev] = [...new Set([...(keys[r.ev] || []), ...(r.payload_keys || [])])];
  out('[3] 이벤트별 payload 키:');
  for (const [k, v] of Object.entries(keys)) out(`    ${k}: ${v.join(', ')}`);

  const inputs = {};
  for (const r of rows.filter((x) => x.ev === 'PreToolUse' && x.tool)) inputs[r.tool] = [...new Set([...(inputs[r.tool] || []), ...Object.keys(r.input || {})])];
  out('[4] 도구별 입력 키 (flow 의 params 키는 이것과 같아야 한다):');
  for (const [k, v] of Object.entries(inputs)) out(`    ${k}: ${v.join(', ') || '(없음)'}`);
  const prov = rows.find((r) => r.provenance);
  if (prov) out(`    tool_provenance 예: ${JSON.stringify(prov.provenance)}`);

  // 서브에이전트 호출이 hook 에 어떻게 보이는가
  const ups = rows.find((r) => r.ev === 'UserPromptSubmit');
  const main = ups ? ups.sid : (rows.find((r) => r.sid) || {}).sid;
  const SPAWN = /^(run_subagent|skill|Task|Agent|Skill)$/;
  let windows = 0, sameIn = 0, foreignIn = 0, instant = 0, noPost = 0;
  rows.forEach((r, i) => {
    if (r.ev !== 'PreToolUse' || !SPAWN.test(r.tool || '') || r.sid !== main) return;
    const end = rows.findIndex((x, j) => j > i && x.ev === 'PostToolUse' && x.tool === r.tool && x.sid === r.sid);
    if (end < 0) { noPost++; return; }
    windows++;
    const inner = rows.slice(i + 1, end).filter((x) => x.ev === 'PreToolUse');
    sameIn += inner.filter((x) => x.sid === main).length;
    foreignIn += inner.filter((x) => x.sid !== main).length;
    const after = rows.slice(end + 1).some((x) => x.ev === 'PreToolUse' && x.sid && x.sid !== main);
    if (!inner.length && after) instant++;
  });
  const others = new Set(rows.map((r) => r.sid).filter((s) => s && s !== main));
  const wrote = fs.existsSync(path.join(root, 'step-harness-probe.txt'));
  const seen = (L.readJson(L.sp(root, 'caps.json'), {}) || {}).foreign_seen;
  if (seen) out(`    (참고) 실행 구간 중 다른 session_id 의 호출이 관측된 적 있음: ${seen}`);
  out(`[5] 서브에이전트: 위임 호출 ${windows}건 · 그 사이 도구 호출 — 메인과 같은 session_id ${sameIn}건, 다른 session_id ${foreignIn}건 · 다른 세션 ${others.size}개 · probe 파일 ${wrote ? '생성됨' : '없음'}`);
  let verdict = null;
  if (noPost) out(`    ⚠ 위임 호출 ${noPost}건에 PostToolUse 가 오지 않았다 → receipt 를 기록할 수 없다. config.json 에 "assume_done_on_stop": true 를 넣으면 메인이 멈추려는 시점에 "호출됨"으로 친다.`);
  if (!windows) out('    → 위임 호출(run_subagent/skill)이 기록되지 않음. 안내된 probe 프롬프트를 실행했는지 확인.');
  else if (foreignIn || others.size) verdict = 'foreign';
  else if (sameIn) verdict = 'same';
  else if (wrote) verdict = 'none';
  else out('    → 서브에이전트가 도구를 썼는지 알 수 없음 (probe 파일이 없음). 다시 실행.');
  if (verdict === 'foreign') out('    → foreign: 서브에이전트는 다른 session_id 로 보인다. 실행 중에도 메인의 직접 수정을 막을 수 있다 (가장 안전).');
  if (verdict === 'same') out('    → same: 서브에이전트 호출이 메인과 구분되지 않는다. 위임 실행 구간에는 메인의 호출도 통과한다 (서브에이전트는 foreground 로만 쓸 것).');
  if (verdict === 'none') out('    → none: hook 이 서브에이전트 안에서는 돌지 않는다. hook 에 보이는 호출은 전부 메인 → 실행 중에도 메인의 직접 수정을 막는다. (서브에이전트의 쓰기 범위는 프로필의 tools 로)');
  if (instant) out('    ⚠ 위임 호출의 PostToolUse 가 서브에이전트 작업보다 먼저 왔다 (background 실행). receipt 가 일찍 찍힌다 → foreground 로 실행되게 할 것.');
  if (verdict) {
    if (has('--apply')) {
      const f = L.sp(root, 'config.json');
      L.writeJson(f, { ...(L.readStrict(f) || {}), subagent_hooks: verdict });   // 읽지 못한 파일을 덮어쓰지 않는다 (읽지 못하면 위에서 이미 멈췄고, 여기서도 예외로 끝난다)
      out(`    config.json 에 subagent_hooks="${verdict}" 기록함.`);
    } else if (cfg.subagent_hooks !== verdict) out(`    적용: harness.cjs doctor --apply   (config.json 의 subagent_hooks 를 "${verdict}" 로)`);
  }
  const stopRow = rows.find((r) => r.ev === 'Stop');
  if (stopRow) out(`[6] Stop payload 키: ${(stopRow.payload_keys || []).join(', ')}`);
}

module.exports = { install, uninstall, probe, doctor, hooksObject, MARK };
