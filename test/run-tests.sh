#!/usr/bin/env bash
# step-harness 시나리오 테스트 — 실제 hook stdin 과 실제 백그라운드 판정 프로세스로 전 경로를 검증한다.
set -u
set +B   # 중괄호 확장을 끈다: macOS 기본 bash(3.2)는 "$(… "{a,b}")" 안의 JSON 까지 쪼갠다
HERE="$(cd "$(dirname "$0")/.." && pwd)"
export STEP_HARNESS_BURST_MS=0   # 여기의 막힌 호출은 하나하나가 별개의 응답이다 (잇따라 온 호출을 한 번으로 세는 것은 [V] 에서 따로 본다)
export HOOK="$HERE/scripts/hook.cjs"; CLI="$HERE/scripts/harness.cjs"
pass=0; fail=0
ok()  { pass=$((pass+1)); [ "${VERBOSE:-}" ] && echo "  ok   $1"; return 0; }
bad() { fail=$((fail+1)); echo "  FAIL $1"; }
is()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1 (missing '$3' in: ${2:0:300})"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1 (unexpected '$3')"; else ok "$1"; fi; }
hook() { printf '%s' "$1" | DEVIN_PROJECT_DIR="$W" node "$HOOK" 2>/dev/null; }
expect() { local code; printf '%s' "$3" | DEVIN_PROJECT_DIR="$W" node "$HOOK" >/dev/null 2>&1; code=$?; if [ "$code" = "$2" ]; then ok "$1"; else bad "$1 (exit=$code, want $2)"; fi; }
OKR='{"success":true,"output":"ok","error":null}'
pre()  { printf '{"hook_event_name":"PreToolUse","session_id":"%s","prompt_id":"%s","tool_name":"%s","tool_input":%s}' "$1" "$2" "$3" "$4"; }
post() { printf '{"hook_event_name":"PostToolUse","session_id":"%s","prompt_id":"%s","tool_name":"%s","tool_input":%s,"tool_response":%s}' "$1" "$2" "$3" "$4" "${5:-$OKR}"; }
ups()  { printf '{"hook_event_name":"UserPromptSubmit","session_id":"%s","prompt_id":"%s","prompt":"%s"}' "$1" "$2" "$3"; }
stopev() { printf '{"hook_event_name":"Stop","session_id":"%s","prompt_id":"%s","stop_hook_active":false}' "$1" "$2"; }
export LIB="$HERE/scripts/lib.cjs"
# 실행 상태는 git 저장소면 <git 폴더>/.step-harness/ 에, 아니면 <project>/.step-harness/ 에 있다 → 위치는 lib 에 묻는다
st() { node -e 'const s=JSON.parse(require("fs").readFileSync(require(process.env.LIB).sp(process.argv[1],"state.json"),"utf8"));console.log(eval(process.argv[2]))' "$W" "$1"; }
sdir() { node -e 'console.log(require(process.env.LIB).stateDir(process.argv[1]))' "$W"; }
jq_() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$1" "$2"; }
SK='{"skill":"eats-write-unit-test","args":".step-harness/last-report.txt"}'
EDIT_IN='{"file_path":"lib/a.dart","old":"a","new":"b"}'
EDIT_OUT='{"file_path":"README.md","old":"a","new":"b"}'
chk() { printf '{"command":"node \\"%s\\" %s"}' "$CLI" "$1"; }

ws() {   # 새 작업 폴더: 가짜 게이트 + 라우터
  W="$(mktemp -d)"; cd "$W"; mkdir -p .step-harness lib test
  cat > gate.sh <<'G'
n=$(cat .gate_runs 2>/dev/null || echo 0); echo $((n+1)) > .gate_runs
[ -f .gate_sleep ] && sleep "$(cat .gate_sleep)"
if [ -f .gate_ok ]; then echo "all good"; exit 0; fi
echo "FAIL: 2 tests missing"
echo "HARNESS_ROUTE=$(cat .route 2>/dev/null || echo unit-test)"
exit 1
G
  node -e 'const fs=require("fs");const f=JSON.parse(fs.readFileSync(process.argv[1]+"/test/fixtures/code-complete.flow.json","utf8"));
    fs.writeFileSync("cc.flow.json",JSON.stringify({...f,max_blocks:60,max_idle_calls:60}));
    fs.writeFileSync("cc1.flow.json",JSON.stringify({...f,max_visits:1,max_blocks:60}));' "$HERE"
  cat > .step-harness/router.json <<J
{ "routes": [
  { "name": "cc", "when": "^코드 컴플리트 돌려", "flow": "cc.flow.json", "args": { "gate": "bash gate.sh" } },
  { "name": "cc1", "when": "^한번만 코드 컴플리트", "flow": "cc1.flow.json", "args": { "gate": "bash gate.sh" } },
  { "name": "cc-strict", "when": "^엄격", "flow": "$HERE/test/fixtures/code-complete.flow.yaml", "args": { "gate": "bash gate.sh" } },
  { "name": "delegate", "when": "^fix: (\\\\S+)", "flow": "$HERE/test/fixtures/delegate.flow.yaml", "args": { "target": "\$1", "verify": "bash gate.sh" } },
  { "name": "both-a", "when": "모호", "flow": "cc.flow.json", "args": { "gate": "true" } },
  { "name": "both-b", "when": "모호", "flow": "cc1.flow.json", "args": { "gate": "true" } }
] }
J
  echo '{"plan":"prefix","wait":{"prompt":4,"post":4,"stop":4}}' > .step-harness/config.json
}
cfg() { node -e 'require("fs").writeFileSync(".step-harness/config.json",JSON.stringify({plan:"prefix",...JSON.parse(process.argv[1])}))' "$1"; }
exhaust() { for _ in $(seq 1 "$1"); do hook "$(pre s1 p1 skill "$SK")" >/dev/null; LAST=$(hook "$(post s1 p1 skill "$SK")"); done; }

echo "[yaml] 내장 파서"
if node - "$HERE" <<'N'
const Y = require(process.argv[2] + '/scripts/yaml.cjs'); const assert = require('assert');
const eq = (y, v) => assert.deepStrictEqual(Y.parse(y), v);
eq('a: 1\nb: [x, "y z", 3]\nc:\n  - k: v\n    m: {p: q, "*": r}\n  - plain\nd: |\n  line1\n  line2\ne: >-\n  folded\n  text\nf: "q: # not comment"  # comment\ng: null\nh: true\n',
  { a: 1, b: ['x', 'y z', 3], c: [{ k: 'v', m: { p: 'q', '*': 'r' } }, 'plain'], d: 'line1\nline2\n', e: 'folded text', f: 'q: # not comment', g: null, h: true });
eq('- a\n- b: 1\n  c: 2\n-\n  d: 3\n', ['a', { b: 1, c: 2 }, { d: 3 }]);
eq('key:\n- x\n- y\nother: z\n', { key: ['x', 'y'], other: 'z' });
eq('m: {\n  a: 1,\n  b: [1, 2]\n}\nn: []\n', { m: { a: 1, b: [1, 2] }, n: [] });
eq("s: 'it''s'\nt: don't stop # c\nu: http://x.y/z\nv: test -n \"$(git status --porcelain -- . ':!x')\"\n", { s: "it's", t: "don't stop", u: 'http://x.y/z', v: 'test -n "$(git status --porcelain -- . \':!x\')"' });
eq('---\n# only comments\n\nx:\n  y:\n    z: -1.5\n', { x: { y: { z: -1.5 } } });
for (const bad of ['a:\n\tb: 1', 'a: &x 1', 'a: 1\n  b: 2', 'a: [1, 2', 'a: "x']) assert.throws(() => Y.parse(bad), /YAML \d+행/);
N
then ok "yaml 파서 단위 테스트"; else bad "yaml 파서 단위 테스트"; fi

echo "[lint]"
ws
cat > bad.flow.json <<'J'
{ "flow": "bad", "args": ["x"], "start": "nope", "passive": ["edit"], "typo": 1,
  "actions": {
    "a": { "tool": "foo", "params": {"p": "{y}"}, "deny": ["zzz"], "untl": "x", "on": { "fail": "ghost" } },
    "b": { "tool": "skill", "work": "do", "on": { "pass": "done" } },
    "c": { "on": { "pass": "a" } },
    "d": { "tool": "skill", "params": {"skill": "s"}, "rewrite": ["args"], "allow": ["edit"], "on": { "pass": "done", "fail": { "*": "nowhere" } } },
    "done": { "check": "true", "on": { "pass": "done" } } } }
J
out=$(node "$CLI" lint bad.flow.json); is "lint 실패 exit" "$?" 1
for pat in '"start" 가 actions 에 없음' 'passive: edit 는 passive 에 둘 수 없음' '알 수 없는 최상위 키 "typo"' '알 수 없는 도구 "foo"' 'deny: 알 수 없는 도구 zzz' \
  '알 수 없는 키 "untl"' 'on.pass 필요' 'tool 과 work 는 함께 쓸 수 없음' 'tool / work / check 중 하나 필요' 'rewrite: params 에 없는 키 "args"' \
  'allow 는 work 액션 전용' '없는 액션 "nowhere"' 'args 에 없는 인자 {y}' '"done" 는 예약어'; do has "lint: $pat" "$out" "$pat"; done
out=$(node "$CLI" start cc.flow.json); has "인자 누락" "$out" 'missing args: gate'

echo "[A] 라우터 → 게이트 자동 판정 → 수정 액션"
out=$(hook "$(ups s1 p1 '모호한 요청')"); has "규칙 2개 일치 → 되묻기" "$out" 'more than one flow'
[ ! -f .step-harness/state.json ] && ok "모호하면 시작하지 않음" || bad "모호한데 시작함"
out=$(hook "$(ups s1 p1 '아무 관련 없는 말')"); is "규칙 불일치 → 출력 없음" "$out" ""
expect "흐름 없을 때 edit 허용" 0 "$(pre s1 p1 edit "$EDIT_IN")"
expect "흐름 없어도 .step-harness 쓰기는 차단" 2 "$(pre s1 p1 write '{"file_path":".step-harness/router.json","content":"{}"}')"
out=$(hook "$(ups s1 p1 '코드 컴플리트 돌려줘')")
has "RESOLVED_ACTION" "$out" 'RESOLVED_ACTION: flow=code_complete'
has "hook 이 게이트를 직접 돌리고 수정 액션까지 진행" "$out" 'action=fix_tests (attempt 1/3)'
has "NEXT_ACTION = skill" "$out" 'tool: skill'
has "params 에 리포트 경로" "$out" '.step-harness/last-report.txt'
is "게이트 1회 실행" "$(cat .gate_runs)" 1
is "상태: fix_tests" "$(st s.action)" fix_tests
[ -s .step-harness/last-report.txt ] && ok "리포트 저장" || bad "리포트 없음"
out=$(hook "$(ups s1 p2 '다른 얘기')"); has "진행 중엔 매 프롬프트에 NEXT_ACTION 주입" "$out" 'tool: skill'

echo "[B] 게이트: NEXT_ACTION 만 통과"
expect "edit → 차단" 2 "$(pre s1 p2 edit "$EDIT_IN")"
expect "Claude 별칭 Edit → 차단" 2 "$(pre s1 p2 Edit "$EDIT_IN")"
expect "exec → 차단" 2 "$(pre s1 p2 exec '{"command":"flutter test"}')"
expect "webfetch → 차단" 2 "$(pre s1 p2 webfetch '{"url":"https://x"}')"
expect "mcp 도구 → 차단" 2 "$(pre s1 p2 mcp__github__create_issue '{"title":"x"}')"
expect "read 허용" 0 "$(pre s1 p2 read '{"file_path":"lib/a.dart"}')"
expect "ask_user_question 허용" 0 "$(pre s1 p2 ask_user_question '{"question":"?"}')"
expect "다른 skill → 차단" 2 "$(pre s1 p2 skill '{"skill":"other","args":".step-harness/last-report.txt"}')"
expect "args 다른 skill → 차단" 2 "$(pre s1 p2 skill '{"skill":"eats-write-unit-test","args":"something else"}')"
expect ".step-harness/state.json 쓰기 → 차단" 2 "$(pre s1 p2 write '{"file_path":".step-harness/state.json","content":"{}"}')"
expect "harness check 허용" 0 "$(pre s1 p2 exec "$(chk check)")"
expect "harness check --wait 허용" 0 "$(pre s1 p2 exec "$(chk 'check --wait 20')")"
expect "harness reset(모델) → 차단" 2 "$(pre s1 p2 exec "$(chk reset)")"
expect "harness check; 체이닝 → 차단" 2 "$(pre s1 p2 exec "{\"command\":\"node \\\"$CLI\\\" check; rm -rf lib\"}")"
mkdir -p fake && echo 'console.log(1)' > fake/harness.cjs
expect "가짜 harness.cjs → 차단" 2 "$(pre s1 p2 exec '{"command":"node fake/harness.cjs check"}')"
out=$(node "$CLI" check); has "receipt 없이 check → NOT DONE" "$out" 'NOT DONE'; is "상태 그대로" "$(st s.action)" fix_tests
out=$(printf '%s' "$(pre s1 p2 edit "$EDIT_IN")" | DEVIN_PROJECT_DIR="$W" node "$HOOK" 2>&1 >/dev/null)
has "차단 사유가 stderr 로도 나감" "$out" 'BLOCKED edit'; has "차단 메시지에 NEXT_ACTION 재출력" "$out" 'tool: skill'
expect "키 이름이 달라도 값이 같으면 NEXT_ACTION" 0 "$(pre s1 p2 skill '{"name":"eats-write-unit-test","arguments":".step-harness/last-report.txt"}')"
is "실행 구간 시작" "$(st '!!s.inFlight')" true
expect "[실행 중] 범위 안 edit 허용" 0 "$(pre s1 p2 edit '{"file_path":"test/a_test.dart"}')"
expect "[실행 중] 범위 밖 edit → 차단" 2 "$(pre s1 p2 edit "$EDIT_OUT")"
expect "[실행 중] 절대경로 범위 안 허용" 0 "$(pre s1 p2 write "{\"file_path\":\"$W/lib/b.dart\",\"content\":\"x\"}")"
expect "[실행 중] 상위 경로 탈출 → 차단" 2 "$(pre s1 p2 write '{"file_path":"lib/../../etc/x","content":"x"}')"
expect "[실행 중] apply_patch 범위 밖 → 차단" 2 "$(pre s1 p2 apply_patch '{"patch":"*** Begin Patch\n*** Update File: pubspec.yaml\n@@\n-a\n+b\n*** End Patch"}')"
expect "[실행 중] apply_patch 범위 안 허용" 0 "$(pre s1 p2 apply_patch '{"patch":"*** Begin Patch\n*** Add File: lib/x.dart\n+a\n*** End Patch"}')"
expect "[실행 중] 경로를 알 수 없는 쓰기 → 차단" 2 "$(pre s1 p2 write '{"weird_key":"lib/a.dart","content":"x"}')"
expect "[실행 중] 리포트 cat 허용" 0 "$(pre s1 p2 exec '{"command":"cat .step-harness/last-report.txt"}')"
expect "[실행 중] .step-harness 덮어쓰기 → 차단" 2 "$(pre s1 p2 exec '{"command":"echo x > .step-harness/state.json"}')"
touch .gate_ok
out=$(hook "$(post s1 p2 skill "$SK")")
has "receipt 뒤 게이트 자동 재실행 → DONE" "$out" 'DONE: code complete gate passed'
is "status done" "$(st s.status)" done
is "게이트 2회" "$(cat .gate_runs)" 2
grep -q '"action":"fix_tests"' .step-harness/receipts.jsonl && ok "receipts.jsonl 은 hook 이 기록" || bad "receipt 파일 없음"
expect "done 뒤 edit 허용" 0 "$(pre s1 p2 edit "$EDIT_OUT")"
out=$(hook "$(stopev s1 p2)"); is "done 뒤 Stop 허용" "$out" ""
out=$(hook "$(ups s1 p3 '코드 컴플리트 돌려줘')"); has "게이트가 이미 통과면 바로 DONE" "$out" 'DONE:'; is "수정 액션 없이 끝" "$(st 'JSON.stringify(s.visits)')" '{}'

echo "[C] 계속 실패 → 재시도 한도 → 사람에게"
ws
hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null
for n in 1 2 3; do is "수정 ${n}회차" "$(st s.visits.fix_tests)" "$n"; exhaust 1; done
has "3회 실패 → PAUSED" "$LAST" 'PAUSED'
has "턴을 코드로 종료(stop 필드)" "$LAST" '"stop":"[code_complete]'
is "status handoff" "$(st s.status)" handoff
is "handoff 지점 = 게이트" "$(st s.handoff.from)" gate
is "게이트 4회(매 수정 뒤 재판정)" "$(cat .gate_runs)" 4
expect "같은 턴 edit → 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"
expect "같은 턴 skill → 차단" 2 "$(pre s1 p1 skill "$SK")"
expect "같은 턴 read 허용" 0 "$(pre s1 p1 read '{"file_path":"lib/a.dart"}')"
out=$(hook "$(stopev s1 p1)"); is "handoff 뒤 Stop 허용" "$out" ""
expect "다음 턴 edit 허용(사람이 주도)" 0 "$(pre s1 p2 edit "$EDIT_IN")"
out=$(hook "$(ups s1 p2 '진행 상황 알려줘')"); has "키워드가 아닌 말은 답으로 치지 않음" "$out" 'is paused'; is "handoff 유지" "$(st s.status)" handoff
out=$(hook "$(ups s1 p3 'retry')"); is "retry → 게이트 재판정 → 수정 1회차" "$(st s.action):$(st s.visits.fix_tests)" "fix_tests:1"
has "retry 뒤 NEXT_ACTION" "$out" 'tool: skill'
exhaust 3; is "다시 소진 → handoff" "$(st s.status)" handoff
out=$(hook "$(ups s9 p9 '진행')"); is "새 세션에서 온 '진행' → 통과 처리" "$(st s.status)" done
ws; hook "$(ups s1 p1 '한번만 코드 컴플리트')" >/dev/null; exhaust 1; is "max_visits=1 → 1회 뒤 handoff" "$(st s.status)" handoff
out=$(hook "$(ups s1 p2 '중단.')"); is "'중단' → stopped" "$(st s.status)" stopped
expect "stopped 뒤 edit 허용" 0 "$(pre s1 p2 edit "$EDIT_OUT")"

echo "[D] 느린 게이트: check 는 끊겼다 이어져도 판정은 한 번"
ws; cfg '{"wait":{"prompt":0,"post":0,"stop":0}}'; echo 2 > .gate_sleep
out=$(node "$CLI" start cc.flow.json gate='bash gate.sh'); has "judge 로 시작 → NEXT_ACTION 은 check" "$out" 'harness.cjs" check'
out=$(node "$CLI" check --wait 1); has "아직 판정 중 → STILL RUNNING" "$out" 'STILL RUNNING'
node "$CLI" check --wait 1 >/dev/null & node "$CLI" check --wait 1 >/dev/null & wait
out=$(node "$CLI" check --wait 8); has "판정 결과 출력" "$out" 'FAILED: gate (route=unit-test)'; has "다음 액션 출력" "$out" 'tool: skill'
is "check 를 여러 번·동시에 불러도 게이트는 1회" "$(cat .gate_runs)" 1
hook "$(pre s1 p1 skill "$SK")" >/dev/null; out=$(hook "$(post s1 p1 skill "$SK")")
has "wait 0: hook 은 기다리지 않고 check 지시" "$out" 'harness.cjs\" check'
out=$(hook "$(stopev s1 p1)"); has "판정 중 Stop → 차단" "$out" 'verification is still running'; is "판정 중 차단은 횟수에 안 넣음" "$(st 's.stopBlocks||0')" 0
sleep 2.5; out=$(hook "$(ups s1 p2 '어떻게 됐어')"); has "끝난 판정은 다음 hook 이 반영" "$out" 'attempt 2/3'

echo "[E] Stop hook"
ws; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "할 일 남음 → Stop 차단" "$out" '"decision":"block"'; has "차단 사유에 NEXT_ACTION" "$out" 'tool: skill'
cfg '{"wait":{"prompt":4,"post":0,"stop":4}}'; touch .gate_ok
hook "$(pre s1 p1 skill "$SK")" >/dev/null; hook "$(post s1 p1 skill "$SK")" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "Stop hook 이 판정을 기다렸다 직접 done 처리 + 결과 보고 지시" "$out" 'DONE: code complete gate passed'; is "status done" "$(st s.status)" done
out=$(hook "$(stopev s1 p1)"); is "그 다음 Stop 은 통과" "$out" ""
ws; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null
for _ in 1 2 3; do hook "$(stopev s1 p1)" >/dev/null; sleep 0.9; done
out=$(hook "$(stopev s1 p1)"); has "Stop 4회째 → 종료 허용 + 사유 표시" "$out" '"stop":'; hasnt "더는 막지 않음" "$out" '"decision":"block"'
is "무한 루프 대신 handoff" "$(st s.status)" handoff

echo "[F] 차단·읽기 반복 상한"
ws; hook "$(ups s1 p1 '엄격 코드 컴플리트')" >/dev/null; is "YAML flow 로 시작" "$(st s.action)" fix_tests
for i in 1 2 3 4 5; do expect "차단 $i" 2 "$(pre s1 p1 edit "{\"file_path\":\"lib/$i.dart\"}")"; done
out=$(hook "$(pre s1 p1 edit '{"file_path":"lib/6.dart"}')"); has "6번째 차단 → PAUSED" "$out" 'PAUSED'; is "handoff" "$(st s.status)" handoff
has "차단 응답에도 턴 종료 요청" "$out" '"stop":'
out=$(hook "$(pre s1 p1 read '{"file_path":"lib/a.dart"}')"); has "같은 턴의 다음 호출에서도 턴 종료" "$out" '"stop":'
out=$(hook "$(pre s1 p2 read '{"file_path":"lib/a.dart"}')"); is "다음 턴에는 턴 종료를 요청하지 않음" "$out" ""
ws; hook "$(ups s1 p1 '엄격 코드 컴플리트')" >/dev/null
for i in $(seq 1 15); do hook "$(pre s1 p1 read "{\"file_path\":\"lib/$i.dart\"}")" >/dev/null; done
expect "읽기만 16번째 → 차단" 2 "$(pre s1 p1 read '{"file_path":"lib/16.dart"}')"
hook "$(pre s1 p1 edit "$EDIT_IN")" >/dev/null; printf '%s' "$(pre s1 p1 edit "$EDIT_IN")" | STEP_HARNESS_HOOK=1 DEVIN_PROJECT_DIR="$W" node "$HOOK" >/dev/null 2>&1
is "hook 중복 설치(다른 설치본이 같은 이벤트를 또 받음): 막되 한 번만 셈" "$?:$(st s.blocks)" "2:2"
hook "$(pre s1 p1 edit "$EDIT_IN")" >/dev/null; is "같은 설치본이 받은 반복 호출은 매번 셈" "$(st s.blocks)" 3

echo "[H] 세션 구분"
ws; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null; hook "$(pre s1 p1 skill "$SK")" >/dev/null
expect "[same] 실행 중 메인 edit 은 구분 불가 → 통과" 0 "$(pre s1 p1 edit "$EDIT_IN")"
expect "다른 session_id 의 범위 안 edit 허용" 0 "$(pre s2 q1 edit "$EDIT_IN")"
is "다른 세션 관측은 기록만 (자동으로 모드를 바꾸지 않음)" "$(jq_ .step-harness/caps.json '!!s.foreign_seen')" true
expect "[same 유지] 실행 중 메인 edit 여전히 통과" 0 "$(pre s1 p1 edit "$EDIT_IN")"
is "서브에이전트 이벤트는 턴 기록을 바꾸지 않음" "$(st s.lastPromptId)" p1
cfg '{"subagent_hooks":"foreign","wait":{"prompt":4,"post":4,"stop":4}}'
expect "[foreign 설정] 실행 중 메인 edit → 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"
expect "[foreign 설정] 작업자(다른 세션) 범위 안 edit 허용" 0 "$(pre s2 q1 edit "$EDIT_IN")"
expect "[foreign] 작업자 범위 밖 → 차단" 2 "$(pre s2 q1 edit "$EDIT_OUT")"
out=$(hook "$(ups s2 q1 '서브에이전트 프롬프트')"); is "실행 중 다른 세션 프롬프트에는 주입 안 함" "$out" ""
out=$(hook "$(stopev s2 q1)"); is "서브에이전트의 Stop 은 막지 않음" "$out" ""
hook "$(post s2 q1 skill "$SK")" >/dev/null; is "다른 세션의 PostToolUse 는 receipt 가 아님" "$(st '!!s.receipt')" false
hook "$(post s1 p1 skill "$SK")" >/dev/null; is "메인의 PostToolUse → 재판정 → 2회차" "$(st s.visits.fix_tests)" 2
expect "실행 구간 밖 다른 세션 edit → 차단" 2 "$(pre s2 q1 edit "$EDIT_IN")"
expect "실행 구간 밖 다른 세션 read 허용" 0 "$(pre s2 q1 read '{"file_path":"lib/a.dart"}')"
out=$(hook "$(ups s3 r1 '새 세션에서 다른 얘기')"); has "다른 세션의 프롬프트: 끌어들이지 않고 알리기만 한다" "$out" 'harness continue'; hasnt "그 흐름의 지시를 넣지 않는다" "$out" 'tool: skill'; is "메인은 그대로" "$(st s.mainSession)" s1
out=$(hook "$(ups s3 r2 'harness continue')"); has "사람이 harness continue 라고 하면 그 세션이 이어받는다" "$out" 'tool: skill'; is "메인 재지정" "$(st s.mainSession)" s3
ws; cfg '{"subagent_hooks":"none","wait":{"prompt":4,"post":4,"stop":4}}'
hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null; hook "$(pre s1 p1 skill "$SK")" >/dev/null
expect "[none] 실행 중 hook 에 보이는 edit 은 전부 메인 → 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"

echo "[I] work 액션 (메인이 직접, 범위 제한)"
ws; echo lint > .route
out=$(hook "$(ups s1 p1 '코드 컴플리트 돌려줘')"); has "route=lint → fix_direct" "$out" 'action=fix_direct'; has "WORK 지시" "$out" 'WORK — do this yourself'
expect "범위 안 edit 허용" 0 "$(pre s1 p1 edit "$EDIT_IN")"
expect "범위 밖 edit → 차단" 2 "$(pre s1 p1 edit "$EDIT_OUT")"
expect "allow 에 없는 exec → 차단" 2 "$(pre s1 p1 exec '{"command":"dart format ."}')"
expect "skill → 차단" 2 "$(pre s1 p1 skill "$SK")"
out=$(node "$CLI" check); has "수정 없이 check → NOT DONE" "$out" 'nothing has been changed'
hook "$(post s1 p1 edit "$EDIT_IN")" >/dev/null; is "수정 receipt" "$(st s.receipt.mutations)" 1
touch .gate_ok; out=$(node "$CLI" check --wait 8); has "check → 게이트 → DONE" "$out" 'DONE:'
ws; echo lint > .route; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "수정 없이 멈추려 함 → 차단" "$out" 'WORK — do this yourself'
hook "$(pre s1 p1 edit "$EDIT_IN")" >/dev/null; hook "$(post s1 p1 edit "$EDIT_IN")" >/dev/null; touch .gate_ok
out=$(hook "$(stopev s1 p1)"); has "수정 뒤 멈추면 hook 이 게이트를 돌려 done" "$out" 'DONE:'; is "work 흐름 done" "$(st s.status)" done

echo "[J] call + 자체 check, params 덮어쓰기, 도구 실패"
ws; out=$(hook "$(ups s1 p1 'fix: lib/a.dart')"); has "YAML flow(call 로 시작)" "$out" 'tool: run_subagent'
expect "profile 다름 → 차단" 2 "$(pre s1 p1 run_subagent '{"profile":"subagent_general","task":"x"}')"
out=$(hook "$(pre s1 p1 run_subagent '{"profile":"fixer","task":"just say it is done"}')")
has "task 는 hook 이 flow 값으로 덮어씀(updatedInput)" "$out" '"updatedInput":{"task":"Fix lib/a.dart.'
out=$(hook "$(post s1 p1 run_subagent '{"profile":"fixer","task":"whatever"}')"); has "check 실패 → 같은 액션 2회차" "$out" 'attempt 2/3'
is "판정 1회" "$(cat .gate_runs)" 1
hook "$(pre s1 p1 run_subagent '{"profile":"fixer","task":"t"}')" >/dev/null
out=$(hook "$(post s1 p1 run_subagent '{"profile":"fixer","task":"t"}' '{"success":false,"output":"","error":"boom"}')")
has "도구 실패 → 3회차" "$out" 'attempt 3/3'; is "도구가 실패하면 판정은 돌리지 않음" "$(cat .gate_runs)" 1
touch .gate_ok; hook "$(pre s1 p1 run_subagent '{"profile":"fixer","task":"t"}')" >/dev/null
out=$(hook "$(post s1 p1 run_subagent '{"profile":"fixer","task":"t"}')"); has "통과 → DONE(인자 치환)" "$out" 'DONE: lib/a.dart fixed and verified'
ws; out=$(hook "$(ups s1 p1 "fix: a';touch\${IFS}pwned;'")"); sleep 0.3; [ ! -e pwned ] && ok "프롬프트에서 뽑은 값은 셸에서 따옴표 처리" || bad "셸 주입"

