// The checks made on a visitor's source before anything is compiled (service/README.md).
//
// It is a tokenizer, not regular expressions over the text: a "#load" in a string or a
// comment is harmless, one in code is refused. The tokenizer follows the compiler's own
// rules (Odin's core/odin/tokenizer, which mirrors the C++ one): nested block comments,
// `#!` line comments, "..." strings that end at a newline, `...` raw strings that may span
// lines, the triple-quoted forms of both, rune literals, numbers. Where a rule is in doubt
// it ends a comment or a string as early as the compiler could, so that more text is
// treated as code (a false refusal, never a missed directive).
//
// Columns are 1-based UTF-16 code units, the way an editor in the browser counts them.

export const MAX_SOURCE_BYTES = 128 * 1024;

// The contract's list (notes/workshop-plan.md, section 1). Exact strings only.
export const ALLOWED_IMPORTS = new Set([
  'sr:core/game', 'sr:core/resources', 'sr:core/utils', 'sdk:lib',
  'core:math', 'core:math/linalg', 'core:math/rand', 'core:slice', 'core:mem', 'core:strings', 'core:fmt',
]);

// Directives that cannot reach the build machine or the linker. Anything else is refused,
// named, so a new compiler release cannot add a file-reading directive unnoticed.
const ALLOWED_DIRECTIVES = new Set([
  'align', 'all_or_none', 'any_int', 'assert', 'bounds_check', 'branch_location', 'by_ptr', 'c_vararg',
  'caller_expression', 'caller_location', 'column_major', 'config', 'const', 'defined', 'directory', 'field_align',
  'file', 'force_inline', 'force_no_inline', 'hash', 'line', 'location', 'max_field_align', 'min_field_align',
  'must_tail', 'no_alias', 'no_bounds_check', 'no_copy', 'no_nil', 'no_type_assert', 'optional_allocator_error',
  'optional_ok', 'packed', 'panic', 'partial', 'procedure', 'raw_union', 'reverse', 'row_major', 'shared_nil',
  'simd', 'soa', 'sparse', 'subtype', 'type', 'type_assert', 'unroll',
]);
const WHY_DIRECTIVE = {
  load: 'reads a file of the build machine into the program',
  load_directory: 'reads files of the build machine into the program',
  load_hash: 'reads a file of the build machine',
  load_or: 'reads a file of the build machine into the program',
  exists: 'asks about files of the build machine',
  assembly: 'is inline assembly',
  foreign_import: 'links native code',
};

// Attributes that change nothing outside the program's own code. Linking and exporting
// (link_name, export, linkage, require, link_prefix, link_section, extra_linker_flags,
// default_calling_convention), threads (thread_local), target features, init/fini (code
// outside the seven procedures) and Objective-C are refused.
const ALLOWED_ATTRIBUTES = new Set([
  'private', 'require_results', 'rodata', 'static', 'cold', 'disabled', 'deprecated', 'warning',
  'optimization_mode', 'no_instrumentation', 'deferred_in', 'deferred_out', 'deferred_none', 'deferred_in_out',
  'deferred_in_by_ptr', 'deferred_out_by_ptr',
]);

// File tags (`#+...` lines before the package clause).
const ALLOWED_FILE_TAGS = new Set(['build', 'private', 'feature', 'vet', 'no-instrumentation', 'ignore', 'lazy']);

const isLetter = (c) => c === '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c > '\x7f' && /\p{L}/u.test(c));
const isDigit = (c) => (c >= '0' && c <= '9') || (c > '\x7f' && /\p{Nd}/u.test(c));
const digitVal = (c) => {
  if (c >= '0' && c <= '9') return c.charCodeAt(0) - 48;
  const l = c.toLowerCase();
  if (l >= 'a' && l <= 'f') return l.charCodeAt(0) - 87;
  return 16;
};

