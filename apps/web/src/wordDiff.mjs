// Above this many word pairs, a diff shows the whole text as replaced instead of searching.
const MAX_PAIRS = 250_000;

/**
 * The difference between two formatted texts (`[{insert, attributes}]`) by words: runs of `same`,
 * `removed` and `added` spans, in order, each keeping its formatting. Whitespace counts as its own
 * word, so spacing changes show where they happen. Words compare by their text; unchanged words
 * show with their formatting after the change.
 */
export function spanDiff(before, after) {
  const runs = diff(spanTokens(before), spanTokens(after), (token) => token.insert);
  return runs.map(({ kind, items }) => ({ kind, spans: joinSpans(items) }));
}

// Runs of `same`, `removed` and `added` items, comparing items by `key`.
function diff(old, now, key) {
  if (old.length * now.length > MAX_PAIRS) {
    return [
      { kind: "removed", items: old },
      { kind: "added", items: now },
    ].filter((run) => run.items.length > 0);
  }

  // Longest common subsequence lengths, from the end.
  const lengths = Array.from({ length: old.length + 1 }, () => new Uint32Array(now.length + 1));
  for (let i = old.length - 1; i >= 0; i -= 1) {
    for (let j = now.length - 1; j >= 0; j -= 1) {
      lengths[i][j] = key(old[i]) === key(now[j]) ? lengths[i + 1][j + 1] + 1 : Math.max(lengths[i + 1][j], lengths[i][j + 1]);
    }
  }

  const steps = [];
  let i = 0;
  let j = 0;
  while (i < old.length && j < now.length) {
    if (key(old[i]) === key(now[j])) {
      steps.push(["same", now[j]]);
      i += 1;
      j += 1;
    } else if (lengths[i + 1][j] >= lengths[i][j + 1]) {
      steps.push(["removed", old[i]]);
      i += 1;
    } else {
      steps.push(["added", now[j]]);
      j += 1;
    }
  }
  for (; i < old.length; i += 1) steps.push(["removed", old[i]]);
  for (; j < now.length; j += 1) steps.push(["added", now[j]]);

  const runs = [];
  for (const [kind, item] of steps) {
    const last = runs[runs.length - 1];
    if (last && last.kind === kind) last.items.push(item);
    else runs.push({ kind, items: [item] });
  }
  return runs;
}

function tokens(text) {
  return text.match(/\s+|\S+/g) ?? [];
}

function spanTokens(spans) {
  return (spans ?? []).flatMap((span) => tokens(span.insert).map((insert) => (span.attributes ? { insert, attributes: span.attributes } : { insert })));
}

// Neighbouring pieces with the same formatting become one span again.
function joinSpans(pieces) {
  const spans = [];
  for (const piece of pieces) {
    const last = spans[spans.length - 1];
    if (last && JSON.stringify(last.attributes) === JSON.stringify(piece.attributes)) last.insert += piece.insert;
    else spans.push({ ...piece });
  }
  return spans;
}