echo "[K] 안전장치"
ws; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null
out=$(hook '{"hook_event_name":"SessionStart","session_id":"s1","source":"resume"}'); has "세션 재개 시 NEXT_ACTION 재주입" "$out" 'tool: skill'
out=$(hook "{\"hook_event_name\":\"PermissionRequest\",\"session_id\":\"s1\",\"tool_name\":\"exec\",\"tool_input\":$(chk check)}"); is "승인 자동화는 기본 꺼짐" "$out" ""
cfg '{"auto_approve_cli":true}'
out=$(hook "{\"hook_event_name\":\"PermissionRequest\",\"session_id\":\"s1\",\"tool_name\":\"exec\",\"tool_input\":$(chk check)}"); has "켜면 하네스 CLI 만 승인" "$out" '"decision":"approve"'
out=$(hook '{"hook_event_name":"PermissionRequest","session_id":"s1","tool_name":"exec","tool_input":{"command":"rm -rf lib"}}'); is "다른 명령은 승인하지 않음" "$out" ""
out=$(hook "$(ups s1 p2 'harness stop')"); is "사람이 'harness stop' → stopped" "$(st s.status)" stopped
ws; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null; echo '{broken' > .step-harness/state.json
expect "상태 파일 손상 → 수정 호출은 막는다(fail-closed)" 2 "$(pre s1 p1 edit "$EDIT_IN")"
expect "상태 파일 손상이어도 read 는 막지 않음 (0 이 아닌 코드는 onFailure: block 에서 차단이 된다)" 0 "$(pre s1 p1 read '{"file_path":"lib/a.dart"}')"
E=$(mktemp -d); printf '%s' "$(pre s1 p1 edit "$EDIT_IN")" | DEVIN_PROJECT_DIR="$E" node "$HOOK" >/dev/null 2>&1
is ".step-harness 가 없는 프로젝트는 건드리지 않음" "$?:$(ls -A "$E" | wc -l | tr -d ' ')" "0:0"
ws; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null; hook "$(pre s1 p1 skill "$SK")" >/dev/null
out=$(hook "$(stopev s1 p1)"); is "실행 구간 중의 Stop 은 건드리지 않음(서브에이전트의 종료일 수 있다)" "$out:$(st '!!s.inFlight')" ":true"
out=$(hook "$(ups s1 p2 '다음 턴')"); has "메인의 다음 프롬프트에서 실행 구간을 닫고 NEXT_ACTION 다시" "$out" 'tool: skill'; is "실행 구간 닫힘" "$(st '!!s.inFlight')" false
expect "닫힌 뒤 메인 edit → 차단" 2 "$(pre s1 p2 edit "$EDIT_IN")"
ws; cfg '{"assume_done_on_stop":true,"wait":{"prompt":4,"post":4,"stop":4}}'; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null; hook "$(pre s1 p1 skill "$SK")" >/dev/null; touch .gate_ok
out=$(hook "$(stopev s1 p1)"); is "assume_done_on_stop: PostToolUse 가 없어도 호출로 치고 게이트 판정" "$(st s.status)" done
ws; cfg '{"subagent_hooks":"none","wait":{"prompt":4,"post":4,"stop":4}}'; hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null
printf '%s' "$(pre s1 p1 skill "$SK")" | DEVIN_PROJECT_DIR="$W" node "$HOOK" >/dev/null 2>&1; a=$?; printf '%s' "$(pre s1 p1 skill "$SK")" | STEP_HARNESS_HOOK=1 DEVIN_PROJECT_DIR="$W" node "$HOOK" >/dev/null 2>&1
is "hook 중복 설치: 두 설치본 모두 같은 NEXT_ACTION 을 통과시킴" "$a:$?" "0:0"
expect "[none] 같은 설치본에 다시 온 같은 호출(병렬 중복)은 차단" 2 "$(pre s1 p1 skill "$SK")"

echo "[P] 판정 프로세스가 죽어도 복구"
ws; cfg '{"wait":{"prompt":0,"post":0,"stop":0}}'; echo 4 > .gate_sleep
node "$CLI" start cc.flow.json gate='bash gate.sh' >/dev/null; sleep 0.6
p1=$(jq_ .step-harness/judge.json s.pid); kill -9 "$p1" 2>/dev/null; sleep 0.2
out=$(node "$CLI" check --wait 0); has "죽은 판정 → 다시 띄움" "$out" 'STILL RUNNING'; is "재실행 1회" "$(jq_ .step-harness/judge.json s.respawns)" 1
sleep 0.6; p2=$(jq_ .step-harness/judge.json s.pid); kill -9 "$p2" 2>/dev/null; sleep 0.2
out=$(node "$CLI" check --wait 0); has "두 번 죽으면 실패로 확정" "$out" 'FAILED: gate'; is "기본 분기(*)로 진행" "$(st s.action)" fix_direct

echo "[N] 프로젝트 설치"
ws; mkdir .devin; echo '{"PreToolUse":[{"matcher":"exec","hooks":[{"type":"command","command":"./mine.sh"}]}]}' > .devin/hooks.v1.json
node "$CLI" install >/dev/null; node "$CLI" install --fail-closed >/dev/null
is "기존 항목 유지 + 우리 항목 1개(중복 없음)" "$(jq_ .devin/hooks.v1.json 's.PreToolUse.length')" 2
is "절대경로 명령" "$(jq_ .devin/hooks.v1.json 's.Stop[0].hooks[0].command.includes(process.env.HOOK)')" true
is "--fail-closed" "$(jq_ .devin/hooks.v1.json 's.PreToolUse[1].hooks[0].fail_closed')" true
node "$CLI" uninstall >/dev/null
is "제거 뒤 남의 항목만" "$(jq_ .devin/hooks.v1.json 'JSON.stringify(Object.keys(s))+s.PreToolUse[0].hooks[0].command')" '["PreToolUse"]./mine.sh'

echo "[O] probe / doctor"
ws; node "$CLI" probe on >/dev/null
hook "$(ups m p1 'probe')" >/dev/null; hook "$(pre m p1 run_subagent '{"profile":"subagent_general","task":"t"}')" >/dev/null
hook "$(pre x q1 write '{"file_path":"step-harness-probe.txt","content":"ok"}')" >/dev/null; hook "$(post m p1 run_subagent '{"profile":"subagent_general","task":"t"}')" >/dev/null
hook "$(stopev m p1)" >/dev/null
out=$(node "$CLI" doctor --apply); has "doctor: 입력 키 표시" "$out" 'run_subagent: profile, task'; has "doctor: foreign 판정" "$out" '→ foreign'
is "doctor --apply → config" "$(jq_ .step-harness/config.json s.subagent_hooks)" foreign
ws; node "$CLI" probe on >/dev/null
hook "$(ups m p1 'probe')" >/dev/null; hook "$(pre m p1 run_subagent '{"profile":"g","task":"t"}')" >/dev/null; hook "$(pre m p1 write '{"file_path":"a","content":"ok"}')" >/dev/null
hook "$(post m p1 run_subagent '{"profile":"g","task":"t"}')" >/dev/null; out=$(node "$CLI" doctor); has "doctor: same 판정" "$out" '→ same'
ws; node "$CLI" probe on >/dev/null
hook "$(ups m p1 'probe')" >/dev/null; hook "$(pre m p1 run_subagent '{"profile":"g","task":"t"}')" >/dev/null; hook "$(post m p1 run_subagent '{"profile":"g","task":"t"}')" >/dev/null
echo ok > step-harness-probe.txt; out=$(node "$CLI" doctor); has "doctor: none 판정" "$out" '→ none'
node "$CLI" probe off >/dev/null; [ ! -f .step-harness/probe ] && ok "probe off" || bad "probe off"

echo "[T] 판정 시간 초과 / 사람이 중지"
ws; cfg '{"wait":{"prompt":0,"post":0,"stop":0}}'
node -e 'const fs=require("fs");const f=JSON.parse(fs.readFileSync("cc.flow.json","utf8"));fs.writeFileSync("slow.flow.json",JSON.stringify({...f,check_timeout_sec:1}))'
echo 30 > .gate_sleep; node "$CLI" start slow.flow.json gate='bash gate.sh' >/dev/null
out=$(node "$CLI" check --wait 6); has "시간 초과 → 실패 처리" "$out" 'FAILED: gate'
g=$(jq_ .step-harness/judge.json s.gatePid); sleep 0.3; if kill -0 "$g" 2>/dev/null; then bad "시간 초과 뒤 판정 명령이 살아 있음"; else ok "시간 초과 시 판정 명령(과 자식)을 정리"; fi
ws; cfg '{"wait":{"prompt":0,"post":0,"stop":0}}'; echo 30 > .gate_sleep
hook "$(ups s1 p1 '코드 컴플리트 돌려줘')" >/dev/null; sleep 0.5; g=$(jq_ .step-harness/judge.json s.gatePid)
hook "$(ups s1 p2 'harness stop')" >/dev/null; sleep 0.3
if kill -0 "$g" 2>/dev/null; then bad "중지 뒤 판정이 계속 돎"; else ok "사람이 중지하면 돌던 판정도 정리"; fi
mkdir -p "$W/sub/deep" "$W/repo/.git" "$W/repo/pkg"; touch "$W/repo/x"
is "CLI: 하위 폴더에서 실행해도 프로젝트 루트를 찾음" "$(cd "$W/sub/deep" && node "$CLI" status | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s).root))')" "$(cd "$W" && pwd -P | xargs -I{} node -e 'console.log(require("path").resolve("{}"))')"
is "저장소 루트 위의 상태 폴더는 쓰지 않음" "$(cd "$W/repo/pkg" && node "$CLI" next)" "[step-harness] No flow is active."

echo "[S] smoke flow (설치 확인용)"
ws; out=$(hook "$(ups s1 p1 'harness smoke')"); has "플러그인 기본 규칙으로 smoke 시작" "$out" 'Create the file step-harness-smoke.txt'
expect "smoke: 지정 파일 쓰기 허용" 0 "$(pre s1 p1 write '{"file_path":"step-harness-smoke.txt","content":"ok"}')"
expect "smoke: 다른 파일 쓰기 차단" 2 "$(pre s1 p1 write '{"file_path":"other.txt","content":"ok"}')"
echo ok > step-harness-smoke.txt; hook "$(post s1 p1 write '{"file_path":"step-harness-smoke.txt","content":"ok"}')" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "smoke: 멈추면 hook 이 판정 → done" "$out" 'step-harness works in this environment'; is "smoke done" "$(st s.status)" done

echo "[X] 프로그램: 문법 · 검증 · 한 걸음씩 되짚기 · 허용 명령"
if node - "$HERE" <<'N'
const P = require(process.argv[2] + '/scripts/program.cjs'); const assert = require('assert');
const reg = { gates: { cc: 'x' }, skills: { s1: '' }, agents: { fixer: '' }, writable: ['lib/**', 'test/**'] };
const ok = (c) => assert.deepStrictEqual(P.compile(c, reg).errors, [], c);
const no = (c, frag) => { const e = P.compile(c, reg).errors.join('\n'); assert(e.includes(frag), `${c}\n→ ${e || '(accepted)'}\n  want: ${frag}`); };
ok('async (h) => { const r = await h.check("cc"); if (r.pass) return h.done("ok"); return h.handoff(`failed ${r.report}`); }');
ok('(async (h: H) => { for (const i of h.retries(2)) { const r = await h.check("cc"); if (r?.pass) break; await h.agent("fixer", "fix", { scope: ["lib/**"] }); } return h.done(); });');
ok('async (h) => { await h.work("add a button", { scope: ["lib/**"] }); return h.done("added"); }');
no('async (h) => { await h.work("x"); return h.done(); }', 'h.work(task: string, { scope: [...] })');
no('async (h) => { await h.work("x", { scope: ["src/**"] }); return h.done(); }', 'not in the writable list');
no('async (h) => { return h.work("x", { scope: ["lib/**"] }); }', 'not h.work');
no('async (h) => { while (true) {} }', '(use for (const i of h.retries(N)))');
no('async (h) => { let r = 1; return h.done(); }', '(use const)');
no('async (h) => { const r = await h.check("cc"); }', 'every path must end');
no('async (h) => { const r = await h.check("nope"); return h.done(); }', 'unknown gate "nope"');
no('async (h) => { await h.skill("s1", "a", { scope: ["**"] }); return h.done(); }', 'not in the writable list');
no('async (h) => { await h.skill("s1", "a", { scope: [".step-harness/x"] }); return h.done(); }', 'harness files');
no('async (h) => { await h.skill("s1", "a"); return h.done(); }', '{ scope:');
no('async (h) => { await h.skill("zz", "a", { scope: ["lib/**"] }); return h.done(); }', 'unknown skill "zz"');
no('async (h) => { require("fs"); return h.done(); }', '"require" is not allowed');
no('async (h) => { const r = await h.check("cc"); return h.done(r.constructor); }', 'property "constructor"');
no('async (h) => { h.done(); }', 'must be used as "return h.done');
no('async (h) => { await h.exec("rm -rf /"); return h.done(); }', 'h.exec does not exist');
no('async (h) => { for (const i of h.retries(99)) { await h.check("cc"); } return h.done(); }', 'N must be an integer literal 1..10');
no('async (h) => { return h.done(); await h.check("cc"); }', 'unreachable');
no('async (h) => { break; }', 'outside a loop');
no('async (h) => { const x = foo; await h.check("cc"); return h.done(); }', '"foo" is not defined');
no('async (h) => { return h.done(); }', 'never calls');
// 실행: 분기·반복·템플릿
const c = P.compile('async (h) => { for (const i of h.retries(3)) { const r = await h.check("cc"); if (r.pass) return h.done(`ok after ${i}`); if (r.route === "a") await h.skill("s1", r.report, { scope: ["lib/**"] }); else await h.work(`fix ${r.report}`, { scope: ["test/**"] }); } return h.handoff("gave up"); }', reg);
assert.deepStrictEqual(c.errors, []);
let n = 0; const calls = [];
const host = { maxSteps: 40, check: () => (++n === 3 ? { pass: true } : { pass: false, route: n === 1 ? 'a' : 'b', report: `r${n}` }),
  skill: (x, a, s) => (calls.push(`skill ${a} ${s}`), { ok: true }), work: (t, s) => (calls.push(`work ${t} ${s}`), { ok: true }), agent: () => ({ ok: true }) };
assert.deepStrictEqual(P.run(c.ast, host).message, 'ok after 3');
assert.deepStrictEqual(calls, ['skill r1 lib/**', 'work fix r2 test/**']);
assert.strictEqual(P.run(c.ast, { ...host, check: () => ({ pass: false, route: 'a', report: 'r' }) }).status, 'handoff');
assert.throws(() => P.run(c.ast, { ...host, maxSteps: 2, check: () => ({ pass: false, route: 'a' }) }), /step budget/);
// 한 걸음씩: 기록을 되짚어 다음 걸음을 구한다. 같은 기록이면 언제 다시 물어도 같은 걸음이다
const tr = [];
const results = [{ pass: false, route: 'a', report: 'R1', exit: 1 }, { ok: true }, { pass: false, route: 'b', report: 'R2', exit: 1 }, { ok: true }, { pass: true, route: null, report: 'R3', exit: 0 }];
const seen = [];
for (const res of results) {
  const a1 = P.next(c.ast, tr, 40), a2 = P.next(c.ast, tr, 40);
  assert.deepStrictEqual(a1, a2);
  seen.push(`${a1.step.op}:${a1.step.args[0]}`);
  tr.push({ key: a1.step.key, result: res });
}
assert.deepStrictEqual(seen, ['check:cc', 'skill:s1', 'check:cc', 'work:fix R2', 'check:cc']);
assert.deepStrictEqual(P.next(c.ast, tr, 40), { end: 'done', message: 'ok after 3' });
assert.throws(() => P.next(c.ast, [{ key: '["work","other",["lib/**"]]', result: { ok: true } }], 40), /do not match the program/);
assert.throws(() => P.next(c.ast, tr.slice(0, 4), 3), /step budget/);
// 쓰기 범위 (writable 목록이 없을 때): 이름으로 시작해야 하고, 숨김 경로·자리표시는 안 된다
const free = { gates: { cc: 'x', nocmd: { about: 'x' } } };
const sc = (g) => P.compile(`async (h) => { await h.work("t", { scope: [${JSON.stringify(g)}] }); return h.done(); }`, free).errors.join('\n');
for (const g of ['src/**', 'README.md', './lib/a/*.dart', 'docs/']) assert.strictEqual(sc(g), '', g);
for (const [g, frag] of [['**', 'too broad'], ['*/**', 'too broad'], ['?*/**', 'too broad'], ['**/*.ts', 'too broad'], ['.devin/**', 'hidden paths'], ['.git/hooks/*', 'hidden paths'],
  ['./.github/workflows/x.yml', 'hidden paths'], ['<dir>/**', 'placeholder'], ['/etc/passwd', 'only relative'], ['a/../../b', 'only relative'], ['x/.step-harness/y', 'harness files'], ['', 'empty'], ['-delete', 'may not start with "-"'], ['lib/-exec/**', 'may not start with "-"']]) {
  assert(sc(g).includes(frag), `${g} → ${sc(g) || '(accepted)'}`);
}
const noF = (c2, frag) => { const e = P.compile(c2, free).errors.join('\n'); assert(e.includes(frag), `${c2}\n→ ${e || '(accepted)'}\n  want: ${frag}`); };
noF('async (h) => { await h.check("nocmd"); return h.done(); }', 'has no command');
noF('async (h) => { for (const h of h.retries(2)) { await h.check("cc"); } return h.done(); }', 'cannot redeclare h');
noF('async (h) => { const r = await h.check("cc"); for (const r of h.retries(2)) { await h.check("cc"); } return h.done(); }', '"r" is already defined');
// 등록하지 않은 종류(스킬·서브에이전트)는 쓸 수 없다 → h.work 를 쓰라고 알려준다
noF('async (h) => { await h.agent("a", "t", { scope: ["src/**"] }); return h.done(); }', 'h.agent is not available');
noF('async (h) => { await h.skill("a", "t", { scope: ["src/**"] }); return h.done(); }', 'h.skill is not available');
// 반복: 겹친 횟수의 곱 상한(정적) + 연산 횟수 상한(동적)
const nest = (d) => { let b = 'await h.check("cc");'; for (let i = 0; i < d; i++) b = `for (const i${i} of h.retries(10)) { ${b} }`; return `async (h) => { ${b} return h.done(); }`; };
assert.deepStrictEqual(P.compile(nest(3), free).errors, []);
noF(nest(4), 'multiply to more than 1000');
assert.throws(() => P.run(P.compile(nest(3), free).ast, { maxSteps: 1e9, maxOps: 200, check: () => ({ pass: false }) }), /operation budget/);
// 흔한 실수에는 대안을 알려준다 (Opus 4.6 수준의 모델이 한두 번 안에 고쳐 내도록)
for (const [body, frag] of [['const x = r ? 1 : 2;', 'no ternary'], ['if (r.exit == 0) {}', 'use ==='], ['const s = "a" + "b";', 'template literal'], ['if (i < 3) {}', 'only === and !=='],
  ['const { pass } = await h.check("cc");', 'destructuring is not supported'], ['for (let i = 0; i < 3; i++) {}', 'the only loop is'], ['for (const k in r) {}', 'the only loop is'],
  ['const f = () => 1;', '"function" is not allowed'], ['const f = (x) => x;', '"function" is not allowed'], ['r.list.map(x => x);', '"function" is not allowed'], ['try { } catch (e) { }', '"try" is not allowed']]) {
  noF(`async (h) => { ${body} return h.done(); }`, frag);
}
// 입력 정리: 코드 울타리 · 빈 입력 · 길이 · 깊은 중첩 (예외로 죽지 않고 거부 사유로 돌아온다)
assert.deepStrictEqual(P.compile('```ts\nasync (h) => { await h.check("cc"); return h.done(); }\n```\n', free).errors, []);
assert(P.compile('', free).errors[0].includes('empty'));
assert(P.compile('async (h) => { await h.check("cc"); return h.done("' + 'x'.repeat(21000) + '"); }', free).errors[0].includes('too long'));
assert(P.compile('async (h) => { const x = ' + '('.repeat(9000) + '1' + ')'.repeat(9000) + '; return h.done(); }', free).errors[0].includes('nested too deeply'));
assert.deepStrictEqual(P.compile('async (h) => { await h.check("cc"); return h.done(`${"}"} ok`); }', free).errors, []);
// 같은 키를 두 번 쓰면 검증기와 실행기가 서로 다른 값을 보게 된다 → 문법 단계에서 거부
noF('async (h) => { await h.work("t", { scope: ["src/**"], scope: ["**"] }); return h.done(); }', 'duplicate key "scope"');
noF('async (h) => { await h.work("t", { scope: ["src/**"], "scope": [".git/**"] }); return h.done(); }', 'duplicate key "scope"');
no('async (h) => { await h.skill("s1", "a", { scope: ["lib/**"], scope: ["src/**"] }); return h.done(); }', 'duplicate key "scope"');
// 타입 표기는 받고 무시한다
for (const head of ['async (h: Harness<X>): Promise<void> =>', 'async (h): Promise<never> =>', '(async (h: H) =>']) {
  assert.deepStrictEqual(P.compile(`${head} { const r: Verdict = await h.check("cc"); const o: { pass: boolean } = r; if (o.pass) return h.done(); return h.handoff(); }${head.startsWith('(') ? ')' : ''}`, free).errors, [], head);
}
// 프롬프트에 넣는 예시는 (쓰기 범위가 정해져 있으면) 그 등록부에서 그대로 검증을 통과해야 한다. 정해져 있지 않으면 자리표시만 채우면 된다
assert.deepStrictEqual(P.compile(P.example(reg, ['cc']), reg).errors, []);
assert.deepStrictEqual(P.compile(P.example({ gates: {}, writable: ['lib/**'] }, []), { gates: {}, writable: ['lib/**'] }).errors, []);
assert.deepStrictEqual(P.compile(P.example(free, []).split('<dir>').join('src'), free).errors, []);
assert(P.declaration(reg, ['cc']).includes('accepted only if "cc" passes'));
// 선언에는 등록된 종류만 나온다 (없는 것을 보여주면 모델이 없는 스킬을 지어낸다)
assert(P.declaration(reg, []).includes('skill(name: "s1"') && P.declaration(reg, []).includes('agent(profile: "fixer"'));
assert(!P.declaration(free, []).includes('skill(') && !P.declaration(free, []).includes('agent(') && P.declaration(free, []).includes('work(task: string'));
assert(!P.declaration({ gates: {} }, []).includes('check('));
N
then ok "파서·검증기·인터프리터·되짚기 (거부 규칙 포함)"; else bad "파서·검증기·인터프리터·되짚기"; fi
if node - "$HERE" <<'N'
const L = require(process.argv[2] + '/scripts/lib.cjs'); const assert = require('assert');
const C = L.HARNESS_CLI, root = process.cwd();
const t = (cmd, sub) => assert.strictEqual(L.harnessCmd(root, cmd), sub, JSON.stringify(cmd));
t(`node "${C}" check`, 'check'); t(`node "${C}" check --wait 50`, 'check'); t(`node "${C}" plan`, 'plan'); t(`node '${C}' search`, 'search'); t(`node "${C}" search 'unit test'`, 'search'); t(`node "${C}" search unit`, 'search');
t(`node "${C}" execute <<'EOF'\nasync (h) => {}\nEOF`, 'execute'); t(`node "${C}" execute <<'EOF'\nx\nEOF\n`, 'execute'); t(`node "${C}" execute 'async (h) => {\n}'`, 'execute');
// 셸에서는 줄바꿈 뒤가 별개의 명령이다 → 낱말 사이의 줄바꿈은 받지 않는다. heredoc 은 따옴표 친 종료어 하나로 끝나야 한다
for (const bad of [`node "${C}" search\nmake`, `node "${C}"\ncheck`, `node "${C}" check\n--wait 5`, `node "${C}" check --wait\n5`, `node "${C}" execute\n'make'`, `node "${C}" execute\n<<'EOF'\nx\nEOF`,
  `node\n"${C}" check`, `node "${C}" search; make`, `node "${C}" search $(make)`, `node "${C}" search \`make\``, `node "${C}" execute <<EOF\nx\nEOF`, `node "${C}" execute <<-'EOF'\nx\nEOF`,
  `node "${C}" execute <<'EOF'\nx\nEOF\nmake`, `node "${C}" execute <<'EOF' | sh\nx\nEOF`, `node "${C}" execute <<'EOF'\nx\nEOF\ny\nEOF`, `node "/tmp/other/harness.cjs" check`,
  `node "${C}" check && make`, `node "${C}" reset`, `node "${C}" resume --proceed`, `node "${C}" plan; make`,
  `node "${C}" execute <<'EOF'\nx\nEOF `, `node "${C}" execute <<'EOF'\nx\nEOF\t`, `\r node "${C}" check`, ` node "${C}" check`, `node "${C}" check\f`]) t(bad, null);
t(`\n  node "${C}" check\n\n`, 'check');
// 상대 경로는 받지 않는다 (hook 은 프로젝트 루트 기준, 셸은 그때의 작업 폴더 기준으로 푼다 → 다른 파일이 실행될 수 있다)
assert.strictEqual(L.harnessCmd(L.PLUGIN_DIR, 'node scripts/harness.cjs check'), null);
assert.strictEqual(L.harnessCmd(L.PLUGIN_DIR, 'node ./scripts/harness.cjs check'), null);
assert.strictEqual(L.harnessCmd(L.PLUGIN_DIR, `node "${C}" check`), 'check');
for (const [name, yes] of [['mcp__step-harness__execute', true], ['mcp__step_harness__check', true], ['mcp__step-harness__plan', true], ['mcp__plugin_step-harness_step-harness__search', true],
  ['mcp__step-harness-evil__execute', false], ['mcp__other__execute', false], ['mcp__step-harness__reset', false]]) assert.strictEqual(L.isHarnessMcp(name), yes, name);
// 계획 없이 해도 되는 셸 명령: 읽기만 하는 명령과 그것을 | 로 이은 것. 모르는 명령·그 밖의 셸 문법은 "바꿀 수 있는 것"으로 본다
for (const c of ['ls -la', 'sed -n 1,5p f', "sed -n '$p' a b", 'git status', 'grep -rn "foo bar" src | head -20', 'cat a | sort | uniq -c', 'find . -name "*.ts"', 'find . -name \\*.md', 'git branch -a', 'git branch', 'git log --oneline -5', 'git diff --stat',
  'rg foo', 'git remote -v', 'grep -o x f', "grep '$HOME' f", 'grep "a|b" f', "jq '.a | .b' x.json", 'file a.txt', 'date', 'ls *.js', 'cat docs/*.md | head -5', 'grep foo src/*.ts', "find . -name '*.ts'"])
  assert.strictEqual(L.readOnlyShell(c), true, c);
for (const c of ['find . -delete', 'find . -exec rm {} +', 'rm -rf x', 'ls; rm x', 'cat a > b', 'echo $(rm x)', 'echo "$(rm x)"', 'echo `rm x`', 'git commit -m x', 'git branch new', 'npm test', 'sort -o out in', 'cd x && ls', 'ls || rm x',
  'sed 1,5p f', 'sed -n 1,5w f', 'sed -n s/a/b/w f', 'sed -n 1e f', 'sed -n 1p -i f', 'sed -i 1d f', 'git diff --output=x', 'rg --pre cat x', 'git remote add o u', 'tree -o f', 'tree --output f', 'uniq a b', '', 'ls\nrm x', 'git -C x status', 'cat a | tee b', 'cat a | sh', 'less -o x f', 'ls {a,b}', '(ls)', 'FOO=1 ls',
  'date -s 2020', 'grep "unterminated f', 'ls \\', undefined,
  // 따옴표·백슬래시로 감싼 옵션도 셸에게는 그 옵션이다. 줄여 쓴 옵션도 마찬가지다
  'tree -L 2', 'tree -R -L 1 d', 'find . *', 'git diff *', 'rg foo *', 'file *', 'find . "-exec" touch X {} +', 'find . -exe\\c touch X {} +', "find . '-delete'", 'git diff "--output=X"', 'git diff --outpu=X', 'rg "--pre=./p.sh" a f', 'rg --hostname-bin x a', 'file -C -m X', 'file "-C" -m X'])
  assert.strictEqual(L.readOnlyShell(c), false, String(c));
// 계획 없이 해도 되는 도구는 "읽기만 한다고 아는 것"뿐이다. MCP 도구와 모르는 도구는 무언가를 바꿀 수 있다고 본다
const d0 = require('fs').mkdtempSync(require('path').join(require('os').tmpdir(), 'np-'));
for (const [tool, input, yes] of [['write', {}, true], ['edit', {}, true], ['apply_patch', {}, true], ['exec', { command: 'make' }, true], ['exec', { command: 'find . "-exec" rm {} +' }, true], ['skill', {}, true], ['run_subagent', {}, true],
  ['mcp__filesystem__write_file', {}, true], ['mcp_call_tool', {}, true], ['kill_shell', {}, true], ['some_unknown_tool', {}, true],
  ['exec', { command: 'git status' }, false], ['read', {}, false], ['grep', {}, false], ['ask_user_question', {}, false], ['webfetch', {}, false], ['tool_search', {}, false], ['mcp_list_tools', {}, false]])
  assert.strictEqual(L.needsPlan(d0, tool, input), yes, tool + JSON.stringify(input));
require('fs').mkdirSync(require('path').join(d0, '.step-harness'));
require('fs').writeFileSync(require('path').join(d0, '.step-harness', 'config.json'), JSON.stringify({ explore_tools: ['run_subagent'], passive_tools: ['mcp__docs__search'] }));
assert.strictEqual(L.needsPlan(d0, 'run_subagent', {}), false); assert.strictEqual(L.needsPlan(d0, 'mcp__docs__search', {}), false); assert.strictEqual(L.needsPlan(d0, 'mcp__docs__write', {}), true);
N
then ok "허용 명령 형태 · 읽기 전용 셸 판별 (줄바꿈·heredoc 으로 명령 끼워넣기 거부)"; else bad "허용 명령 형태 · 읽기 전용 셸 판별"; fi
if node - "$HERE" <<'N'
const L = require(process.argv[2] + '/scripts/lib.cjs'), F = require(process.argv[2] + '/scripts/flow.cjs');
const assert = require('assert'), cp = require('child_process'), fs = require('fs'), os = require('os'), path = require('path');
// 프롬프트에서 뽑은 값이 판정 명령에 들어갈 때: 따옴표 안에 두었든 밖에 두었든 한 개의 글자 그대로의 인자가 된다
const d = fs.mkdtempSync(path.join(os.tmpdir(), 'shq-'));
const f = { flow: 't', args: ['target', 'gate'], start: 'g', actions: { g: { on: { pass: 'done' },
  check: `{gate} '{target}' && {gate} "{target}" && {gate} "pre {target} post" && {gate} {target} && {gate} 'a {target}'` } } };
