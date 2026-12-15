#!/usr/bin/env python3
"""Semantic diff of two multi-document Helm renders.

Documents are keyed by kind/namespace/name. The AgentClusterInstall install-config-overrides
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
            out[f'{doc["kind"]}/{md.get("namespace", "")}/{md["name"]}'] = doc
    return out


def walk(a, b, path, diffs):
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b), key=str):
            walk(a.get(k, "<absent>"), b.get(k, "<absent>"), f"{path}.{k}", diffs)
    elif a != b:
        diffs.append(f"  {path}: {json.dumps(a)[:150]} -> {json.dumps(b)[:150]}")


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
