#!/usr/bin/env node
'use strict';
// run-tests.sh 를 섹션(`echo "[X] …"` 으로 시작하는 덩어리)마다 따로 떼어 나란히 돌린다. 검사하는 내용은 run-tests.sh 그대로다 (사본을 두지 않는다).
//   node test/run-parallel.cjs            전부
//   node test/run-parallel.cjs Y Z        고른 섹션만
//   JOBS=2 node test/run-parallel.cjs     동시에 돌릴 수 (기본 4. 시간에 민감한 검사가 있어 코어 수만큼 늘리지 않는다)
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const lines = fs.readFileSync(path.join(__dirname, 'run-tests.sh'), 'utf8').split('\n');
const isHead = (l) => /^echo "\[\w+\]/.test(l);
const end = lines.findIndex((l) => l.startsWith('echo; echo "pass=$pass'));
const first = lines.findIndex(isHead);
if (first < 0 || end < 0) { console.error('run-tests.sh 의 모양이 달라졌다 (섹션 제목 또는 마지막 집계 줄을 찾지 못함)'); process.exit(2); }

// 섹션 안에서 정의했지만 뒤의 섹션도 쓰는 것(함수 · 대문자 변수)은 모든 조각의 앞에 넣는다
const shared = [];
for (let i = first; i < end; i++) {
  const l = lines[i];
  let j = i;
  if (/^[a-z_]\w*\(\) *\{/.test(l)) { if (!/\}\s*(#.*)?$/.test(l)) while (lines[++j] !== '}' && !/^ .*; \}$/.test(lines[j])); }
  else if (/^[A-Z][A-Z_]+='/.test(l)) { if ((l.match(/'/g).length % 2)) while (!lines[++j].includes("'")); } else continue;
  shared.push(...lines.slice(i, j + 1));
  i = j;
}
const parts = [];
//   앞 섹션의 작업 폴더를 이어 쓰는 섹션(첫 줄부터 상태를 확인하거나 이벤트를 보낸다)은 앞의 것과 한 조각으로 둔다
for (let i = first; i < end; i++) {
  if (isHead(lines[i])) {
    const name = /\[(\w+)\]/.exec(lines[i])[1];
    const prev = parts[parts.length - 1];
    if (prev && /^(out=|expect |is |has )/.test(lines[i + 1])) prev.names.push(name); else parts.push({ names: [name], body: [] });
  }
  parts[parts.length - 1].body.push(lines[i]);
}
// 긴 섹션은 새 작업 폴더를 만들며 시작하는 줄에서 더 나눈다 (그 줄 앞의 상태에 기대지 않는다. heredoc 안은 건너뛴다)
const CHUNK = 70;
for (let k = 0; k < parts.length; k++) {
  const { names, body } = parts[k];
  let eof = null;
  for (let i = 0; i < body.length; i++) {
    if (eof) { if (body[i] === eof) eof = null; continue; }
    if (i >= CHUNK && body.length - i > 10 && /^[a-z]*ws\b/.test(body[i])) {
      parts.splice(k + 1, 0, { names, body: [`echo "[${names[0]}] (이어서)"`, ...body.slice(i)] });
      body.length = i;
      break;
    }
    const m = /<<'?(\w+)'?/.exec(body[i]);
    if (m && body.includes(m[1], i + 1)) eof = m[1];
  }
}

const want = process.argv.slice(2);
const unknown = want.filter((w) => !parts.some((p) => p.names.includes(w)));
if (unknown.length) { console.error(`없는 섹션: ${unknown.join(', ')} (있는 것: ${parts.flatMap((p) => p.names).join(' ')})`); process.exit(2); }
const queue = parts.filter((p) => !want.length || p.names.some((n) => want.includes(n))).sort((a, b) => b.body.length - a.body.length);
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'step-harness-test-'));
const head = lines.slice(0, first).map((l) => (l.startsWith('HERE=') ? `HERE='${path.resolve(__dirname, '..').replace(/'/g, `'\\''`)}'` : l));
let pass = 0, fail = 0, broken = 0;
const t0 = Date.now();
function next() {
  const p = queue.shift();
  if (!p) return Promise.resolve();
  const file = path.join(tmp, `${p.names.join('-')}-${queue.length}.sh`);
  fs.writeFileSync(file, [...head, "W=''", ...shared, 'ws', ...p.body, lines[end], lines[end + 1], ''].join('\n'));
  return new Promise((resolve) => {
    let out = '';
    const t = Date.now();
    const c = spawn('bash', [file], { stdio: ['ignore', 'pipe', 'pipe'] });
    c.stdout.on('data', (d) => { out += d; });
    c.stderr.on('data', (d) => { out += d; });
    c.on('close', (code) => {
      const m = /pass=(\d+) fail=(\d+)\s*$/.exec(out);
      if (m) { pass += Number(m[1]); fail += Number(m[2]); }
      if (!m || (code !== 0 && m[2] === '0')) broken++;   // 끝까지 돌지 못한 섹션은 실패다
      console.log(`${out.replace(/\n*pass=\d+ fail=\d+\s*$/, '')}  — ${m ? `${m[1]} 통과 · ${m[2]} 실패` : `끝까지 돌지 못함 (exit ${code})`} · ${((Date.now() - t) / 1000).toFixed(0)}초`);
      resolve(next());
    });
  });
}
Promise.all(Array.from({ length: Math.max(1, Number(process.env.JOBS) || 4) }, next)).then(() => {
  fs.rmSync(tmp, { recursive: true, force: true });
  console.log(`\npass=${pass} fail=${fail}${broken ? ` broken=${broken}` : ''} (${((Date.now() - t0) / 1000).toFixed(0)}초)`);
  process.exitCode = fail || broken ? 1 : 0;
});