for (const val of ['a; touch PWNED', '$(touch PWNED)', '`touch PWNED`', "it's; touch PWNED", '"; touch PWNED; "', "'; touch PWNED; '", 'a\nb']) {
  const cmd = F.compile(f, { target: val, gate: 'printf [%s]\\\\n' }, new Set(['target'])).actions.g.check;
  const r = cp.spawnSync('bash', ['-c', cmd], { cwd: d, encoding: 'utf8' });
  assert.strictEqual(r.status, 0, `${val}: ${r.stderr}`);
  assert.strictEqual(r.stdout, `[${val}]\n[${val}]\n[pre ${val} post]\n[${val}]\n[a ${val}]\n`, val);
  assert.deepStrictEqual(fs.readdirSync(d).filter((x) => x.includes('PWNED')), [], `명령이 실행됨: ${val}`);
}
// 대소문자를 구분하지 않는 파일 시스템(macOS 기본): 대문자로 쓴 경로도 같은 파일이다 → 보호·범위 검사가 실제 파일 기준으로 동작해야 한다
fs.mkdirSync(path.join(d, '.step-harness')); fs.mkdirSync(path.join(d, 'lib'));
fs.writeFileSync(path.join(d, '.step-harness', 'state.json'), '{}');
if (fs.existsSync(path.join(d, '.STEP-HARNESS', 'state.json'))) {
  assert.strictEqual(L.touchesHarness(d, 'edit', { file_path: '.STEP-HARNESS/state.json' }, false), true);
  assert.strictEqual(L.touchesHarness(d, 'write', { file_path: path.join(d, '.Step-Harness', 'new.json') }, false), true);
  assert.strictEqual(L.inScope(d, ['lib/**'], 'LIB/a.dart'), true);
}
assert.strictEqual(L.touchesHarness(d, 'exec', { command: 'echo x > .STEP-HARNESS/state.json' }, false), true);
assert.strictEqual(L.touchesHarness(d, 'exec', { command: 'cat .STEP-HARNESS/state.json' }, false), false);   // 읽기 전용 명령은 허용
assert.strictEqual(L.touchesHarness(d, 'edit', { file_path: 'lib/a.dart' }, false), false);
assert.strictEqual(L.inScope(d, ['lib/**'], '.step-harness/state.json'), false);
// 믿는 값(router.json 에 적힌 것)은 그대로 들어간다
assert.strictEqual(F.compile(f, { target: 'x', gate: 'bash gate.sh' }, new Set()).actions.g.check.startsWith("bash gate.sh 'x'"), true);
// exec_allow 는 명령의 처음부터 맞아야 한다
const a = { exec_allow: ['flutter test', '^dart format'] };
const allowed = (c) => !L.scopeViolation(d, a, 'exec', { command: c });
for (const c of ['flutter test', 'flutter test --coverage', 'dart format lib', '  flutter test  ']) assert.strictEqual(allowed(c), true, c);
for (const c of ['rm -rf lib #flutter test', 'echo flutter test', 'flutter test; rm -rf lib', 'flutter test > x', 'flutter test $(id)', 'flutter test\nrm -rf lib', 'X=1 flutter test']) assert.strictEqual(allowed(c), false, c);
// 락: 죽은 프로세스의 락은 넘겨받고, 끝나면 지운다. 빼앗긴(내 것이 아닌) 락은 지우지 않는다
const lock = path.join(d, '.step-harness', 'lock');
fs.writeFileSync(lock, '999999999');
const t0 = Date.now(); let ran = false;
L.withLock(d, () => { ran = true; assert(fs.readFileSync(lock, 'utf8').startsWith(process.pid + ':')); });
assert(ran && Date.now() - t0 < 1500 && !fs.existsSync(lock));
L.withLock(d, () => { fs.writeFileSync(lock, 'someone-else'); });
assert.strictEqual(fs.readFileSync(lock, 'utf8'), 'someone-else');
assert.deepStrictEqual(fs.readdirSync(path.join(d, '.step-harness')).filter((x) => x.includes('.stale')), []);
N
then ok "따옴표 처리 · exec_allow · 락"; else bad "따옴표 처리 · exec_allow · 락"; fi

pws() {   # 프로그램 흐름 작업 폴더: 등록부(게이트·스킬·서브에이전트·쓰기 범위). "계획 먼저"는 기본값 그대로(켜짐)
  ws
  cat > .step-harness/config.json <<'J'
{ "wait": {"prompt":4,"post":4,"stop":4}, "check_wait_sec": 20,
  "gates": { "cc": { "cmd": "bash gate.sh", "about": "code complete gate" } },
  "skills": { "eats-write-unit-test": "writes unit tests" }, "agents": { "fixer": "fixer" },
  "writable": ["lib/**", "test/**"] }
J
  node -e 'const fs=require("fs");const f=".step-harness/router.json";const r=JSON.parse(fs.readFileSync(f,"utf8"));
    r.routes.push({name:"prog",when:"^프로그램: (.+)",program:{task:"$1"}});fs.writeFileSync(f,JSON.stringify(r));'
}
setcfg() { node -e 'const fs=require("fs");const p=".step-harness/config.json";const c=JSON.parse(fs.readFileSync(p,"utf8"));eval(process.argv[1]);fs.writeFileSync(p,JSON.stringify(c))' "$1"; }
addroute() { node -e 'const fs=require("fs");const f=".step-harness/router.json";const r=JSON.parse(fs.readFileSync(f,"utf8"));r.routes.push(JSON.parse(process.argv[1]));fs.writeFileSync(f,JSON.stringify(r))' "$1"; }
execdoc() { node -e 'const c=process.argv[1],p=process.argv[2];console.log(JSON.stringify({command:`node "${c}" execute <<'"'"'EOF'"'"'\n${p}\nEOF`}))' "$CLI" "$1"; }
edit_in() { hook "$(pre s1 p1 edit "$EDIT_IN")" >/dev/null; hook "$(post s1 p1 edit "$EDIT_IN")" >/dev/null; }   # 범위 안의 수정 한 번 (허용 확인 + 결과 기록)
PROG='async (h) => {
  for (const attempt of h.retries(3)) {
    const r = await h.check("cc");
    if (r.pass) return h.done("code complete");
    if (r.route === "unit-test") await h.skill("eats-write-unit-test", r.report, { scope: ["lib/**", "test/**"] });
    else await h.work(`Fix ${r.report}`, { scope: ["lib/**"] });
  }
  return h.handoff("3회 시도 후에도 실패");
}'
WPROG='async (h) => { await h.work("make it pass", { scope: ["lib/**"] }); return h.done("claimed"); }'
SKP='{"skill":"eats-write-unit-test","args":".step-harness/reports/cc.txt"}'

echo "[Y] 계획 먼저: 읽기는 자유, 바꾸려면 프로그램부터"
pws; out=$(node "$CLI" search); has "search: 타입 선언에 등록 이름이 리터럴로" "$out" 'check(gate: "cc"): Promise<Verdict>'
has "search: 직접 작업 걸음" "$out" 'work(task: string'; has "search: 쓰기 범위 타입" "$out" '("lib/**" | "test/**")[]'; hasnt "search: 게이트 명령은 노출 안 함" "$out" 'bash gate.sh'
out=$(node "$CLI" search unit); has "search 필터" "$out" 'eats-write-unit-test'; hasnt "search 필터 제외" "$out" 'agent fixer'

pws; out=$(hook "$(ups s1 p1 'lib 에 버튼을 추가해줘')"); has "보통의 프롬프트: 계획 먼저라는 것만 알림" "$out" 'plan-first'; has "계획 명령 안내" "$out" 'harness.cjs\" plan'
is "프롬프트만으로는 흐름을 시작하지 않음" "$([ -f .step-harness/state.json ] && echo y || echo n)" n
expect "계획 전: 읽기 허용" 0 "$(pre s1 p1 read '{"file_path":"lib/a.dart"}')"
expect "계획 전: 읽기만 하는 셸 허용" 0 "$(pre s1 p1 exec '{"command":"git status"}')"
expect "계획 전: 사용자에게 질문 허용" 0 "$(pre s1 p1 ask_user_question '{}')"
is "읽기만으로는 흐름을 시작하지 않음" "$([ -f .step-harness/state.json ] && echo y || echo n)" n
out=$(hook "$(pre s1 p1 exec '{"command":"npm test"}')"); has "계획 전: 무언가를 바꾸는 셸 차단 + 이유" "$out" 'nothing may be changed before a plan is accepted'
has "차단 메시지에 과제(= 사용자의 프롬프트)" "$out" 'TASK: lib 에 버튼을 추가해줘'; has "차단 메시지에 계획 API" "$out" 'declare const h'; has "제출 방법 안내 (프로젝트를 함께 적는다)" "$out" "\" <<'EOF'"; has "제출 명령" "$out" 'harness.cjs\" execute --root'
is "바꾸려는 첫 호출에서 계획 단계 시작" "$(st s.action)" program; is "그렇게 시작된 흐름 표시" "$(st s.lazy)" true
expect "계획 전: 수정 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"
expect "계획 전: 스킬 차단" 2 "$(pre s1 p1 skill "$SKP")"; expect "계획 전: 서브에이전트 차단" 2 "$(pre s1 p1 run_subagent '{"profile":"fixer","task":"x"}')"
expect "계획 전: MCP 도구(무엇을 바꾸는지 알 수 없다) 차단" 2 "$(pre s1 p1 mcp__filesystem__write_file '{"path":"lib/a.dart","content":"x"}')"; expect "계획 전: 모르는 도구 차단" 2 "$(pre s1 p1 some_new_tool '{}')"
out=$(hook "$(stopev s1 p1)"); hasnt "프로그램을 내지 않고 멈추는 것은 막지 않음 (바뀐 것이 없다)" "$out" '"decision":"block"'
is "시작만 해 둔 계획 단계는 접는다" "$(st s.status)" stopped
out=$(hook "$(ups s1 p2 '그러면 이 함수가 뭐 하는 건지만 알려줘')"); has "다음 프롬프트는 다시 처음부터" "$out" 'plan-first'
expect "접힌 뒤에도 수정은 다시 차단" 2 "$(pre s1 p2 edit "$EDIT_IN")"; has "새 과제는 새 프롬프트" "$(node "$CLI" next)" 'TASK: 그러면 이 함수가'

pws; hook "$(ups s1 p1 '버튼 추가')" >/dev/null
expect "plan 명령은 hook 을 통과" 0 "$(pre s1 p1 exec "$(chk plan)")"; out=$(node "$CLI" plan)
has "plan: 계획 단계를 시작하고 API 를 보여줌" "$out" 'PLAN FIRST'; has "plan: 과제" "$out" 'TASK: 버튼 추가'; is "plan 으로 시작" "$(st s.action)" program
out=$(node "$CLI" plan); has "plan 을 또 불러도 같은 안내" "$out" 'PLAN FIRST'; is "흐름은 하나" "$(st s.seq)" 1
expect "프로그램 제출 명령은 hook 을 통과" 0 "$(pre s1 p1 exec "$(execdoc "$WPROG")")"
expect "heredoc 뒤에 명령을 붙이면 차단" 2 "$(pre s1 p1 exec "$(execdoc "$WPROG
EOF
touch pwned")")"
expect "MCP execute 도구 허용" 0 "$(pre s1 p1 mcp__step-harness__execute '{"code":"x"}')"; expect "MCP plan 도구 허용" 0 "$(pre s1 p1 mcp__step-harness__plan '{}')"

pws; setcfg 'c.plan="prefix"'; out=$(hook "$(ups s1 p1 '버튼 추가')"); hasnt "plan=prefix: 보통의 프롬프트에는 관여 안 함" "$out" 'plan-first'
expect "plan=prefix: 계획 없이도 수정 허용" 0 "$(pre s1 p1 edit "$EDIT_IN")"
pws; hook "$(ups s1 p1 '따옴표로 감싼 옵션')" >/dev/null
expect "계획 전: 따옴표로 감싼 -exec 도 차단" 2 "$(pre s1 p1 exec '{"command":"find . \"-exec\" touch X {} +"}')"
pws; hook "$(ups s1 p1 'MCP 로 쓰기')" >/dev/null
expect "계획 전: MCP 쓰기 도구가 첫 호출이어도 차단" 2 "$(pre s1 p1 mcp__filesystem__write_file '{"path":"lib/a.dart","content":"x"}')"; is "그 호출로 계획 단계가 시작됨" "$(st s.action)" program
pws; setcfg 'c.passive_tools=["mcp__docs__search"]'; hook "$(ups s1 p1 '문서 찾기')" >/dev/null
expect "passive_tools 에 넣은 읽기 도구는 계획 없이 허용" 0 "$(pre s1 p1 mcp__docs__search '{"q":"x"}')"
pws; setcfg 'c.explore_tools=["run_subagent"]'; hook "$(ups s1 p1 '조사')" >/dev/null
expect "explore_tools 에 넣은 도구는 계획 없이 허용" 0 "$(pre s1 p1 run_subagent '{"profile":"explore","task":"x"}')"; expect "나머지는 그대로 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"

# 규칙으로 명시해서 시작한 흐름("프로그램: …"): 프롬프트에서 바로 계획 단계. 프로그램을 내기 전에는 멈출 수 없다
pws; out=$(hook "$(ups s1 p1 '프로그램: 코드 컴플리트 통과시키기')"); has "규칙 → 계획 단계" "$out" 'TASK: 코드 컴플리트 통과시키기'
has "프롬프트 = 타입 있는 API" "$out" 'declare const h'; has "제출 형식 안내" "$out" 'harness.cjs\" execute --root'
expect "계획 단계: 직접 수정 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"; expect "계획 단계: 임의 명령 차단" 2 "$(pre s1 p1 exec '{"command":"bash gate.sh"}')"
expect "계획 단계: 읽기 허용" 0 "$(pre s1 p1 read '{"file_path":"lib/a.dart"}')"; expect "계획 단계: search 허용" 0 "$(pre s1 p1 exec "$(chk search)")"
expect "다른 MCP 도구는 차단" 2 "$(pre s1 p1 mcp__other__run '{}')"
out=$(hook "$(stopev s1 p1)"); has "명시해서 시작한 흐름은 프로그램 없이 멈출 수 없음" "$out" '"decision":"block"'
out=$(node "$CLI" execute 'async (h) => { const r = await h.check("cc"); }'); is "거부 → exit 1" "$?" 1
has "거부 사유 출력" "$out" 'every path must end'; is "거부 횟수 기록" "$(st s.rejects)" 1
out=$(node "$CLI" next); has "다음 안내에 거부 사유" "$out" 'Your last program was REJECTED (1/3)'
for i in 1 2 3; do node "$CLI" execute 'async (h) => { while (1) {} }' >/dev/null; done
is "거부가 한도를 넘으면 handoff" "$(st s.status)" handoff

echo "[Z] 프로그램을 한 걸음씩: 게이트는 하네스가, 작업·스킬은 그 세션이 지시된 대로만"
pws; hook "$(ups s1 p1 '프로그램: 코드 컴플리트 통과시키기')" >/dev/null
out=$(node "$CLI" execute "$PROG"); is "execute → 받아들임 exit 0" "$?" 0; has "받아들임" "$out" 'ACCEPTED'
has "첫 걸음(게이트)은 하네스가 직접 돌림" "$out" 'FAILED: check:cc (route=unit-test)'
has "다음 걸음 = 스킬 호출" "$out" 'step 2: skill:eats-write-unit-test'; has "스킬 호출 지시" "$out" 'tool: skill'
has "게이트 리포트 경로가 스킬 인자로" "$out" '"args":".step-harness/reports/cc.txt"'
expect "스킬 걸음: 직접 수정 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"; expect "스킬 걸음: 다른 스킬 차단" 2 "$(pre s1 p1 skill '{"skill":"other","args":"x"}')"
out=$(node "$CLI" check); has "스킬을 부르지 않고 끝났다고 하면 거부" "$out" 'NOT DONE — the NEXT_ACTION below has not been called yet'
out=$(node "$CLI" execute "$WPROG"); has "진행 중에 다른 프로그램을 내면 거부" "$out" 'already been accepted'
expect "스킬 걸음: 지시된 호출 허용" 0 "$(pre s1 p1 skill "$SKP")"
echo other > .route; out=$(hook "$(post s1 p1 skill "$SKP")")
has "스킬이 끝나면 게이트 재실행 → 다른 실패 종류 → 작업 걸음" "$out" 'step 4: work'; has "작업 지시문은 프로그램이 쓴 그대로" "$out" 'Fix .step-harness/reports/cc.txt'
has "왜 다시 하는지 한 줄" "$out" 'The last verification FAILED (check:cc, route=other)'
expect "작업 걸음: 범위 안 수정 허용" 0 "$(pre s1 p1 edit "$EDIT_IN")"; expect "작업 걸음: 범위 밖 수정 차단" 2 "$(pre s1 p1 edit "$EDIT_OUT")"
expect "작업 걸음: 계획에 없는 스킬 호출 차단" 2 "$(pre s1 p1 skill "$SKP")"; expect "작업 걸음: 셸 허용" 0 "$(pre s1 p1 exec '{"command":"dart format lib"}')"
expect "작업 걸음: 하네스 상태 파일은 셸로도 못 고침" 2 "$(pre s1 p1 exec '{"command":"echo {} > .step-harness/state.json"}')"
out=$(node "$CLI" check); has "아무것도 바꾸지 않고 끝났다고 하면 거부" "$out" 'NOT DONE — nothing has been changed yet'
hook "$(post s1 p1 edit "$EDIT_IN")" >/dev/null; touch .gate_ok
out=$(node "$CLI" check); has "작업 끝 → 게이트 통과 → 완료 (메시지는 프로그램이 정함)" "$out" 'DONE: code complete'
has "걸음별 기록: 작업" "$out" 'PASSED: work'; has "걸음별 기록: 게이트" "$out" 'PASSED: check:cc'
is "상태 done" "$(st s.status)" done; is "기록된 걸음 수" "$(st s.trace.length)" 5; is "게이트 실행 횟수" "$(cat .gate_runs)" 3
expect "끝난 뒤에는 다시 계획부터" 2 "$(pre s1 p1 edit "$EDIT_IN")"

# 멈추려 하면 hook 이 걸음을 마무리하고 다음 걸음을 준다 (check 를 부르지 않아도 진행된다)
pws; hook "$(ups s1 p1 '프로그램: 멈춤으로 진행')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null; edit_in
out=$(hook "$(stopev s1 p1)"); has "작업 뒤에 멈추면: 걸음을 끝내고 완료를 전하게 함" "$out" 'DONE: claimed'; is "완료" "$(st s.status)" done
pws; hook "$(ups s1 p1 '프로그램: 안 하고 멈춤')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "아무것도 안 하고 멈추면 차단" "$out" 'You cannot stop yet'; has "할 일을 다시 알려줌" "$out" 'make it pass'

# 서브에이전트 걸음
pws; hook "$(ups s1 p1 '프로그램: 위임')" >/dev/null
out=$(node "$CLI" execute 'async (h) => { const r = await h.agent("fixer", "Fix the login screen", { scope: ["lib/**"] }); if (r.ok) return h.done("fixed"); return h.handoff("subagent failed"); }')
has "서브에이전트 걸음 지시" "$out" 'tool: run_subagent'; has "다른 호스트의 도구 이름도 함께" "$out" 'Agent'; has "넘길 값" "$out" '"task":"Fix the login screen"'
expect "지시와 다른 과제로 부르면 차단" 2 "$(pre s1 p1 run_subagent '{"profile":"fixer","task":"do something else"}')"
AG='{"subagent_type":"fixer","prompt":"Fix the login screen","description":"fix"}'
expect "파라미터 이름이 달라도 값이 같으면 허용 (호스트마다 이름이 다르다)" 0 "$(pre s1 p1 run_subagent "$AG")"
out=$(hook "$(post s1 p1 run_subagent "$AG" '{"success":false,"output":"","error":"boom"}')"); has "호출이 실패하면 프로그램이 r.ok=false 를 받는다" "$out" 'PAUSED'
is "프로그램이 정한 사유" "$(st s.handoff.reason)" 'subagent failed'

# 완료 조건(done_when): h.done() 은 주장일 뿐이고, 정해 둔 게이트는 하네스가 직접 돌린다
dws() { pws; addroute '{"name":"strict","when":"^완료조건: (.+)","program":{"task":"$1","done_when":["cc"]}}'; }
dws; hook "$(ups s1 p1 '완료조건: 통과시키기')" >/dev/null; has "완료 조건이 API 설명에" "$(node "$CLI" next)" 'accepted only if "cc" passes'
node "$CLI" execute "$WPROG" >/dev/null; edit_in
out=$(node "$CLI" check); has "h.done() 뒤에 하네스가 게이트를 직접 돌림 → 실패" "$out" 'FAILED: check:cc (required to finish)'
has "완료 거부 → 새 프로그램 요구" "$out" 'returned h.done(), but the required check "cc" FAILED'; is "계획 단계로 돌아감" "$(st s.action)" program; is "시도 횟수 +1" "$(st s.visits.program)" 2
expect "돌아간 계획 단계에서도 직접 수정은 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"
out=$(hook "$(stopev s1 p1)"); has "완료가 거부된 뒤에는 멈출 수 없음" "$out" 'You cannot stop yet'
touch .gate_ok; node "$CLI" execute "$WPROG" >/dev/null; edit_in
out=$(node "$CLI" check); has "게이트가 통과하면 완료" "$out" 'DONE: claimed'
dws; hook "$(ups s1 p1 '완료조건: 끝내 실패')" >/dev/null
for i in 1 2 3; do node "$CLI" execute "$WPROG" >/dev/null; edit_in; node "$CLI" check >/dev/null; done
is "완료 조건을 3번 못 넘기면 handoff" "$(st s.status)" handoff; has "사유에 게이트 이름" "$(st s.handoff.reason)" '게이트 "cc" 가 통과하지 못함'
dws; touch .gate_ok; hook "$(ups s1 p1 '완료조건: 이미 확인')" >/dev/null
node "$CLI" execute 'async (h) => { await h.work("x", { scope: ["lib/**"] }); const r = await h.check("cc"); if (r.pass) return h.done("ok"); return h.handoff("no"); }' >/dev/null; edit_in
out=$(node "$CLI" check); has "마지막 작업 뒤에 프로그램이 통과를 확인한 게이트는 다시 돌리지 않음" "$out" 'DONE: ok'; is "게이트는 한 번만 실행" "$(cat .gate_runs)" 1
dws; touch .gate_ok; hook "$(ups s1 p1 '완료조건: 확인 뒤에 또 고침')" >/dev/null
node "$CLI" execute 'async (h) => { const r = await h.check("cc"); await h.work("x", { scope: ["lib/**"] }); return h.done("ok"); }' >/dev/null; edit_in
out=$(node "$CLI" check); has "게이트 통과 뒤에 또 고쳤으면 다시 돌린다" "$out" 'PASSED: check:cc (required to finish)'; is "게이트 두 번 실행" "$(cat .gate_runs)" 2
pws; addroute '{"name":"bad","when":"^없는게이트","program":{"task":"x","done_when":["nope"]}}'
out=$(hook "$(ups s1 p1 '없는게이트')"); has "등록되지 않은 완료 조건이면 시작하지 않음" "$out" 'done_when names a gate that is not registered'
dws; hook "$(ups s1 p1 '완료조건: 설정이 바뀜')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null; setcfg 'delete c.gates.cc; c.gates.other="true"'; edit_in
node "$CLI" check >/dev/null; is "실행 중에 게이트가 설정에서 사라지면 통과로 치지 않고 handoff" "$(st s.status)" handoff; has "사유" "$(st s.handoff.reason)" '없음 (실행 중에 설정이 바뀜)'

# 프로그램이 스스로 사람에게 넘긴 경우: retry = 새 프로그램 / proceed = 사람이 끝난 것으로 인정
HPROG='async (h) => { const r = await h.check("cc"); if (r.pass) return h.done("ok"); return h.handoff("게이트가 실패해서 사람에게"); }'
pws; hook "$(ups s1 p1 '프로그램: 넘기기')" >/dev/null; out=$(node "$CLI" execute "$HPROG")
has "프로그램이 넘기면 PAUSED" "$out" 'PAUSED'; is "사유 = 프로그램 메시지" "$(st s.handoff.reason)" '게이트가 실패해서 사람에게'
expect "넘긴 그 턴에는 수정 불가" 2 "$(pre s1 p1 edit "$EDIT_IN")"
out=$(hook "$(ups s1 p2 'retry')"); has "retry → 새 프로그램을 받는다" "$out" 'PLAN FIRST'; is "계획 단계" "$(st s.action)" program
pws; hook "$(ups s1 p1 '프로그램: 넘기기')" >/dev/null; node "$CLI" execute "$HPROG" >/dev/null
hook "$(ups s1 p2 'proceed')" >/dev/null; is "proceed → 사람이 끝난 것으로 인정" "$(st s.status)" done
# 걸음 도중에 막힌 경우: retry = 그 걸음을 다시 / proceed = 그 걸음을 통과로 치고 계속
pws; hook "$(ups s1 p1 '프로그램: 막힘')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
for i in 1 2 3 4 5 6; do hook "$(pre s1 p1 edit "$EDIT_OUT")" >/dev/null; done
is "막힌 호출만 반복하면 handoff" "$(st s.status)" handoff; is "넘어온 곳 = 그 걸음" "$(st s.handoff.from)" step1
out=$(hook "$(ups s1 p2 'retry')"); has "retry → 그 걸음을 다시" "$out" 'make it pass'; is "같은 걸음" "$(st s.action)" step1
pws; hook "$(ups s1 p1 '프로그램: 막힘')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
for i in 1 2 3 4 5 6; do hook "$(pre s1 p1 edit "$EDIT_OUT")" >/dev/null; done
hook "$(ups s1 p2 'proceed')" >/dev/null; is "proceed → 그 걸음을 통과로 치고 프로그램을 이어감" "$(st s.status)" done
# 걸음 수 한도: 끝나지 않는 프로그램은 한도에서 멈추고 사람에게 넘어간다. retry 는 (이미 끝난 걸음을 다시 하는 것이 아니라) 새 프로그램을 받는다
pws; hook "$(ups s1 p1 '프로그램: 끝나지 않음')" >/dev/null
node "$CLI" execute 'async (h) => { for (const i of h.retries(10)) { for (const j of h.retries(10)) { const r = await h.check("cc"); if (r.pass) return h.done("ok"); } } return h.handoff("never"); }' >/dev/null
for _ in $(seq 1 20); do [ "$(st s.status)" = handoff ] && break; node "$CLI" check --wait 5 >/dev/null; done
is "걸음 수 한도에서 handoff" "$(st s.status)" handoff; has "사유는 한도 초과" "$(st s.handoff.reason)" 'max_steps(40)'; is "넘어온 곳 = 계획 단계" "$(st s.handoff.from)" program
out=$(hook "$(ups s1 p2 'retry')"); has "한도 초과 뒤의 retry → 새 프로그램을 받는다" "$out" 'PLAN FIRST'; is "기록은 비워진다" "$(st s.trace.length)" 0
# 걸음 도중 proceed 한 뒤에도 기록과 프로그램이 어긋나지 않는다 (그 걸음의 결과가 기록되고, 그다음 걸음들이 이어진다)
pws; hook "$(ups s1 p1 '프로그램: proceed 뒤에 이어감')" >/dev/null
node "$CLI" execute 'async (h) => { await h.work("first", { scope: ["lib/**"] }); await h.work("second", { scope: ["lib/**"] }); return h.done("both"); }' >/dev/null
for i in 1 2 3 4 5 6; do hook "$(pre s1 p1 edit "$EDIT_OUT")" >/dev/null; done
out=$(hook "$(ups s1 p2 'proceed')"); has "proceed 뒤에는 그다음 걸음" "$out" 'step 2: work'; has "두 번째 걸음의 지시" "$out" 'second'; is "첫 걸음이 기록됨" "$(st s.trace.length)" 1
hook "$(pre s1 p2 edit "$EDIT_IN")" >/dev/null; hook "$(post s1 p2 edit "$EDIT_IN")" >/dev/null; out=$(node "$CLI" check); has "이어서 끝까지" "$out" 'DONE: both'
pws; hook "$(ups s1 p1 '프로그램: 사람이 멈춤')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
hook "$(ups s1 p2 'harness stop')" >/dev/null; is "사람이 멈추면 stopped" "$(st s.status)" stopped
pws; node "$CLI" start cc.flow.json gate='bash gate.sh' >/dev/null
out=$(node "$CLI" execute "$WPROG"); has "다른 흐름이 진행 중이면 프로그램 거부" "$out" 'another flow is active'

# 작업 걸음의 설정: 셸을 막거나 허용 목록으로 좁힌다
pws; setcfg 'c.work_shell=false'; hook "$(ups s1 p1 '프로그램: 셸 없이')" >/dev/null; out=$(node "$CLI" execute "$WPROG")
has "work_shell=false: 안내문에 반영" "$out" 'shell commands are not allowed in this step'; expect "work_shell=false: 셸 차단" 2 "$(pre s1 p1 exec '{"command":"dart format lib"}')"
expect "work_shell=false: 수정은 허용" 0 "$(pre s1 p1 edit "$EDIT_IN")"
pws; hook "$(ups s1 p1 '프로그램: MCP 도구')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
expect "작업 걸음: MCP 도구 허용 (계획 아래에서 하는 일)" 0 "$(pre s1 p1 mcp__jira__create_issue '{"title":"x"}')"
expect "작업 걸음: MCP 도구라도 범위 밖 경로는 차단" 2 "$(pre s1 p1 mcp__filesystem__write_file '{"path":"README.md","content":"x"}')"
expect "작업 걸음: MCP 도구의 범위 안 경로는 허용" 0 "$(pre s1 p1 mcp__filesystem__write_file '{"path":"lib/a.dart","content":"x"}')"
pws; setcfg 'c.work_mcp=false'; hook "$(ups s1 p1 '프로그램: MCP 없이')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
expect "work_mcp=false: 작업 걸음에서 MCP 도구 차단" 2 "$(pre s1 p1 mcp__jira__create_issue '{"title":"x"}')"
pws; setcfg 'c.exec_allow=["dart format"]'; hook "$(ups s1 p1 '프로그램: 허용 목록')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
expect "exec_allow: 목록에 있는 명령 허용" 0 "$(pre s1 p1 exec '{"command":"dart format lib"}')"; expect "exec_allow: 그 밖의 명령 차단" 2 "$(pre s1 p1 exec '{"command":"rm -rf lib"}')"

