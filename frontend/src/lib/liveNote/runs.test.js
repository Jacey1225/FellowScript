// Task 20270101-collab-note-editing, testing gate: the web run model, the
// editor diff and what it writes into the Yjs document.
import { describe, test, expect } from 'vitest';
import * as Y from 'yjs';
import {
  bodyRuns, diffText, htmlToRuns, plainText, runsToHtml, writeBody,
} from './runs.js';

const edit = (doc, html) => doc.transact(() => writeBody(doc.getText('body'), bodyRuns(doc), htmlToRuns(html)));
const sync = (a, b) => {
  Y.applyUpdate(b, Y.encodeStateAsUpdate(a));
  Y.applyUpdate(a, Y.encodeStateAsUpdate(b));
};

describe('live note runs', () => {
  test('stored HTML keeps formatting and drops anything that can run', () => {
    const runs = htmlToRuns('<b>a</b><em>b</em><mark>c</mark><br><img src=x onerror=alert(1)><script>x()</script><a href="javascript:1">d</a>');
    expect(plainText(runs)).toBe('abc\nd');
    expect(runsToHtml(runs)).toBe('<b>a</b><em>b</em><mark>c</mark><br>d');
  });

  test('a diff never splits a surrogate pair', () => {
    const d = diffText('a😀b', 'a😁b');
    expect(d).toEqual({ start: 1, remove: 2, insert: '😁' });
  });

  test('two editors changing text and formatting at once converge', () => {
    const a = new Y.Doc();
    const b = new Y.Doc();
    edit(a, 'one two three four');
    sync(a, b);
    // Apart from each other: an insert right on a format boundary may take it.
    edit(a, 'one <b>two</b> three four 👨‍👩‍👧');
    edit(b, 'zero <mark>one</mark> two three four');
    sync(a, b);
    expect(bodyRuns(a)).toEqual(bodyRuns(b));
    expect(runsToHtml(bodyRuns(a))).toBe('zero <mark>one</mark> <b>two</b> three four 👨‍👩‍👧');
  });
});
