#!/usr/bin/env python3
"""Synthetic fixed-format dataset: a short sentence -> name=<Name>;city=<City>;year=<YYYY>.

Deterministic for a given seed (stdlib only, so the Jobs and the host produce the same bytes). Train and held-out
examples never share a (name, city, year) triple. The bad variant keeps the inputs and changes only the train
targets to "<City>, <Name> (<YYYY>)"; held-out targets always use the good format, which is what the gate scores.

Usage: python3 data/generate.py [--variant good|bad] [--seed 1234] [--n-train 300] [--n-heldout 100] [--out DIR]
"""
import argparse
import hashlib
import json
import os
import random

NAMES = [
    "Anna", "Bruno", "Clara", "David", "Elena", "Felix", "Greta", "Hugo", "Ingrid", "Jonas",
    "Karin", "Lukas", "Maria", "Nils", "Olga", "Pablo", "Rosa", "Stefan", "Tilda", "Viktor",
    "Wanda", "Yusuf", "Zoe", "Amir", "Beatrix", "Carlos", "Dagmar", "Emil", "Fatima", "Gustav",
    "Hanna", "Ivan", "Julia", "Kenji", "Lena", "Marco", "Nadia", "Oskar", "Petra", "Rafael",
    "Sofia", "Tomas", "Ulla", "Vera", "Walter", "Ximena", "Yara", "Zeno", "Alma", "Boris",
]
CITIES = [
    "Paris", "Berlin", "Madrid", "Rome", "Vienna", "Prague", "Lisbon", "Dublin", "Oslo", "Helsinki",
    "Warsaw", "Budapest", "Athens", "Zurich", "Munich", "Krakow", "Porto", "Seville", "Lyon", "Gothenburg",
    "New York", "Los Angeles", "San Francisco", "Buenos Aires", "Cape Town", "Hong Kong", "Kuala Lumpur",
    "Mexico City", "Rio de Janeiro", "Tel Aviv", "Toronto", "Chicago", "Sydney", "Tokyo", "Nairobi",
]
YEARS = range(1950, 2025)
TEMPLATES = [
    "{name} moved to {city} in {year}.",
    "In {year}, {name} settled in {city}.",
    "{name} has lived in {city} since {year}.",
    "Back in {year} {name} arrived in {city}.",
    "{name} opened a small shop in {city} in {year}.",
    "It was {year} when {name} first visited {city}.",
    "{name} was born in {city} in {year}.",
    "During {year}, {name} worked in {city}.",
]
VARIANTS = ("good", "bad")


def format_target(name, city, year, variant="good"):
    if variant == "good":
        return f"name={name};city={city};year={year}"
    if variant == "bad":
        return f"{city}, {name} ({year})"
    raise ValueError(f"unknown variant {variant!r}, expected one of {VARIANTS}")


def generate(seed=1234, n_train=300, n_heldout=100, variant="good"):
    """Return (train, heldout): lists of dicts with input, target, name, city, year."""
    if variant not in VARIANTS:
        raise ValueError(f"unknown variant {variant!r}, expected one of {VARIANTS}")
    total = n_train + n_heldout
    if n_train < 1 or n_heldout < 1 or total > len(NAMES) * len(CITIES) * len(YEARS):
        raise ValueError("n_train and n_heldout must be >= 1 and fit the (name, city, year) space")
    rng = random.Random(seed)
    triples, seen = [], set()
    while len(triples) < total:
        t = (rng.choice(NAMES), rng.choice(CITIES), rng.choice(YEARS))
        if t not in seen:
            seen.add(t)
            triples.append(t)
    examples = [
        {"name": n, "city": c, "year": y, "input": rng.choice(TEMPLATES).format(name=n, city=c, year=y)}
        for n, c, y in triples
    ]
    train = [dict(e, target=format_target(e["name"], e["city"], e["year"], variant)) for e in examples[:n_train]]
    heldout = [dict(e, target=format_target(e["name"], e["city"], e["year"], "good")) for e in examples[n_train:]]
    return train, heldout


def to_jsonl(rows):
    return "".join(json.dumps(r, sort_keys=True, ensure_ascii=True) + "\n" for r in rows)


def dataset_sha256(train, heldout):
    """sha256 over the canonical JSONL of train followed by held-out (logged as param dataset_sha256)."""
    return hashlib.sha256((to_jsonl(train) + to_jsonl(heldout)).encode()).hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--variant", default=os.environ.get("VARIANT", "good"), choices=VARIANTS)
    p.add_argument("--seed", type=int, default=int(os.environ.get("DATA_SEED", "1234")))
    p.add_argument("--n-train", type=int, default=int(os.environ.get("DATA_N_TRAIN", "300")))
    p.add_argument("--n-heldout", type=int, default=int(os.environ.get("DATA_N_HELDOUT", "100")))
    p.add_argument("--out", default="out/data")
    a = p.parse_args()
    train, heldout = generate(a.seed, a.n_train, a.n_heldout, a.variant)
    os.makedirs(a.out, exist_ok=True)
    for name, rows in (("train", train), ("heldout", heldout)):
        with open(os.path.join(a.out, f"{name}-{a.variant}.jsonl"), "w") as fh:
            fh.write(to_jsonl(rows))
    print(f"variant={a.variant} seed={a.seed} train={len(train)} heldout={len(heldout)} "
          f"dataset_sha256={dataset_sha256(train, heldout)} out={a.out}")


if __name__ == "__main__":
    main()