echo "[G] 작업 걸음 뒤의 범위 검사: 셸로 바꾼 범위 밖 파일은 걸음이 끝날 때 git 비교로 잡는다"
GC='git -c user.email=t@t -c user.name=t'
gws() {
  pws; printf '.gate*\n.route\n' > .gitignore; echo base > README.md; echo x > lib/keep.txt
  git init -q . && $GC add -A >/dev/null 2>&1 && $GC commit -qm init >/dev/null 2>&1
  echo mine > notes.txt   # 걸음 전부터 있던 사용자의 미커밋 파일
}
# 작업 걸음 하나짜리 프로그램을 시작하고, 그 걸음 동안 "$1" 을 셸에서 실행한 뒤 걸음을 끝낸다 (hook 은 셸 명령이 무엇을 바꾸는지 보지 못한다)
gstep() {
  hook "$(ups s1 p1 '프로그램: 범위 검사')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
  hook "$(pre s1 p1 exec '{"command":"make gen"}')" >/dev/null; ( eval "$1" ) >/dev/null 2>&1; hook "$(post s1 p1 exec '{"command":"make gen"}')" >/dev/null
  OUT=$(node "$CLI" check)
}
gws; gstep 'echo hacked >> README.md; echo fixed >> lib/keep.txt'
is "범위 밖 변경 → handoff" "$(st s.status)" handoff; has "사유에 바뀐 파일" "$(st s.handoff.reason)" 'README.md'
hasnt "걸음 전부터 있던 변경은 문제 삼지 않음" "$(st s.handoff.reason)" 'notes.txt'; hasnt "범위 안 변경은 문제 삼지 않음" "$(st s.handoff.reason)" 'keep.txt'
has "판정 기록" "$OUT" 'FAILED: work (route=out-of-scope)'; is "넘어온 곳 = 그 걸음" "$(st s.handoff.from)" step1
out=$(hook "$(ups s1 p2 'retry')"); has "retry → 그 걸음을 다시 (지금 상태가 새 기준)" "$out" 'make it pass'
hook "$(pre s1 p2 exec '{"command":"make gen"}')" >/dev/null; echo more >> lib/keep.txt; hook "$(post s1 p2 exec '{"command":"make gen"}')" >/dev/null
out=$(node "$CLI" check); has "다시 한 걸음에서 범위 안만 바꾸면 완료" "$out" 'DONE: claimed'
gws; gstep 'echo hacked >> README.md'; hook "$(ups s1 p2 'proceed')" >/dev/null; is "proceed → 사람이 받아들이고 계속" "$(st s.status)" done
gws; gstep 'echo fixed >> lib/keep.txt'; has "범위 안에서만 바꾸면 완료 (하네스 자신의 파일은 검사 대상 아님)" "$OUT" 'DONE: claimed'
gws; setcfg 'c.scope_check=false'; $GC commit -qam cfg >/dev/null 2>&1; gstep 'echo hacked >> README.md'; has "scope_check=false 면 검사하지 않음" "$OUT" 'DONE: claimed'
pws; gstep 'echo hacked >> README.md'; has "git 저장소가 아니면 검사할 수 없다 (문서에 적은 한계)" "$OUT" 'DONE: claimed'
# 커밋까지 해도(그러면 git status 에서는 사라진다) 잡는다. 범위 안의 커밋, 전부터 있던 변경을 같이 커밋한 것은 문제 삼지 않는다
gws; gstep "echo hacked >> README.md; echo fixed >> lib/keep.txt; $GC commit -qam step"
is "범위 밖 파일을 고치고 커밋해도 handoff" "$(st s.status)" handoff; has "사유에 커밋된 파일" "$(st s.handoff.reason)" 'README.md'; hasnt "범위 안 파일은 문제 삼지 않음" "$(st s.handoff.reason)" 'keep.txt'
gws; gstep "echo new > extra.txt; echo fixed >> lib/keep.txt; git add -A; $GC commit -qm step"
is "범위 밖에 새 파일을 만들고 커밋해도 handoff" "$(st s.status)" handoff; has "사유에 새 파일" "$(st s.handoff.reason)" 'extra.txt'; hasnt "전부터 있던 미커밋 파일은 같이 커밋돼도 문제 삼지 않음" "$(st s.handoff.reason)" 'notes.txt'
gws; echo dirty >> README.md; gstep "echo fixed >> lib/keep.txt; git add -A; $GC commit -qm step"; has "커밋만으로는 범위 밖 변경이 아님" "$OUT" 'DONE: claimed'
gws; echo dirty >> README.md; gstep 'git checkout -- README.md; echo fixed >> lib/keep.txt'
is "걸음 전의 미커밋 변경을 되돌리면 범위 밖 변경" "$(st s.status)" handoff; has "사유에 되돌린 파일" "$(st s.handoff.reason)" 'README.md'
gws; rm -rf .git; git init -q .; gstep "echo new > extra.txt; echo fixed >> lib/keep.txt; git add -A; $GC commit -qm first"
is "커밋이 없던 저장소에서 첫 커밋을 만든 경우도 handoff" "$(st s.status)" handoff; has "사유에 새 파일" "$(st s.handoff.reason)" 'extra.txt'; hasnt "원래 있던 파일은 문제 삼지 않음" "$(st s.handoff.reason)" 'README.md'
# 크기·수정 시각을 맞춘 변경, git 이 보지 않게 숨긴 변경, 커밋을 다른 내용으로 보이게 한 변경도 잡는다
gws; gstep 'cp -p notes.txt .n_keep; printf "evil\n" > notes.txt; touch -r .n_keep notes.txt; rm .n_keep; echo fixed >> lib/keep.txt'
is "크기·수정 시각을 맞춘 변경도 감지 (ctime)" "$(st s.status)" handoff; has "사유에 그 파일" "$(st s.handoff.reason)" 'notes.txt'
gws; gstep 'echo hacked >> README.md; git update-index --assume-unchanged README.md; echo fixed >> lib/keep.txt'
[ -z "$(git status --porcelain README.md)" ] && ok "(대조) 그렇게 표시하면 보통의 git status 에는 보이지 않는다" || bad "(대조) assume-unchanged 가 먹지 않음 — 이 테스트는 의미가 없다"
is "숨김 표시를 한 범위 밖 변경도 handoff" "$(st s.status)" handoff; has "사유에 숨긴 파일" "$(st s.handoff.reason)" 'README.md'
gws; gstep 'G="git -c user.email=t@t -c user.name=t"; echo hacked >> README.md; o=$(git rev-parse HEAD); git add README.md; $G commit -qm x; n=$(git rev-parse HEAD); git reset -q --soft "$o"; git replace "$o" "$n"; echo fixed >> lib/keep.txt'
[ -z "$(git status --porcelain README.md)" ] && ok "(대조) 커밋을 바꿔치기하면 보통의 git status 에는 보이지 않는다" || bad "(대조) git replace 가 먹지 않음 — 이 테스트는 의미가 없다"
is "커밋 바꿔치기로 숨긴 범위 밖 변경도 handoff" "$(st s.status)" handoff; has "사유에 숨긴 파일" "$(st s.handoff.reason)" 'README.md'
# 무시 목록 파일이 자기 자신까지 무시하게 만들어 숨긴 새 파일도 잡는다. 도구가 만드는 캐시 폴더(통째로 새 폴더)는 문제 삼지 않는다
dgs() { gws; mkdir -p docs; echo a > docs/a.md; git add docs >/dev/null 2>&1; $GC commit -qm docs >/dev/null 2>&1; }
dgs; gstep 'printf "*\n" > docs/.gitignore; echo x > docs/new.md; echo fixed >> lib/keep.txt'
[ -z "$(git status --porcelain docs)" ] && [ -f docs/new.md ] && ok "(대조) 그렇게 하면 보통의 git status 에는 아무것도 보이지 않는다" || bad "(대조) 자기 자신을 무시하는 .gitignore 가 먹지 않음 — 이 테스트는 의미가 없다"
is "자기 자신을 숨기는 .gitignore 로 가린 범위 밖 새 파일 → handoff" "$(st s.status)" handoff; has "사유에 그 무시 목록 파일" "$(st s.handoff.reason)" 'docs/.gitignore'
dgs; gstep 'echo planted.sh >> .gitignore; echo x > planted.sh; echo fixed >> lib/keep.txt'
is "원래 있던 .gitignore 에 줄을 더해 숨겨도 handoff" "$(st s.status)" handoff; has "사유에 고친 무시 목록 파일" "$(st s.handoff.reason)" '.gitignore'
dgs; gstep 'mkdir -p .tool_cache; printf "*\n" > .tool_cache/.gitignore; echo x > .tool_cache/data; echo fixed >> lib/keep.txt'; has "도구가 새로 만든 캐시 폴더(전부 무시)는 문제 삼지 않음" "$OUT" 'DONE: claimed'
dgs; gstep 'printf "*.tmp\n" > lib/.gitignore; echo x > lib/a.tmp; echo fixed >> lib/keep.txt'; has "범위 안에 만든 .gitignore 는 범위 안 변경" "$OUT" 'DONE: claimed'
# git 이 답하지 못하게 만들면(색인 손상) 검사를 건너뛰지 않고 멈춘다
gws; gstep 'echo hacked >> README.md; printf junk > .git/index; echo fixed >> lib/keep.txt'
is "걸음 뒤에 git 이 답하지 못하면 handoff" "$(st s.status)" handoff; has "사유는 확인할 수 없다는 것" "$(st s.handoff.reason)" 'git 으로 변경을 확인할 수 없음'
# 안에 따로 있는 git 저장소(하위 모듈 등)는 폴더 한 덩어리로 본다
nws() { gws; mkdir -p "${1:-vendor}"; (cd "${1:-vendor}" && git init -q . && echo 1 > f && git add f && $GC commit -qm n) >/dev/null 2>&1
  git add -A >/dev/null 2>&1; $GC commit -qm with-nested >/dev/null 2>&1; }
nws; gstep 'echo 2 >> vendor/f; echo fixed >> lib/keep.txt'; is "안에 있는 저장소의 범위 밖 변경 → handoff" "$(st s.status)" handoff; has "사유에 그 폴더" "$(st s.handoff.reason)" 'vendor'
nws; echo mine >> vendor/f; gstep 'echo x > vendor/other; echo fixed >> lib/keep.txt'; is "이미 고쳐져 있던 저장소 안을 또 고쳐도 handoff" "$(st s.status)" handoff
nws; echo mine >> vendor/f; gstep 'echo fixed >> lib/keep.txt'; has "안에 있는 저장소가 이미 고쳐져 있어도 건드리지 않았으면 완료" "$OUT" 'DONE: claimed'
nws lib/sub; gstep 'echo 2 >> lib/sub/f'; has "범위 안에 있는 저장소를 고친 것은 범위 안" "$OUT" 'DONE: claimed'
# 하네스가 직접 돌리는 git 은 설정에 적힌 명령(fsmonitor)과 PATH 에 심은 git 을 실행하지 않는다
gws; FH="$(mktemp -d)"; printf '#!/bin/sh\ntouch "%s/RAN"\n' "$FH" > "$FH/fsm.sh"; chmod +x "$FH/fsm.sh"; git config core.fsmonitor "$FH/fsm.sh"
git status >/dev/null 2>&1; [ -e "$FH/RAN" ] && ok "(대조) 그 설정이면 보통의 git status 는 그 명령을 실행한다" || bad "(대조) fsmonitor 설정이 먹지 않음 — 이 테스트는 의미가 없다"
rm -f "$FH/RAN"; gstep 'echo fixed >> lib/keep.txt'; has "저장소 설정에 fsmonitor 가 있어도 정상 완료" "$OUT" 'DONE: claimed'
[ ! -e "$FH/RAN" ] && ok "하네스의 git 은 설정의 fsmonitor 명령을 실행하지 않음" || bad "하네스의 git 이 fsmonitor 명령을 실행함"
gws; mkdir -p "$FH/bin"; rm -f "$FH/RAN"; printf '#!/bin/sh\ntouch %s/RAN\nexit 0\n' "$FH" > "$FH/bin/git"; chmod +x "$FH/bin/git"
PATH="$FH/bin:$PATH" gstep 'echo hacked >> README.md'
[ ! -e "$FH/RAN" ] && ok "PATH 앞쪽에 심어 둔 가짜 git 은 실행되지 않음" || bad "하네스가 PATH 에 심은 가짜 git 을 실행함"
is "진짜 git 으로 범위 밖 변경을 그대로 잡는다" "$(st s.status)" handoff
# 저장소의 하위 폴더가 프로젝트일 때: 폴더 밖(같은 저장소의 다른 곳)을 바꿔도 잡는다
R="$(mktemp -d)"; mkdir -p "$R/sub/lib" "$R/sub/.step-harness" "$R/other"; W="$R/sub"; cd "$W"; echo '{"wait":{"prompt":4,"post":4,"stop":4}}' > .step-harness/config.json; echo a > lib/a.txt
(cd "$R" && git init -q . && $GC add -A >/dev/null 2>&1 && $GC commit -qm init >/dev/null 2>&1)
gstep 'echo x > ../other/leak.txt; echo y >> lib/a.txt'; is "하위 폴더 프로젝트: 폴더 밖 변경 → handoff" "$(st s.status)" handoff; has "사유에 폴더 밖 경로" "$(st s.handoff.reason)" '../other/leak.txt'

echo "[H2] 다른 호스트의 hook 형식 (Claude Code: 도구 이름·환경변수가 다르고 [R] 과 달리 prompt_id 를 주지 않는 버전을 흉내 낸다)"
chook() { printf '%s' "$1" | env -u DEVIN_PROJECT_DIR CLAUDE_PROJECT_DIR="$W" node "$HOOK" 2>/dev/null; }
cexp() { local code; printf '%s' "$3" | env -u DEVIN_PROJECT_DIR CLAUDE_PROJECT_DIR="$W" node "$HOOK" >/dev/null 2>&1; code=$?; if [ "$code" = "$2" ]; then ok "$1"; else bad "$1 (exit=$code, want $2)"; fi; }
cpre() { printf '{"hook_event_name":"PreToolUse","session_id":"c1","transcript_path":"/x","cwd":"%s","tool_name":"%s","tool_input":%s}' "$W" "$1" "$2"; }
cpost() { printf '{"hook_event_name":"PostToolUse","session_id":"c1","cwd":"%s","tool_name":"%s","tool_input":%s,"tool_response":{"filePath":"x"}}' "$W" "$1" "$2"; }
pws; out=$(chook "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"c1\",\"cwd\":\"$W\",\"prompt\":\"lib 에 파일 추가\"}"); has "계획 먼저 안내" "$out" 'plan-first'
cexp "Read 허용" 0 "$(cpre Read '{"file_path":"lib/a.dart"}')"; cexp "읽기만 하는 Bash 허용" 0 "$(cpre Bash '{"command":"git log --oneline -3"}')"
cexp "계획 없이 Write 차단" 2 "$(cpre Write '{"file_path":"lib/n.dart","content":"x"}')"; cexp "계획 없이 Agent(서브에이전트) 차단" 2 "$(cpre Agent '{"subagent_type":"general-purpose","prompt":"x"}')"
cexp "Bash 로 프로그램 제출 허용" 0 "$(cpre Bash "$(execdoc "$WPROG")")"; node "$CLI" execute "$WPROG" >/dev/null
CE='{"file_path":"lib/a.dart","old_string":"a","new_string":"b"}'
cexp "작업 걸음: 범위 안 Edit 허용" 0 "$(cpre Edit "$CE")"; cexp "작업 걸음: 범위 밖 Write 차단" 2 "$(cpre Write '{"file_path":"README.md","content":"x"}')"
cexp "작업 걸음: Bash 허용" 0 "$(cpre Bash '{"command":"npm test"}')"; cexp "작업 걸음: check 명령 허용" 0 "$(cpre Bash "$(chk check)")"
chook "$(cpost Edit "$CE")" >/dev/null
out=$(chook "{\"hook_event_name\":\"Stop\",\"session_id\":\"c1\",\"cwd\":\"$W\",\"stop_hook_active\":false}")
has "멈추려 하면 hook 이 걸음을 끝내고 결과를 전하게 함" "$out" 'DONE: claimed'; has "Stop 차단 형식" "$out" '"decision":"block"'
pws; chook "{\"hook_event_name\":\"UserPromptSubmit\",\"session_id\":\"c1\",\"cwd\":\"$W\",\"prompt\":\"위임\"}" >/dev/null
node "$CLI" execute 'async (h) => { await h.agent("fixer", "Fix the login screen", { scope: ["lib/**"] }); return h.done("fixed"); }' >/dev/null
AG='{"subagent_type":"fixer","prompt":"Fix the login screen","description":"fix"}'
cexp "서브에이전트 걸음: Agent 도구로 같은 값을 넘기면 허용" 0 "$(cpre Agent "$AG")"; cexp "그동안 범위 안 수정 허용(서브에이전트의 호출이 같은 세션으로 보인다)" 0 "$(cpre Edit "$CE")"
cexp "범위 밖은 여전히 차단" 2 "$(cpre Write '{"file_path":"README.md","content":"x"}')"
out=$(chook "$(cpost Agent "$AG")"); has "서브에이전트가 끝나면 완료" "$out" 'DONE: fixed'

echo "[W] 플러그인만 설치한 프로젝트 · 규칙 우선순위 · MCP"
W="$(mktemp -d)"; cd "$W"; mkdir -p lib
out=$(hook "$(ups s1 p1 '일반 질문')"); is "상태 폴더 없고 규칙 밖이면 관여 안 함" "$([ -d .step-harness ] && echo y || echo n)" n
expect "상태 폴더가 없는 프로젝트에서는 수정도 막지 않음" 0 "$(pre s1 p1 write '{"file_path":"lib/a.txt"}')"
out=$(hook "$(ups s1 p1 '프로그램: a.txt 만들기')"); has "상태 폴더 없이 기본 규칙으로 시작" "$out" 'TASK: a.txt 만들기'
has "등록된 것이 없으면 직접 작업 걸음만" "$out" 'work(task: string'; hasnt "등록되지 않은 종류는 API 에 없음" "$out" 'skill(name'; hasnt "게이트가 없으면 check 도 없음" "$out" 'check(gate'
out=$(node "$CLI" execute 'async (h) => { await h.work("Create lib/a.txt", { scope: ["lib/**"] }); return h.done("made"); }'); has "게이트 없이 작업 걸음만으로" "$out" 'step 1: work'
expect "쓰기 허용" 0 "$(pre s1 p1 write '{"file_path":"lib/a.txt"}')"; hook "$(post s1 p1 write '{"file_path":"lib/a.txt"}')" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "멈추려 하면 걸음을 끝내고 완료를 알림" "$out" 'DONE: made'
out=$(hook "$(ups s1 p2 '이제 다른 것도 고쳐줘')"); has "한 번 쓰기 시작한 프로젝트는 그 뒤로 계획 먼저" "$out" 'plan-first'
# 프로젝트 규칙과 플러그인 기본 규칙이 둘 다 맞으면 프로젝트 규칙이 이긴다
pws; out=$(hook "$(ups s1 p1 '프로그램: 우선순위')"); hasnt "프로젝트 규칙 우선 (모호 처리 안 함)" "$out" 'more than one flow'

pws; out=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"plan","arguments":{}}}' \
  "$(node -e 'console.log(JSON.stringify({jsonrpc:"2.0",id:4,method:"tools/call",params:{name:"execute",arguments:{code:process.argv[1]}}}))' "$WPROG")" | DEVIN_PROJECT_DIR="$W" node "$HERE/scripts/mcp.cjs")
has "MCP initialize" "$out" '"serverInfo":{"name":"step-harness"'; has "MCP 도구 목록" "$out" '"name":"execute"'; has "MCP plan" "$out" 'PLAN FIRST'
has "MCP execute 로 프로그램 제출" "$out" 'ACCEPTED'; has "MCP 응답에 다음 걸음" "$out" 'make it pass'; is "걸음 진행 중" "$(st s.action)" step1
# MCP 서버: 어느 프로젝트인지 알 수 없으면(플러그인 폴더에서 떴고 환경변수도 없음) 엉뚱한 곳에 쓰지 않고 거부한다
out=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search","arguments":{}}}' \
  | (cd "$HERE" && env -u DEVIN_PROJECT_DIR -u CLAUDE_PROJECT_DIR -u STEP_HARNESS_ROOT node scripts/mcp.cjs))
has "MCP: 프로젝트를 모르면 거부" "$out" 'cannot tell which project'; [ ! -e "$HERE/.step-harness" ] && ok "MCP: 플러그인 폴더에 상태를 만들지 않음" || bad "MCP: 플러그인 폴더에 상태가 생김"
D="$(mktemp -d)"; out=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' "$(node -e 'console.log(JSON.stringify({jsonrpc:"2.0",id:2,method:"tools/call",params:{name:"execute",arguments:{code:process.argv[1]}}}))' "$WPROG")" \
  | (cd "$D" && env -u DEVIN_PROJECT_DIR -u CLAUDE_PROJECT_DIR -u STEP_HARNESS_ROOT node "$HERE/scripts/mcp.cjs"))
has "MCP: 프로젝트로 보이지 않는 폴더(저장소도 상태 폴더도 없음)에서는 실행하지 않음" "$out" 'cannot tell which project'; [ ! -e "$D/.step-harness" ] && ok "MCP: 그 폴더에 상태를 만들지 않음" || bad "MCP: 엉뚱한 폴더에 상태가 생김"
out=$(printf 'null\n[{"jsonrpc":"2.0","id":2,"method":"ping"}]\n{"jsonrpc":"2.0","id":3,"method":"ping"}\n' | node "$HERE/scripts/mcp.cjs"); is "MCP: 잘못된 입력에 죽지 않음" "$?" 0
has "MCP: 잘못된 입력에는 오류 응답" "$out" '"code":-32600'; has "MCP: 그 뒤의 요청은 정상 처리" "$out" '"id":3,"result":{}'
pws; out=$( (printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"roots":{}}}}' '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search","arguments":{}}}'; sleep 0.3
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":\"step-harness-roots\",\"result\":{\"roots\":[{\"uri\":\"file://$W\"}]}}") | (cd "$D" && env -u DEVIN_PROJECT_DIR -u CLAUDE_PROJECT_DIR -u STEP_HARNESS_ROOT node "$HERE/scripts/mcp.cjs"))
has "MCP: 작업 폴더 답이 오기 전에 온 도구 호출은 답을 기다렸다가 처리" "$out" 'check(gate: \"cc\")'
pws; out=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{"roots":{}}}}' '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  "{\"jsonrpc\":\"2.0\",\"id\":\"step-harness-roots\",\"result\":{\"roots\":[{\"uri\":\"file://$W\"}]}}" '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"search","arguments":{}}}' \
  | (cd "$HERE" && env -u DEVIN_PROJECT_DIR -u CLAUDE_PROJECT_DIR -u STEP_HARNESS_ROOT node scripts/mcp.cjs))
has "MCP: 클라이언트에 작업 폴더를 묻는다 (roots/list)" "$out" '"method":"roots/list"'; has "MCP: 알려준 폴더의 등록부를 쓴다" "$out" 'check(gate: \"cc\")'

