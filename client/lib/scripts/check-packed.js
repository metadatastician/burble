// SPDX-License-Identifier: MPL-2.0
//
// Install @burble/client the way someone using it would, then import every
// entry in package.json `exports`.
//
// Why: the compiled src/**/*.res.mjs is what ships, and it imports runtime
// packages by path. Inside this repo those imports can resolve by accident (a
// sibling's node_modules, or files a local `rescript` build generated), so a
// broken published package still passes every in-repo test. This script packs
// the package, installs the tarball into an empty directory outside the repo,
// and imports each export there, so only declared `dependencies` are available.
//
// It also checks that deno.json's `exports` match package.json's, since both
// manifests are published.
//
// Usage (from client/lib):  bun scripts/check-packed.js

import { mkdtempSync, readFileSync, writeFileSync, rmSync, readdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const libDir = resolve(import.meta.dir, "..");
const pkg = JSON.parse(readFileSync(join(libDir, "package.json"), "utf8"));
const deno = JSON.parse(readFileSync(join(libDir, "deno.json"), "utf8"));

const failures = [];

function run(cmd, cwd) {
  const p = Bun.spawnSync(cmd, { cwd, stdout: "pipe", stderr: "pipe" });
  if (p.exitCode !== 0) {
    throw new Error(`${cmd.join(" ")} failed in ${cwd}:\n${p.stdout}${p.stderr}`);
  }
  return p.stdout.toString();
}

// 1. The two published manifests must expose the same entry points.
const pkgExports = JSON.stringify(pkg.exports, Object.keys(pkg.exports).sort());
const denoExports = JSON.stringify(deno.exports, Object.keys(deno.exports ?? {}).sort());
if (pkgExports !== denoExports) {
  failures.push(`deno.json exports differ from package.json exports:\n  package.json: ${pkgExports}\n  deno.json:    ${denoExports}`);
}

// 2. Pack, install into a clean directory, import every export.
const work = mkdtempSync(join(tmpdir(), "burble-client-packed-"));
try {
  run(["bun", "pm", "pack", "--destination", work, "--quiet"], libDir);
  const tarball = readdirSync(work).find((f) => f.endsWith(".tgz"));
  if (!tarball) throw new Error(`bun pm pack produced no .tgz in ${work}`);

  const consumer = join(work, "consumer");
  run(["mkdir", "-p", consumer], work);
  writeFileSync(join(consumer, "package.json"), JSON.stringify({
    name: "burble-client-consumer-check",
    private: true,
    type: "module",
    dependencies: { [pkg.name]: `file:${join(work, tarball)}` },
  }, null, 2));
  run(["bun", "install"], consumer);

  for (const sub of Object.keys(pkg.exports)) {
    const spec = sub === "." ? pkg.name : `${pkg.name}/${sub.slice(2)}`;
    // A fresh process per export, so one module's side effects can't make
    // another's import succeed.
    const p = Bun.spawnSync(["bun", "-e", `await import(${JSON.stringify(spec)})`], {
      cwd: consumer, stdout: "pipe", stderr: "pipe",
    });
    if (p.exitCode === 0) {
      console.log(`ok   ${spec}`);
    } else {
      const msg = (p.stderr.toString().match(/^(?:error|\w*Error)[^\n]*/m) ?? [p.stderr.toString().trim()])[0];
      console.log(`FAIL ${spec}: ${msg}`);
      failures.push(`${spec}: ${msg}`);
    }
  }
} finally {
  rmSync(work, { recursive: true, force: true });
}

if (failures.length) {
  console.error(`\n${failures.length} problem(s) with the packed @burble/client:\n- ${failures.join("\n- ")}`);
  process.exit(1);
}
console.log("\npacked @burble/client: every export imports from a clean install");
