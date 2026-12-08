// SPDX-License-Identifier: MPL-2.0
//
// client_package_test.js — the installed @burble/client must match client/lib.
//
// The suites import client/lib the way an app would, as the package
// `@burble/client` (package.json: "file:../lib"), so only its declared
// dependencies resolve. `bun install` puts a copy of client/lib into
// node_modules. If client/lib/src changes after that (a rescript rebuild, a
// branch switch, an editor that replaces files), the suites would quietly test
// the old copy. This test catches that and says what to run.

import assert from "node:assert";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, relative } from "node:path";
import { test } from "./runner.js";

const here = new URL(".", import.meta.url).pathname;
const libSrc = join(here, "../../lib/src");
const installedSrc = join(here, "../node_modules/@burble/client/src");

function compiledFiles(dir) {
  const out = [];
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) out.push(...compiledFiles(p));
    else if (name.endsWith(".res.mjs")) out.push(p);
  }
  return out;
}

test("client package: installed @burble/client matches client/lib/src", () => {
  assert.ok(existsSync(installedSrc),
    "@burble/client is not installed in client/web/node_modules. Run `bun install` in client/web.");

  const stale = [];
  for (const file of compiledFiles(libSrc)) {
    const rel = relative(libSrc, file);
    const copy = join(installedSrc, rel);
    if (!existsSync(copy)) stale.push(`${rel} (missing)`);
    else if (readFileSync(copy, "utf8") !== readFileSync(file, "utf8")) stale.push(`${rel} (differs)`);
  }
  for (const file of compiledFiles(installedSrc)) {
    const rel = relative(installedSrc, file);
    if (!existsSync(join(libSrc, rel))) stale.push(`${rel} (no longer in client/lib)`);
  }

  assert.deepStrictEqual(stale, [],
    `client/web's installed @burble/client is out of date with client/lib/src. Run \`bun install\` in client/web.\n  ${stale.join("\n  ")}`);
});
