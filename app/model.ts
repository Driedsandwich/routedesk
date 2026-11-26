import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';

const modelBytes = readFileSync(new URL('../model/weights.json', import.meta.url));
export const classes = ['review', 'refund', 'redeliver'] as const;
export const modelSha256 = createHash('sha256').update(modelBytes).digest('hex');
export const minimumConfidenceBps = 8500;

type Model = {
  format: number;
  labels: string[];
  vocabulary: string[];
  weights: [number[][], number[], number[][], number[]];
};
const model: Model = JSON.parse(modelBytes.toString());
if (model.format !== 1 || model.labels.join(',') !== classes.join(',')) throw new Error('Unexpected model format.');
const [w1, b1, w2, b2] = model.weights;
const indices = new Map(model.vocabulary.map((feature, i) => [feature, i]));

function activeFeatures(text: string) {
  const words = text.toLowerCase().match(/[a-z]+(?:'[a-z]+)?/g) ?? [];
  const features = new Set(words);
  for (let i = 1; i < words.length; i++) features.add(words[i - 1] + ' ' + words[i]);
  return [...features].flatMap((feature) => {
    const index = indices.get(feature);
    return index === undefined ? [] : [index];
  }).sort((a, b) => a - b);
}

function probabilities(active: number[], omit?: number) {
  const hidden = [...b1];
  for (const i of active) {
    if (i !== omit) {
      for (let j = 0; j < hidden.length; j++) hidden[j] += w1[i][j];
    }
  }
  const logits = b2.map((bias, k) => hidden.reduce(
    (sum, value, j) => sum + Math.max(value, 0) * w2[j][k], bias,
  ));
  const max = Math.max(...logits);
  const exps = logits.map((logit) => Math.exp(logit - max));
  const sum = exps.reduce((a, b) => a + b);
  return exps.map((score) => score / sum);
}

export function infer(text: string) {
  const active = activeFeatures(text);
  const scores = probabilities(active);
  const classId = scores.indexOf(Math.max(...scores));
  return { active, scores, classId, confidenceBps: Math.round(scores[classId] * 10_000) };
}

export function explain(text: string) {
  const { active, scores, classId, confidenceBps } = infer(text);
  const deltas = active.map((i) => ({
    feature: model.vocabulary[i],
    confidenceDeltaBps: Math.round((scores[classId] - probabilities(active, i)[classId]) * 10_000),
  })).filter((entry) => entry.confidenceDeltaBps !== 0);
  const supporting = deltas.filter((entry) => entry.confidenceDeltaBps > 0)
    .sort((a, b) => b.confidenceDeltaBps - a.confidenceDeltaBps).slice(0, 5);
  const opposing = deltas.filter((entry) => entry.confidenceDeltaBps < 0)
    .sort((a, b) => a.confidenceDeltaBps - b.confidenceDeltaBps).slice(0, 5);
  return {
    modelSha256, classId, class: classes[classId], confidenceBps,
    scoresBps: Object.fromEntries(classes.map((label, i) => [label, Math.round(scores[i] * 10_000)])),
    supporting, opposing,
  };
}
