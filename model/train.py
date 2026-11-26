"""Train and evaluate RouteDesk's NumPy network, using synthetic data only."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re

import numpy as np

from corpus import LABELS, examples

HERE = Path(__file__).resolve().parent
BPS_MIN = 8500
HIDDEN = 24
TOKENS = re.compile(r"[a-z]+(?:'[a-z]+)?")


def features(text):
    words = TOKENS.findall(text.lower())
    return set(words) | {f"{left} {right}" for left, right in zip(words, words[1:])}


def encode(rows, vocabulary):
    columns = {feature: i for i, feature in enumerate(vocabulary)}
    x = np.zeros((len(rows), len(vocabulary)))
    for row, entry in enumerate(rows):
        for feature in features(entry["text"]):
            if feature in columns:
                x[row, columns[feature]] = 1
    return x


def forward(x, weights):
    w1, b1, w2, b2 = weights
    hidden = np.maximum(x @ w1 + b1, 0)
    logits = hidden @ w2 + b2
    exp = np.exp(logits - logits.max(axis=1, keepdims=True))
    return hidden, exp / exp.sum(axis=1, keepdims=True)


def fit(train):
    counts = Counter(feature for row in train for feature in features(row["text"]))
    vocabulary = sorted(feature for feature, count in counts.items() if count >= 6)
    x = encode(train, vocabulary)
    y = np.eye(len(LABELS))[[LABELS.index(row["label"]) for row in train]]
    # Inference with no recognized features should defer to a human.
    x = np.vstack([x, np.zeros((24, len(vocabulary)))])
    y = np.vstack([y, np.tile([1, 0, 0], (24, 1))])
    rng = np.random.default_rng(20261126)
    weights = [
        rng.normal(0, 0.15, (len(vocabulary), HIDDEN)),
        np.zeros(HIDDEN),
        rng.normal(0, 0.15, (HIDDEN, len(LABELS))),
        np.zeros(len(LABELS)),
    ]
    first = [np.zeros_like(weight) for weight in weights]
    second = [np.zeros_like(weight) for weight in weights]
    step = 0
    for _ in range(90):
        for indices in np.array_split(rng.permutation(len(x)), 12):
            step += 1
            batch = x[indices]
            hidden, probability = forward(batch, weights)
            output_gradient = (probability - y[indices]) / len(indices)
            hidden_gradient = (output_gradient @ weights[2].T) * (hidden > 0)
            gradients = [
                batch.T @ hidden_gradient + 0.0004 * weights[0],
                hidden_gradient.sum(axis=0),
                hidden.T @ output_gradient + 0.0004 * weights[2],
                output_gradient.sum(axis=0),
            ]
            for i, gradient in enumerate(gradients):
                first[i] = 0.9 * first[i] + 0.1 * gradient
                second[i] = 0.999 * second[i] + 0.001 * gradient**2
                mean = first[i] / (1 - 0.9**step)
                variance = second[i] / (1 - 0.999**step)
                weights[i] -= 0.008 * mean / (np.sqrt(variance) + 1e-8)
    return {"format": 1, "labels": LABELS, "vocabulary": vocabulary,
            "weights": [weight.round(8).tolist() for weight in weights]}


REFUND_WORDS = {"refund", "refunds", "reimburse", "reimbursed", "reimbursement"}
REDELIVERY_WORDS = {"resend", "redeliver", "reissue"}


def baseline(text):
    words = set(TOKENS.findall(text.lower()))
    refund = bool(words & REFUND_WORDS)
    redeliver = bool(words & REDELIVERY_WORDS)
    if refund == redeliver:
        return "review"
    return "refund" if refund else "redeliver"


def evaluate(model):
    train, test = examples("train"), examples("test")
    assert not {tuple(TOKENS.findall(row["text"].lower())) for row in train} & {
        tuple(TOKENS.findall(row["text"].lower())) for row in test
    }, "Training and test sentences overlap"
    _, scores = forward(encode(test, model["vocabulary"]), [np.asarray(w) for w in model["weights"]])
    predictions = []
    for row, prediction in zip(test, scores):
        raw = int(np.argmax(prediction))
        confidence = int(np.floor(prediction[raw] * 10_000 + 0.5))
        predictions.append({**row, "modelClass": LABELS[raw], "confidence": confidence,
                            "decision": LABELS[raw] if confidence >= BPS_MIN else "review",
                            "baseline": baseline(row["text"])})
    policies = ("modelClass", "decision", "baseline")
    total = len(predictions)
    correct = {policy: sum(row[policy] == row["label"] for row in predictions) for policy in policies}
    confusion = {
        policy: {label: {guess: sum(row["label"] == label and row[policy] == guess for row in predictions)
                         for guess in LABELS} for label in LABELS}
        for policy in policies
    }
    return {"trainRows": len(train), "testRows": total, "vocabularySize": len(model["vocabulary"]),
            "hiddenUnits": len(model["weights"][1]), "minimumConfidenceBps": BPS_MIN, "correct": correct,
            "accuracy": {policy: correct[policy] / total for policy in policies},
            "confusion": confusion, "predictions": predictions}


def write(path, contents):
    path.write_text(json.dumps(contents, ensure_ascii=True, separators=(",", ":")) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--train", action="store_true", help="regenerate the bundled NumPy weights")
    parser.add_argument("--save-report", action="store_true", help="record held-out results in the repository")
    args = parser.parse_args()
    if args.train:
        write(HERE / "weights.json", fit(examples("train")))
    result = evaluate(json.loads((HERE / "weights.json").read_text()))
    if args.save_report:
        (HERE / "benchmark.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps({k: v for k, v in result.items() if k != "predictions"}, indent=2))
