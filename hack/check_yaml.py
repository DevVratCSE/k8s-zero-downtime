#!/usr/bin/env python3
"""Offline YAML sanity check (no helm/kubectl required).

* Plain YAML files (values, Chart.yaml, workflows, kind config, Argo CD app)
  are parsed with PyYAML.
* Helm templates are parsed after stubbing out Go-template directives:
    - lines that are only a control directive ({{- if }}, {{- end }}, ...) are dropped
    - `{{- include/toYaml ... | nindent N }}` lines become a placeholder entry
      at indent N (a list item if the surrounding block is a list)
    - remaining inline `{{ ... }}` expressions become the string "TPL"
  This catches indentation and structure mistakes; `helm template` +
  kubeconform in CI remain the real check.

Exit code 1 if anything fails to parse.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SKIP_DIRS = {".git", ".venv", "node_modules", "rendered", "results"}

CONTROL_ONLY = re.compile(r"^\s*\{\{-?\s*(if|else|end|with|range|define|/\*).*?-?\}\}\s*$")
COMMENT_BLOCK = re.compile(r"\{\{-?\s*/\*.*?\*/\s*-?\}\}", re.S)
NINDENT = re.compile(r"^\s*\{\{-?.*\|\s*nindent\s+(\d+)\s*-?\}\}\s*$")
INLINE_CONTROL = re.compile(r"\{\{-?\s*(if|else|end|with|range)\b.*?-?\}\}")
INLINE = re.compile(r"\{\{-?.*?-?\}\}")


def stub_template(text: str) -> str:
    text = COMMENT_BLOCK.sub("", text)
    out: list[str] = []
    counter = 0
    for line in text.splitlines():
        if CONTROL_ONLY.match(line):
            continue
        m = NINDENT.match(line)
        if m:
            indent = int(m.group(1))
            counter += 1
            # Nearest earlier line at indent <= N decides: a "- " item at the same
            # indent means we are inside a list (e.g. extra env vars).
            anchor = next(
                (p for p in reversed(out) if p.strip() and len(p) - len(p.lstrip()) <= indent),
                "",
            )
            anchor_indent = len(anchor) - len(anchor.lstrip())
            is_list = anchor_indent == indent and anchor.lstrip().startswith("- ")
            prefix = "- " if is_list else ""
            out.append(" " * indent + f"{prefix}tpl_placeholder_{counter}: TPL")
            continue
        if "{{" in line:
            # "- {{- with .Values.x }}" -> "-": drop inline control directives,
            # then stub value expressions.
            line = INLINE.sub("TPL", INLINE_CONTROL.sub("", line)).rstrip()
        out.append(line)
    return "\n".join(out) + "\n"


def iter_yaml_files() -> list[Path]:
    files = []
    for path in sorted(ROOT.rglob("*")):
        if any(part in SKIP_DIRS for part in path.relative_to(ROOT).parts):
            continue
        if path.suffix in {".yaml", ".yml"} and path.is_file():
            files.append(path)
    return files


def main() -> int:
    failures = 0
    for path in iter_yaml_files():
        rel = path.relative_to(ROOT)
        is_template = "templates" in rel.parts
        text = path.read_text()
        try:
            docs = list(yaml.safe_load_all(stub_template(text) if is_template else text))
        except yaml.YAMLError as err:
            failures += 1
            print(f"FAIL {rel}: {err}")
            continue
        kinds = [d.get("kind", "?") for d in docs if isinstance(d, dict)]
        tag = "template" if is_template else "yaml"
        print(f"ok   {rel} [{tag}] {', '.join(map(str, kinds))}")
    print(f"\n{'FAILED' if failures else 'all YAML parsed'}: {failures} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
