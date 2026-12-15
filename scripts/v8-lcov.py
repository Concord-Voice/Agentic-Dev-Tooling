#!/usr/bin/env python3
"""Convert NODE_V8_COVERAGE output for one generated module into lcov for its source file.

usage: v8-lcov.py COVERAGE_DIR MODULE SOURCE_PATH OUT

MODULE is a generated copy of SOURCE_PATH that keeps every line number (test-design-panel.sh
puts its wrapper on line 1 and one closing line at the end). Each source line takes the
count of the innermost V8 range holding its first non-blank character. Blank and comment
lines are not lines to cover.
"""
import json
import sys
from pathlib import Path


def utf16_len(text):
    # V8 reports offsets in UTF-16 code units, not code points.
    return len(text.encode("utf-16-le")) // 2


def ranges_for(coverage_dir, module):
    url = module.resolve().as_uri()
    found = [entry["functions"] for path in sorted(Path(coverage_dir).glob("*.json"))
             for entry in json.loads(path.read_text(encoding="utf-8")).get("result", [])
             if entry.get("url") == url]
    if len(found) != 1:
        raise SystemExit(f"v8-lcov: expected one coverage record for {url}, found {len(found)}")
    return [r for fn in found[0] for r in fn["ranges"]]


def line_counts(source_lines, ranges):
    counts, offset = {}, 0
    for number, line in enumerate(source_lines, 1):
        stripped = line.lstrip()
        code = stripped and not stripped.startswith(("//", "/*", "*"))
        if code:
            at = offset + utf16_len(line[:len(line) - len(stripped)])
            inner = min((r for r in ranges if r["startOffset"] <= at < r["endOffset"]),
                        key=lambda r: r["endOffset"] - r["startOffset"])
            counts[number] = inner["count"]
        offset += utf16_len(line)
    return counts


def main(argv):
    coverage_dir, module, source_path, out = argv
    lines = Path(module).read_text(encoding="utf-8").splitlines(keepends=True)[:-1]  # drop the wrapper's closing line
    counts = line_counts(lines, ranges_for(coverage_dir, Path(module)))
    records = [f"SF:{source_path}"] + [f"DA:{n},{c}" for n, c in sorted(counts.items())]
    records += [f"LF:{len(counts)}", f"LH:{sum(1 for c in counts.values() if c)}", "end_of_record"]
    Path(out).write_text("\n".join(records) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main(sys.argv[1:])