// Tokens: {k: kind, v: text, line, col}. Kinds: ident, string, rune, number, comment, hash,
// at, tag (a `#+` file tag), punct, eof. Comments are kept (for the parser to skip).
export function tokenize(src) {
  const out = [];
  let i = 0, line = 1, lineStart = 0;
  // code points, not UTF-16 units, so a letter outside the BMP is one character
  const at = (j) => {
    const c = src.codePointAt(j);
    return c === undefined ? '' : String.fromCodePoint(c);
  };
  const adv = () => {
    const c = at(i);
    if (c === '') return '';
    i += c.length;
    if (c === '\n') { line++; lineStart = i; }
    return c;
  };
  const push = (k, start, sl, sc) => out.push({ k, v: src.slice(start, i), line: sl, col: sc });

  // an escape after a backslash, as far as the compiler would read it
  const escape = () => {
    const c = at(i);
    if ('abefntvr\\\'"'.includes(c) && c !== '') { adv(); return; }
    let n = 0, base = 16;
    if (c >= '0' && c <= '7') { n = 3; base = 8; }
    else if (c === 'x') { adv(); n = 2; }
    else if (c === 'u') { adv(); n = 4; }
    else if (c === 'U') { adv(); n = 8; }
    else return; // unknown escape: an error; the character is read normally
    while (n > 0) {
      const d = at(i);
      if (d === '' || digitVal(d) >= base) return;
      adv(); n--;
    }
  };

  while (i < src.length) {
    const c = at(i);
    if (c === ' ' || c === '\t' || c === '\r' || c === '\n') { adv(); continue; }
    const start = i, sl = line, sc = i - lineStart + 1;
    if (isLetter(c)) {
      while (i < src.length && (isLetter(at(i)) || isDigit(at(i)))) adv();
      push('ident', start, sl, sc);
      continue;
    }
    if (c >= '0' && c <= '9') { number(); push('number', start, sl, sc); continue; }
    adv();
    if (c === '/' && (at(i) === '/' || at(i) === '*')) { comment(); push('comment', start, sl, sc); continue; }
    if (c === '#' && at(i) === '!') { lineComment(); push('comment', start, sl, sc); continue; }
    if (c === '#' && at(i) === '+') {
      // to the end of the line, or a comment
      while (i < src.length && at(i) !== '\n' && !(at(i) === '/' && (src[i + 1] === '/' || src[i + 1] === '*'))) adv();
      push('tag', start, sl, sc);
      continue;
    }
    if (c === '"' || c === '`') { string(c); push('string', start, sl, sc); continue; }
    if (c === '\'') { rune(); push('rune', start, sl, sc); continue; }
    if (c === '.' && at(i) >= '0' && at(i) <= '9') { number(true); push('number', start, sl, sc); continue; }
    if (c === '#') { push('hash', start, sl, sc); continue; }
    if (c === '@') { push('at', start, sl, sc); continue; }
    push('punct', start, sl, sc);
  }
  out.push({ k: 'eof', v: '', line, col: i - lineStart + 1 });
  return out;

  function lineComment() { while (i < src.length && at(i) !== '\n') adv(); }
  function comment() {
    if (at(i) === '/') { lineComment(); return; }
    adv(); // the '*'
    let nest = 1;
    while (i < src.length && nest > 0) {
      const ch = adv();
      if (ch === '/' && at(i) === '*') nest++;
      if (ch === '*' && at(i) === '/') { nest--; adv(); }
    }
  }
  function string(q) {
    if (at(i) === q && src[i + 1] === q) { // triple-quoted, may span lines
      adv(); adv();
      while (i < src.length) {
        const r = adv();
        if (r === q && at(i) === q && src[i + 1] === q) { adv(); adv(); return; }
        if (r === '\\' && q === '"') escape();
      }
      return;
    }
    while (i < src.length) {
      const r = at(i);
      if (q === '"' && r === '\n') return; // not terminated: the compiler stops here too
      adv();
      if (r === q) return;
      if (r === '\\' && q === '"') escape();
    }
  }
  function rune() {
    while (i < src.length) {
      const r = at(i);
      if (r === '\n') return;
      adv();
      if (r === '\'') return;
      if (r === '\\') escape();
    }
  }
  function number(seenPoint = false) {
    const mantissa = (base) => { while (i < src.length && (digitVal(at(i)) < base || at(i) === '_')) adv(); };
    const exponent = () => {
      if (at(i) === 'e' || at(i) === 'E') {
        adv();
        if (at(i) === '-' || at(i) === '+') adv();
        mantissa(10);
      }
      if ('ijk'.includes(at(i)) && at(i) !== '') adv();
    };
    if (seenPoint) { mantissa(10); exponent(); return; }
    // the first digit is still unread
    if (at(i) === '0') {
      adv();
      const p = at(i);
      const bases = { b: 2, o: 8, d: 10, z: 12, x: 16, h: 16 };
      if (p in bases) { adv(); mantissa(bases[p]); if ('ijk'.includes(at(i)) && at(i) !== '') adv(); return; }
    }
    mantissa(10);
    if (at(i) === '.' && src[i + 1] !== '.') { adv(); mantissa(10); }
    exponent();
  }
}

