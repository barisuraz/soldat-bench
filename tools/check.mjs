// The check every pull request to soldat-bench passes before anything is built (CONTRIBUTING.md).
//
//   node tools/check.mjs --author <github login> --changed <file>   (CI: `git diff --name-status base...head`)
//   node tools/check.mjs --dir bots/<login>/<name>                   (locally: one bot folder)
//   --maintainer: the repository's owner or a collaborator, who may change any file
//
// Rules: a pull request changes files only under bots/<its author>/; a bot folder is
// bots/<login>/<name>/ with bot.toml, an optional README.md, and bot/ holding the Odin package
// (1-16 .odin files, `package bot`, 256 KB at most in all, 128 KB a file), nothing else; every
// file passes the source check (precheck.mjs: allowed imports, no #load, foreign, ...).
// Prints one line per problem as `path:line:col: message` and exits 1 if there is any.
import { readFileSync, readdirSync, statSync, existsSync } from 'node:fs';
import { join, relative } from 'node:path';
import { precheck } from './precheck.mjs';

export const LIMITS = { files: 16, totalBytes: 256 * 1024, fileBytes: 128 * 1024 };
export const TOML_FIELDS = {
  name: { required: true, re: /^[a-z0-9][a-z0-9-]{1,31}$/, what: 'the folder name: 2-32 of a-z, 0-9, -' },
  description: { required: true, max: 200, what: 'one line about the bot, at most 200 characters' },
  model: { required: true, max: 60, what: 'the model that wrote it ("Opus 5.5", "Gemini 4 Neon", "gpt-6.2-astra")' },
  license: { required: true, oneOf: ['MIT'], what: 'MIT (every bot in this repository is MIT)' },
  based_on: { required: false, max: 120, what: 'the bot this one builds on, if any (credit; "anchors/flagrun-v2-mid", "bots/someone/thing")' },
};

// bot.toml: flat `key = "value"` lines and comments; nothing nested
export function parseToml(text) {
  const out = {}, errors = [];
  text.split('\n').forEach((raw, i) => {
    const line = raw.replace(/^\s+|\s+$/g, '');
    if (!line || line.startsWith('#')) return;
    const m = /^([a-z_]+)\s*=\s*"((?:[^"\\]|\\.)*)"\s*(#.*)?$/.exec(line);
    if (!m) { errors.push({ line: i + 1, message: 'expected key = "value"' }); return; }
    if (m[1] in out) errors.push({ line: i + 1, message: `${m[1]} given twice` });
    out[m[1]] = m[2].replace(/\\(.)/g, '$1');
  });
  return { values: out, errors };
}

