#!/usr/bin/env python3
"""Copy named top-level declarations verbatim from app Swift files.

Used only by the macOS fallback (run_cli.sh): some plain model types live in
SwiftUI/UIKit files that cannot be compiled for macOS. Each named
struct/enum/class/extension block is copied byte for byte (brace-matched,
string/comment aware enough for this codebase) together with its leading
attributes and doc comments. Nothing is edited.

usage: extract_decls.py OUT.swift FILE:Name[,Name...] [FILE:Name...]
"""
import re
import sys

DECL = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|fileprivate|private|final|nonisolated)\s+)*"
                  r"(struct|enum|class|extension|actor)\s+([A-Za-z_][A-Za-z0-9_]*)")


def blocks(text):
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        m = DECL.match(lines[i])
        if not m:
            i += 1
            continue
        start = i
        # Include attributes/doc comments directly above.
        while start > 0 and (lines[start - 1].startswith("@") or lines[start - 1].startswith("///")):
            start -= 1
        depth, seen, j = 0, False, i
        in_str = False
        while j < len(lines):
            line = lines[j]
            k = 0
            while k < len(line):
                c = line[k]
                if not in_str and line.startswith("//", k):
                    break
                if line.startswith('"""', k):
                    in_str = not in_str
                    k += 3
                    continue
                if c == '"' and not in_str:
                    # skip a one-line string literal
                    e = k + 1
                    while e < len(line) and (line[e] != '"' or line[e - 1] == "\\"):
                        e += 1
                    k = e + 1
                    continue
                if not in_str:
                    if c == "{":
                        depth += 1
                        seen = True
                    elif c == "}":
                        depth -= 1
                k += 1
            if seen and depth == 0:
                break
            j += 1
        yield m.group(1), m.group(2), "\n".join(lines[start:j + 1])
        i = j + 1


def main():
    out = sys.argv[1]
    parts = ["import Foundation", "import UIKit  // the fallback shim module, see run_cli.sh"]
    for spec in sys.argv[2:]:
        path, names = spec.split(":", 1)
        wanted = set(names.split(","))
        text = open(path, encoding="utf-8").read()
        found = set()
        for kind, name, body in blocks(text):
            if name in wanted:
                parts.append(f"// copied verbatim from {path.split('/')[-1]} ({kind} {name})\n{body}")
                found.add(name)
        missing = wanted - found
        if missing:
            sys.exit(f"extract_decls: not found in {path}: {sorted(missing)}")
    open(out, "w", encoding="utf-8").write("\n\n".join(parts) + "\n")


if __name__ == "__main__":
    main()
