import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import ts from 'typescript';

const source = await readFile(new URL('../src/windows-drive-activity.ts', import.meta.url), 'utf8');
const compiled = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.ES2022, target: ts.ScriptTarget.ES2022 } }).outputText;
const { windowsDriveActivityText } = await import(`data:text/javascript;base64,${Buffer.from(compiled).toString('base64')}`);

const lane = (phase, extra = {}) => ({
  active: true, held: false, kind: 'file', phase, age_since_accepted_ms: null, ...extra,
});

const snapshot = lanes => ({
  state: 'observed',
  observation_age_ms: 2_000,
  owner_step_in_progress: false,
  activity: { held: false, lanes, waiting_batches: 0, queued_hints: 0, cursor_remaining: 0, pending_files: 0 },
});

test('drive activity accepts legacy four lanes and eight current lanes without inferring completion', () => {
  const legacyLanes = [lane('prepare'), lane('send'), lane('refresh'), lane('unknown')];
  const representativeLanes = [
    lane('prepare'),
    lane('prepare_sdk', { kind: 'directory' }),
    lane('snapshot'),
    lane('prepare_recovery_unfinished_capture', { kind: 'directory' }),
    lane('send'),
    lane('complete'),
    lane('unknown', { kind: 'other' }),
    lane('send', { held: true, age_since_accepted_ms: 120_000 }),
  ];
  for (const lanes of [legacyLanes, representativeLanes]) {
    const { title, detail } = windowsDriveActivityText(snapshot(lanes));
    assert.match(detail, /Remaining files and cloud completion are unconfirmed\./);
    assert.match(detail, /Sending and checking uploads: 1\./);
    assert.match(detail, /Checking final state: 1\./);
    if (lanes === legacyLanes) {
      assert.equal(title, 'Drive upload and folder activity');
      assert.match(detail, /Preparing: 1\./);
      assert.match(detail, /4 file operations\./);
      assert.doesNotMatch(detail, /Retained operations/);
    } else {
      assert.equal(title, 'Drive creation needs attention');
      assert.match(detail, /Preparing: 4\./);
      assert.match(detail, /4 file operations, 2 folder operations, 1 other operation\./);
      assert.match(detail, /Retained operations needing review: 1\./);
      assert.doesNotMatch(detail, /Oldest accepted task/);
    }
  }
});

test('recovery preparation and closed-unsent lanes stay distinct from sending', () => {
  const { detail } = windowsDriveActivityText(snapshot([
    lane('prepare_recovery'),
    lane('prepare_recovery_unjoined_capture'),
    lane('closed_unsent'),
    lane('send', { active: false }),
  ]));
  assert.match(detail, /Preparing: 2\./);
  assert.match(detail, /Closed before sending: 1\./);
  assert.doesNotMatch(detail, /Sending and checking uploads|Checking final state/);
});

test('drive activity rejects malformed observations and more than eight lanes', () => {
  for (const payload of [
    null,
    snapshot([lane('new_unrecognized_phase')]),
    snapshot([lane('send', { held: 'yes' })]),
    snapshot([lane('send', { age_since_accepted_ms: -1 })]),
    snapshot(Array.from({ length: 9 }, () => lane('unknown'))),
  ]) {
    const { title, detail } = windowsDriveActivityText(payload);
    assert.equal(title, 'Drive upload activity unavailable');
    assert.match(detail, /Pending files and cloud completion remain unconfirmed\./);
  }
});