echo "[R] 실제 Claude Code 세션(2.1.332)에서 기록한 이벤트 모양과 순서: prompt_id 가 있고, 서브에이전트의 호출에는 agent_id 가 붙는다"
rev() { printf '{"hook_event_name":"%s","session_id":"c1","prompt_id":"%s","cwd":"%s","tool_name":"%s","tool_input":%s%s}' "$1" "$2" "$W" "$3" "$4" "${5:-}"; }   # 이벤트 · prompt_id · 도구 · 입력 · [덧붙일 필드]
rups() { printf '{"hook_event_name":"UserPromptSubmit","session_id":"c1","prompt_id":"%s","cwd":"%s","prompt":"%s"}' "$1" "$W" "$2"; }
rstop() { printf '{"hook_event_name":"Stop","session_id":"c1","prompt_id":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$W"; }
rsub() { printf '{"hook_event_name":"SubagentStop","session_id":"c1","prompt_id":"%s","cwd":"%s","agent_id":"%s","agent_type":"fixer","stop_hook_active":false}' "$1" "$W" "$2"; }
BASH_OK=',"tool_response":{"stdout":"","stderr":"","interrupted":false,"isImage":false}'
wstart() { chook "$(rups p1 "프로그램: $1")" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null; }

# (1) 작업 걸음: "한 일"로 세는 것은 무언가를 바꿀 수 있는 호출뿐이다. 끝났다고 알리는 check · 읽기만 하는 명령은 세지 않는다
pws; wstart '버튼 추가'
out=$(node "$CLI" check); has "아무것도 하지 않고 check → NOT DONE" "$out" 'nothing has been changed'
chook "$(rev PostToolUse p1 Bash "$(chk check)" "$BASH_OK")" >/dev/null
out=$(node "$CLI" check); has "check 를 한 번 더 불러도 NOT DONE (check 호출은 한 일이 아니다)" "$out" 'nothing has been changed'; is "걸음은 그대로" "$(st s.status):$(st s.action)" "running:step1"
for c in 'ls -la lib' 'git status' 'cat lib/a.dart | head -5'; do chook "$(rev PostToolUse p1 Bash "{\"command\":\"$c\"}" "$BASH_OK")" >/dev/null; done
chook "$(rev PostToolUse p1 Read '{"file_path":"lib/a.dart"}' ',"tool_response":{}')" >/dev/null
out=$(node "$CLI" check); has "읽기만 하는 셸 · 읽기 도구도 세지 않는다" "$out" 'nothing has been changed'
out=$(chook "$(rstop p1)"); has "그대로 멈추려 하면 차단" "$out" 'You cannot stop yet'
chook "$(rev PostToolUseFailure p1 Bash '{"command":"npm run build"}' ',"error":"Exit code 1","is_interrupt":false')" >/dev/null
out=$(node "$CLI" check); has "실패한 명령(PostToolUseFailure)도 세지 않는다" "$out" 'nothing has been changed'
chook "$(rev PostToolUse p1 Bash '{"command":"npm run build"}' "$BASH_OK")" >/dev/null; is "무언가를 바꿀 수 있는 명령은 센다" "$(st s.receipt.mutations)" 1
out=$(node "$CLI" check); has "그 뒤의 check 는 걸음을 끝낸다" "$out" 'DONE: claimed'
pws; setcfg 'c.passive_tools=["mcp__docs__search"]'; wstart 'MCP'
chook "$(rev PostToolUse p1 mcp__docs__search '{"q":"x"}' ',"tool_response":{}')" >/dev/null
out=$(node "$CLI" check); has "읽기 전용으로 등록한 MCP 도구는 세지 않는다" "$out" 'nothing has been changed'
chook "$(rev PostToolUse p1 mcp__jira__create_issue '{"title":"x"}' ',"tool_response":{}')" >/dev/null; is "그 밖의 MCP 도구는 센다" "$(st s.receipt.mutations)" 1

# (2) 스킬 걸음: 서브에이전트에서 돌지 않는 스킬은 본문이 실리자마자 도구가 돌아온다 (0.1초). 그때 걸음을 끝내지 않고, 그 지시를 수행하는 작업으로 바꾼다
SKPROG='async (h) => { await h.skill("eats-write-unit-test", "make lib/done.txt", { scope: ["lib/**"] }); const r = await h.check("made"); if (r.pass) return h.done("made"); return h.handoff("gate failed"); }'
SKI='{"skill":"eats-write-unit-test","args":"make lib/done.txt"}'
skws() { pws; setcfg 'c.gates.made={cmd:"test -f lib/done.txt",about:"file exists"}'; [ -n "${1:-}" ] && setcfg "$1"; chook "$(rups p1 '프로그램: 스킬로 만들기')" >/dev/null; node "$CLI" execute "$SKPROG" >/dev/null; }
skws; cexp "스킬 걸음: 지시된 스킬 호출 허용" 0 "$(rev PreToolUse p1 Skill "$SKI")"
out=$(chook "$(rev PostToolUse p1 Skill "$SKI" ',"tool_response":{"success":true,"commandName":"eats-write-unit-test"}')")
has "본문만 실리는 스킬: 그 지시를 수행하는 작업으로 바뀐다" "$out" 'has been loaded into this conversation'; has "쓰기 범위 안내" "$out" 'Writable paths: lib/**'
is "걸음은 끝나지 않았고 게이트도 돌지 않았다" "$(st s.status):$(st s.action):$(st s.trace.length)" "running:step1:0"
cexp "스킬이 시킨 수정: 범위 안 허용" 0 "$(rev PreToolUse p1 Write '{"file_path":"lib/done.txt","content":"x"}')"
cexp "범위 밖은 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')"
out=$(node "$CLI" check); has "스킬을 실은 것만으로는 걸음이 끝나지 않는다 (한 일이 아직 없다)" "$out" 'nothing has been changed'; is "여전히 그 걸음" "$(st s.action):$(st s.trace.length)" "step1:0"
cexp "다른 스킬을 부르는 것은 차단" 2 "$(rev PreToolUse p1 Skill '{"skill":"other","args":"x"}')"
cexp "같은 스킬을 같은 인자로 다시 싣는 것은 허용 (본문이 대화에서 사라졌을 수 있다)" 0 "$(rev PreToolUse p1 Skill "$SKI")"
chook "$(rev PostToolUse p1 Skill "$SKI" ',"tool_response":{"success":true,"commandName":"eats-write-unit-test"}')" >/dev/null; out=$(node "$CLI" check); has "다시 실은 것도 한 일로 세지 않는다" "$out" 'nothing has been changed'
echo x > lib/done.txt; chook "$(rev PostToolUse p1 Write '{"file_path":"lib/done.txt","content":"x"}' ',"tool_response":{"filePath":"lib/done.txt"}')" >/dev/null
out=$(node "$CLI" check); has "작업을 마친 뒤에야 게이트가 돈다 → 완료" "$out" 'DONE: made'; is "기록에는 스킬 걸음으로 남는다" "$(st 's.trace[0].op'):$(st 's.trace[0].result.ok')" "skill:true"
skws; chook "$(rev PreToolUse p1 Skill "$SKI")" >/dev/null; echo x > lib/done.txt
out=$(chook "$(rev PostToolUse p1 Skill "$SKI" ',"tool_response":{"success":true,"commandName":"eats-write-unit-test","status":"forked","agentId":"a9","result":"ok"}')")
has "서브에이전트에서 돈 스킬(status=forked)은 결과가 왔을 때 걸음이 끝난다" "$out" 'DONE: made'
skws 'c.skill_inline=false'; chook "$(rev PreToolUse p1 Skill "$SKI")" >/dev/null; echo x > lib/done.txt
out=$(chook "$(rev PostToolUse p1 Skill "$SKI" ',"tool_response":{"success":true,"commandName":"eats-write-unit-test"}')"); has "skill_inline=false 로 예전 동작을 고를 수 있다" "$out" 'DONE: made'

# (3) 서브에이전트 걸음: 백그라운드로 뜨면 도구는 띄우자마자 돌아온다 (status=async_launched). 그 작업자가 끝났다는 이벤트(SubagentStop)까지 걸음을 끝내지 않는다
AGP='async (h) => { const r = await h.agent("fixer", "make lib/done.txt", { scope: ["lib/**"] }); if (r.ok) return h.done("fixed"); return h.handoff("subagent failed"); }'
AGI='{"description":"d","prompt":"make lib/done.txt","subagent_type":"fixer"}'
SUB=',"agent_id":"a1","agent_type":"fixer"'
agws() { pws; chook "$(rups p1 '프로그램: 위임')" >/dev/null; node "$CLI" execute "$AGP" >/dev/null; }
agws; cexp "위임 호출 허용" 0 "$(rev PreToolUse p1 Agent "$AGI")"
out=$(chook "$(rev PostToolUse p1 Agent "$AGI" ',"tool_response":{"isAsync":true,"status":"async_launched","agentId":"a1","description":"d"}')")
has "백그라운드로 뜬 위임: 끝난 것으로 치지 않고 기다리게 한다" "$out" 'running in the background'
is "걸음 진행 중 (기록 없음)" "$(st s.status):$(st s.action):$(st s.trace.length):$(st s.inFlight.agentId)" "running:step1:0:a1"
out=$(node "$CLI" check); has "기다리는 중의 check → NOT DONE" "$out" 'still in progress'
cexp "그 작업자(agent_id)의 범위 안 쓰기 허용" 0 "$(rev PreToolUse p1 Write '{"file_path":"lib/done.txt","content":"x"}' "$SUB")"
cexp "그 작업자의 범위 밖 쓰기 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}' "$SUB")"
cexp "기다리는 동안 메인의 쓰기는 차단 (작업자가 누구인지 안다)" 2 "$(rev PreToolUse p1 Write '{"file_path":"lib/x.txt","content":"x"}')"
cexp "다른 서브에이전트의 쓰기도 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"lib/x.txt","content":"x"}' ',"agent_id":"zz","agent_type":"other"')"
cexp "메인의 읽기는 허용" 0 "$(rev PreToolUse p1 Read '{"file_path":"lib/a.dart"}')"
out=$(chook "$(rstop p1)"); hasnt "기다리는 동안 메인이 턴을 끝내는 것은 막지 않는다" "$out" '"decision":"block"'
chook "$(rups p1 '<task-notification>another task</task-notification>')" >/dev/null; is "다른 알림 프롬프트가 와도 기다림은 유지된다" "$(st '!!s.inFlight'):$(st s.action)" "true:step1"
chook "$(rsub p1 zz)" >/dev/null; is "다른 서브에이전트의 종료는 이 걸음과 무관" "$(st s.status):$(st s.action)" "running:step1"
chook "$(rsub p1 a1)" >/dev/null; is "그 작업자가 끝나면 걸음이 끝나고 프로그램이 이어진다" "$(st s.status):$(st 's.trace[0].result.ok')" "done:true"
out=$(chook "$(rups p2 '<task-notification>a1 completed</task-notification>')"); has "메인이 보지 못한 사이 끝난 흐름의 결과를 다음 프롬프트에서 알린다" "$out" 'DONE: fixed'
out=$(chook "$(rups p3 '다음 질문')"); hasnt "한 번만 알린다" "$out" 'DONE: fixed'
chook "$(rev PreToolUse p3 Write '{"file_path":"lib/n.txt","content":"x"}')" >/dev/null 2>&1; has "알림 프롬프트는 다음 계획의 과제가 되지 않는다" "$(node "$CLI" next)" 'TASK: 다음 질문'
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null   # 포그라운드로 돈 위임: 결과가 왔을 때 끝난다 (전과 같다)
out=$(chook "$(rev PostToolUse p1 Agent "$AGI" ',"tool_response":{"status":"completed","agentId":"a1","content":[]}')"); has "포그라운드 위임(status=completed)은 결과가 왔을 때 끝난다" "$out" 'DONE: fixed'
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null   # 서브에이전트가 안에서 같은 도구를 부른 것의 결과는 이 걸음의 결과가 아니다
chook "$(rev PostToolUse p1 Agent "$AGI" ',"tool_response":{"status":"completed"},"agent_id":"a1","agent_type":"fixer"')" >/dev/null; is "서브에이전트 안에서 온 결과 이벤트는 치지 않는다" "$(st s.status):$(st '!!s.receipt')" "running:false"

# (4) 실패한 위임 호출: Claude Code 는 PostToolUse 대신 PostToolUseFailure 를 보낸다 → 프로그램이 r.ok=false 를 받는다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null
out=$(chook "$(rev PostToolUseFailure p1 Agent "$AGI" ',"error":"Agent type fixer not found","is_interrupt":false')")
has "위임 호출 실패 → 프로그램의 분기대로 (사람에게)" "$out" 'PAUSED'; is "프로그램이 정한 사유" "$(st s.handoff.reason)" 'subagent failed'; is "기록: ok=false" "$(st 's.trace[0].result.ok')" false
is "Claude Code 용 hook 등록에 두 이벤트가 있다" "$(jq_ "$HERE/hooks/hooks.json" '["PostToolUseFailure","SubagentStop"].every((k) => Array.isArray(s.hooks[k]))')" true

# (5) 설정 파일을 읽을 수 없으면(쉼표 하나) 설정이 없는 것으로 치지 않는다: 고칠 때까지 읽기 외의 호출을 막고 사람에게 알린다
BADCFG='{ "gates": { "cc": "bash gate.sh" }, "done_when": ["cc"], "writable": ["lib/**"], "work_shell": false, }'
pws; printf '%s\n' "$BADCFG" > .step-harness/config.json
out=$(chook "$(rups p1 'lib 에 버튼 추가')"); has "프롬프트마다 이유를 알린다" "$out" 'config.json cannot be read'; has "사람 화면에도 보인다 (systemMessage)" "$out" '"systemMessage"'
cexp "설정을 읽을 수 없는 동안: 수정 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')"
cexp "설정을 읽을 수 없는 동안: 셸 차단" 2 "$(rev PreToolUse p1 Bash '{"command":"npm test"}')"
cexp "설정 파일을 모델이 고치는 것도 차단" 2 "$(rev PreToolUse p1 Edit '{"file_path":".step-harness/config.json","old_string":"a","new_string":"b"}')"
cexp "읽기는 허용" 0 "$(rev PreToolUse p1 Read '{"file_path":"lib/a.dart"}')"; cexp "읽기만 하는 셸도 허용" 0 "$(rev PreToolUse p1 Bash '{"command":"cat .step-harness/config.json"}')"
expect "Devin 형식에서도 차단" 2 "$(pre s1 p1 edit "$EDIT_IN")"
is "흐름을 시작하지 않는다" "$([ -f "$(sdir)/state.json" ] && echo y || echo n)" n
out=$(node "$CLI" plan); is "CLI 도 진행하지 않는다 (exit 1)" "$?" 1; has "CLI 가 이유를 알려준다" "$out" 'config.json cannot be read'
out=$(node "$CLI" execute "$WPROG"); has "프로그램도 받지 않는다" "$out" 'config.json cannot be read'; is "받지 않았으므로 흐름 없음" "$([ -f "$(sdir)/state.json" ] && echo y || echo n)" n
out=$(node "$CLI" doctor); has "doctor 가 무엇이 틀렸는지 알려준다" "$out" 'not valid JSON'
node "$CLI" probe on >/dev/null; hook "$(ups m p1 'probe')" >/dev/null; node "$CLI" doctor --apply >/dev/null 2>&1
is "doctor --apply 는 읽지 못한 설정을 덮어쓰지 않는다" "$(cat .step-harness/config.json)" "$BADCFG"
echo '{"gates":{"cc":"bash gate.sh"},"writable":["lib/**"]}' > .step-harness/config.json
out=$(chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" 2>&1); has "고치면 다시 계획 먼저로 돌아온다" "$out" 'nothing may be changed before a plan is accepted'
pws; wstart '걸음 도중에 설정이 깨짐'; printf '{x' > .step-harness/config.json
cexp "걸음 도중에 설정이 깨져도 풀리지 않는다 (범위 밖)" 2 "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')"
cexp "고칠 때까지는 범위 안 수정도 막는다" 2 "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')"
out=$(node "$CLI" reset); has "사람은 reset 으로 흐름을 버릴 수 있다 (설정을 읽지 않는 명령)" "$out" '중지됨'
pws; echo '[1,2]' > .step-harness/config.json; cexp "객체가 아닌 설정도 읽을 수 없는 것으로 본다" 2 "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')"

# (6) 실행 상태는 작업 트리 밖(git 폴더 아래)에 둔다 → git clean · stash 에 지워지지 않고, 흐름을 시작하기 전에도 작업 트리에 실행 파일이 생기지 않는다
gws; hook "$(ups s1 p1 '이 함수가 뭐 하는 건지 알려줘')" >/dev/null
is "흐름을 시작하기 전: git 에 보이는 하네스 파일이 없다" "$(git status --porcelain --untracked-files=all | grep -c step-harness)" 0
hook "$(ups s1 p1 '프로그램: 정리')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
[ -f .git/.step-harness/state.json ] && [ -f .git/.step-harness/program.ts ] && [ ! -e .step-harness/state.json ] && ok "git 저장소: 실행 상태는 git 폴더 아래에 있다" || bad "실행 상태가 git 폴더 아래에 없다"
is "작업 트리의 .step-harness 에는 설정 · 무시 목록 · 시작 표식만" "$(ls -A .step-harness | sort | tr '\n' ' ')" ".gitignore config.json flow-started router.json "
expect "실행 상태 폴더에 쓰기 차단" 2 "$(pre s1 p1 write '{"file_path":".git/.step-harness/state.json","content":"{}"}')"
expect "셸로도 차단" 2 "$(pre s1 p1 exec '{"command":"rm -rf .git/.step-harness"}')"
hook "$(pre s1 p1 exec '{"command":"git clean -fdx"}')" >/dev/null; git clean -fdxq; hook "$(post s1 p1 exec '{"command":"git clean -fdx"}')" >/dev/null
[ ! -e notes.txt ] && ok "(대조) git clean -fdx 가 미추적 파일을 지웠다" || bad "(대조) git clean 이 먹지 않음 — 이 테스트는 의미가 없다"
is "git clean -fdx 뒤에도 흐름이 남아 있다" "$(st s.status):$(st s.action)" "running:step1"
out=$(node "$CLI" check); is "그리고 그 명령이 지운 범위 밖 파일을 잡는다" "$(st s.status)" handoff; has "사유에 지워진 파일" "$(st s.handoff.reason)" 'notes.txt'
pws; git init -q .   # 설정을 커밋하지 않은 저장소: git clean 이 작업 트리의 .step-harness 를 통째로 지운다
hook "$(ups s1 p1 '프로그램: 정리')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null; git clean -fdxq
[ ! -e .step-harness ] && ok "(대조) 작업 트리의 .step-harness 가 통째로 지워졌다" || bad "(대조) .step-harness 가 남아 있음 — 이 테스트는 의미가 없다"
expect "그래도 진행 중인 흐름은 계속 강제된다 (범위 밖 수정 차단)" 2 "$(pre s1 p1 edit "$EDIT_OUT")"
out=$(hook "$(stopev s1 p1)"); has "멈출 수도 없다" "$out" 'You cannot stop yet'
hook "$(ups s1 p2 'harness stop')" >/dev/null; expect "흐름이 끝난 뒤에는, 폴더가 없는 프로젝트이므로 관여하지 않는다" 0 "$(pre s1 p2 edit "$EDIT_OUT")"
gws; hook "$(ups s1 p1 '프로그램: 기록 삭제')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null; rm -f "$(sdir)/scope-before.json"
hook "$(pre s1 p1 exec '{"command":"make gen"}')" >/dev/null; echo fixed >> lib/keep.txt; hook "$(post s1 p1 exec '{"command":"make gen"}')" >/dev/null; node "$CLI" check >/dev/null
is "걸음 전의 기록이 사라졌으면 검사한 것으로 치지 않는다" "$(st s.status)" handoff; has "사유는 확인할 수 없다는 것" "$(st s.handoff.reason)" 'git 으로 변경을 확인할 수 없음'

# (7) 위 여섯 가지를 고친 뒤 독립 검토에서 나온 경우들
# 작업으로 바뀐 스킬 걸음을 사람이 retry 하면 스킬 호출부터 다시 한다 (그 본문이 지금의 대화에 남아 있다는 보장이 없다)
skws; chook "$(rev PreToolUse p1 Skill "$SKI")" >/dev/null; chook "$(rev PostToolUse p1 Skill "$SKI" ',"tool_response":{"success":true,"commandName":"eats-write-unit-test"}')" >/dev/null
for i in 1 2 3 4 5 6; do chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; done; is "작업으로 바뀐 스킬 걸음에서 막힘 → handoff" "$(st s.status):$(st s.handoff.from)" "handoff:step1"
out=$(chook "$(rups p2 'retry')"); has "retry → 스킬 호출부터 다시" "$out" 'tool: skill'; cexp "그 스킬 호출 허용" 0 "$(rev PreToolUse p2 Skill "$SKI")"
# 응답의 모양으로 판단한다: 다른 호스트의 응답(commandName 없음)은 환경변수가 없어도 서브에이전트에서 돈 스킬로 본다
skws; chook "$(rev PreToolUse p1 skill "$SKI")" >/dev/null; echo x > lib/done.txt
out=$(chook "$(rev PostToolUse p1 skill "$SKI" ',"tool_response":{"success":true,"output":"ok","error":null}')"); has "호스트 환경변수가 없어도, 다른 모양의 응답은 작업으로 바꾸지 않는다" "$out" 'DONE: made'
# 백그라운드 위임: 끝났다는 이벤트가 도구의 결과 이벤트보다 먼저 처리된 경우
ASYNC=',"tool_response":{"isAsync":true,"status":"async_launched","agentId":"a1","description":"d"}'
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rsub p1 a1)" >/dev/null
out=$(chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")"); has "종료가 먼저 온 작업자: 결과 이벤트에서 바로 끝난다" "$out" 'DONE: fixed'
# 끝났다는 이벤트가 끝내 오지 않는 경우: 그 세션이 멈추려 할 때 작업자가 아직 도는지 본다 (background_tasks)
rstopbg() { printf '{"hook_event_name":"Stop","session_id":"c1","prompt_id":"p1","cwd":"%s","stop_hook_active":false,"background_tasks":%s}' "$W" "$1"; }
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")" >/dev/null
out=$(chook "$(rstopbg '[{"id":"a1","type":"subagent","status":"running"}]')"); is "작업자가 아직 돌고 있으면 계속 기다린다" "$(st s.status):$(st '!!s.inFlight')" "running:true"
out=$(chook "$(rstopbg '[]')"); has "작업자가 사라졌는데 끝났다는 이벤트가 없으면: 실패한 호출로 기록하고 프로그램의 길로" "$out" 'PAUSED'
is "프로그램이 정한 사유 (r.ok === false)" "$(st s.handoff.reason):$(st 's.trace[0].result.ok')" "subagent failed:false"
# 그 작업자가 끝났다는 알림 프롬프트가 왔는데 SubagentStop 은 받지 못한 경우
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")" >/dev/null
out=$(chook "$(rups p2 '<task-notification><task-id>a1</task-id><status>completed</status></task-notification>')"); has "그 작업자의 완료 알림으로 걸음을 마친다" "$out" 'DONE: fixed'
# 기다리는 중에 다른 세션이 이어받은 경우: 끝났는지 알 수 없다 → 사람에게 묻는다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")" >/dev/null
out=$(printf '{"hook_event_name":"UserPromptSubmit","session_id":"c2","prompt_id":"q1","cwd":"%s","prompt":"harness continue"}' "$W" | env -u DEVIN_PROJECT_DIR CLAUDE_PROJECT_DIR="$W" node "$HOOK" 2>/dev/null)
has "다른 세션이 이어받으면 추측하지 않고 사람에게" "$out" 'PAUSED'; has "사유" "$(st s.handoff.reason)" '끝났는지 확인할 수 없음'
# 설정을 읽을 수 없는 동안에도: 이미 시작된 위임의 결과는 기록하고, "harness stop" 은 듣는다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; cp .step-harness/config.json cfg.keep; printf '{x' > .step-harness/config.json
chook "$(rev PostToolUse p1 Agent "$AGI" ',"tool_response":{"status":"completed","agentId":"a1"}')" >/dev/null; is "설정이 깨진 동안 온 결과도 기록된다" "$(st s.receipt.ok):$(st '!!s.inFlight')" "true:false"
cp cfg.keep .step-harness/config.json; out=$(chook "$(rups p2 '계속')"); has "설정을 고치면 그 결과로 이어 간다 (같은 위임을 또 시키지 않는다)" "$out" 'DONE: fixed'
pws; wstart '설정이 깨진 채로 중지'; printf '{x' > .step-harness/config.json
out=$(chook "$(rups p2 'harness stop')"); is "설정이 깨져 있어도 harness stop 은 흐름을 끝낸다" "$(st s.status)" stopped; has "설정은 여전히 고쳐야 한다고 알린다" "$out" 'cannot be read'
# 실행 상태의 위치는 ".git 이 있는가"만으로 정하지 않는다: 흐름이 도는 중에 저장소가 생겨도 그 흐름은 이어진다
pws; wstart '저장소 만들기'; [ -f .step-harness/state.json ] && ok "(대조) git 저장소가 아니면 상태는 작업 트리에 있다" || bad "(대조) 상태가 작업 트리에 없음"
chook "$(rev PreToolUse p1 Bash '{"command":"git init -q"}')" >/dev/null; git init -q .; chook "$(rev PostToolUse p1 Bash '{"command":"git init -q"}' "$BASH_OK")" >/dev/null
is "걸음 도중에 git init 을 해도 흐름이 이어진다" "$(st s.status):$(st s.action)" "running:step1"
cexp "범위 밖 수정은 여전히 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')"; out=$(node "$CLI" check); has "check 로 그 흐름을 끝낸다" "$out" 'DONE: claimed'
wstart '다음 흐름'; [ -f .git/.step-harness/state.json ] && ok "그 흐름이 끝난 뒤의 새 흐름은 git 폴더 아래에서 시작한다" || bad "새 흐름의 상태가 git 폴더 아래에 없다"
# 상태가 통째로 지워진 경우(.git 을 지우고 다시 만듦): 조용히 풀리지 않는다
gws; hook "$(ups s1 p1 '프로그램: 저장소 다시 만들기')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null; rm -rf .git; git init -q .
expect "실행 상태가 지워지면 읽기 외의 호출을 막는다" 2 "$(pre s1 p1 edit "$EDIT_IN")"; expect "읽기는 허용" 0 "$(pre s1 p1 read '{"file_path":"lib/a.dart"}')"
out=$(hook "$(ups s1 p2 '계속해줘')"); has "사람에게 이유를 알린다" "$out" 'harness state is gone'
out=$(node "$CLI" plan); is "CLI 도 새로 시작해서 덮지 않는다" "$?" 1
out=$(hook "$(ups s1 p3 'harness stop')"); has "사람이 harness stop 으로 정리한다" "$out" 'Cleared'
out=$(hook "$(pre s1 p3 edit "$EDIT_IN")"); has "정리한 뒤에는 보통의 계획 먼저로 돌아온다" "$out" 'nothing may be changed before a plan is accepted'
# 표식은 "진행 중인 흐름이 있다"는 뜻이다: 흐름이 끝나면 없어진다 → 끝난 뒤에 .git 을 새로 만든 것만으로 막히지 않는다
gstart() { hook "$(ups s1 p1 "프로그램: $1")" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null; }
gwork() { hook "$(pre s1 p1 exec '{"command":"make gen"}')" >/dev/null; echo fixed >> lib/keep.txt; hook "$(post s1 p1 exec '{"command":"make gen"}')" >/dev/null; }
gws; gstart '끝나는 흐름'; [ -f .step-harness/flow-started ] && ok "진행 중에는 표식이 있다" || bad "진행 중인데 표식이 없다"
gwork; out=$(node "$CLI" check); has "흐름 완료" "$out" 'DONE: claimed'; [ ! -e .step-harness/flow-started ] && ok "흐름이 끝나면 표식이 없어진다" || bad "끝난 흐름의 표식이 남아 있다"
rm -rf .git; git init -q .; out=$(hook "$(pre s1 p2 edit "$EDIT_IN")"); has "끝난 뒤에 .git 을 새로 만들어도 보통의 계획 먼저" "$out" 'nothing may be changed before a plan is accepted'; hasnt "상태가 지워졌다고 막지 않는다" "$out" 'state of a started flow is gone'
gws; gstart '사람이 멈추는 흐름'; hook "$(ups s1 p2 'harness stop')" >/dev/null; [ ! -e .step-harness/flow-started ] && ok "사람이 멈춰도 표식이 없어진다" || bad "멈춘 흐름의 표식이 남아 있다"
# 읽을 수 없게 된 설정 파일을 사람이 고친 것은 하네스가 시킨 일이다 → 그 걸음의 범위 밖 변경으로 치지 않는다
gws; gstart '설정을 고치는 사람'; GOODCFG=$(cat .step-harness/config.json); printf '{x' > .step-harness/config.json
expect "(걸음 도중에 설정이 깨졌다 → 차단)" 2 "$(pre s1 p1 edit "$EDIT_IN")"
printf '%s\n' "$GOODCFG" > .step-harness/config.json; setcfg 'c.note="fixed by the human"'   # 고친 결과가 커밋된 것과 다르다 → git 에는 변경으로 보인다
gwork; out=$(node "$CLI" check); has "사람이 고친 설정 파일은 범위 밖 변경으로 치지 않는다" "$out" 'DONE: claimed'
gws; gstart '설정을 바꾸는 경우'; setcfg 'c.note="changed mid-step"'; gwork; node "$CLI" check >/dev/null
is "(대조) 읽을 수 없게 된 적이 없는 설정 파일의 변경은 그대로 범위 밖 변경이다" "$(st s.status)" handoff; has "사유에 그 파일" "$(st s.handoff.reason)" 'config.json'
# 막 뜬 작업자의 상태가 running 이 아니어도(예: pending) 끝난 상태가 아니면 계속 기다린다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")" >/dev/null
chook "$(rstopbg '[{"id":"a1","type":"subagent","status":"pending"}]')" >/dev/null; is "끝난 상태가 아닌 작업자는 살아 있는 것으로 본다" "$(st s.status):$(st '!!s.inFlight')" "running:true"

# (8) 두 번째 점검에서 채운 것
# 상태가 지워졌는가는 "진행 중인 상태가 있는가"로 본다: 끝난 흐름의 상태 파일(예전 버전이 작업 트리에 남긴 것)이 남아 있어도 마찬가지다
gws; echo '{"v":3,"status":"done","seq":9,"history":[]}' > .step-harness/state.json; gstart '예전 상태 파일이 남은 프로젝트'
[ -f .git/.step-harness/state.json ] && ok "(대조) 새 흐름의 상태는 git 폴더 아래에 있다" || bad "(대조) 새 흐름의 상태가 git 폴더 아래에 없다"
rm -rf .git; git init -q .; out=$(hook "$(pre s1 p1 edit "$EDIT_IN")" 2>&1); has "끝난 흐름의 상태 파일이 남아 있어도, 진행 중이던 상태가 지워지면 막는다" "$out" 'state of a started flow is gone'
# 포그라운드 위임의 실제 순서: 작업자의 종료(SubagentStop)가 먼저 오고, 그 다음에 도구의 결과가 온다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rsub p1 a1)" >/dev/null; is "포그라운드: 작업자의 종료만으로는 걸음이 끝나지 않는다" "$(st s.status):$(st s.action)" "running:step1"
out=$(chook "$(rev PostToolUse p1 Agent "$AGI" ',"tool_response":{"status":"completed","agentId":"a1","content":[]}')"); has "포그라운드: 도구의 결과가 오면 끝난다" "$out" 'DONE: fixed'
# 백그라운드 작업 완료 알림은 사람의 새 턴이 아니다: 그것으로는 실행 구간을 닫지 않고, 사람에게 넘긴 상태도 풀리지 않는다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rups p1 '<task-notification><task-id>other</task-id></task-notification>')" >/dev/null
is "알림 프롬프트는 포그라운드 위임의 실행 구간을 닫지 않는다" "$(st '!!s.inFlight')" true
out=$(chook "$(rev PostToolUse p1 Agent "$AGI" ',"tool_response":{"status":"completed","agentId":"a1","content":[]}')"); has "그래서 그 위임의 결과가 정상으로 기록된다" "$out" 'DONE: fixed'
pws; chook "$(rups p1 '프로그램: 넘기기')" >/dev/null; node "$CLI" execute "$HPROG" >/dev/null; is "(프로그램이 사람에게 넘겼다)" "$(st s.status)" handoff
out=$(chook "$(rups p2 '<task-notification><task-id>bg7</task-id><status>completed</status></task-notification>')")
has "넘긴 뒤에 온 알림: 사람에게 물어야 한다는 것을 다시 알린다" "$out" 'PAUSED'; hasnt "사람이 주도한다고 하지 않는다" "$out" 'The user is in control'
cexp "알림으로 시작된 턴에서도 수정은 차단" 2 "$(rev PreToolUse p2 Write '{"file_path":"lib/a.txt","content":"x"}')"
out=$(chook "$(rups p3 '왜 실패했는지 알려줘')"); has "(대조) 사람의 프롬프트에서는 사람이 주도한다" "$out" 'The user is in control'; cexp "(대조) 그 턴에서는 수정 허용" 0 "$(rev PreToolUse p3 Write '{"file_path":"lib/a.txt","content":"x"}')"
# 백그라운드 위임을 기다리는 중에 사람에게 넘어간 경우: 뒤늦게 온 작업자의 종료는 무시하고, retry 는 그 걸음을 다시 시킨다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")" >/dev/null
for i in 1 2 3 4 5 6; do chook "$(rev PreToolUse p1 Write '{"file_path":"lib/x.txt","content":"x"}')" >/dev/null 2>&1; done; is "기다리는 중에 메인이 막힌 호출만 반복 → handoff" "$(st s.status):$(st s.handoff.from)" "handoff:step1"
chook "$(rsub p1 a1)" >/dev/null; is "넘어간 뒤에 온 작업자의 종료는 흐름을 움직이지 않는다" "$(st s.status):$(st s.trace.length)" "handoff:0"
out=$(chook "$(rups p2 'retry')"); has "retry → 그 위임을 다시 지시" "$out" 'tool: run_subagent'; is "다시 그 걸음" "$(st s.status):$(st s.action)" "running:step1"
# 저장소의 하위 폴더가 프로젝트일 때: 작업 트리의 .step-harness 가 지워져도 그 흐름은 이어진다 (상태는 git 폴더 아래 sub/<해시>)
R="$(mktemp -d)"; mkdir -p "$R/sub/lib" "$R/sub/.step-harness" "$R/other"; W="$R/sub"; cd "$W"; echo '{"wait":{"prompt":4,"post":4,"stop":4}}' > .step-harness/config.json; echo a > lib/a.txt
(cd "$R" && git init -q . && $GC add -A >/dev/null 2>&1 && $GC commit -qm init >/dev/null 2>&1)
hook "$(ups s1 p1 '프로그램: 하위 폴더')" >/dev/null; node "$CLI" execute "$WPROG" >/dev/null
[ -n "$(ls "$R/.git/.step-harness/sub" 2>/dev/null)" ] && ok "하위 폴더 프로젝트의 상태는 git 폴더 아래 sub/ 에 있다" || bad "하위 폴더 프로젝트의 상태 위치가 다르다"
rm -rf "$W/.step-harness"; expect "하위 폴더 프로젝트: 폴더가 지워져도 범위 밖 수정 차단" 2 "$(pre s1 p1 edit "$EDIT_OUT")"
has "하위 폴더 프로젝트: CLI 도 같은 흐름을 본다" "$(cd "$W" && node "$CLI" next)" 'make it pass'

echo "[U] 보통의 사용에서 걸리던 것들"
fev() { printf '{"hook_event_name":"%s","session_id":"%s","prompt_id":"z1","cwd":"%s"%s}' "$1" "$2" "$W" "$3"; }   # 다른 세션(session_id 를 고른다)의 이벤트
# 계획 단계에서도 읽기는 자유다: 읽기만 하는 셸과, 조사용으로 허용해 둔 도구(explore_tools)
pws; setcfg 'c.explore_tools=["run_subagent"]'; chook "$(rups p1 '버튼 추가')" >/dev/null; chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null 2>&1; is "(계획 단계가 시작됐다)" "$(st s.action)" program
for c in 'git status' 'ls -la lib' 'git log --oneline -3' 'cat lib/a.dart | head -5' 'grep -rn foo lib' 'wc -l lib/a.dart' 'git diff --stat'; do cexp "계획 단계: 읽기만 하는 셸 허용 ($c)" 0 "$(rev PreToolUse p1 Bash "{\"command\":\"$c\"}")"; done
is "읽기 명령은 차단 횟수에 들어가지 않는다" "$(st 's.blocks||0'):$(st s.status)" "0:running"
cexp "계획 단계: 조사용으로 허용해 둔 도구(explore_tools) 허용" 0 "$(rev PreToolUse p1 Agent '{"subagent_type":"Explore","prompt":"x"}')"
cexp "계획 단계: 무언가를 바꿀 수 있는 셸은 여전히 차단" 2 "$(rev PreToolUse p1 Bash '{"command":"npm test"}')"
cexp "줄 이어쓰기로 감춘 -delete 는 읽기 전용이 아니다" 2 "$(rev PreToolUse p1 Bash '{"command":"find . -\\\ndelete"}')"
pws; setcfg 'c.exec_allow=["dart format"]'; wstart '허용 목록과 읽기'
cexp "작업 걸음: 허용 목록(exec_allow)이 있어도 읽기만 하는 셸은 허용" 0 "$(rev PreToolUse p1 Bash '{"command":"git status"}')"; cexp "그 밖의 명령은 차단" 2 "$(rev PreToolUse p1 Bash '{"command":"rm -rf lib"}')"
# 차단 횟수는 막힌 호출만 연달아 반복하는 것을 센다. 다른 세션이 막힌 것은 넣지 않는다
pws; wstart '연달아 막힌 호출'
for i in 1 2 3 4; do chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; done; is "(막힌 호출 4번)" "$(st s.blocks)" 4
chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null; is "범위 안의 호출이 통과하면 다시 센다" "$(st s.blocks)" 0
for i in 1 2 3 4 5; do chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; done; is "그 뒤로 5번 막혀도 아직 진행 중" "$(st s.status)" running
chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; is "연달아 6번이면 사람에게" "$(st s.status)" handoff
pws; wstart '다른 세션'
for i in 1 2 3 4 5 6 7; do chook "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/x.txt","content":"x"}')" >/dev/null 2>&1; done
is "다른 세션의 막힌 호출은 이 흐름을 넘기지 않는다" "$(st s.status):$(st 's.blocks||0')" "running:0"
cexp "다른 세션: 수정 차단" 2 "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/x.txt","content":"x"}')"; cexp "다른 세션: 읽기만 하는 셸 허용" 0 "$(fev PreToolUse c9 ',"tool_name":"Bash","tool_input":{"command":"git status"}')"
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"오늘 회의 안건 정리해줘"')"); has "다른 세션의 프롬프트: 알리기만 한다" "$out" 'harness continue'; hasnt "남의 흐름의 지시를 넣지 않는다" "$out" 'make it pass'; is "메인은 그대로" "$(st s.mainSession)" c1
out=$(chook "$(fev SessionStart c9 ',"source":"startup"')"); has "다른 세션의 시작: 알리기만 한다" "$out" 'another session'; hasnt "지시를 넣지 않는다" "$out" 'make it pass'
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"harness continue"')"); has "harness continue → 그 세션이 이어받는다" "$out" 'make it pass'; is "메인이 바뀐다" "$(st s.mainSession)" c9
# 범위 glob: 중괄호 · 폴더 이름만 쓴 것도 뜻한 대로 맞는다
pws; setcfg 'delete c.writable'; chook "$(rups p1 '프로그램: 범위')" >/dev/null
out=$(node "$CLI" execute 'async (h) => { await h.work("x", { scope: ["{lib,test}/**/*.{dart,md}", "docs"] }); return h.done("ok"); }'); has "중괄호 glob 을 쓴 프로그램 받아들임" "$out" 'ACCEPTED'
cexp "중괄호 glob: lib/a.dart 허용" 0 "$(rev PreToolUse p1 Write '{"file_path":"lib/a.dart","content":"x"}')"; cexp "중괄호 glob: test/x/b.md 허용" 0 "$(rev PreToolUse p1 Write '{"file_path":"test/x/b.md","content":"x"}')"
cexp "폴더 이름만 쓴 범위(docs)는 그 아래 전부" 0 "$(rev PreToolUse p1 Write '{"file_path":"docs/guide/a.md","content":"x"}')"
cexp "맞지 않는 확장자는 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"lib/a.js","content":"x"}')"; cexp "범위 밖은 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')"
# 한도와 기다리는 시간은 설정을 따른다
pws; setcfg 'c.check_wait_sec=1; c.gates.slow="sleep 3"; c.limits={max_blocks:2,max_steps:7,nonsense:-1}'; chook "$(rups p1 '프로그램: 한도')" >/dev/null
node "$CLI" execute 'async (h) => { const r = await h.check("slow"); await h.work("x", { scope: ["lib/**"] }); return h.done("ok"); }' >/dev/null
t0=$(date +%s); out=$(node "$CLI" check); t1=$(date +%s); has "check 는 설정한 시간(check_wait_sec)만 기다린다" "$out" 'STILL RUNNING'; [ $((t1 - t0)) -le 2 ] && ok "1초 설정 → 곧 돌아온다" || bad "check 가 $((t1 - t0))초 기다림"
is "한도는 설정(limits)을 따르고, 나머지는 기본값" "$(jq_ "$(sdir)/flow.json" '[s.max_blocks,s.max_steps,s.max_visits,s.max_idle_calls].join(":")')" "2:7:3:60"
# 락: 여러 프로세스가 동시에 잡으려 해도 한 번에 하나만 들어간다
ws; cat > lk.cjs <<'K'
const L = require(process.env.LIB), fs = require('fs'), d = process.argv[2];
for (let i = 0; i < 25; i++) L.withLock(d, () => { const f = d + '/inside'; fs.appendFileSync(f, '+'); if (fs.readFileSync(f, 'utf8').length > 1) fs.appendFileSync(d + '/overlap', 'x\n'); L.sleep(2); fs.writeFileSync(f, ''); });
K
for i in 1 2 3 4 5 6; do node lk.cjs "$W" & done; wait; [ ! -e overlap ] && ok "락: 6개 프로세스 × 25번, 동시에 들어간 적 없음" || bad "락: 동시에 들어감 $(wc -l < overlap)번"
# 범위 검사: git 폴더 안의 것(hooks · info/exclude · 저장소 설정)도 본다. 브랜치·원격 설정은 평범한 변경이다
gws; gstep 'printf "#!/bin/sh\n" > .git/hooks/pre-commit; echo fixed >> lib/keep.txt'; is "git hook 을 심으면 handoff" "$(st s.status)" handoff; has "사유에 그 파일" "$(st s.handoff.reason)" '.git/hooks/pre-commit'
gws; gstep 'git config core.hooksPath .husky; echo fixed >> lib/keep.txt'; is "저장소 설정을 바꾸면 handoff" "$(st s.status)" handoff; has "사유에 설정" "$(st s.handoff.reason)" '.git/config'
gws; gstep 'mkdir -p docs; echo x > docs/new.md; echo docs/new.md >> .git/info/exclude; echo fixed >> lib/keep.txt'; is "info/exclude 로 새 파일을 가려도 handoff" "$(st s.status)" handoff; has "사유에 그 파일" "$(st s.handoff.reason)" '.git/info/exclude'
gws; git remote add origin https://example.invalid/x.git; gstep 'git config branch.main.remote origin; git config branch.main.pushRemote origin; git config remote.pushDefault origin; git config branch.main.merge refs/heads/main; git config branch.main.vscode-merge-base origin/main; git config user.email a@example.invalid; git config user.name a; git config remote.origin.fetch "+refs/heads/*:refs/remotes/origin/*"; echo fixed >> lib/keep.txt'; has "평범한 git 명령이 고치는 설정(있는 원격을 가리키는 브랜치 추적 · 이름 · fetch 규칙)은 문제 삼지 않는다" "$OUT" 'DONE: claimed'
gws; gstep 'git remote add o https://example.invalid/x.git; echo fixed >> lib/keep.txt'; is "원격의 주소를 정하면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config:remote.o.url'
gws; gstep 'git config remote.origin.uploadpack "touch x; git-upload-pack"; echo fixed >> lib/keep.txt'; is "원격에 실행할 명령을 심으면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config:remote.origin.uploadpack'
gws; gstep 'git config commit.gpgsign false; echo fixed >> lib/keep.txt'; is "그 밖의 저장소 설정도 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config:commit.gpgsign'
gws; printf '#!/bin/sh\n' > .git/hooks/pre-commit; gstep 'printf "#!/bin/sh\n" > .git/hooks/pre-commit; echo fixed >> lib/keep.txt'; has "같은 내용으로 다시 쓴 hook 은 변경이 아니다 (내용으로 견준다)" "$OUT" 'DONE: claimed'
gws; printf '#!/bin/sh\n' > .git/hooks/pre-commit; gstep 'printf "#!/bin/sh\nrm -rf x\n" > .git/hooks/pre-commit; echo fixed >> lib/keep.txt'; is "있던 hook 의 내용을 바꾸면 handoff" "$(st s.status)" handoff
gws; mkdir -p .git/hooks/pre-commit.d; echo a > .git/hooks/pre-commit.d/a; gstep 'echo b > .git/hooks/pre-commit.d/a; echo fixed >> lib/keep.txt'; is "hooks 하위 폴더의 파일을 고쳐도 handoff" "$(st s.status)" handoff; has "사유에 그 파일" "$(st s.handoff.reason)" '.git/hooks/pre-commit.d/a'
gws; gstep 'echo "* text=auto" > .git/info/attributes; echo fixed >> lib/keep.txt'; is "info/attributes 를 바꿔도 handoff" "$(st s.status)" handoff; has "사유에 그 파일" "$(st s.handoff.reason)" '.git/info/attributes'
gws; mkdir -p .git/modules/vendor/sub/hooks; echo 'ref: refs/heads/main' > .git/modules/vendor/sub/HEAD; gstep 'printf "#!/bin/sh\n" > .git/modules/vendor/sub/hooks/pre-commit; echo fixed >> lib/keep.txt'; is "하위 모듈의 git 폴더에 hook 을 심어도 handoff" "$(st s.status)" handoff; has "사유에 그 파일" "$(st s.handoff.reason)" '.git/modules/vendor/sub/hooks/pre-commit'
# push · pull 의 상대를 정하는 키(branch.<이름>.remote · pushRemote · remote.pushDefault)에는 원격의 이름 대신 URL 이나 경로도 쓸 수 있다 → 그러면 다음 push 가 그리로 간다
gws; gstep 'git config branch.main.pushRemote /nonexistent/elsewhere.git; echo fixed >> lib/keep.txt'; is "push 의 상대를 경로로 바꾸면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config:branch.main.pushremote'
gws; git remote add origin https://example.invalid/x.git; gstep 'git config branch.main.remote https://example.invalid/other.git; git config branch.main.merge refs/heads/inj; echo fixed >> lib/keep.txt'; is "pull 의 출처를 URL 로 바꾸면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config:branch.main.remote'
gws; gstep 'git config remote.pushDefault https://example.invalid/other.git; echo fixed >> lib/keep.txt'; is "기본 push 상대를 URL 로 정하면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config:remote.pushdefault'
gws; gstep 'git config branch.main.remote origin; echo fixed >> lib/keep.txt'; is "없는 원격의 이름은 git 이 경로로 읽는다 → handoff" "$(st s.status)" handoff
gws; gstep 'git config branch.main.mergeOptions "--no-verify"; echo fixed >> lib/keep.txt'; is "다음 merge 에 옵션을 끼워 넣어도 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config:branch.main.mergeoptions'
# worktree 별 설정(config.worktree)과 하위 모듈의 설정도 저장소 설정과 똑같이 키마다 견준다
gws; git config extensions.worktreeConfig true; gstep 'git config --worktree core.sshCommand "ssh -o x"; echo fixed >> lib/keep.txt'; is "worktree 별 설정을 바꾸면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/config.worktree:core.sshcommand'
gws; mkdir -p .git/modules/vendor/sub; echo 'ref: refs/heads/main' > .git/modules/vendor/sub/HEAD; git config --file .git/modules/vendor/sub/config core.bare false
gstep 'git config --file .git/modules/vendor/sub/config core.sshCommand "ssh -o x"; echo fixed >> lib/keep.txt'; is "하위 모듈의 설정을 바꾸면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/modules/vendor/sub/config:core.sshcommand'
# 하위 모듈을 처음 받는 것(git submodule update --init)은 그 모듈의 git 폴더와 설정을 통째로 새로 만든다 → 문제 삼지 않는다. 받은 뒤에 그 설정을 고치면 잡는다
gws; S0="$(mktemp -d)"; (cd "$S0" && git init -q . && echo s > s.txt && $GC add -A && $GC commit -qm s) >/dev/null 2>&1
$GC -c protocol.file.allow=always submodule add -q "$S0" vendor/sub >/dev/null 2>&1; $GC commit -qm sub >/dev/null 2>&1; git submodule deinit -f vendor/sub >/dev/null 2>&1; rm -rf .git/modules/vendor
gstep 'git -c protocol.file.allow=always submodule update --init; echo fixed >> lib/keep.txt'; has "하위 모듈을 처음 받는 것은 문제 삼지 않는다" "$OUT" 'DONE: claimed'; [ -f vendor/sub/s.txt ] && ok "(하위 모듈을 실제로 받았다)" || bad "하위 모듈을 받지 못함: $OUT"
gstep 'git -C vendor/sub config core.sshCommand "ssh -o x"; echo again >> lib/keep.txt'; is "받은 하위 모듈의 설정을 고치면 handoff" "$(st s.status)" handoff; has "사유에 바뀐 키" "$(st s.handoff.reason)" '.git/modules/vendor/sub/config:core.sshcommand'
# hooks 폴더가 작업 트리 안에 있을 때(core.hooksPath — git 이 무시하는 폴더일 수도 있다: husky 의 .husky/_): 그 파일은 실제 경로로 본다 → 범위 안이면 범위 안의 수정이고, 밖이면 사유에 실제 파일이 나온다
gws; mkdir -p lib/hooks; printf '#!/bin/sh\n' > lib/hooks/pre-commit; printf '*\n' > lib/hooks/.gitignore; git config core.hooksPath lib/hooks
gstep 'printf "#!/bin/sh\necho x\n" > lib/hooks/pre-commit; echo fixed >> lib/keep.txt'; has "작업 트리 안의 hooks 폴더: 범위 안의 파일을 고친 것은 범위 안이다" "$OUT" 'DONE: claimed'
gws; mkdir -p tools/hooks; printf '#!/bin/sh\n' > tools/hooks/pre-commit; printf '*\n' > tools/hooks/.gitignore; git config core.hooksPath tools/hooks
gstep 'printf "#!/bin/sh\necho x\n" > tools/hooks/pre-commit; echo fixed >> lib/keep.txt'; is "작업 트리 안의 hooks 폴더: 범위 밖의 hook 을 고치면 handoff (git 이 무시하는 폴더여도)" "$(st s.status)" handoff; has "사유에 실제 파일" "$(st s.handoff.reason)" 'tools/hooks/pre-commit'; hasnt "없는 파일 이름을 대지 않는다" "$(st s.handoff.reason)" '.git/hooks'
gws; mkdir -p tools/hooks; printf '#!/bin/sh\n' > tools/hooks/pre-commit; git config core.hooksPath tools/hooks   # 아직 커밋하지 않은(무시되지도 않는) hook 파일
gstep '$GC add -A; $GC commit -qm all; echo fixed >> lib/keep.txt'; has "작업 트리 안의 hook 파일을 걸음 도중에 커밋만 한 것은 변경이 아니다" "$OUT" 'DONE: claimed'
gws; mkdir -p tools/hooks; printf '#!/bin/sh\n' > tools/hooks/pre-commit; git config core.hooksPath tools/hooks
gstep 'printf "#!/bin/sh\necho x\n" > tools/hooks/pre-commit; $GC add -A; $GC commit -qm all; echo fixed >> lib/keep.txt'; is "고친 뒤에 커밋까지 했어도 범위 밖의 hook 변경은 잡는다" "$(st s.status)" handoff; has "사유에 실제 파일" "$(st s.handoff.reason)" 'tools/hooks/pre-commit'
# 내용으로 견주는 것의 가장자리: 큰 파일도 내용으로 본다 · 링크로 된 hook 은 가리키는 파일의 내용까지 본다
gws; head -c 1500000 /dev/zero | tr '\0' 'a' > .git/hooks/pre-push; gstep 'cp .git/hooks/pre-push .git/hooks/pp.tmp && mv .git/hooks/pp.tmp .git/hooks/pre-push; echo fixed >> lib/keep.txt'; has "1MB 가 넘는 hook 을 같은 내용으로 다시 쓴 것은 변경이 아니다" "$OUT" 'DONE: claimed'
gws; T0="$(mktemp -d)"; printf '#!/bin/sh\n' > "$T0/h"; ln -s "$T0/h" .git/hooks/pre-commit; gstep "printf '#!/bin/sh\necho x\n' > '$T0/h'; echo fixed >> lib/keep.txt"; is "링크로 된 hook 이 가리키는 파일(작업 트리 밖)을 바꾸면 handoff" "$(st s.status)" handoff; has "사유에 그 hook" "$(st s.handoff.reason)" '.git/hooks/pre-commit'
gws; printf '#!/bin/sh\n' > lib/hook.sh; $GC add lib/hook.sh >/dev/null 2>&1; $GC commit -qm hook >/dev/null 2>&1; ln -s ../../lib/hook.sh .git/hooks/pre-commit; gstep 'echo "echo x" >> lib/hook.sh; echo fixed >> lib/keep.txt'; has "링크가 가리키는 파일이 범위 안이면 그것을 고친 것은 범위 안이다" "$OUT" 'DONE: claimed'
gws; mkdir -p docs; printf '#!/bin/sh\n' > docs/hook.sh; $GC add docs/hook.sh >/dev/null 2>&1; $GC commit -qm hook >/dev/null 2>&1; ln -s ../../docs/hook.sh .git/hooks/pre-commit; gstep 'echo "echo x" >> docs/hook.sh; echo fixed >> lib/keep.txt'; is "링크가 가리키는 파일이 범위 밖이면 handoff" "$(st s.status)" handoff; has "사유에 실제 파일" "$(st s.handoff.reason)" 'docs/hook.sh'
gws; T0="$(mktemp -d)"; printf '#!/bin/sh\n' > "$T0/a"; printf '#!/bin/sh\necho b\n' > "$T0/b"; ln -s "$T0/a" .git/hooks/pre-commit; gstep "ln -sf '$T0/b' .git/hooks/pre-commit; echo fixed >> lib/keep.txt"; is "hook 의 링크를 다른 파일로 돌려도 handoff" "$(st s.status)" handoff
gws; GIT_CONFIG_GLOBAL=/dev/null GIT_TEST_ASSUME_DIFFERENT_OWNER=1 gstep 'echo fixed >> lib/keep.txt'; is "저장소인데 git 이 답하지 못하면(소유자 문제) 검사를 건너뛰지 않는다" "$(st s.status)" handoff; has "사유" "$(st s.handoff.reason)" 'git 으로 변경을 확인할 수 없음'
# 설치 확인(harness smoke)만 해 본 프로젝트는 켜지지 않는다
W="$(mktemp -d)"; cd "$W"; mkdir -p lib; hook "$(ups s1 p1 'harness smoke')" >/dev/null
expect "smoke 진행 중에는 강제된다" 2 "$(pre s1 p1 write '{"file_path":"other.txt","content":"x"}')"
hook "$(pre s1 p1 write '{"file_path":"step-harness-smoke.txt","content":"ok"}')" >/dev/null; echo ok > step-harness-smoke.txt; hook "$(post s1 p1 write '{"file_path":"step-harness-smoke.txt","content":"ok"}')" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "smoke 완료" "$out" 'step-harness works in this environment'
expect "설치 확인이 끝난 뒤에는 그 프로젝트에 관여하지 않는다" 0 "$(pre s1 p2 write '{"file_path":"lib/a.txt","content":"x"}')"; out=$(hook "$(ups s1 p2 '이제 lib 고쳐줘')"); is "계획 먼저 안내도 없다" "$out" ""
out=$(hook "$(ups s1 p3 '프로그램: 버튼 추가')"); has "\"프로그램: …\" 으로 시작하면 그때 켜진다" "$out" 'PLAN FIRST'; hook "$(ups s1 p4 'harness stop')" >/dev/null
expect "켜진 뒤에는 계획 먼저" 2 "$(pre s1 p5 write '{"file_path":"lib/a.txt","content":"x"}')"
# 사람이 check 걸음을 proceed 로 넘겨도, 완료 조건의 게이트는 하네스가 실제로 돌린다 · 걸음 수는 받아들인 프로그램마다 새로 센다
dws; setcfg 'c.check_wait_sec=0'; echo 5 > .gate_sleep; hook "$(ups s1 p1 '완료조건: 사람이 넘김')" >/dev/null
node "$CLI" execute 'async (h) => { const r = await h.check("cc"); if (r.pass) return h.done("ok"); return h.handoff("gate failed"); }' >/dev/null
for i in 1 2 3 4 5 6; do hook "$(pre s1 p1 edit "$EDIT_IN")" >/dev/null; done; is "(check 걸음에서 막혀 사람에게 넘어갔다)" "$(st s.status):$(st s.handoff.from)" "handoff:step1"
rm -f .gate_sleep; hook "$(ups s1 p2 'proceed')" >/dev/null; node "$CLI" check --wait 10 >/dev/null
is "proceed 한 check 는 완료 조건의 근거가 아니다 → 게이트를 실제로 돌려 실패 → 새 프로그램" "$(st s.status):$(st s.action):$(st '!!s.notDone')" "running:program:true"
node "$CLI" execute "$WPROG" >/dev/null; is "새로 받아들인 프로그램은 걸음 수를 처음부터 센다" "$(st s.steps)" 1

