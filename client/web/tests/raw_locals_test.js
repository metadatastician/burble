// SPDX-License-Identifier: MPL-2.0
//
// raw_locals_test.js — `%raw` JavaScript must not name ReScript bindings.
// The why and the detector live in raw_locals.js.

import assert from "node:assert";
import { readFileSync } from "node:fs";
import { join, relative } from "node:path";
import { test } from "./runner.js";
import { findViolations, resFiles, roots } from "./raw_locals.js";

const here = new URL(".", import.meta.url).pathname;

test("raw_locals: detector flags a raw block naming a ReScript local", () => {
  const bad = "let stepper = make()\nlet _: unit = %raw(`(() => { while (stepper.firstChild) c.appendChild(stepper.firstChild) })()`)\n";
  assert.deepStrictEqual(findViolations(bad).map((v) => v.name), ["stepper"]);
});

test("raw_locals: detector accepts a closed raw function given its values as arguments", () => {
  const good = "let stepper = make()\nlet move: (Dom.t, Dom.t) => unit = %raw(`(from, to) => { while (from.firstChild) to.appendChild(from.firstChild) }`)\nmove(stepper, c)\n";
  assert.deepStrictEqual(findViolations(good), []);
});

test("raw_locals: no %raw block in client/web/src or client/lib/src (.res or .affine) names a ReScript binding", () => {
  const problems = [];
  for (const root of roots) {
    for (const file of resFiles(root)) {
      for (const v of findViolations(readFileSync(file, "utf8"))) {
        problems.push(`${relative(join(here, "../.."), file)}:${v.line} uses ReScript binding \`${v.name}\``);
      }
    }
  }
  assert.deepStrictEqual(problems, [], "%raw must not reference ReScript locals by name:\n" + problems.join("\n"));
});
