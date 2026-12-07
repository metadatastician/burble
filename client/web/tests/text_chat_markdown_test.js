// SPDX-License-Identifier: MPL-2.0
//
// text_chat_markdown_test.js — TextChat.renderMarkdown.
//
// The regexes here were written with doubled backslashes (`\\[`), which
// ReScript 12's `%re` copies as written. The patterns matched literal
// backslashes, and the link pattern was a JavaScript syntax error, so the
// compiled module could not even load. Importing it is the first assertion.

import assert from "node:assert";
import { test } from "./runner.js";
import { renderMarkdown } from "../src/app/text/TextChat.res.mjs";

test("renderMarkdown: bold, italic, inline code, code block, line break", () => {
  assert.strictEqual(renderMarkdown("**b** and *i*"), "<strong>b</strong> and <em>i</em>");
  assert.strictEqual(renderMarkdown("use `x`"), "use <code>x</code>");
  assert.strictEqual(renderMarkdown("```a\nb```"), "<pre><code>a<br>b</code></pre>");
  assert.strictEqual(renderMarkdown("one\ntwo"), "one<br>two");
});

test("renderMarkdown: http(s) links become anchors", () => {
  assert.strictEqual(
    renderMarkdown("[docs](https://example.org/a?b=1&c=2)"),
    '<a href="https://example.org/a?b=1&amp;c=2" target="_blank" rel="noopener noreferrer">docs</a>',
  );
});

test("renderMarkdown: escapes HTML, including quotes", () => {
  assert.strictEqual(
    renderMarkdown(`<img src=x onerror="a('b')">`),
    "&lt;img src=x onerror=&quot;a(&#39;b&#39;)&quot;&gt;",
  );
});

test("renderMarkdown: a quote in a link URL cannot break out of href", () => {
  const out = renderMarkdown('[x](https://e.org/" onmouseover="alert(1))');
  assert.ok(!out.includes('" onmouseover'), out);
});

test("renderMarkdown: javascript: and other non-http URLs are not linked", () => {
  for (const url of ["javascript:alert(1)", "data:text/html,hi", "vbscript:x"]) {
    const out = renderMarkdown(`[x](${url})`);
    assert.ok(!out.includes("<a "), `${url} -> ${out}`);
  }
});
