"""Prepare HermesTests files for run_cli_tests.sh.

usage: prepare_tests.py <HermesTests dir> <out dir> <file>...

Copies each file without its `@testable import Hermes` line. A test function
that names a type living in a SwiftUI view file cannot run outside the app: it
is removed and printed as SKIPPED, so nothing disappears quietly.
"""
import pathlib, re, sys

VIEW_TYPES = ["ActivityDetail", "ActivityArtwork", "ActivityStyle", "ActivityMetrics", "ActivityBadgeCopy",
              "StepDetailView", "ProfileView", "JobKind", "ScheduledJob", "CronJobsStore", "RevealClock", "UIFont",
              "HarnessModel", "ActivityRowText", "ActivityStepRing", "ActivityTimelineRow", "ActivityRingState", "RequestCard"]
VIEW = re.compile(r"\b(" + "|".join(VIEW_TYPES) + r")\b")


def block_end(lines, start):
    """Last line of the declaration starting at `start`, by its indentation."""
    indent = len(lines[start]) - len(lines[start].lstrip())
    if lines[start].count("{") and lines[start].count("{") == lines[start].count("}"):
        return start
    for i in range(start + 1, len(lines)):
        if lines[i].startswith(" " * indent + "}") and len(lines[i]) - len(lines[i].lstrip()) == indent:
            return i
    return len(lines) - 1


def main():
    source, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
    for name in sys.argv[3:]:
        lines = [l for l in (source / name).read_text().splitlines() if not l.startswith("@testable import Hermes")]
        kept, i = [], 0
        while i < len(lines):
            match = re.match(r"\s+(?:@\w+(?:\(.*\))?\s+)*(?:private |static |fileprivate )*func (\w+)", lines[i])
            if match:
                end = block_end(lines, i)
                if VIEW.search("\n".join(lines[i:end + 1])):
                    while kept and re.match(r"\s*(@|///)", kept[-1]):
                        kept.pop()
                    print(f"SKIPPED (needs the app): {name}: {match.group(1)}")
                else:
                    kept += lines[i:end + 1]
                i = end + 1
                continue
            kept.append(lines[i])
            i += 1
        (out / name).write_text("\n".join(kept) + "\n")


main()
