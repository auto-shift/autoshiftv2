#!/usr/bin/env python3
"""Semantic diff of two multi-document Helm renders.

Documents are keyed by apiVersion/kind/namespace/name; a duplicate key is an error. The AgentClusterInstall install-config-overrides
annotation is parsed as JSON so formatting changes don't show as differences.
Usage: semdiff.py OLD.yaml NEW.yaml   (exit 1 if they differ)
"""
import json
import sys

import yaml

ICO = "agent-install.openshift.io/install-config-overrides"


def load(path):
    out = {}
    with open(path) as f:
        for doc in yaml.safe_load_all(f):
            if not doc:
                continue
            md = doc.get("metadata", {})
            ann = md.get("annotations") or {}
            if ICO in ann:
                ann[ICO] = json.loads(ann[ICO])
            key = f'{doc.get("apiVersion", "")}/{doc["kind"]}/{md.get("namespace", "")}/{md["name"]}'
            if key in out:
                sys.exit(f"error: {path}: two documents share the key {key}")
            out[key] = doc
    return out


ABSENT = object()  # a key missing on one side; no YAML value can equal it


def show(v):
    return "<absent>" if v is ABSENT else json.dumps(v)[:150]


def walk(a, b, path, diffs):
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b), key=str):
            walk(a.get(k, ABSENT), b.get(k, ABSENT), f"{path}.{k}", diffs)
    elif isinstance(a, list) and isinstance(b, list) and len(a) == len(b):
        for i, (x, y) in enumerate(zip(a, b)):
            walk(x, y, f"{path}[{i}]", diffs)
    # type check first: Python treats False == 0 and True == 1
    elif type(a) is not type(b) or a != b:
        diffs.append(f"  {path}: {show(a)} -> {show(b)}")


old, new = load(sys.argv[1]), load(sys.argv[2])
diffs = []
for key in sorted(set(old) | set(new)):
    if key not in new:
        diffs.append(f"- removed {key}")
    elif key not in old:
        diffs.append(f"+ added {key}")
    else:
        walk(old[key], new[key], key, diffs)
print("\n".join(diffs))
sys.exit(1 if diffs else 0)
