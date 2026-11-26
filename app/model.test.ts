import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { classes, explain, infer, minimumConfidenceBps } from './model.ts';

test('the daemon reproduces every held-out NumPy prediction and basis-point score', () => {
  const report = JSON.parse(readFileSync(new URL('../model/benchmark.json', import.meta.url), 'utf8'));
  const counts = { modelClass: 0, decision: 0, baseline: 0 };
  assert.equal(report.minimumConfidenceBps, minimumConfidenceBps);
  for (const row of report.predictions) {
    const inference = infer(row.text);
    const modelClass = classes[inference.classId];
    const decision = inference.confidenceBps >= minimumConfidenceBps ? modelClass : 'review';
    assert.equal(modelClass, row.modelClass, row.text);
    assert.equal(inference.confidenceBps, row.confidence, row.text);
    assert.equal(decision, row.decision, row.text);
    if (row.label === 'review') assert.equal(decision, 'review', row.text);
    counts.modelClass += Number(modelClass === row.label);
    counts.decision += Number(decision === row.label);
    counts.baseline += Number(row.baseline === row.label);
  }
  assert.equal(report.testRows, report.predictions.length);
  assert.deepEqual(counts, report.correct);
});

test('refund and redelivery paraphrases qualify and ambiguous or unfamiliar text defers', () => {
  const samples = [
    ['Could you put the purchase money back in my account?', 'refund'],
    ['Could you share a new link to my purchase?', 'redeliver'],
    ['Please do not send me the file again.', 'review'],
    ['Can I have a refund or can you send another copy?', 'review'],
    ['The code has not turned up.', 'review'],
    ['Would you repeat my delivery please?', 'review'],
    ['xyzzy qqq', 'review'],
  ];
  for (const [text, expected] of samples) {
    const { classId, confidenceBps } = infer(text);
    assert.equal(confidenceBps >= minimumConfidenceBps ? classes[classId] : 'review', expected, text);
  }
});

test('attribution reports signed score changes for observed features', () => {
  const text = 'Can I have a refund or can you send another copy?';
  const prediction = explain(text);
  assert.equal(prediction.class, 'review');
  assert.match(prediction.modelSha256, /^[a-f0-9]{64}$/);
  assert.ok(prediction.supporting.length > 0);
  assert.ok(prediction.opposing.length > 0);
  for (const { feature, confidenceDeltaBps } of prediction.supporting) {
    assert.ok(text.toLowerCase().includes(feature));
    assert.ok(confidenceDeltaBps > 0);
  }
  for (const { feature, confidenceDeltaBps } of prediction.opposing) {
    assert.ok(text.toLowerCase().includes(feature));
    assert.ok(confidenceDeltaBps < 0);
  }
});
