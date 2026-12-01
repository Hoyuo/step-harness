'use strict';
// 쓰기 범위(scope)의 글로브: 중괄호 풀기 · 맞춰 보기.
//   `*`  한 폴더 안의 글자들        `**`  폴더를 넘어 무엇이든        `**/`  폴더 0개 이상        `?`  `/` 가 아닌 한 글자
//   `{a,b}`  둘 중 하나 (겹쳐 쓰지 않는다)        와일드카드가 없는 항목 = 그 경로와 그 아래 전부 (`src` 는 `src/**` 와 같다)
//   대괄호는 글자 그대로다: `app/[id]/page.tsx` · `routes/[...slug]` 같은 폴더 이름이 흔하고, 문자 클래스로 읽으면 그 폴더에 맞지 않는다.
// 정규식으로 바꾸지 않고 직접 맞춘다. `*` 가 여럿인 글로브를 정규식으로 만들면, 맞지 않는 경로 하나에 되짚기로 몇 초씩 걸린다 (hook 은 쓰기마다 이것을 돈다).
//   여기의 맞춤은 (토막 수 × 경로 길이)에 비례한다.

const MAX_EXPANSIONS = 64;

// {a,b} 를 푼다 → { parts: [...] } | { error: 'shape' (겹침 · 짝이 맞지 않음) | 'many' (조합이 너무 많음) }
function expand(glob) {
  const parts = [];
  let error = null;
  const walk = (s) => {
    const a = s.indexOf('{');
    if (a < 0) {
      if (s.includes('}')) { error = 'shape'; return false; }
      parts.push(s);
      if (parts.length > MAX_EXPANSIONS) { error = 'many'; return false; }
      return true;
    }
    const b = s.indexOf('}', a);
    if (b < 0 || s.slice(0, a).includes('}') || s.slice(a + 1, b).includes('{')) { error = 'shape'; return false; }
    return s.slice(a + 1, b).split(',').every((alt) => walk(s.slice(0, a) + alt + s.slice(b + 1)));
  };
  return walk(String(glob)) ? { parts } : { error };
}
const expandBraces = (glob) => expand(glob).parts || null;

// 중괄호를 푼 글로브 하나 → 토막 목록
//   lit(글자) · one(`?`) · star(`*`) · glob(`**`) · dirs(`**/`) · tail(와일드카드가 없는 항목의 끝: 그 아래 전부)
function tokens(part) {
  let g = String(part).replace(/^(?:\.\/)+/, '');
  if (g.endsWith('/')) g += '**';
  const T = [];
  let wild = false;
  for (let i = 0; i < g.length; i++) {
    const c = g[i];
    if (c === '*') {
      wild = true;
      let run = 1;
      while (g[i + 1] === '*') { i++; run++; }
      if (run === 1) T.push({ t: 'star' });
      else if (g[i + 1] === '/') { i++; if (!(T.length && T[T.length - 1].t === 'dirs')) T.push({ t: 'dirs' }); }   // `**/**/` 는 `**/` 와 같다
      else T.push({ t: 'glob' });
    } else if (c === '?') { wild = true; T.push({ t: 'one' }); } else T.push({ t: 'lit', c });
  }
  if (!wild) T.push({ t: 'tail' });
  return T;
}

// 토막 목록 T 가 문자열 s 전체와 맞는가. 뒤에서부터 채운다: next[j] = "토막 i+1 부터가 s 의 j 번째 글자부터와 맞는다"
function match(T, s) {
  const n = s.length;
  let next = new Uint8Array(n + 2);
  next[n] = 1;   // 토막이 끝났으면 글자도 끝나 있어야 한다
  for (let i = T.length - 1; i >= 0; i--) {
    const k = T[i].t;
    const cur = new Uint8Array(n + 2);
    let later = 0;   // (dirs) 이 자리 이후의 어느 `/` 바로 뒤에서 나머지가 맞는가
    for (let j = n; j >= 0; j--) {
      const ch = j < n ? s[j] : '';
      let ok = 0;
      if (k === 'lit') ok = j < n && ch === T[i].c && next[j + 1];
      else if (k === 'one') ok = j < n && ch !== '/' && next[j + 1];
      else if (k === 'star') ok = next[j] || (j < n && ch !== '/' && cur[j + 1]);
      else if (k === 'glob') ok = next[j] || (j < n && cur[j + 1]);
      else if (k === 'dirs') { if (j < n && ch === '/' && next[j + 1]) later = 1; ok = next[j] || later; }
      else if (k === 'tail') ok = j === n || ch === '/';
      cur[j] = ok ? 1 : 0;
    }
    next = cur;
  }
  return next[0] === 1;
}

// 글로브 하나에 대한 판별기. 풀 수 없는 중괄호(검증이 거부하는 모양)는 글자 그대로 맞춘다
function matcher(glob) {
  const lists = (expandBraces(glob) || [String(glob)]).map(tokens);
  return { test: (p) => lists.some((T) => match(T, String(p))) };
}

module.exports = { expand, expandBraces, tokens, match, matcher, MAX_EXPANSIONS };