export function checkFolder(root, dir) {
  const problems = [];
  const p = (path, message, line = 1, col = 1) => problems.push({ path, line, col, message });
  const rel = relative(root, dir);
  const parts = rel.split('/');
  if (parts.length !== 3 || parts[0] !== 'bots') { p(rel, 'a bot folder is bots/<login>/<name>/'); return problems; }
  const name = parts[2];
  for (const f of readdirSync(dir)) {
    const st = statSync(join(dir, f));
    if (f === 'bot.toml' || f === 'README.md') { if (!st.isFile()) p(join(rel, f), 'must be a file'); continue; }
    if (f === 'bot' && st.isDirectory()) continue;
    p(join(rel, f), 'not allowed in a bot folder (only bot.toml, README.md, bot/)');
  }
  const tomlPath = join(dir, 'bot.toml');
  if (!existsSync(tomlPath)) p(join(rel, 'bot.toml'), 'missing');
  else {
    const { values, errors } = parseToml(readFileSync(tomlPath, 'utf8'));
    for (const e of errors) p(join(rel, 'bot.toml'), e.message, e.line);
    for (const [k, f] of Object.entries(TOML_FIELDS)) {
      const v = values[k];
      if (v === undefined) { if (f.required) p(join(rel, 'bot.toml'), `${k} is missing: ${f.what}`); continue; }
      if (f.re && !f.re.test(v)) p(join(rel, 'bot.toml'), `${k}: ${f.what}`);
      if (f.max && (v.length === 0 || v.length > f.max)) p(join(rel, 'bot.toml'), `${k}: ${f.what}`);
      if (f.oneOf && !f.oneOf.includes(v)) p(join(rel, 'bot.toml'), `${k}: ${f.what}`);
    }
    for (const k of Object.keys(values)) if (!(k in TOML_FIELDS)) p(join(rel, 'bot.toml'), `unknown key ${k}`);
    if (values.name && values.name !== name) p(join(rel, 'bot.toml'), `name is "${values.name}" but the folder is "${name}"`);
  }
  const pkg = join(dir, 'bot');
  if (!existsSync(pkg)) { p(join(rel, 'bot'), 'missing: the Odin package (bot/*.odin)'); return problems; }
  const files = readdirSync(pkg);
  let total = 0, odin = 0;
  for (const f of files) {
    const fp = join(pkg, f), rp = join(rel, 'bot', f);
    const st = statSync(fp);
    if (!st.isFile() || !/^[a-z0-9_]+\.odin$/.test(f)) { p(rp, 'only .odin files (lowercase names: a-z, 0-9, _) in bot/'); continue; }
    odin++; total += st.size;
    if (st.size > LIMITS.fileBytes) { p(rp, `${st.size} bytes; a file may have ${LIMITS.fileBytes} (128 KB)`); continue; }
    const src = readFileSync(fp, 'utf8');
    if (!/^\s*(\/\/[^\n]*\n|\/\*[\s\S]*?\*\/|#\+[^\n]*\n|\s)*package\s+bot\b/.test(src)) p(rp, 'must be `package bot`');
    for (const e of precheck(src)) p(rp, e.message, e.line ?? 1, e.col ?? 1);
  }
  if (odin === 0) p(join(rel, 'bot'), 'no .odin files');
  if (odin > LIMITS.files) p(join(rel, 'bot'), `${odin} files; at most ${LIMITS.files}`);
  if (total > LIMITS.totalBytes) p(join(rel, 'bot'), `${total} bytes in all; at most ${LIMITS.totalBytes} (256 KB)`);
  return problems;
}

// a pull request: every changed path is the author's, and every bot folder it touches is valid
export function checkChanges(root, author, lines, { maintainer = false } = {}) {
  const problems = [];
  const mine = `bots/${author.toLowerCase()}/`;
  const folders = new Set();
  for (const line of lines) {
    if (!line.trim()) continue;
    const cols = line.split('\t');
    const status = cols[0][0];
    const paths = cols.slice(1);
    for (const path of paths) {
      if (maintainer && !path.startsWith('bots/')) continue;   // the repository's own files: the maintainer's
      if (!path.toLowerCase().startsWith(mine) && !(maintainer && path.startsWith('bots/'))) {
        problems.push({ path, line: 1, col: 1, message: `a pull request may change only ${mine} (its author's folder); this is a change to ${path}` });
        continue;
      }
      const parts = path.split('/');
      if (parts.length < 4) { problems.push({ path, line: 1, col: 1, message: 'files go in bots/<login>/<name>/' }); continue; }
      const folder = parts.slice(0, 3).join('/');
      if (existsSync(join(root, folder)) || status !== 'D') folders.add(folder);
    }
  }
  for (const f of folders) if (existsSync(join(root, f))) problems.push(...checkFolder(root, join(root, f)));
  return { problems, folders: [...folders].filter((f) => existsSync(join(root, f))) };
}

if (process.argv[1] && import.meta.url.endsWith(process.argv[1].split('/').pop())) {
  const args = process.argv.slice(2);
  const opt = (k) => { const i = args.indexOf(k); return i >= 0 ? args[i + 1] : undefined; };
  const root = opt('--root') || process.cwd();
  let problems, folders = [];
  if (opt('--dir')) problems = checkFolder(root, join(root, opt('--dir')));
  else if (opt('--author') && opt('--changed')) ({ problems, folders } = checkChanges(root, opt('--author'), readFileSync(opt('--changed'), 'utf8').split('\n'), { maintainer: args.includes('--maintainer') }));
  else { console.error('node tools/check.mjs --author <login> --changed <name-status file> | --dir bots/<login>/<name>'); process.exit(2); }
  for (const q of problems) console.log(`${q.path}:${q.line}:${q.col}: ${q.message}`);
  if (folders.length) console.error(`bot folders: ${folders.join(' ')}`);
  if (process.env.GITHUB_OUTPUT && folders.length) {
    const { appendFileSync } = await import('node:fs');
    appendFileSync(process.env.GITHUB_OUTPUT, `folders=${folders.join(' ')}\n`);
  }
  console.error(problems.length ? `${problems.length} problem(s)` : 'ok');
  process.exit(problems.length ? 1 : 0);
}
