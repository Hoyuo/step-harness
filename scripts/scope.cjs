'use strict';
// 작업 단계가 끝났을 때 "허용 범위 밖의 파일이 바뀌었는가"를 git 으로 확인한다.
// hook 은 파일 도구의 경로만 본다. 셸 명령이 바꾼 파일은 여기서(단계 전후의 비교로) 잡힌다.
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawnSync } = require('child_process');
const L = require('./lib.cjs');

// 하네스가 직접 돌리는 git. git 은 설정에 적힌 명령을 대신 실행한다 (예: core.fsmonitor 는 `git status` 때마다 실행된다).
// 에이전트가 쓸 수 있는 설정(~/.gitconfig 등)을 통해 하네스 프로세스가 엉뚱한 명령을 실행하지 않도록:
//   · 사용자·시스템 설정은 읽지 않는다 · fsmonitor 는 끈다 · 색인을 고쳐 쓰지 않는다
//   · 실행 파일은 PATH 에서 그때그때 찾지 않고 처음에 정한 절대 경로를 쓴다 (PATH 앞쪽의 사용자 폴더에 심은 `git` 을 실행하지 않도록)
//   · 객체 바꿔치기(refs/replace)는 따르지 않는다 (커밋을 다른 내용으로 보이게 해서 변경을 숨기지 못하도록)
const GIT_ENV = { GIT_CONFIG_GLOBAL: '/dev/null', GIT_CONFIG_SYSTEM: '/dev/null', GIT_CONFIG_NOSYSTEM: '1', GIT_ATTR_NOSYSTEM: '1', GIT_OPTIONAL_LOCKS: '0', GIT_TERMINAL_PROMPT: '0', GIT_NO_REPLACE_OBJECTS: '1' };
const notMine = (p) => { try { fs.accessSync(p, fs.constants.W_OK); return false; } catch { return fs.existsSync(p); } };   // 있지만 내가 고쳐 쓸 수는 없는 경로
const fixedPlace = (p) => !!p && path.isAbsolute(p) && notMine(p) && notMine(path.dirname(p));
function findGit() {
  let found = '';
  try { found = String(spawnSync('/bin/sh', ['-c', 'command -v git'], { encoding: 'utf8' }).stdout || '').trim(); } catch { /* 없음 */ }
  try { if (found) found = fs.realpathSync(found); } catch { /* 그대로 */ }
  if (fixedPlace(found)) return found;
  // PATH 의 git 이 사용자가 고쳐 쓸 수 있는 곳에 있다(Homebrew 등) → 시스템 것이 쓸 만하면 그것을, 아니면 지금 찾은 것을 절대 경로로 고정한다
  const sys = '/usr/bin/git';
  const usable = fixedPlace(sys) && (process.platform !== 'darwin' || spawnSync('/usr/bin/xcode-select', ['-p'], { stdio: 'ignore' }).status === 0);
  return usable ? sys : (found || 'git');
}
let GIT_BIN = null;
let GIT_FLAGS = null;
function gitFlags() {
  if (GIT_FLAGS) return GIT_FLAGS;
  GIT_FLAGS = ['-c', 'core.fsmonitor=false', '-c', 'core.untrackedCache=false'];
  // 사용자 설정을 읽지 않으면 사용자가 정해 둔 전역 무시 목록(core.excludesFile)도 빠진다 → 그 값만 읽어 넘긴다 (값을 읽는 것은 아무것도 실행하지 않는다)
  try {
    const r = spawnSync(GIT_BIN, ['config', '--global', '--get', 'core.excludesFile'], { encoding: 'utf8' });
    const v = String(r.stdout || '').trim();
    // 전역 값이 없으면 git 의 기본 자리(~/.config/git/ignore)를 명시한다 → 저장소 설정의 core.excludesFile 로 새 파일을 숨길 수 없다 (명령줄의 값이 저장소 설정보다 앞선다)
    const cfgHome = process.env.XDG_CONFIG_HOME || (process.env.HOME ? path.join(process.env.HOME, '.config') : '');
    const dflt = cfgHome ? path.join(cfgHome, 'git', 'ignore') : '';
    GIT_FLAGS.push('-c', `core.excludesFile=${(r.status === 0 && v) || (dflt && fs.existsSync(dflt) ? dflt : '/dev/null')}`);
    // 사용자가 믿는다고 해 둔 저장소(safe.directory)도 그대로 넘긴다: 사용자의 git 은 되는데 하네스의 git 만 "dubious ownership" 으로 거부되어 검사가 빠지는 일이 없도록
    const sd = spawnSync(GIT_BIN, ['config', '--global', '--get-all', 'safe.directory'], { encoding: 'utf8' });
    if (sd.status === 0) for (const d of String(sd.stdout || '').split('\n').map((x) => x.trim()).filter(Boolean)) GIT_FLAGS.push('-c', `safe.directory=${d}`);
  } catch { /* 없음 */ }
  return GIT_FLAGS;
}
function git(cwd, args) {
  if (!GIT_BIN) GIT_BIN = findGit();
  return spawnSync(GIT_BIN, [...gitFlags(), ...args], { cwd, encoding: 'utf8', maxBuffer: 64 << 20, env: { ...process.env, ...GIT_ENV } });
}
const real = (p) => { try { return fs.realpathSync(p); } catch { return p; } };
const onDisk = (p) => { try { return (fs.realpathSync.native || fs.realpathSync)(p); } catch { return p; } };
// 파일 하나의 서명: 크기·수정 시각·ctime·모드 (없으면 gone). ctime 은 내용을 바꾸고 크기·수정 시각을 되돌려도 달라진다.
const fileSig = (abs) => { try { const st = fs.lstatSync(abs); return `${st.size}:${st.mtimeMs}:${st.ctimeMs}:${st.mode}`; } catch { return 'gone'; } };
// 폴더가 그 자체로 git 저장소(하위 모듈 · 안에 따로 만든 저장소)면 한 덩어리로 본다: 그 저장소의 커밋과 "깨끗하지 않은 파일" 전부가 서명이다.
//   (바깥 저장소의 `git status` 는 그 폴더가 달라졌다는 것만 알려준다 → 이미 달라져 있던 폴더 안을 또 고친 것은 이 서명으로 잡는다)
const isRepoDir = (abs) => { try { return fs.lstatSync(abs).isDirectory() && fs.existsSync(path.join(abs, '.git')); } catch { return false; } };
function sigOf(abs, depth = 0) {
  const inner = depth < 3 && isRepoDir(abs) ? snapshot(abs, abs, depth + 1) : null;
  return inner ? `repo:${inner.head}:${crypto.createHash('sha1').update(JSON.stringify([...inner].sort())).digest('hex')}` : fileSig(abs);
}
// 반환: Map<root 기준 상대경로, 서명> — git 이 "깨끗하지 않다"고 보는 파일 전부(변경·추가·삭제·미추적)와,
//   git 이 보지 않게 표시해 둔 파일(assume-unchanged · skip-worktree), git 이 관리하는 폴더에 있는 관리 밖의 .gitignore.
//   지금의 커밋은 .head 에 둔다. git 저장소가 아니거나 git 이 답하지 못하면 null.
function snapshot(root, dir = root, depth = 0) {
  const top = git(dir, ['rev-parse', '--show-toplevel']);
  if (top.status !== 0 || !top.stdout.trim()) return null;
  const base = real(top.stdout.trim());
  if (depth && onDisk(base) !== onDisk(dir)) return null;   // .git 이 있지만 저장소가 아닌 폴더 (git 이 바깥 저장소를 가리킨다)
  const args = ['status', '--porcelain=v1', '-z', '--untracked-files=all'];
  let r = git(dir, [...args, '--no-renames']);
  if (r.status !== 0) r = git(dir, args);   // 오래된 git 은 --no-renames 를 모른다 → 이름 변경 항목(R/C)은 아래에서 두 경로로 풀어 읽는다
  if (r.status !== 0) return null;
  const here = depth ? base : real(root);
  const m = new Map();
  const add = (file) => {
    const abs = path.join(base, file);
    const key = path.relative(here, abs).split(path.sep).join('/');
    // 작업 트리 안에 있는 hook 파일은 내용 서명으로 이미 적혀 있다 (gitInternals) → 그것을 덮어쓰지 않는다
    //   (덮어쓰면, 걸음 도중에 커밋되기만 한 hook 파일이 앞 목록의 서명과 모양이 달라 "바뀐 것"으로 나온다 — addCommitted)
    if (String(m.get(key) || '').startsWith(HOOK_TAG)) return;
    m.set(key, sigOf(abs, depth));
  };
  const parts = r.stdout.split('\0');
  for (let i = 0; i < parts.length; i++) {
    const e = parts[i];
    if (e.length < 4) continue;
    add(e.slice(3));
    if (/[RC]/.test(e.slice(0, 2)) && parts[i + 1]) add(parts[++i]);   // "R  새이름\0원래이름"
  }
  const hid = git(dir, ['ls-files', '-v', '-z', '--full-name', ':/']);
  if (hid.status === 0) {
    const tracked = new Set();
    const dirs = new Set(['']);   // git 이 관리하는 파일이 있는 폴더들 ('' = 저장소 맨 위)
    for (const e of hid.stdout.split('\0')) {
      if (e.length < 3) continue;
      const file = e.slice(2);
      if (/^[a-zS] /.test(e)) add(file);   // `git status` 가 보지 않게 표시된 파일(소문자 = assume-unchanged, S = skip-worktree)
      tracked.add(file);
      for (let d = path.posix.dirname(file); d !== '.' && !dirs.has(d); d = path.posix.dirname(d)) dirs.add(d);
    }
    // 무시 목록 파일(.gitignore)이 자기 자신까지 무시하게 적혀 있으면, 그 파일도 그것이 가린 새 파일도 `git status` 에 나오지 않는다
    //   → git 이 관리하는 파일이 있는 폴더의, git 이 관리하지 않는 .gitignore 는 직접 찾아 목록에 넣는다.
    //   (통째로 새로 생긴 폴더 안의 것은 보지 않는다: 도구들이 캐시 폴더에 "전부 무시"하는 .gitignore 를 같이 만든다)
    for (const d of dirs) {
      const file = d ? `${d}/.gitignore` : '.gitignore';
      if (!tracked.has(file) && fs.existsSync(path.join(base, file))) add(file);
    }
  }
  const head = git(dir, ['rev-parse', '-q', '--verify', 'HEAD^{commit}']);
  m.head = head.status === 0 ? head.stdout.trim() : '';   // 아직 커밋이 없으면 빈 문자열
  if (!depth) for (const [k, v] of gitInternals(dir, here)) m.set(k, v);
  m.add = add;
  return m;
}
// git 폴더 안에서 "다음에 git 을 쓸 때 무엇이 실행되는가 · 무엇이 가려지는가 · 어디와 통신하는가"를 정하는 것들. `git status` 에는 나오지 않는다 → 따로 서명을 남긴다.
//   이름은 .git/… 로 적는다 (설정은 키마다 ".git/config:<키>" — 무엇이 바뀌었는지 사람이 바로 알 수 있도록).
//   · hooks 의 파일 (견본 *.sample 제외, 하위 폴더 포함, 하위 모듈의 것 포함) · info/exclude · info/attributes — 내용으로 견준다
//     (도구가 같은 내용으로 다시 쓰는 것 — 예: 설치할 때마다 hook 을 다시 만드는 husky — 은 변경이 아니다)
//   · 설정의 키 (저장소 설정 · worktree 별 설정 · 하위 모듈의 설정) — 평범한 git 명령이 스스로 고치고, 무엇이 실행되거나 어디와 통신하는지는 바꾸지 않는 키는 뺀다
const BENIGN_CFG = [
  /^remote\.(?:.+\.)?(?:fetch|push|gh-resolved|tagopt|prune|prunetags|skipdefaultupdate|skipfetchall|promisor|partialclonefilter)$/,
  /^(?:user|author|committer)\.(?:name|email)$/,                                 // 커밋하려고 이름을 정한다
  /^submodule\.(?:.+\.)?(?:active|url)$/,                                        // git submodule update --init 이 .gitmodules 에서 옮겨 적는다
];
// "어느 원격과 주고받는가"를 정하는 키. git push -u · checkout -b 가 적는 평범한 값은 이미 있는 원격의 이름(또는 "." = 이 저장소)이다.
//   그런데 이 자리에는 URL 이나 경로도 쓸 수 있다 → 그러면 다음 push 가 그리로 가고 다음 pull 이 거기서 온다. 이름일 때만 평범한 것으로 친다
const WHERE_CFG = /^(?:branch\..+\.(?:remote|pushremote)|remote\.pushdefault)$/;
// git 이 저장소(하위 모듈의 git 폴더)를 만들 때 적는 키. 하위 모듈의 설정에서만 뺀다 (git submodule update --init 이 그 설정 파일을 통째로 새로 만든다)
const MODULE_INIT_CFG = /^(?:core\.(?:repositoryformatversion|filemode|bare|logallrefupdates|ignorecase|precomposeunicode|symlinks|worktree)|extensions\.(?:objectformat|refstorage|partialclone)|remote\.[^.]+\.url)$/;
const MARK_INTERNALS = '.git/internals';
const HOOK_TAG = 'hook:';   // 작업 트리 안에 있는 hook 파일의 서명 앞에 붙인다 (이름이 .git/ 으로 시작하지 않아도 git 폴더 안의 것처럼 서명끼리 견준다 — changedOutside)
const HASH_MAX = 64 << 20;
const sha1 = (x) => crypto.createHash('sha1').update(x).digest('hex');
// 파일 하나의 내용 서명: 권한 + 내용의 해시. 링크는 링크의 글자만 (가리키는 파일은 부르는 쪽이 따로 본다). 파일이 아니거나 아주 크면 상태로
const contentSig = (abs) => {
  try {
    const st = fs.lstatSync(abs);
    if (st.isSymbolicLink()) return `link:${fs.readlinkSync(abs)}`;
    if (!st.isFile() || st.size > HASH_MAX) return `${st.size}:${st.mtimeMs}:${st.ctimeMs}:${st.mode}`;
    return `${st.mode & 0o777}:${sha1(fs.readFileSync(abs))}`;
  } catch { return 'gone'; }
};
// 링크면 가리키는 파일의 내용까지 (git 은 링크를 따라가 그 파일을 읽고 실행한다)
const followSig = (abs) => {
  const sig = contentSig(abs);
  if (!sig.startsWith('link:')) return sig;
  try { return `${sig}:${contentSig(fs.realpathSync(abs))}`; } catch { return `${sig}:dangling`; }
};
// 작업 트리(here) 안의 경로면 그 상대 경로, 아니면 null (git 폴더 안은 작업 트리 안으로 치지 않는다)
const inTree = (here, abs) => {
  const rel = path.relative(here, abs).split(path.sep).join('/');
  return rel && !rel.startsWith('../') && rel !== '..' && !path.isAbsolute(rel) && rel !== '.git' && !rel.startsWith('.git/') ? rel : null;
};
// dir 아래의 hook 파일들을 name/… 으로 (견본 제외). o = { here: 작업 트리, tag: 서명 앞에 붙일 것 }
//   링크로 된 hook: 가리키는 파일이 작업 트리 안이면 그 파일을 실제 경로로 따로 적는다 (그 파일을 고치는 것이 범위 안인지는 그 경로로 본다).
//   작업 트리 밖이면 그 내용을 링크의 서명에 넣는다
function hookFiles(dir, name, out, o, depth = 0) {
  let list = [];
  try { list = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const e of list.sort((a, b) => (a.name < b.name ? -1 : 1))) {
    if (out.size > 4000) return;
    const abs = path.join(dir, e.name);
    if (e.isDirectory()) { if (depth < 3) hookFiles(abs, `${name}/${e.name}`, out, o, depth + 1); continue; }
    if (e.name.endsWith('.sample')) continue;
    if (!e.isSymbolicLink()) { out.set(`${name}/${e.name}`, o.tag + contentSig(abs)); continue; }
    let target = null;
    try { target = fs.realpathSync(abs); } catch { /* 끊어진 링크 */ }
    const rel = target ? inTree(o.here, target) : null;
    if (rel) { out.set(`${name}/${e.name}`, o.tag + contentSig(abs)); out.set(rel, HOOK_TAG + contentSig(target)); }
    else out.set(`${name}/${e.name}`, o.tag + followSig(abs));
  }
}
// 설정 목록(`git config --list -z` 의 출력)을 키마다의 서명으로. module = 하위 모듈의 설정
function signConfig(out, label, stdout, module) {
  const vals = new Map();
  for (const e of String(stdout).split('\0')) {   // "키\n값" (값이 없는 키는 줄바꿈도 없다). 같은 키가 여러 번 나올 수 있다
    if (!e) continue;
    const nl = e.indexOf('\n');
    const key = nl < 0 ? e : e.slice(0, nl);
    vals.set(key, [...(vals.get(key) || []), nl < 0 ? '' : e.slice(nl + 1)]);
  }
  const remotes = new Set();
  for (const k of vals.keys()) { const m = k.match(/^remote\.(.+)\.url$/); if (m) remotes.add(m[1]); }
  for (const [k, v] of vals) {
    if (WHERE_CFG.test(k)) { if (v.every((x) => x === '.' || remotes.has(x))) continue; }   // 있는 원격의 이름 = 평범한 추적 설정
    else if (/^branch\./.test(k)) { if (!/\.mergeoptions$/.test(k)) continue; }            // merge · rebase · description · 도구들의 메모. mergeoptions 는 다음 merge 에 옵션을 끼워 넣는다 → 견준다
    else if (BENIGN_CFG.some((re) => re.test(k)) || (module && MODULE_INIT_CFG.test(k))) continue;
    out.set(`${label}:${k}`, sha1(v.join('\0')));
  }
}
// 하위 모듈의 git 폴더들(<git 폴더>/modules/…): 그 안의 hooks 와 설정
function moduleInternals(cwd, dir, name, out, o, depth = 0) {
  let list = [];
  try { list = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  if (list.some((e) => e.name === 'HEAD')) {
    if (list.some((e) => e.name === 'hooks' && e.isDirectory())) hookFiles(path.join(dir, 'hooks'), `${name}/hooks`, out, o);
    if (list.some((e) => e.name === 'config')) {
      const cfg = git(cwd, ['config', '--file', path.join(dir, 'config'), '--list', '-z']);
      if (cfg.status === 0) signConfig(out, `${name}/config`, cfg.stdout, true);
      else out.set(`${name}/config`, contentSig(path.join(dir, 'config')));   // 읽을 수 없는 설정 파일: 통째로 견준다
    }
  }
  for (const e of list) {
    if (depth >= 6 || out.size > 4000 || !e.isDirectory() || ['hooks', 'objects', 'refs', 'logs', 'info', 'lfs'].includes(e.name)) continue;
    moduleInternals(cwd, path.join(dir, e.name), `${name}/${e.name}`, out, o, depth + 1);
  }
}
function gitInternals(dir, here) {
  const out = new Map([[MARK_INTERNALS, '3']]);
  const at = (name) => { const r = git(dir, ['rev-parse', '--git-path', name]); return r.status === 0 && r.stdout.trim() ? path.resolve(dir, r.stdout.trim()) : null; };
  const o = { here, tag: '' };
  for (const n of ['info/exclude', 'info/attributes']) { const p = at(n); if (p) out.set(`.git/${n}`, followSig(p)); }
  const hooks = at('hooks');
  if (hooks) {
    // hooks 폴더가 작업 트리 안에 있을 수 있다 (core.hooksPath — husky 의 .husky/_ 등. git 이 무시하는 폴더일 수도 있어 `git status` 에 맡길 수 없다)
    //   → 그 파일들은 실제 경로로 적는다: 사유에 실제 파일이 나오고, 그 폴더가 걸음의 범위 안이면 범위 안의 수정이다
    const realHooks = real(hooks);
    const rel = inTree(here, realHooks);
    hookFiles(realHooks, rel || '.git/hooks', out, rel ? { here, tag: HOOK_TAG } : o);
  }
  const mods = at('modules');
  if (mods) moduleInternals(dir, mods, '.git/modules', out, o);
  const cfg = git(dir, ['config', '--local', '--list', '-z']);
  if (cfg.status === 0) signConfig(out, '.git/config', cfg.stdout, false);
  const wt = at('config.worktree');   // worktree 별 설정 (extensions.worktreeConfig 를 켠 저장소에서 git 이 읽는다)
  if (wt && fs.existsSync(wt)) {
    const w = git(dir, ['config', '--file', wt, '--list', '-z']);
    if (w.status === 0) signConfig(out, '.git/config.worktree', w.stdout, false);
    else out.set('.git/config.worktree', contentSig(wt));
  }
  return out;
}
// 단계 도중에 커밋까지 하면 바꾼 파일이 `git status` 에서 사라진다 → 전후의 커밋이 다르면 그 사이에 달라진 파일도 "뒤 목록"에 넣는다.
//   (전부터 고쳐져 있던 파일을 커밋만 한 것은 서명이 그대로다 → changedOutside 가 넘긴다)
// 반환: 확인했으면 true, git 이 답하지 못했으면 false
function addCommitted(root, before, after) {
  if (!after.head || after.head === before.head) return true;   // 커밋이 없는 상태가 됐다면 파일은 전부 `git status` 에 나온다
  const r = before.head ? git(root, ['diff', '--name-only', '-z', '--no-renames', '--no-ext-diff', '--no-textconv', before.head, after.head])
    : git(root, ['ls-tree', '-r', '-z', '--name-only', '--full-tree', after.head]);
  if (r.status !== 0) return false;
  for (const file of r.stdout.split('\0')) if (file) after.add(file);
  return true;
}
// 전후의 목록을 비교해, 범위 밖에서 바뀐 파일을 돌려준다.
//   · 앞 목록에 있던 파일: 지금 다시 재서 그때와 다르면 바뀐 것 (git 의 목록에서 사라졌는지는 보지 않는다 —
//     커밋만 해도 목록에서 사라지지만 파일은 그대로다. 반대로 내용을 되돌렸으면 서명이 달라진다)
//   · 뒤 목록에 새로 나타난 파일: 앞에서는 깨끗했다는 뜻이므로 바뀐 것
function changedOutside(root, before, after, scope, ignore = []) {
  const res = scope.map((g) => L.globMatcher(g));
  const here = real(root);
  const out = [];
  const internals = before.get(MARK_INTERNALS) === after.get(MARK_INTERNALS);   // 앞뒤 목록이 git 폴더 안의 것을 같은 방식으로 남겼는가 (다른 버전이 남긴 목록과는 견주지 않는다)
  for (const p of new Set([...before.keys(), ...after.keys()])) {
    const hookFile = [before.get(p), after.get(p)].some((v) => typeof v === 'string' && v.startsWith(HOOK_TAG));   // 작업 트리 안에 있는 hook 파일 (gitInternals)
    if (p.startsWith('.git/') || hookFile) {   // git 폴더 안의 것과 hook 파일: 다시 재지 않고 전후의 서명을 그대로 견준다
      const file = p.startsWith('.git/') ? p.replace(/:.*$/, '') : p;   // 범위는 파일 이름으로 견준다 (".git/config:키" → ".git/config")
      if (internals && before.get(p) !== after.get(p) && !res.some((re) => re.test(file))) out.push(p);
      continue;
    }
    const abs = path.resolve(here, p);
    if (before.has(p) && before.get(p) === sigOf(abs)) continue;
    if (p.startsWith(`${L.DIR}/`) && !/\/(config|router)\.json$/.test(p)) continue;   // 하네스가 실행 중에 쓰는 파일
    if (ignore.includes(p)) continue;   // 이번 걸음에서만 눈감아 주는 경로 (steps.cjs: 읽을 수 없게 된 설정 파일을 사람이 고친 경우)
    const names = isRepoDir(abs) ? [p, `${p}/`] : [p];   // 저장소인 폴더는 한 덩어리 → 범위가 그 폴더 전체(예: vendor/lib/**)를 덮으면 범위 안
    if (!p.startsWith('../') && names.some((q) => res.some((re) => re.test(q)))) continue;
    out.push(p);
  }
  return out.sort();
}

// ───────── 단계 전후 (hook·CLI 는 호출마다 다른 프로세스다 → 앞 목록은 파일에 둔다)
const FILE = 'scope-before.json';
// 단계에 들어갈 때: 지금의 목록을 남긴다. git 저장소가 아니면(또는 scope_check=false) 남기지 않는다 → 그 단계는 검사하지 않는다
function begin(root, seq) {
  const f = L.sp(root, FILE);
  const off = L.config(root).scope_check === false;
  const snap = off ? null : snapshot(root);
  const g = !snap && !off ? L.gitDir(path.resolve(root)) : null;
  if (g && fs.existsSync(path.join(g.dir, 'HEAD'))) {
    // git 저장소인데 git 이 답하지 못했다 (소유자 · 권한 · 손상). "저장소가 아니다"와 같게 치면 그 걸음은 검사 없이 지나간다 → 확인할 수 없음으로 남긴다 (걸음이 끝날 때 사람에게 넘어간다)
    //   (.git 이라는 이름의 폴더가 있을 뿐 저장소가 아닌 곳 — HEAD 가 없다 — 은 저장소가 아닌 것으로 친다: 전처럼 검사하지 않는다)
    L.writeJson(f, { seq, unknown: true });
    return true;
  }
  if (!snap) { try { fs.unlinkSync(f); } catch { /* 없음 */ } return false; }
  L.writeJson(f, { seq, head: snap.head, files: [...snap] });
  return true;
}
// 단계가 끝났을 때. 반환: null(검사 안 함) | { unknown: true }(확인할 수 없음) | { outside: [경로…] }
//   expected = 이 단계에 들어갈 때 목록을 남겼다 (상태에 적혀 있다). 그런데 그 목록이 없거나 다른 단계의 것이면 "검사 안 함"이 아니라 확인할 수 없는 것이다
function end(root, seq, scope, expected, ignore) {
  const saved = L.readJson(L.sp(root, FILE), null);
  if (!saved || saved.seq !== seq) return expected ? { unknown: true } : null;
  if (saved.unknown) return { unknown: true };
  const before = new Map(saved.files);
  before.head = saved.head;
  const after = snapshot(root);
  if (!after || !addCommitted(root, before, after)) return { unknown: true };   // 확인할 수 없으면 통과로 치지 않는다 (색인을 망가뜨려 검사를 건너뛰게 하지 못하도록)
  return { outside: changedOutside(root, before, after, scope, ignore || []) };
}

module.exports = { snapshot, addCommitted, changedOutside, begin, end };