// The whole check. Returns a list of {line, col, message}; empty when the source may be built.
export function precheck(source, { allowedImports = ALLOWED_IMPORTS } = {}) {
  const errors = [];
  const err = (t, message) => errors.push({ line: t ? t.line : 0, col: t ? t.col : 0, message });
  if (typeof source !== 'string') { err(null, 'The source must be a string.'); return errors; }
  const bytes = Buffer.byteLength(source, 'utf8');
  if (bytes > MAX_SOURCE_BYTES) { err(null, `The source is ${bytes} bytes; the limit is ${MAX_SOURCE_BYTES} (128 KB).`); return errors; }
  if (bytes === 0 || !source.trim()) { err(null, 'The source is empty.'); return errors; }
  if (!source.isWellFormed()) { err(null, 'The source is not valid UTF-8 (it holds a lone surrogate).'); return errors; }
  const nul = source.indexOf('\0');
  if (nul >= 0) { const p = posOf(source, nul); err(p, 'The source holds a NUL character.'); return errors; }

  const all = tokenize(source);
  const toks = all.filter((t) => t.k !== 'comment');
  const first = toks.find((t) => t.k !== 'tag');
  const firstAt = toks.indexOf(first);
  if (!(first.k === 'ident' && first.v === 'package' && toks[firstAt + 1]?.k === 'ident')) {
    err(first.k === 'eof' ? null : first, 'The file must begin with its package clause, `package bot`.');
  }
  for (let n = 0; n < toks.length; n++) {
    const t = toks[n];
    if (t.k === 'tag') {
      const name = /^#\+\s*([A-Za-z_-]*)/.exec(t.v)[1];
      if (!ALLOWED_FILE_TAGS.has(name)) err(t, `The file tag \`#+${name}\` is not allowed here.`);
      continue;
    }
    if (t.k === 'ident' && t.v === 'foreign') {
      err(t, toks[n + 1]?.v === 'import' ? '`foreign import` links native code; it is not allowed in a bot.'
        : '`foreign` declares native code; it is not allowed in a bot.');
      if (toks[n + 1]?.v === 'import') n++; // not a second error for the same import
      continue;
    }
    if (t.k === 'ident' && t.v === 'asm') { err(t, 'Inline assembly (`asm`) is not allowed in a bot.'); continue; }
    if (t.k === 'hash') {
      const d = toks[n + 1];
      if (!d || d.k !== 'ident') { err(t, 'A `#` must be followed by a directive name.'); continue; }
      n++;
      if (ALLOWED_DIRECTIVES.has(d.v)) continue;
      const why = WHY_DIRECTIVE[d.v];
      err(t, why ? `\`#${d.v}\` ${why}; it is not allowed in a bot.` : `The directive \`#${d.v}\` is not allowed in a bot.`);
      continue;
    }
    if (t.k === 'at') {
      const a = toks[n + 1];
      if (a?.k === 'ident') { n++; checkAttribute(a); continue; }
      if (a?.v !== '(') { err(t, 'An attribute must be `@(name)` or `@name`.'); continue; }
      // @(name, name = value, ...): the first token of each element is the name
      let depth = 0, expectName = true;
      for (n = n + 1; n < toks.length; n++) {
        const x = toks[n];
        if (x.k === 'eof') break;
        if (x.v === '(' || x.v === '[' || x.v === '{') { depth++; if (depth === 1) continue; }
        if (x.v === ')' || x.v === ']' || x.v === '}') { depth--; if (depth === 0) break; continue; }
        if (depth === 1 && x.v === ',') { expectName = true; continue; }
        if (depth === 1 && expectName) {
          expectName = false;
          if (x.k === 'ident') checkAttribute(x);
          else err(x, 'An attribute must be a name.');
          continue;
        }
        // values may hold anything but the checks above still apply to them
        if (x.k === 'hash' || x.k === 'at' || (x.k === 'ident' && (x.v === 'foreign' || x.v === 'asm'))) { n--; depth = 0; break; }
      }
      continue;
    }
    if (t.k === 'ident' && t.v === 'import') {
      let p = toks[n + 1];
      if (p?.k === 'ident') p = toks[n + 2];
      if (p?.k !== 'string') { err(t, 'An import must name its package as a string, `import "core:fmt"`.'); continue; }
      const path = importPath(p.v);
      if (path === null || !allowedImports.has(path)) {
        err(p, `\`${p.v}\` cannot be imported by a bot. Allowed: ${[...allowedImports].join(', ')}.`);
      }
    }
  }
  return errors;

  function checkAttribute(a) {
    if (!ALLOWED_ATTRIBUTES.has(a.v)) err(a, `The attribute \`@(${a.v})\` is not allowed in a bot.`);
  }
}

function importPath(lit) {
  let s;
  if (lit.startsWith('"""') || lit.startsWith('```')) s = lit.slice(3, -3);
  else s = lit.slice(1, -1);
  if (lit.length < 2 || s.includes('\\') || s.includes('\n')) return null;
  return s;
}

function posOf(src, index) {
  const before = src.slice(0, index);
  const line = before.split('\n').length;
  return { line, col: index - before.lastIndexOf('\n') };
}

// Odin reports columns in bytes; the editor counts UTF-16 units. Converts with the source.
export function byteColToCol(source, line, byteCol) {
  const text = source.split('\n')[line - 1];
  if (text === undefined || byteCol <= 1) return byteCol;
  const b = Buffer.from(text, 'utf8');
  return b.subarray(0, byteCol - 1).toString('utf8').length + 1;
}