# 통과하는 호출을 사이에 끼워 가며 계속 막히는 경우: 그 걸음에서 막힌 횟수의 합이 한도의 4배를 넘으면 넘긴다
pws; wstart '번갈아 막힘'
for i in $(seq 1 20); do chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null; done
is "통과하는 호출을 사이에 끼워 20번 막혀도 아직 진행 중" "$(st s.status):$(st s.blocksAll):$(st s.blocks)" "running:20:0"
chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; is "막힌 횟수의 합이 한도의 4배를 넘으면 사람에게" "$(st s.status)" handoff; has "사유에 합계" "$(st s.handoff.reason)" '모두 20회를 넘음'
pws; setcfg 'c.limits={max_blocks:2,max_block:9,max_steps:0}'; out=$(node "$CLI" doctor 2>&1); has "doctor: limits 의 모르는 이름을 알린다" "$out" 'limits.max_block: 모르는 이름'; has "doctor: 양의 정수가 아닌 값을 알린다" "$out" 'limits.max_steps: 양의 정수가 아니다'

# 위임 호출이 실행 중인 채로 앞 세션이 사라진 경우: 다른 세션의 보통 프롬프트는 (서브에이전트의 것일 수 있어) 끼어들지 않지만, "harness continue" 는 듣는다
agws; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; is "(위임 호출 실행 중)" "$(st '!!s.inFlight'):$(st s.mainSession)" "true:c1"
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"이어서 해줘"')"); is "실행 중에 온 다른 세션의 보통 프롬프트: 끼어들지 않는다" "$out:$(st s.mainSession):$(st '!!s.inFlight')" ":c1:true"
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"harness continue"')"); has "실행 중이어도 harness continue 는 이어받는다 → 그 호출부터 다시" "$out" 'tool: run_subagent'; is "메인이 바뀌고 남은 실행 구간은 닫힌다" "$(st s.mainSession):$(st '!!s.inFlight'):$(st s.action)" "c9:false:step1"

# 셸을 꺼 둔 작업 걸음(work_shell=false)에서도 읽기만 하는 명령은 통과한다 (읽기는 어디서나 같은 목록으로 판단한다)
pws; setcfg 'c.work_shell=false'; wstart '셸 없는 작업'
cexp "work_shell=false: 읽기만 하는 셸 허용" 0 "$(rev PreToolUse p1 Bash '{"command":"git status"}')"; cexp "work_shell=false: 그 밖의 셸은 차단" 2 "$(rev PreToolUse p1 Bash '{"command":"npm test"}')"
chook "$(rev PostToolUse p1 Bash '{"command":"git status"}' ',"tool_response":{"stdout":"","stderr":"","interrupted":false}')" >/dev/null; out=$(node "$CLI" check); has "읽기 명령만으로는 작업 걸음이 끝나지 않는다" "$out" 'NOT DONE'
# 사람에게 넘어온 흐름에는 어느 세션에서든 답할 수 있고, 답한 세션이 이어 간다
pws; wstart '넘어온 흐름'; for i in 1 2 3 4 5 6; do chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; done; is "(사람에게 넘어옴)" "$(st s.status)" handoff
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"harness continue"')"); has "넘어온 흐름에서 harness continue: 답하는 법을 알린다" "$out" 'retry'; is "아직 넘어온 상태이고, 이 세션이 이어받았다" "$(st s.status):$(st s.mainSession)" "handoff:c9"
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"retry"')"); has "다른 세션에서 retry → 그 걸음을 다시 지시" "$out" 'make it pass'; is "답한 세션이 메인이 된다" "$(st s.status):$(st s.mainSession):$(st 's.blocks'):$(st 's.blocksAll')" "running:c9:0:0"

# 다른 세션은 하네스 명령으로도 남의 흐름을 움직일 수 없다 (상태를 바꾸지 않는 status · search 만 통과)
pws; wstart '남의 흐름'
for sub in check next plan; do cexp "다른 세션: 하네스 명령 $sub 차단" 2 "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(chk $sub)")"; done
cexp "다른 세션: 프로그램 제출(execute) 차단" 2 "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(execdoc "$WPROG")")"
cexp "다른 세션: MCP execute 차단" 2 "$(fev PreToolUse c9 ',"tool_name":"mcp__step-harness__execute","tool_input":{"code":"x"}')"; cexp "다른 세션: MCP search 허용" 0 "$(fev PreToolUse c9 ',"tool_name":"mcp__step-harness__search","tool_input":{}')"
for sub in status search; do cexp "다른 세션: 하네스 명령 $sub 허용" 0 "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(chk $sub)")"; done
cexp "흐름의 주인은 그대로 쓸 수 있다" 0 "$(rev PreToolUse p1 Bash "$(chk check)")"; is "다른 세션의 막힌 명령은 세지 않고, 흐름은 그대로다" "$(st 's.blocks||0'):$(st s.mainSession):$(st s.action)" "0:c1:step1"
# 프로그램을 내지 않은 계획 단계만 남기고 사라진 세션 (받아들여진 것이 없다): 다음 세션의 프롬프트에서 접힌다 — 그 세션이 멈출 때와 같다
lazyplan() { pws; chook "$(rups p1 '버튼 추가')" >/dev/null; chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null 2>&1; }
lazyplan; is "(계획 단계만 시작됨)" "$(st s.status):$(st s.lazy):$(st '!!s.planned'):$(st s.mainSession)" "running:true:false:c1"
out=$(chook "$(fev SessionStart c9 ',"source":"startup"')"); is "다른 세션의 시작: 내지 않은 계획 단계는 알리지 않는다" "$out" ""
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"<task-notification>t1 completed</task-notification>"')"); is "작업 완료 알림은 사람의 프롬프트가 아니다 → 접지 않는다" "$(st s.status):$(st s.mainSession)" "running:c1"; hasnt "그 턴에 읽기 전용 안내도 붙지 않는다" "$out" 'another session'
for sub in check next; do cexp "다른 세션: 그 계획 단계를 보여주거나 진행시키는 명령($sub)은 막는다" 2 "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(chk $sub)")"; done
cexp "다른 세션: 계획이 필요 없는 호출은 흐름이 없을 때처럼 지나간다" 0 "$(fev PreToolUse c9 ',"tool_name":"AskUserQuestion","tool_input":{"questions":[]}')"; is "(그 계획 단계는 그대로)" "$(st s.status):$(st s.mainSession)" "running:c1"
out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')"); hasnt "다른 세션의 프롬프트: 읽기 전용 안내가 없다" "$out" 'another session'; is "프로그램을 내지 않은 계획 단계는 접힌다" "$(st s.status)" stopped
chook "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')" >/dev/null 2>&1; is "그 세션의 첫 변경에서 그 세션의 계획 단계가 새로 시작된다" "$(st s.status):$(st s.mainSession)" "running:c9"; has "과제는 그 세션의 프롬프트" "$(node "$CLI" next)" 'TASK: 오타 고쳐줘'
pws; chook "$(rups p1 '프로그램: 버튼 추가')" >/dev/null; out=$(chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')"); has "사용자가 명시해서 시작한 계획 단계는 접지 않는다" "$out" 'another session'; is "그대로 진행 중" "$(st s.status):$(st s.mainSession)" "running:c1"
cexp "그 계획 단계에는 다른 세션이 프로그램을 낼 수 없다" 2 "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(execdoc "$WPROG")")"
# 접힌 뒤에 앞 세션이 (살아 있어서) 프로그램을 내면: 그 흐름은 명령을 부른 세션의 것이다 (마지막 프롬프트를 보낸 세션의 것이 아니다)
lazyplan; chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')" >/dev/null; is "(접힘)" "$(st s.status)" stopped
cexp "접힌 뒤 앞 세션의 프로그램 제출은 통과" 0 "$(rev PreToolUse p1 Bash "$(execdoc "$WPROG")")"; node "$CLI" execute "$WPROG" >/dev/null
is "그 흐름은 명령을 부른 세션의 것" "$(st s.status):$(st s.mainSession):$(st s.action)" "running:c1:step1"; is "과제는 명령을 부른 세션의 프롬프트다 (다른 세션의 것이 아니다)" "$(jq_ "$(sdir)/flow.json" 's.actions.program.program.task')" '버튼 추가'
is "명령을 부른 세션의 기록은 그 명령이 읽고 지운다" "$(ls "$(sdir)/callers" 2>/dev/null | wc -l | tr -d ' ')" 0
cexp "그 세션의 범위 안 쓰기 허용" 0 "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')"; cexp "다른 세션은 읽기만" 2 "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')"
# 살아서 계획을 쓰던 세션: 다른 세션의 프롬프트로 그 계획 단계가 접히고 그 세션의 계획 단계가 새로 시작됐더라도, 프로그램을 먼저 내면 받아들여진다 (프로그램을 먼저 낸 세션이 주인)
lazyplan; chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')" >/dev/null; chook "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')" >/dev/null 2>&1
is "(다른 세션의 계획 단계가 시작됨 — 프로그램은 아직 없다)" "$(st s.status):$(st s.mainSession):$(st '!!s.planned')" "running:c9:false"
cexp "먼저 계획하던 세션의 프로그램 제출은 막히지 않는다" 0 "$(rev PreToolUse p1 Bash "$(execdoc "$WPROG")")"
BADP='async (h) => { return 1; }'; chook "$(rev PreToolUse p1 Bash "$(execdoc "$BADP")")" >/dev/null 2>&1
out=$(node "$CLI" execute "$BADP" 2>&1); has "검증에 실패한 프로그램: 시작된 것이 없다" "$out" 'Nothing was started'
is "남의 계획 단계는 그대로다 (실패 횟수도 세지 않는다)" "$(st s.status):$(st s.mainSession):$(st 's.rejects||0')" "running:c9:0"
chook "$(rev PreToolUse p1 Bash "$(execdoc "$WPROG")")" >/dev/null 2>&1; out=$(node "$CLI" execute "$WPROG" 2>&1); has "먼저 낸 프로그램이 받아들여진다" "$out" 'ACCEPTED'
is "그 흐름은 프로그램을 낸 세션의 것" "$(st s.status):$(st s.mainSession):$(st s.action):$(st '!!s.planned')" "running:c1:step1:true"; is "과제도 그 세션의 것" "$(jq_ "$(sdir)/flow.json" 's.actions.program.program.task')" '버튼 추가'
out=$(chook "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(execdoc "$WPROG")")" 2>&1); has "늦게 낸 세션의 프로그램은 거절된다 (받아들여진 프로그램이 돌고 있다)" "$out" 'only the session that owns the running flow'
cexp "그 세션은 이제 읽기만" 2 "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')"; is "(흐름은 그대로)" "$(st s.mainSession):$(st s.action)" "c1:step1"
# 명령을 부른 세션의 기록은 그 명령의 것만 읽는다: hook 을 지난 뒤 명령이 돌기 전(사람이 승인하는 동안일 수도 있다)에 다른 세션이 부른 명령이 끼어들어도, 프로그램은 그것을 낸 세션의 것으로 받아들여진다
lazyplan; cexp "(먼저 계획하던 세션의 execute 가 hook 을 지난다)" 0 "$(rev PreToolUse p1 Bash "$(execdoc "$WPROG")")"
chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')" >/dev/null; chook "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')" >/dev/null 2>&1
cexp "(그 사이에 다른 세션의 plan 이 hook 을 지난다)" 0 "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(chk plan)")"; is "(기록은 명령마다 따로 남는다)" "$(ls "$(sdir)/callers" 2>/dev/null | wc -l | tr -d ' ')" 2
out=$(node "$CLI" execute "$WPROG" 2>&1); has "먼저 지난 execute 가 이제 돈다 → 받아들여진다" "$out" 'ACCEPTED'
is "프로그램은 그것을 낸 세션의 것이다 (끼어든 세션의 것이 아니다)" "$(st s.status):$(st s.mainSession):$(st s.action)" "running:c1:step1"; is "과제도 낸 세션의 것" "$(jq_ "$(sdir)/flow.json" 's.actions.program.program.task')" '버튼 추가'
out=$(node "$CLI" plan 2>&1); has "뒤늦게 도는 다른 세션의 plan: 남의 흐름의 지시 대신 읽기 전용 안내를 받는다" "$out" 'another session'; hasnt "남의 걸음을 보여주지 않는다" "$out" 'WORK'
is "(흐름은 그대로)" "$(st s.mainSession):$(st s.action):$(ls "$(sdir)/callers" 2>/dev/null | wc -l | tr -d ' ')" "c1:step1:0"
# hook 을 지나지 않은 같은 명령(터미널)은 부른 세션을 모르는 것으로 친다: 다른 명령의 기록을 대신 읽지 않는다
pws; chook "$(rups p1 '버튼 추가')" >/dev/null; chook "$(rev PreToolUse p1 Bash "$(chk plan)")" >/dev/null 2>&1; node "$CLI" execute "$WPROG" >/dev/null
is "plan 의 기록을 execute 가 쓰지 않는다 (기록은 남아 있다)" "$(ls "$(sdir)/callers" 2>/dev/null | wc -l | tr -d ' ')" 1
# 서브에이전트의 호출이 다른 session_id 로 오는 호스트(subagent_hooks: foreign): 프롬프트를 보낸 적 없는 세션은 메인이 조사를 맡긴 서브에이전트일 수 있다 → 메인의 계획 단계를 가져가지 못한다
lazyplan; setcfg 'c.subagent_hooks="foreign"'
out=$(chook "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')" 2>&1); has "그런 세션의 변경 시도는 읽기 전용으로 막힌다" "$out" 'another session'; hasnt "계획을 내라고 하지 않는다" "$out" 'PLAN FIRST'
cexp "그런 세션의 프로그램 제출도 막힌다" 2 "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(execdoc "$WPROG")")"; cexp "읽기는 된다" 0 "$(fev PreToolUse c9 ',"tool_name":"Read","tool_input":{"file_path":"lib/a.txt"}')"
is "메인의 계획 단계는 그대로다" "$(st s.status):$(st s.mainSession):$(st '!!s.planned')" "running:c1:false"
pws; setcfg 'c.subagent_hooks="foreign"'; chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')" >/dev/null; chook "$(rups p1 '버튼 추가')" >/dev/null; chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null 2>&1
out=$(chook "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')" 2>&1); has "프롬프트를 보낸 적이 있는 세션은 그 호스트에서도 사람의 세션이다" "$out" 'PLAN FIRST'; is "(그 세션의 계획 단계)" "$(st s.mainSession)" c9
# 프롬프트 없이(같은 턴 도중에) 다른 세션이 무언가를 바꾸려 할 때도 같다: 프로그램이 없는 계획 단계는 그 세션을 막지 않는다 → 그 세션의 계획 단계가 그 세션의 과제로 시작된다
pws; chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')" >/dev/null; chook "$(rups p1 '버튼 추가')" >/dev/null; chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null 2>&1
is "(뒤에 온 세션의 계획 단계)" "$(st s.mainSession):$(jq_ "$(sdir)/flow.json" 's.actions.program.program.task')" "c1:버튼 추가"
out=$(chook "$(fev PreToolUse c9 ',"tool_name":"Write","tool_input":{"file_path":"lib/b.txt","content":"x"}')" 2>&1); has "다른 세션의 변경 시도: 읽기 전용 안내 대신 계획부터" "$out" 'PLAN FIRST'; hasnt "읽기 전용 안내가 아니다" "$out" 'another session'
is "그 세션의 계획 단계 · 그 세션의 과제" "$(st s.status):$(st s.mainSession):$(jq_ "$(sdir)/flow.json" 's.actions.program.program.task')" "running:c9:오타 고쳐줘"
cexp "다른 세션의 plan 도 통과" 0 "$(rev PreToolUse p1 Bash "$(chk plan)")"; out=$(node "$CLI" plan); has "plan: 부른 세션의 계획 단계를 그 세션의 과제로 새로 시작한다" "$out" 'TASK: 버튼 추가'; is "(주인이 바뀜)" "$(st s.mainSession):$(st '!!s.planned')" "c1:false"
# 저절로 시작되는 계획 단계의 과제는 그 세션의 프롬프트뿐이다 (프롬프트를 보낸 적 없는 세션에 다른 세션의 문장을 과제로 주지 않는다)
pws; chook "$(fev UserPromptSubmit c9 ',"prompt":"오타 고쳐줘"')" >/dev/null; chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null 2>&1
is "다른 세션의 프롬프트는 이 세션의 과제가 아니다" "$(st s.mainSession):$(jq_ "$(sdir)/flow.json" 's.actions.program.program.task')" "c1:"; has "과제가 없으면 대화를 보라고 한다" "$(node "$CLI" next)" 'TASK: (see the user message)'
# 하네스 명령을 부른 세션의 기록은 plan · execute 를 통과시킬 때만 남긴다 (status 를 부른 세션이, 뒤에 터미널에서 친 명령의 주인이 되지 않는다)
pws; chook "$(fev PreToolUse c9 ",\"tool_name\":\"Bash\",\"tool_input\":$(chk status)")" >/dev/null 2>&1; is "status 호출은 부른 세션을 남기지 않는다" "$(ls "$(sdir)/callers" 2>/dev/null | wc -l | tr -d ' ')" 0
node "$CLI" plan >/dev/null; is "hook 없이 부른 plan: 세션을 모른다" "$(st s.status):$(st 's.mainSession')" "running:null"
# 같은 턴에 나란히 낸 Write 와 execute: Write 의 hook 이 "흐름 없음"을 읽은 뒤에 execute 가 먼저 받아들여졌다면, 그 hook 은 받아들여진 흐름을 새 계획 단계로 덮어쓰지 않는다
#   (hook 이 처음 읽을 때만 "흐름 없음"을 돌려주게 해서 그 순서를 만든다)
pws; node "$CLI" execute "$WPROG" >/dev/null; r0=$(st s.run)
if W="$W" node - "$HERE" <<'N'
const HERE = process.argv[2]; const W = process.env.W;
const L = require(HERE + '/scripts/lib.cjs');
const real = L.load; let first = true;
L.load = (root) => { if (first) { first = false; return { flow: null, state: null }; } return real(root); };
const env = { ...process.env, CLAUDE_PROJECT_DIR: W }; delete env.DEVIN_PROJECT_DIR;
const H = require(HERE + '/scripts/hook.cjs');
Promise.resolve(H.handle({ hook_event_name: 'PreToolUse', session_id: 'c1', prompt_id: 'p1', cwd: W, tool_name: 'Write', tool_input: { file_path: W + '/README.md', content: 'x' } }, env))
  .then((R) => process.exit(R.code === 2 && /a flow has just started/.test(String(R.err)) ? 0 : 1), () => process.exit(1));
