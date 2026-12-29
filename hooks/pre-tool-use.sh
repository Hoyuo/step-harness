#!/bin/sh
# Claude Code 의 PreToolUse 등록이 부르는 껍데기 (hooks.json 에서 onFailure: "block").
# 0(통과)과 2(차단)가 아닌 종료는 하네스가 판단하지 못했다는 뜻이다: node 가 없음 · 버전 관리자의 껍데기만 있음 · hook 이 죽음.
#   하네스를 쓰는 프로젝트에서는 그대로 실패로 끝내 호출을 막고, 쓰지 않는 프로젝트의 도구 호출까지 막지는 않는다.
STEP_HARNESS_HOOK=claude-layout node "$(dirname "$0")/../scripts/hook.cjs"
code=$?
case "$code" in 0|2) exit "$code" ;; esac
d="${CLAUDE_PROJECT_DIR:-$PWD}"
while :; do
  if [ -d "$d/.step-harness" ]; then
    echo "[step-harness] the harness hook could not run (exit $code), so this call was not checked. Tell the user." >&2
    exit "$code"
  fi
  case "$d" in */*) d="${d%/*}" ;; *) exit 0 ;; esac
  [ -n "$d" ] || exit 0
done
