// SPDX-License-Identifier: MPL-2.0
//
// raw_locals.js — find `%raw` JavaScript that names ReScript bindings.
//
// ReScript makes no promise that a `let` binding keeps its name in the emitted
// JavaScript: it renames (`foo$1`), inlines, or drops the binding outright when
// it thinks the value is unused. A `%raw` block that refers to a ReScript local
// by name therefore compiles fine and then throws `ReferenceError` at runtime.
// That is exactly how `SetupWizard.res` shipped `stepper is not defined` and
// stopped the setup wizard rendering at all.
//
// The rule: a `%raw` block is a closed JavaScript term. Values go in as function
// arguments — `let f: (a, b) => unit = %raw(`(a, b) => ...`)` then `f(x, y)` —
// never by name. This test enforces the rule statically over every `.res` file
// in client/web/src and client/lib/src, and over their `.affine` migration
// copies, which carry the same `%raw` blocks (see raw_locals_test.js). Any
// identifier the raw JS uses that is not bound inside the raw block itself,
// and that is also a `let` name in the surrounding file, is reported.

import { readdirSync, statSync } from "node:fs";
import { join } from "node:path";

const here = new URL(".", import.meta.url).pathname;
export const roots = [join(here, "../src"), join(here, "../../lib/src")];

export function resFiles(dir) {
  const out = [];
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) out.push(...resFiles(p));
    else if (name.endsWith(".res") || name.endsWith(".affine")) out.push(p);
  }
  return out;
}

// Every `%raw(` followed by a backtick- or quote-delimited string.
export function rawBlocks(source) {
  const blocks = [];
  const re = /%raw\(\s*(`|")/g;
  let m;
  while ((m = re.exec(source))) {
    const quote = m[1];
    let i = re.lastIndex;
    let body = "";
    while (i < source.length && source[i] !== quote) {
      if (source[i] === "\\") { body += source[i] + source[i + 1]; i += 2; continue; }
      body += source[i++];
    }
    const line = source.slice(0, m.index).split("\n").length;
    blocks.push({ line, body, start: m.index, end: i + 1, quote });
    re.lastIndex = i + 1;
  }
  return blocks;
}

// Blank out JS strings and comments so their contents are not read as code.
function stripJs(js) {
  return js
    .replace(/\/\*[\s\S]*?\*\//g, " ")
    .replace(/\/\/[^\n]*/g, " ")
    .replace(/'(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"/g, "''")
    .replace(/`(?:\\.|[^`\\])*`/g, "''");
}

// Identifiers used as free names: not after `.`, and not object-literal keys
// (a name followed by `:` counts as a key only when it follows `{` or `,`, so
// the middle of `cond ? name : other` is still read as a use).
function usedNames(js) {
  const names = new Set();
  const re = /(?<![\w$.])[A-Za-z_$][\w$]*/g;
  let m;
  while ((m = re.exec(js))) {
    const before = js.slice(0, m.index).trimEnd().slice(-1);
    const after = js.slice(m.index + m[0].length).trimStart();
    const isKey = (before === "{" || before === ",") && after.startsWith(":") && !after.startsWith("::");
    if (!isKey) names.add(m[0]);
  }
  return names;
}

// Names bound inside the raw block: params, declarations, catch/for bindings.
function boundNames(js) {
  const names = new Set();
  const add = (s) => s.split(/[^\w$]+/).filter(Boolean).forEach((n) => names.add(n));
  for (const m of js.matchAll(/\b(?:let|const|var|function|class)\s+([\w$]+)/g)) add(m[1]);
  for (const m of js.matchAll(/\b(?:let|const|var)\s*[{[]([^}\]]*)[}\]]/g)) add(m[1].replace(/:\s*[\w$]+/g, ""));
  for (const m of js.matchAll(/\bfunction\s*[\w$]*\s*\(([^)]*)\)/g)) add(m[1]);
  for (const m of js.matchAll(/\(([^()]*)\)\s*=>/g)) add(m[1].replace(/=[^,]*/g, ""));
  for (const m of js.matchAll(/(?<![\w$.])([\w$]+)\s*=>/g)) add(m[1]);
  for (const m of js.matchAll(/\bcatch\s*\(\s*([\w$]+)/g)) add(m[1]);
  return names;
}

// `let x`, `let rec x`, `let (a, b)`, `let {a, b}` in ReScript, plus function params.
function rescriptBindings(source) {
  const names = new Set();
  for (const m of source.matchAll(/\blet\s+(?:rec\s+)?([a-z_][\w']*)/g)) names.add(m[1]);
  for (const m of source.matchAll(/\blet\s*[({]([^)}=]*)[)}]/g))
    m[1].split(/[^\w']+/).filter((n) => /^[a-z_]/.test(n)).forEach((n) => names.add(n));
  for (const m of source.matchAll(/\(([^()]*)\)\s*(?::\s*[^=()]+)?=>/g))
    m[1].split(/[,\s]+/).map((p) => p.replace(/^~/, "").split(/[:=]/)[0].trim())
      .filter((n) => /^[a-z_][\w']*$/.test(n)).forEach((n) => names.add(n));
  // Labelled arguments (`~body: string`), bare lambda params (`t => ...`), and
  // functions defined with `and` in a `let rec` group.
  for (const m of source.matchAll(/~([a-z_][\w']*)/g)) names.add(m[1]);
  for (const m of source.matchAll(/(?<![\w$.'~])([a-z_][\w']*)\s*=>/g)) names.add(m[1]);
  for (const m of source.matchAll(/\band\s+([a-z_][\w']*)\s*=/g)) names.add(m[1]);
  // Names bound by switch patterns: `| Some(root) =>`, `| Ok((a, b)) =>`.
  for (const m of source.matchAll(/\|\s*[A-Z][\w.]*\(([^=]*?)\)\s*(?:when\b[^=]*)?=>/g))
    m[1].split(/[^\w']+/).filter((n) => /^[a-z_][\w']*$/.test(n)).forEach((n) => names.add(n));
  return names;
}

// Names any JS code may legitimately use even if the .res file happens to bind
// the same word (keywords and the handful of globals raw code actually uses).
const JS_ALLOWED = new Set(
  ("break case catch class const continue debugger default delete do else export extends " +
   "false finally for function if import in instanceof let new null of return super switch " +
   "this throw true try typeof undefined var void while with yield async await " +
   "window document navigator console globalThis self location performance crypto " +
   "Math JSON Object Array String Number Boolean Promise Error Date Map Set Symbol " +
   "Uint8Array Float32Array ArrayBuffer TextEncoder TextDecoder URL RegExp Intl " +
   "setTimeout clearTimeout setInterval clearInterval requestAnimationFrame " +
   "cancelAnimationFrame fetch WebSocket RTCPeerConnection MediaStream AudioContext " +
   "localStorage sessionStorage Event CustomEvent isNaN parseInt parseFloat").split(/\s+/),
);

export function findViolations(source) {
  const bound = rescriptBindings(source);
  const found = [];
  for (const block of rawBlocks(source)) {
    const { line, body } = block;
    const js = stripJs(body);
    const own = boundNames(js);
    for (const name of usedNames(js)) {
      if (own.has(name) || JS_ALLOWED.has(name)) continue;
      if (bound.has(name)) found.push({ line, name, block });
    }
  }
  return found;
}