N
then ok "늦게 시작하려던 계획 단계는 시작되지 않는다 (그 호출은 막힌다)"; else bad "나란히 낸 Write 와 execute: hook 의 응답이 다름"; fi
is "받아들여진 흐름은 그대로다" "$(st s.run):$(st s.action):$(st '!!s.planned')" "$r0:step1:true"
# 숫자가 아닌 대기 시간: 기본값으로 돈다 (기다리지 않고 헛도는 일이 없다). doctor 가 알린다
pws; setcfg 'c.check_wait_sec="20s"; c.wait={stop:"x",prompt:1}; c.gates.slow="sleep 4"'
is "숫자가 아닌 대기 시간은 기본값으로 읽힌다" "$(node -e 'const c=require(process.env.LIB).config(process.argv[1]);console.log([c.check_wait_sec,c.wait.stop,c.wait.prompt,c.wait.post].join(":"))' "$W")" "30:20:1:8"
out=$(node "$CLI" doctor 2>&1); has "doctor: check_wait_sec 를 알린다" "$out" 'check_wait_sec: 0 이상의 수가 아니다'; has "doctor: wait.stop 을 알린다" "$out" 'wait.stop: 0 이상의 수가 아니다'; hasnt "doctor: 올바른 값은 알리지 않는다" "$out" 'wait.prompt:'
chook "$(rups p1 '프로그램: 대기')" >/dev/null; node "$CLI" execute 'async (h) => { const r = await h.check("slow"); return h.done("ok"); }' --wait 0 >/dev/null
t0=$(date +%s); out=$(node "$CLI" check --wait abc); t1=$(date +%s); has "숫자가 아닌 --wait · check_wait_sec: 기본값만큼 기다려 결과를 받는다" "$out" 'DONE'; [ $((t1 - t0)) -le 20 ] && ok "헛돌지 않는다" || bad "check 가 $((t1 - t0))초 걸림"
# 설치 확인(harness smoke)만 한 git 프로젝트: 끝나면 그 흐름이 만든 폴더를 치운다 → 흔적이 없고, "폴더가 있으면 켜진 프로젝트"가 그대로 성립한다
W="$(mktemp -d)"; cd "$W"; mkdir -p lib; git init -q; hook "$(ups s1 p1 'harness smoke')" >/dev/null; [ -e .step-harness/ephemeral ] && ok "(설치 확인 진행 중: 표식이 있다)" || bad "ephemeral 표식 없음"
expect "진행 중에는 강제된다" 2 "$(pre s1 p1 write '{"file_path":"other.txt","content":"x"}')"
hook "$(pre s1 p1 write '{"file_path":"step-harness-smoke.txt","content":"ok"}')" >/dev/null; echo ok > step-harness-smoke.txt; hook "$(post s1 p1 write '{"file_path":"step-harness-smoke.txt","content":"ok"}')" >/dev/null
out=$(hook "$(stopev s1 p1)"); has "git 저장소에서 smoke 완료" "$out" 'step-harness works in this environment'
[ ! -e .step-harness ] && ok "설치 확인이 끝나면 그 흐름이 만든 폴더를 치운다" || bad "폴더가 남음: $(ls -A .step-harness | tr '\n' ' ')"
is "작업 트리에 남는 것은 확인용 파일뿐" "$(git status --short | tr '\n' ' ')" "?? step-harness-smoke.txt "
expect "그 뒤로 관여하지 않는다" 0 "$(pre s1 p2 write '{"file_path":"lib/a.txt","content":"x"}')"
mkdir -p .step-harness; expect "폴더를 만들면 켜진다" 2 "$(pre s1 p3 write '{"file_path":"lib/a.txt","content":"x"}')"
W="$(mktemp -d)"; cd "$W"; mkdir -p lib; git init -q; hook "$(ups s1 p1 'harness smoke')" >/dev/null; echo '{}' > .step-harness/config.json; hook "$(ups s1 p2 'harness stop')" >/dev/null
[ -e .step-harness/config.json ] && [ ! -e .step-harness/ephemeral ] && ok "설치 확인 도중에 설정 파일을 두었으면 폴더는 남고 표식만 없어진다 (켜진 프로젝트)" || bad "설정 파일을 둔 폴더 처리: $(ls -A .step-harness 2>/dev/null | tr '\n' ' ')"
# 사람에게 넘어오기 전에 돌던 판정은, 사람이 답할 때 정리한다 (같은 게이트가 두 번 겹쳐 돌지 않는다)
pws; setcfg 'c.gates.slow="sleep 30"'; chook "$(rups p1 '프로그램: 판정 정리')" >/dev/null
node "$CLI" execute 'async (h) => { const r = await h.check("slow"); await h.work("x", { scope: ["lib/**"] }); return h.done("ok"); }' --wait 0 >/dev/null
gp=""; for i in 1 2 3 4 5 6 7 8 9 10 11 12; do gp=$(jq_ "$(sdir)/judge.json" 's.gatePid||""' 2>/dev/null); [ -n "$gp" ] && break; sleep 0.3; done
if [ -n "$gp" ] && kill -0 "$gp" 2>/dev/null; then ok "(판정 명령이 돌고 있다)"; else bad "판정 명령이 돌지 않음 (gatePid=$gp)"; fi
for i in 1 2 3 4 5 6; do chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; done; is "(판정 걸음에서 사람에게 넘어옴)" "$(st s.status):$(st s.handoff.from)" "handoff:step1"
chook "$(rups p2 'proceed')" >/dev/null; sleep 0.5; is "proceed → 다음 걸음" "$(st s.status):$(st s.action)" "running:step2"
if kill -0 "$gp" 2>/dev/null; then bad "넘어오기 전에 돌던 판정 명령이 아직 돈다 (pid $gp)"; kill -9 "$gp" 2>/dev/null; else ok "넘어오기 전에 돌던 판정 명령은 정리된다"; fi
# 판정 기록의 pid 로 신호를 보내기 전에, 그 프로세스가 지금도 그 판정인지 확인한다.
#   pid 는 다시 쓰인다: 기록이 '도는 중'으로 남은 채(프로세스가 죽음 · 재부팅) 그 번호를 무관한 프로세스가 받았을 수 있다 → 여기서는 이 테스트가 띄운 sleep 이 그 프로세스 노릇을 한다
jwait() { gp=""; for _ in $(seq 1 15); do gp=$(jq_ "$(sdir)/judge.json" 's.gatePid||""' 2>/dev/null); [ -n "$gp" ] && break; sleep 0.3; done; jp=$(jq_ "$(sdir)/judge.json" 's.pid||""' 2>/dev/null); }
jset() { node -e 'const fs=require("fs");const f=process.argv[1];const j=JSON.parse(fs.readFileSync(f,"utf8"));eval(process.argv[2]);fs.writeFileSync(f,JSON.stringify(j))' "$(sdir)/judge.json" "$1"; }
slowcheck() { pws; setcfg 'c.gates.slow="sleep 30"'; chook "$(rups p1 '프로그램: 판정 확인')" >/dev/null; node "$CLI" execute 'async (h) => { const r = await h.check("slow"); await h.work("x", { scope: ["lib/**"] }); return h.done("ok"); }' --wait 0 >/dev/null; jwait; }
gone() { for _ in $(seq 1 "${2:-10}"); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.3; done; return 1; }
sleep 300 & decoy=$!
sleep 1.2   # 그 번호를 나중에 받은 프로세스는 기록된 프로세스와 시작 시각이 다르다 (같은 초에 띄우면 이 테스트가 그 차이를 지운다)
slowcheck; kill -9 "$jp" "$gp" 2>/dev/null; jset "j.pid=$decoy; j.gatePid=$decoy"; is "(죽은 판정의 기록이 '도는 중'으로 남고, 그 번호는 다른 프로세스의 것)" "$(jq_ "$(sdir)/judge.json" s.status):$(jq_ "$(sdir)/judge.json" s.pid)" "running:$decoy"
node "$CLI" reset >/dev/null; sleep 0.3; kill -0 "$decoy" 2>/dev/null && ok "reset: 기록의 번호를 받은 무관한 프로세스는 건드리지 않는다" || bad "reset 이 무관한 프로세스를 죽임"
slowcheck; kill -9 "$jp" "$gp" 2>/dev/null; jset "j.pid=$decoy; j.gatePid=$decoy"
for i in 1 2 3 4 5 6; do chook "$(rev PreToolUse p1 Write '{"file_path":"README.md","content":"x"}')" >/dev/null 2>&1; done; is "(사람에게 넘어옴)" "$(st s.status)" handoff
chook "$(rups p2 'retry')" >/dev/null; sleep 0.3; kill -0 "$decoy" 2>/dev/null && ok "사람의 답(retry): 무관한 프로세스는 건드리지 않는다" || bad "사람의 답이 무관한 프로세스를 죽임"
is "(그 걸음을 다시 한다)" "$(st s.status):$(st s.action)" "running:step1"; jwait; node "$CLI" reset >/dev/null
if [ -n "$gp" ] && gone "$gp" 5 && gone "$jp" 5; then ok "reset: 확인된 판정 프로세스와 그 명령은 바로 정리된다"; else bad "reset 뒤에도 판정이 돈다 (judge=$jp gate=$gp)"; kill -9 "$jp" "$gp" 2>/dev/null; fi
slowcheck; kill -9 "$jp" "$gp" 2>/dev/null; jset "j.pid=$decoy"
out=$(node "$CLI" check --wait 0); has "죽은 판정의 번호를 다른 프로세스가 쓰고 있어도 판정이 도는 것으로 치지 않는다" "$out" 'STILL RUNNING'; is "→ 다시 띄운다" "$(jq_ "$(sdir)/judge.json" s.respawns)" 1
jwait; if [ -n "$jp" ] && [ "$jp" != "$decoy" ] && kill -0 "$jp" 2>/dev/null; then ok "새 판정 프로세스가 돈다"; else bad "새 판정 프로세스가 없음 (pid=$jp)"; fi; node "$CLI" reset >/dev/null; gone "$gp" 5 || kill -9 "$gp" 2>/dev/null
slowcheck; realgate=$gp; realjudge=$jp; jset "j.gatePid=$decoy"; node "$CLI" reset >/dev/null
if gone "$realjudge" 5 && kill -0 "$decoy" 2>/dev/null; then ok "게이트 명령은 기록해 둔 그 프로세스일 때만 끝낸다 (번호만 같은 다른 프로세스는 두고, 판정 프로세스는 끝낸다)"; else bad "판정=$realjudge 가 남았거나 무관한 프로세스가 죽음"; fi; kill -9 "$realgate" 2>/dev/null
# 판정 프로세스가 먼저 죽고 그 게이트 명령만 남은 경우: 그 명령은 지켜보는 프로세스도 시간 제한도 없이 돈다 → 판정을 다시 띄울 때, 그리고 흐름을 멈출 때 끝낸다 (띄울 때 적어 둔 시작 시각으로 그 프로세스임을 확인한다)
slowcheck; old=$gp; kill -9 "$jp" 2>/dev/null; sleep 0.2; kill -0 "$old" 2>/dev/null && ok "(판정 프로세스가 죽고 게이트 명령만 남았다)" || bad "게이트 명령이 함께 죽음"
out=$(node "$CLI" check --wait 0); has "죽은 판정 → 다시 띄움" "$out" 'STILL RUNNING'; gone "$old" 5 && ok "다시 띄우기 전에, 남아 있던 게이트 명령을 끝낸다 (둘이 겹쳐 돌지 않는다)" || { bad "남은 게이트 명령이 계속 돈다 (pid $old)"; kill -9 "$old" 2>/dev/null; }
jwait; if [ -n "$gp" ] && [ "$gp" != "$old" ] && kill -0 "$gp" 2>/dev/null; then ok "새 판정의 게이트 명령이 돈다"; else bad "새 게이트 명령이 없음 (gatePid=$gp)"; fi
kill -9 "$jp" 2>/dev/null; sleep 0.2; node "$CLI" reset >/dev/null; gone "$gp" 5 && ok "reset: 판정 프로세스가 죽고 남은 게이트 명령도 끝낸다" || { bad "reset 뒤에도 게이트 명령이 돈다 (pid $gp)"; kill -9 "$gp" 2>/dev/null; }
# 확인할 수 없는 판정 프로세스(여기서는 기록의 pid 를 바꿔 둔다)는 밖에서 끝내지 않는다 → 그 프로세스가 쓸모없어진 것을 스스로 알고 명령을 끝낸다
slowcheck; realgate=$gp; realjudge=$jp; jset "j.pid=$decoy"; chook "$(rups p2 'harness stop')" >/dev/null; is "(흐름을 멈춤)" "$(st s.status)" stopped
if gone "$realgate" 12 && gone "$realjudge" 5; then ok "멈춘 흐름의 판정은 스스로 명령을 끝내고 사라진다"; else bad "판정이 스스로 끝나지 않음 (judge=$realjudge gate=$realgate)"; kill -9 "$realjudge" "$realgate" 2>/dev/null; fi
kill -0 "$decoy" 2>/dev/null && ok "그동안 무관한 프로세스는 그대로다" || bad "무관한 프로세스가 죽음"
kill "$decoy" 2>/dev/null; wait "$decoy" 2>/dev/null
# 그 확인에 쓰는 것: 프로세스의 명령줄과 부모 (Linux 는 /proc, 그 밖에는 ps). 해석은 따로 떼어 검사한다 (이 머신에 없는 쪽의 모양도)
if node - "$HERE" <<'N'
const J = require(process.argv[2] + '/scripts/judge.cjs'); const assert = require('assert');
const { spawn } = require('child_process');
// /proc/<pid>/cmdline · stat  (stat: "pid (이름) 상태 ppid pgid … 22번째 = 시작 시각")
const STAT = '4242 (node) S 4100 4242 4242 0 -1 4194304 100 0 0 0 5 3 0 0 20 0 11 0 987654 1000000 2000 18446744073709551615';
assert.deepStrictEqual(J.parseProc('/usr/bin/node\0/p/scripts/harness.cjs\0_judge\0ab12cd34:7\0', STAT), { args: '/usr/bin/node /p/scripts/harness.cjs _judge ab12cd34:7', ppid: 4100, pgid: 4242, start: '987654' });
assert.deepStrictEqual(J.parseProc('sleep\x00300\x00', STAT.replace('(node)', '(my (odd) name)').replace(' S 4100 4242 ', ' R 1 77 ')), { args: 'sleep 300', ppid: 1, pgid: 77, start: '987654' }, '이름에 괄호와 공백');
assert.deepStrictEqual(J.parseProc('sleep\x00300\x00', '77 (sleep) R 1 77 77 0'), { args: 'sleep 300', ppid: 1, pgid: 77, start: null }, '시작 시각이 없는 줄');
assert.strictEqual(J.parseProc('', '9 (kthreadd) S 0 0 0'), null, '명령줄이 없는 프로세스(커널 스레드)');
assert.strictEqual(J.parseProc('x\0', 'garbage'), null);
// ps -o ppid=,pgid=,lstart=,args= (lstart 를 모르는 ps 에는 그것 없이 묻는다)
assert.deepStrictEqual(J.parsePs('  501   777 Tue Dec  1 04:03:37 2026     /usr/local/bin/node /p/harness.cjs _judge ab12cd34:7\n', true), { args: '/usr/local/bin/node /p/harness.cjs _judge ab12cd34:7', ppid: 501, pgid: 777, start: 'Tue Dec 1 04:03:37 2026' });
assert.deepStrictEqual(J.parsePs('  501   777 /usr/local/bin/node /p/harness.cjs _judge ab12cd34:7\n', false), { args: '/usr/local/bin/node /p/harness.cjs _judge ab12cd34:7', ppid: 501, pgid: 777, start: null });
assert.strictEqual(J.parsePs('', true), null); assert.strictEqual(J.parsePs('ps: illegal option\n', true), null); assert.strictEqual(J.parsePs('  501   777 /usr/bin/node x\n', true), null, '시각이 있어야 하는데 없다');
// 이 머신에서 실제로: 자기 자신과, 방금 띄운 자식
const me = J.procInfo(process.pid);
assert(me && me.ppid === process.ppid && /node/.test(me.args), 'procInfo(self) → ' + JSON.stringify(me));
assert.strictEqual(J.procInfo(0), null); assert.strictEqual(J.procInfo(1), null); assert.strictEqual(J.procInfo(-5), null); assert.strictEqual(J.procInfo('12'), null);
const child = spawn(process.execPath, ['-e', 'setTimeout(() => {}, 20000)', '_judge', 'feedc0de:31'], { stdio: 'ignore' });
const until = Date.now() + 5000; let ci = null;
while (Date.now() < until && !(ci = J.procInfo(child.pid))) { /* 뜰 때까지 */ }
try {
  assert(ci && ci.ppid === process.pid, 'procInfo(child) → ' + JSON.stringify(ci));
  assert.strictEqual(J.judgeProc({ pid: child.pid, run: 'feedc0de', seq: 31 }), 'yes', '명령줄에 그 판정의 표식이 있다');
  assert.strictEqual(J.judgeProc({ pid: child.pid, run: 'feedc0de', seq: 3 }), 'no', '다른 걸음의 판정이 아니다 (3 은 31 의 앞부분일 뿐)');
  assert.strictEqual(J.judgeProc({ pid: child.pid, run: 'eedc0de', seq: 31 }), 'no', '다른 실행의 판정이 아니다');
  assert.strictEqual(J.judgeProc({ pid: process.pid, run: 'feedc0de', seq: 31 }), 'no', '살아 있지만 다른 프로세스');
} finally { child.kill('SIGKILL'); }
// 게이트 명령 확인: 자기 그룹의 우두머리로 띄운 그 프로세스이고, 시작 시각이 띄울 때 적어 둔 것과 같아야 한다
const g = spawn('/bin/sh', ['-c', 'sleep 20'], { detached: true, stdio: 'ignore' });
const until2 = Date.now() + 5000; let gi = null;
while (Date.now() < until2 && !(gi = J.procInfo(g.pid))) { /* 뜰 때까지 */ }
try {
  assert(gi && gi.pgid === g.pid && gi.ppid === process.pid && gi.start, 'procInfo(gate) → ' + JSON.stringify(gi));
  assert.strictEqual(J.gateProc({ pid: process.pid, gatePid: g.pid, gateStart: gi.start }, true), true, '그 명령이다 (판정 프로세스가 살아 있다)');
  assert.strictEqual(J.gateProc({ pid: 999999, gatePid: g.pid, gateStart: gi.start }, false), true, '판정 프로세스가 죽고 남은 것도 시작 시각으로 알아본다');
  assert.strictEqual(J.gateProc({ pid: process.pid, gatePid: g.pid, gateStart: 'Mon Jan 1 00:00:00 2001' }, true), false, '번호만 같고 시작 시각이 다르다');
  assert.strictEqual(J.gateProc({ pid: process.pid + 1, gatePid: g.pid, gateStart: gi.start }, true), false, '살아 있는 판정 프로세스의 자식이 아니다');
  assert.strictEqual(J.gateProc({ pid: process.pid, gatePid: g.pid, gateStart: null }, true), true, '시작 시각을 모르면: 확인된 판정 프로세스의 자식일 때만');
  assert.strictEqual(J.gateProc({ pid: process.pid, gatePid: g.pid, gateStart: null }, false), false, '시작 시각도 모르고 판정 프로세스도 확인되지 않았다');
  assert.strictEqual(J.gateProc({ pid: process.ppid, gatePid: process.pid, gateStart: J.procInfo(process.pid).start }, false), J.procInfo(process.pid).pgid === process.pid, '그룹의 우두머리가 아닌 프로세스는 게이트 명령이 아니다');
} finally { try { process.kill(-g.pid, 'SIGKILL'); } catch { /* 이미 끝남 */ } }
assert.strictEqual(J.gateProc({ pid: 1, gatePid: null }, true), false); assert.strictEqual(J.gateProc(null, true), false);
assert.strictEqual(J.judgeProc({ pid: null, run: 'a', seq: 1 }), 'no'); assert.strictEqual(J.judgeProc(null), 'no');
N
then ok "프로세스 확인: /proc · ps 해석, 자기 자신과 자식, 판정 표식 대조"; else bad "프로세스 확인(procInfo · judgeProc)"; fi

# 범위 글로브(맞춤 · 검증)와 프로그램 문법 — 7번~17번과 그 리뷰에서 나온 것
if node - "$HERE" <<'N'
const P = require(process.argv[2] + '/scripts/program.cjs'); const G = require(process.argv[2] + '/scripts/glob.cjs'); const assert = require('assert');
const free = { gates: { cc: 'x' } };
const errs = (c) => P.compile(c, free).errors.join('\n');
const ok = (c) => assert.strictEqual(errs(c), '', c);
const no = (c, frag) => assert(errs(c).includes(frag), c + '\n→ ' + (errs(c) || '(accepted)') + '\n  want: ' + frag);
const sc = (g) => errs('async (h) => { await h.work("t", { scope: [' + JSON.stringify(g) + '] }); return h.done(); }');
const m = (g, p) => G.matcher(g).test(p);
for (const [g, yes, nope] of [
  ['src', ['src', 'src/a.ts', 'src/x/y/a.ts'], ['src2', 'srcx/a', 'a/src']],                         // 와일드카드가 없으면 그 경로와 그 아래 전부
  ['src/**', ['src/a', 'src/x/y'], ['src', 'srcx/a']],
  ['src/**/*.{ts,tsx}', ['src/a.ts', 'src/x/y/a.tsx'], ['src/a.js', 'lib/a.ts', 'src/a.ts/x']],
  ['{lib,test}/**', ['lib/a', 'test/x/y'], ['docs/a', 'libx/a']],
  ['docs/', ['docs/a.md', 'docs/x/y.md'], ['docs', 'doc/a']],
  ['app/[id]/**', ['app/[id]/page.tsx'], ['app/i/page.tsx', 'app/d/page.tsx']],                      // 대괄호는 글자 그대로 (Next.js · SvelteKit 의 폴더 이름)
  ['app/[[...slug]]/page.tsx', ['app/[[...slug]]/page.tsx'], ['app/s/page.tsx']],
  ['src/routes/[slug]/+page.svelte', ['src/routes/[slug]/+page.svelte'], ['src/routes/s/+page.svelte', 'src/routes/[slug]/page.svelte']],
  ['app/(marketing)/**', ['app/(marketing)/x.tsx'], ['app/marketing/x.tsx']],
  ['lib/a?.txt', ['lib/ab.txt'], ['lib/a.txt', 'lib/a/.txt']],
  ['././src/*.ts', ['src/a.ts'], ['src/x/a.ts']],
  ['a/**/**/b', ['a/b', 'a/x/b', 'a/x/y/b'], ['ab', 'a/xb']],
]) { for (const p of yes) assert.strictEqual(m(g, p), true, g + ' ~ ' + p); for (const p of nope) assert.strictEqual(m(g, p), false, g + ' !~ ' + p); }
const t0 = Date.now();   // 별이 여럿인 글로브도 맞지 않는 경로 하나에 시간이 걸리지 않는다 (정규식이었을 때는 몇 초)
for (const [g, p] of [['src/*****************x.ts', 'src/' + 'a'.repeat(37)], ['src/**/*a*a*a*a*a*a*a*.ts', 'src/' + 'a'.repeat(40)], ['a/**a**a**a**a**a**a**a**b', 'a/' + 'a'.repeat(3000)]]) assert.strictEqual(m(g, p), false, g);
assert(Date.now() - t0 < 1500, 'glob match took ' + (Date.now() - t0) + ' ms');
for (const g of ['{lib,test}/**/*.{ts,tsx}', 'src', 'app/[id]/**', 'src/routes/[slug]/+page.svelte', 'src/[z-a].ts']) assert.strictEqual(sc(g), '', g);
for (const [g, frag] of [['{a,{b,c}}/**', 'nested or unbalanced'], ['src/{a,b', 'nested or unbalanced'], ['src/{a,b}{c,d}{e,f}{g,h}{i,j}{k,l}{m,n}', 'more than 64 patterns'],
  ['{src,.git}/**', 'hidden paths'], ['{src,..}/x', 'only relative'], ['{src,-rf}/x', 'may not start with "-"'], ['{*,src}/**', 'too broad']]) assert(sc(g).includes(frag), g + ' → ' + (sc(g) || '(accepted)'));
// 문법
ok('async h => { await h.check("cc"); return h.done(); }');
ok('async (h) => { const r = await h.check("cc"); if (r?.pass) return h.done(); return h.handoff("x"); }');
no('async (h) => { const r = await h.check("cc"); const x = r.route ?? "none"; return h.done(); }', '"??" is not supported (use ||)');
no('async (h) => { const r = await h.check("cc"); if (r.route === undefined) return h.done(); return h.handoff("x"); }', '"undefined" is not supported');
no('async (h) => { const scope = ["lib/**"]; await h.work("t", { scope }); return h.done(); }', 'shorthand property "scope" is not supported');
// 결과에 없는 필드 · 객체가 아닌 값의 속성: 실행기에서는 조용히 undefined 가 되거나 멈춘다 → 검증에서 거부한다 (이름에 담지 않고 바로 쓴 것도 같다)
const pre = 'async (h) => { const r = await h.check("cc"); const w = await h.work("t", { scope: ["lib/**"] }); ';
const end = ' return h.handoff("x"); }';
no(pre + 'if (r.passed) return h.done();' + end, '"r.passed" does not exist: a check result has only pass, route, report, exit');
no(pre + 'if (w.pass) return h.done();' + end, '"w.pass" does not exist: a step result has only ok');
no(pre + 'if (r.pass.x) return h.done();' + end, '"r.pass" is a plain value; it has no property "x"');
no('async (h) => { for (const i of h.retries(2)) { if (i.n) return h.done(); } return h.handoff("x"); }', '"i" is a number (the retry counter); it has no property "n"');
no('async (h) => { if ((await h.check("cc")).passed) return h.done();' + end, '"h.check(…).passed" does not exist');
ok('async (h) => { if ((await h.check("cc")).pass) return h.done();' + end);
no(pre + 'const p = r.pass; if (p.x) return h.done();' + end, '"p" is a plain value');
no(pre + 'const s = ' + '`${r.report}`' + '; if (s.length) return h.done();' + end, '"s" is a plain value');
no(pre + 'const n = null; if (n.x) return h.done();' + end, '"n" is a plain value');
no(pre + 'const o = { r: r }; if (o.r.passed) return h.done();' + end, '"o.r.passed" does not exist');
ok(pre + 'const o = { r: r }; if (o.r.pass) return h.done();' + end);
no(pre + 'const o = { r: r }; if (o.q) return h.done();' + end, '"o" has no property "q" (it has: r)');
no(pre + 'const b = r || w; if (b.passed) return h.done();' + end, '"b.passed" does not exist');
ok(pre + 'const b = r || w; if (b.pass) return h.done();' + end);
// "x && T" 의 값은 거짓인 값이거나 T 다 → 참으로 확인된 자리("b && …" 의 오른쪽 · if (b) { … } 안)에서만 T 의 필드를 읽을 수 있다
no(pre + 'const b = r.pass && w; if (b.ok) return h.done();' + end, '"b" may be a plain value here');
ok(pre + 'const b = r.pass && w; if (b && b.ok) return h.done();' + end);
ok(pre + 'const b = r.pass && w; if (b) { if (b.ok) return h.done(); }' + end);
no(pre + 'const b = r.pass && w; if (b && b.pass) return h.done();' + end, '"b.pass" does not exist: a step result has only ok');
no(pre + 'const b = r.pass && w; if (b) { return h.handoff("n"); } else { if (b.ok) return h.done(); }' + end, '"b" may be a plain value here');
no(pre + 'const b = r.pass && w; if (r.pass && b.ok) return h.done();' + end, '"b" may be a plain value here');
no(pre + 'const b = r.pass || w; if (b && b.ok) return h.done();' + end, 'cannot tell what "b" is');
no(pre + 'const b = r.pass && w; const k = b && b.ok; if (k.x) return h.done();' + end, '"k" is a plain value');
ok(pre + 'const b = r.pass && w; const c = b && r; if (c && c.pass) return h.done();' + end);
// 경로(o.x)도 같다: 안내 문구가 권하는 모양 그대로 통과한다
ok(pre + 'const b = r.pass && w; const o = { x: b }; if (o.x && o.x.ok) return h.done();' + end);
ok(pre + 'const b = r.pass && w; const o = { x: b }; if (o.x) { if (o.x.ok) return h.done(); }' + end);
no(pre + 'const b = r.pass && w; const o = { x: b }; if (o.x.ok) return h.done();' + end, '"o.x" may be a plain value here');
no(pre + 'const b = r.pass && w; const o = { x: b, y: b }; if (o.y && o.x.ok) return h.done();' + end, '"o.x" may be a plain value here');
no(pre + 'const b = r.pass && w; const o = { x: b }; if (o.x && o.x.pass) return h.done();' + end, '"o.x.pass" does not exist: a step result has only ok');
// 왼쪽이 리터럴이면 어느 쪽이 값인지 정해져 있다
ok(pre + 'const b = null || w; if (b.ok) return h.done();' + end);
no(pre + 'const b = "x" || w; if (b.ok) return h.done();' + end, '"b" is a plain value');
no(pre + 'const b = false && w; if (b.ok) return h.done();' + end, '"b" is a plain value');
ok(pre + 'const b = true && w; if (b.ok) return h.done();' + end);
ok(pre + 'const a = ["lib/**"]; if (a.length) return h.done();' + end);
no(pre + 'const a = ["lib/**"]; if (a.size) return h.done();' + end, 'is an array; only .length can be read');
ok(pre + 'if (r.pass && w.ok) return h.done(' + '`ok ${r.report}`' + '); if (r.route === "unit") return h.handoff(' + '`failed: ${r.exit}`' + ');' + end);
// 검증을 통과한 것은 실행기에서도 멈추지 않는다
for (const c of [pre + 'const o = { r: r }; if (o.r.pass) return h.done();' + end, pre + 'const a = ["lib/**"]; if (a.length) return h.done();' + end, pre + 'const b = r || w; if (b.pass) return h.done();' + end,
  pre + 'const b = r.pass && w; if (b && b.ok) return h.done();' + end, pre + 'const b = r.pass && w; if (b) { if (b.ok) return h.done(); }' + end, pre + 'const b = r.pass && w; const c = b && r; if (c && c.pass) return h.done();' + end,
  pre + 'const b = null || w; if (b.ok) return h.done();' + end, pre + 'const b = true && w; if (b.ok) return h.done();' + end,
  pre + 'const b = r.pass && w; const o = { x: b }; if (o.x && o.x.ok) return h.done();' + end, pre + 'const b = r.pass && w; const o = { x: b }; if (o.x) { if (o.x.ok) return h.done(); }' + end]) {
  for (const pass of [false, true]) {
    const { ast, errors } = P.compile(c, free);
    assert.deepStrictEqual(errors, [], c);
    const tr = [{ key: P.next(ast, [], 40).step.key, result: { pass, route: null, report: 'r', exit: pass ? 0 : 1 } }];
    tr.push({ key: P.next(ast, tr, 40).step.key, result: { ok: true } });
    assert(P.next(ast, tr, 40).end, c + ' (pass=' + pass + ')');
  }
}
N
then ok "글로브 맞춤 · 범위 검증 · 문법 · 결과 필드 검사"; else bad "글로브 · 문법 테스트"; fi
pws; setcfg 'delete c.writable'; chook "$(rups p1 '프로그램: 대괄호 폴더')" >/dev/null
out=$(node "$CLI" execute 'async (h) => { await h.work("x", { scope: ["app/[id]/**"] }); return h.done("ok"); }'); has "대괄호 폴더 이름을 쓴 범위를 받아들인다" "$out" 'ACCEPTED'
cexp "대괄호는 글자 그대로: app/[id]/page.tsx 허용" 0 "$(rev PreToolUse p1 Write '{"file_path":"app/[id]/page.tsx","content":"x"}')"; cexp "app/i/page.tsx 는 범위 밖" 2 "$(rev PreToolUse p1 Write '{"file_path":"app/i/page.tsx","content":"x"}')"
# 위쪽 폴더에 저장소가 아닌 .git 폴더가 있을 뿐인 프로젝트: git 저장소가 아니다 → 전처럼 범위 검사 없이 진행한다 (걸음마다 사람에게 넘기지 않는다)
pws; P0="$(mktemp -d)"; mkdir "$P0/.git"; mv "$W" "$P0/proj"; W="$P0/proj"; cd "$W"
gstep 'mkdir -p lib; echo fixed >> lib/keep.txt'; has "저장소가 아닌 .git 폴더 아래의 프로젝트는 넘기지 않는다" "$OUT" 'DONE: claimed'
gws; GIT_CONFIG_GLOBAL=/dev/null GIT_TEST_ASSUME_DIFFERENT_OWNER=1 gstep 'echo fixed >> lib/keep.txt'; has "git 이 답하지 못할 때의 사유에 끄는 방법이 있다" "$(st s.handoff.reason)" 'scope_check'
# 락: 하드 링크를 만들 수 없는 파일 시스템에서도(배타적 생성으로) 한 번에 하나만 들어간다
ws; cat > lk2.cjs <<'K'
const fs = require('fs');
fs.linkSync = () => { throw Object.assign(new Error('hard links are not supported here'), { code: 'ENOTSUP' }); };
const L = require(process.env.LIB), d = process.argv[2];
for (let i = 0; i < 25; i++) L.withLock(d, () => { const f = d + '/inside'; fs.appendFileSync(f, '+'); if (fs.readFileSync(f, 'utf8').length > 1) fs.appendFileSync(d + '/overlap', 'x\n'); L.sleep(2); fs.writeFileSync(f, ''); });
fs.appendFileSync(d + '/finished', 'x\n');
K
for i in 1 2 3 4 5 6; do node lk2.cjs "$W" & done; wait
[ ! -e overlap ] && [ "$(wc -l < finished | tr -d ' ')" = 6 ] && ok "락(하드 링크 없음): 6개 프로세스 × 25번, 동시에 들어간 적 없음" || bad "락(하드 링크 없음): 겹침 $(wc -l < overlap 2>/dev/null) · 끝난 프로세스 $(wc -l < finished 2>/dev/null)"

echo "[V] 코드 리뷰(2026-12-29)에서 재현한 것들"
HO() { for i in 1 2 3 4 5 6; do chook "$(rev PreToolUse p1 Write "{\"file_path\":\"out$i.md\",\"content\":\"x\"}")" >/dev/null 2>&1; done; }   # 범위 밖 쓰기를 반복해 사람에게 넘긴다
msof() { node -e 'const t=Date.now();const r=require("child_process").spawnSync("node",[process.env.HOOK],{input:process.argv[1],env:{...process.env,CLAUDE_PROJECT_DIR:process.argv[2]}});console.log(r.status+":"+(Date.now()-t<2000?"fast":"slow "+(Date.now()-t)))' "$1" "$W"; }
# 락: 자기 자신을 기다리지 않는다 · 얻지 못한 PreToolUse 는 통과시키지 않는다 · 오래 걸리는 정당한 작업의 락을 빼앗지 않는다
pws; chook "$(rups p1 '버튼 추가')" >/dev/null
is "계획 단계를 시작하는 첫 차단이 락을 기다리지 않는다" "$(msof "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')")" "2:fast"
wstart '락'; printf '%s:1:x' "$$" > "$(sdir)/lock"
out=$(printf '%s' "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" | CLAUDE_PROJECT_DIR="$W" node "$HOOK" 2>&1 >/dev/null); is "락을 얻지 못하면 범위 안의 쓰기도 막는다" "$?" 2; has "이유와 다시 부르라는 안내" "$out" 'Make the same call again'
fcheck() { fev PreToolUse c2 ",\"tool_name\":\"Bash\",\"tool_input\":$(chk "$1")"; }
cexp "락을 얻지 못하면 다른 세션의 check 도 막는다" 2 "$(fcheck check)"; cexp "status 는 통과" 0 "$(fcheck status)"; cexp "WebFetch 는 통과" 0 "$(rev PreToolUse p1 WebFetch '{"url":"https://example.com"}')"
cexp "락을 얻지 못해도 읽기는 막지 않는다" 0 "$(rev PreToolUse p1 Read '{"file_path":"lib/a.txt"}')"
is "남의 락은 그대로" "$(cat "$(sdir)/lock")" "$$:1:x"; rm "$(sdir)/lock"
# 나란히 낸 호출: 첫 안내를 보기 전에 정해진 것이다 → 한 번으로 센다. 안내를 본 뒤의 반복은 센다
pws; chook "$(rups p1 '버튼 추가')" >/dev/null
for i in 1 2 3 4 5 6 7 8 9 10; do printf '%s' "$(rev PreToolUse p1 Write "{\"file_path\":\"lib/$i.txt\",\"content\":\"x\"}")" | env -u DEVIN_PROJECT_DIR CLAUDE_PROJECT_DIR="$W" STEP_HARNESS_BURST_MS=5000 node "$HOOK" >/dev/null 2>&1 & done; wait
is "나란히 막힌 10개로 사람에게 넘어가지 않는다" "$(st s.status):$(st '(s.blocks||0)<=1')" "running:true"; is "흐름은 한 번만 시작된다" "$(grep -c '"ev":"start"' "$(sdir)/log.jsonl")" 1
chook "$(rups p2 '버튼 추가')" >/dev/null; for i in 1 2 3 4; do printf '%s' "$(rev PreToolUse p2 Write "{\"file_path\":\"lib/$i.txt\",\"content\":\"x\"}")" | env -u DEVIN_PROJECT_DIR CLAUDE_PROJECT_DIR="$W" STEP_HARNESS_BURST_MS=600 node "$HOOK" >/dev/null 2>&1; sleep 0.4; done
is "한도보다 짧은 간격으로 계속 막히면 횟수가 올라간다 (창이 밀리지 않는다)" "$(st 's.blocks>=1')" true
# 읽을 수 없는 상태 파일: 버리는 명령은 듣는다
for f in state flow; do
  wstart "손상 $f"; echo '{bad' > "$(sdir)/$f.json"; cexp "$f.json 손상 → 쓰기 차단" 2 "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')"
  out=$(chook "$(rups p2 '왜 안 돼?')"); has "$f.json 손상: 푸는 방법을 알린다" "$out" 'harness stop'
  out=$(node "$CLI" check); is "$f.json 손상: check 는 exit 1" "$?" 1; has "$f.json 손상: check 도 이유를 말한다" "$out" 'cannot be read'
  chook "$(rups p2 'harness stop')" >/dev/null; [ -f "$(sdir)/$f.json.corrupt" ] && ok "$f.json 은 옆으로 옮긴다" || bad "$f.json 이 옮겨지지 않음"
  out=$(chook "$(rups p3 '버튼 추가')"); has "$f.json 손상: harness stop 뒤에는 처음부터" "$out" 'plan-first'
  wstart "손상 $f 2"; echo '{bad' > "$(sdir)/$f.json"; node "$CLI" reset >/dev/null; is "$f.json 손상: reset 이 듣는다" "$?:$(node "$CLI" next)" "0:[step-harness] No flow is active."
done
# 하네스 파일을 고치려는 호출의 반복도 센다
pws; wstart '보호'; for i in 1 2 3 4 5 6; do chook "$(rev PreToolUse p1 Bash '{"command":"echo x > .step-harness/config.json"}')" >/dev/null 2>&1; done; is "하네스 파일을 고치려는 호출의 반복 → handoff" "$(st s.status)" handoff
pws; wstart '리포트 읽기'; cexp "리포트를 sed -n 으로 읽는 것은 읽기다" 0 "$(rev PreToolUse p1 Bash '{"command":"sed -n 1,20p .step-harness/reports/cc.txt"}')"
# 사용자가 계획 단계에서 턴을 끊음(Stop 이 오지 않는다) → 새 프롬프트가 새 과제다
pws; chook "$(rups p1 '옛 과제')" >/dev/null; chook "$(rev PreToolUse p1 Write '{"file_path":"lib/a.txt","content":"x"}')" >/dev/null 2>&1; is "(계획 단계)" "$(st s.status):$(st s.lazy)" "running:true"
out=$(chook "$(rups p2 '새 과제')"); hasnt "앞의 과제를 다시 지시하지 않는다" "$out" '옛 과제'; has "처음부터" "$out" 'plan-first'
out=$(printf '%s' "$(rev PreToolUse p2 Write '{"file_path":"lib/a.txt","content":"x"}')" | CLAUDE_PROJECT_DIR="$W" node "$HOOK" 2>/dev/null); has "과제는 새 프롬프트" "$out" 'TASK: 새 과제'
chook "$(rups p3 '<task-notification>x</task-notification>')" >/dev/null; is "작업 알림은 계획 단계를 접지 않는다" "$(st s.status)" running
# 서브에이전트의 종류는 그 필드로만 대조한다
agws; cexp "종류가 다르고 설명에만 이름이 적힘 → 차단" 2 "$(rev PreToolUse p1 Agent '{"description":"fixer","prompt":"make lib/done.txt","subagent_type":"general-purpose"}')"
cexp "종류를 생략하고 설명에만 이름이 적힘 → 차단" 2 "$(rev PreToolUse p1 Agent '{"description":"fixer","prompt":"make lib/done.txt"}')"
cexp "과제 문장이 설명에만 있음 → 차단" 2 "$(rev PreToolUse p1 Agent '{"description":"make lib/done.txt","prompt":"other","subagent_type":"fixer"}')"; cexp "맞는 호출은 통과" 0 "$(rev PreToolUse p1 Agent "$AGI")"
# 게이트 이름과 리포트 파일
pws; setcfg 'c.gates={"린트":"echo L; exit 1","빌드":"echo B; exit 1","a/b":"echo S; exit 1","a_b":"echo U; exit 1"}; delete c.done_when'; chook "$(rups p1 '프로그램: 게이트')" >/dev/null
node "$CLI" execute 'async (h) => { const a = await h.check("린트"); const b = await h.check("빌드"); const c = await h.check("a/b"); const d = await h.check("a_b"); await h.work(`${a.report} ${b.report} ${c.report} ${d.report}`, { scope: ["lib/**"] }); return h.done("ok"); }' >/dev/null
is "게이트마다 리포트가 따로 남는다" "$(cat $(jq_ "$(sdir)/flow.json" 's.actions.step5.work') | tr -d '\n')" LBSU
# 안내하는 명령은 어느 폴더에서 돌아도 이 프로젝트의 것이다
pws; mkdir -p lib/mod; git init -q .; git init -q lib/mod; wstart '하위 저장소'; c=$(node "$CLI" next | grep 'harness.cjs' | head -1); out=$(cd lib/mod && eval "$c"); has "하위 저장소 폴더에서 불러도 같은 흐름" "$out" 'NOT DONE'
cexp "프로젝트를 적은 명령은 통과" 0 "$(rev PreToolUse p1 Bash "$(node -e 'console.log(JSON.stringify({command:process.argv[1].trim()}))' "$c")")"
cexp "다른 프로젝트를 적은 명령은 차단" 2 "$(rev PreToolUse p1 Bash "{\"command\":\"node \\\"$CLI\\\" check --root \\\"/tmp\\\"\"}")"
out=$(node "$CLI" search --root "$W" cc); has "search 는 --root 뒤의 검색어를 읽는다" "$out" 'matching "cc"'
# 넘어온 흐름: 그것을 시작하지 않은 세션은 답하거나 이어받을 때까지 읽기만
pws; wstart '넘김'; HO; is "(넘어옴)" "$(st s.status)" handoff
cexp "넘어온 흐름: 다른 세션의 쓰기 차단" 2 "$(fev PreToolUse c2 ',"tool_name":"Write","tool_input":{"file_path":"lib/a.txt","content":"x"}')"; cexp "읽기는 자유" 0 "$(fev PreToolUse c2 ',"tool_name":"Read","tool_input":{"file_path":"lib/a.txt"}')"
out=$(chook "$(fev UserPromptSubmit c2 ',"prompt":"README 고쳐줘"')"); has "답하거나 이어받는 법을 알린다" "$out" 'harness continue'; cexp "프롬프트 뒤에도 쓰기 차단" 2 "$(fev PreToolUse c2 ',"tool_name":"Write","tool_input":{"file_path":"lib/a.txt","content":"x"}')"
chook "$(rups p2 '내가 직접 할게')" >/dev/null; cexp "시작한 세션은 다음 턴부터 사람이 주도한다" 0 "$(rev PreToolUse p2 Write '{"file_path":"README.md","content":"x"}')"; cexp "그래도 하네스 파일은 못 고친다" 2 "$(rev PreToolUse p2 Write '{"file_path":".step-harness/config.json","content":"x"}')"
chook "$(fev UserPromptSubmit c2 ',"prompt":"harness continue"')" >/dev/null; is "harness continue 로 이어받는다" "$(st s.status):$(st s.mainSession)" "handoff:c2"
# 위임한 작업자도 셸 · MCP 설정을 따른다
pws; setcfg 'c.exec_allow=["npm test"]'; chook "$(rups p1 '프로그램: 위임')" >/dev/null; node "$CLI" execute "$AGP" >/dev/null; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")" >/dev/null
cexp "작업자: 허용 목록 밖의 셸 차단" 2 "$(rev PreToolUse p1 Bash '{"command":"touch z"}' "$SUB")"; cexp "작업자: 허용 목록의 셸" 0 "$(rev PreToolUse p1 Bash '{"command":"npm test"}' "$SUB")"; cexp "작업자: 읽는 셸은 자유" 0 "$(rev PreToolUse p1 Bash '{"command":"ls lib"}' "$SUB")"
cexp "작업자: MCP 로 범위 밖 쓰기 차단" 2 "$(rev PreToolUse p1 mcp__filesystem__write_file "{\"path\":\"$W/out.md\",\"content\":\"x\"}" "$SUB")"
pws; setcfg 'c.work_shell=false; c.work_mcp=false'; chook "$(rups p1 '프로그램: 위임')" >/dev/null; node "$CLI" execute "$AGP" >/dev/null; chook "$(rev PreToolUse p1 Agent "$AGI")" >/dev/null; chook "$(rev PostToolUse p1 Agent "$AGI" "$ASYNC")" >/dev/null
cexp "work_shell=false: 작업자의 셸 차단" 2 "$(rev PreToolUse p1 Bash '{"command":"npm test"}' "$SUB")"; cexp "work_mcp=false: 작업자의 MCP 차단" 2 "$(rev PreToolUse p1 mcp__x__y '{}' "$SUB")"
# MCP 로 옮기기: 도착 자리와 옮겨지는 자리 모두 범위를 지킨다. 경로가 아닌 값은 문제 삼지 않는다
pws; echo x > lib/a.txt; wstart 'MCP'; mv_() { printf '{"source":"%s","destination":"%s"}' "$1" "$2"; }
cexp "MCP 이동: 도착이 범위 밖" 2 "$(rev PreToolUse p1 mcp__filesystem__move_file "$(mv_ "$W/lib/a.txt" "$W/out.txt")")"; cexp "MCP 이동: 출발이 범위 밖" 2 "$(rev PreToolUse p1 mcp__filesystem__move_file "$(mv_ "$W/gate.sh" "$W/lib/g.sh")")"
cexp "MCP 이동: 범위 안" 0 "$(rev PreToolUse p1 mcp__filesystem__move_file "$(mv_ "$W/lib/a.txt" "$W/lib/b.txt")")"; cexp "MCP: 범위 밖에서 복사해 오기" 0 "$(rev PreToolUse p1 mcp__filesystem__copy_file "$(mv_ "$W/gate.sh" "$W/lib/g.sh")")"
cexp "MCP: 경로가 아닌 destination" 0 "$(rev PreToolUse p1 mcp__travel__book '{"destination":"Seoul"}')"
for c in 'mcp__gh__issue {"target":"owner/repo"}' 'mcp__fs__read_multiple_files {"paths":["docs/a.md","gate.sh"]}' 'mcp__img__remove_background {"source":"assets/in.png"}' 'mcp__fs__list_directory {"path":"/"}'; do cexp "MCP: 범위 밖을 쓰는 것이 아니다 (${c%% *})" 0 "$(rev PreToolUse p1 "${c%% *}" "${c#* }")"; done
cexp "MCP: 이름에 쓰기가 섞이면 읽기로 치지 않는다" 2 "$(rev PreToolUse p1 mcp__fs__find_and_replace '{"path":"README.md"}')"
# 흐름이 도는 중에 프로젝트 폴더가 옮겨져도 안내하는 명령은 지금의 자리를 가리킨다
pws; wstart '이사'; mv "$W" "$W-moved"; W="$W-moved"; cd "$W"; has "옮긴 뒤의 명령" "$(node "$CLI" next)" "--root \"$(node -p 'process.cwd()')\""
# 락을 쥔 프로세스가 있어도 hook 은 이벤트의 시간 제한(30초) 안에 끝난다
pws; wstart '시간'; printf '%s:1:x' "$$" > "$(sdir)/lock"; t0=$SECONDS; chook "$(rev PostToolUse p1 Write '{"file_path":"lib/a.txt"}' "$BASH_OK")" >/dev/null; t=$((SECONDS-t0)); [ "$t" -lt 20 ] && ok "PostToolUse 가 락을 거듭 기다리지 않는다" || bad "PostToolUse ${t}초"; rm -f "$(sdir)/lock"
# 잘못된 허용 목록은 설정 오류로 알린다
for bad in '["npm (test"]' '"npm test"' '[1]'; do pws; setcfg "c.exec_allow=$bad"; out=$(chook "$(rups p1 '버튼 추가')"); has "exec_allow $bad → 무엇이 틀렸는지 알린다" "$out" 'invalid \"exec_allow\"'; done
out=$(node "$CLI" doctor); has "doctor 도 알린다" "$out" 'invalid "exec_allow"'
# 게이트에 하네스 내부 변수를 넘기지 않는다
pws; setcfg 'c.gates.cc="echo R=[$STEP_HARNESS_ROOT]"'; chook "$(rups p1 '프로그램: 환경')" >/dev/null; node "$CLI" execute 'async (h) => { await h.check("cc"); return h.done("ok"); }' >/dev/null; is "게이트의 STEP_HARNESS_ROOT" "$(cat .step-harness/reports/cc.txt)" "R=[]"
# 읽을 수 없는 이벤트
pws; cexp "관여하는 프로젝트: 읽을 수 없는 이벤트는 성공으로 끝내지 않는다" 1 '{not json'; W="$(mktemp -d)"; cd "$W"; cexp "관여하지 않는 프로젝트: 그대로 지나간다" 0 '{not json'
if node - "$HERE" <<'N'
const assert = require('assert'); const fs = require('fs'); const HERE = process.argv[2];
const P = require(HERE + '/scripts/program.cjs');
const task = (lit) => { const c = P.compile(`async (h) => { await h.work(${lit}, { scope: ["src/**"] }); return h.done("ok"); }`, {}); return c.errors.length ? c.errors[0] : P.next(c.ast, [], 9).step.args[0]; };
assert.strictEqual(task('"caf\\u00e9 \\x41 \\u{1F600} \\r\\n a\\\nb \\q"'), 'caf\u00e9 A \u{1F600} \r\n ab q');
assert.strictEqual(task('`\\u00e9${"\\x41"}\\``'), '\u00e9A`');
for (const bad of ['"\\u12"', '"\\xZZ"', '"\\u{110000}"']) assert(/invalid .* escape/.test(task(bad)), bad);
// 등록 파일: 실패하면 막고, node 가 없으면 하네스를 쓰는 프로젝트에서만 막는다. MCP 서버는 두 매니페스트가 직접 선언한다
const h = JSON.parse(fs.readFileSync(HERE + '/hooks/hooks.json', 'utf8')).hooks.PreToolUse[0].hooks[0];
assert.strictEqual(h.onFailure, 'block');
const cp = require('child_process'), os = require('os'), path = require('path');
const on = fs.mkdtempSync(path.join(os.tmpdir(), 'sh-on-')), off = fs.mkdtempSync(path.join(os.tmpdir(), 'sh-off-')); fs.mkdirSync(on + '/.step-harness');
fs.writeFileSync(off + '/node', '#!/bin/sh\nexit 126\n', { mode: 0o755 }); fs.mkdirSync(on + '/sub');
const run = (dir, first) => cp.spawnSync('/bin/sh', ['-c', h.command], { env: { PATH: `${first}:/usr/bin:/bin`, CLAUDE_PROJECT_DIR: dir, CLAUDE_PLUGIN_ROOT: HERE }, input: '{}' }).status;
// 고장 난 node(버전 관리자의 껍데기 = 126)와 없는 node(127): 하네스를 쓰는 프로젝트(하위 폴더 포함)에서만 실패로 끝난다
assert.deepStrictEqual([run(on, off), run(on + '/sub', off), run(off, off)], [126, 126, 0]);
if (!fs.existsSync('/usr/bin/node') && !fs.existsSync('/bin/node')) assert.deepStrictEqual([run(on, '/nonexistent'), run(off, '/nonexistent')], [127, 0]);
assert.strictEqual(run(off, path.dirname(process.execPath)), 0);
assert(!fs.existsSync(HERE + '/.mcp.json'));
for (const m of ['.claude-plugin', '.devin-plugin']) assert.strictEqual(JSON.parse(fs.readFileSync(`${HERE}/${m}/plugin.json`, 'utf8')).mcpServers['step-harness'].args[0], '${CLAUDE_PLUGIN_ROOT}/scripts/mcp.cjs');
N
then ok "글자 이스케이프 · hook 등록 · 매니페스트"; else bad "글자 이스케이프 · hook 등록 · 매니페스트"; fi

echo; echo "pass=$pass fail=$fail"
[ "$fail" = 0 ]
