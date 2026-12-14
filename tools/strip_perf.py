#!/usr/bin/env python3
"""Strip the temporary PERF instrumentation from the shipped tree (Phase 6).

Removes lib/perf_probe.dart and every PERF/PERF_K call site so the release tree
and APK carry no measurement code. The harness (tools/perf.sh) stays as tooling;
re-measuring means re-applying the probe from this branch's history.
"""
import re
import sys
from pathlib import Path

root = Path(__file__).resolve().parent.parent

changed = []

# 1) Dart: drop the probe file, its import, and every perf(...) call.
probe = root / "lib/perf_probe.dart"
if probe.exists():
    probe.unlink()
    changed.append(str(probe.relative_to(root)))

for dart in (root / "lib").rglob("*.dart"):
    src = dart.read_text()
    orig = src
    src = re.sub(r"^import 'perf_probe\.dart';\n", "", src, flags=re.M)
    # perf('x') and perf('x', args) as whole statements.
    src = re.sub(r"^\s*perf\('[^']*'(?:,[^\n]*)?\);\n", "", src, flags=re.M)
    if src != orig:
        dart.write_text(src)
        changed.append(str(dart.relative_to(root)))

# 2) Kotlin: drop the PERF const, perfK helper and every perfK(...) call.
kt_dir = root / "android/app/src/main/kotlin"
for kt in kt_dir.rglob("*.kt"):
    src = kt.read_text()
    orig = src
    src = re.sub(
        r"\n        // Temporary perf instrumentation; stripped before release \(Phase 6\)\.\n"
        r"        private const val PERF = true\n"
        r"        fun perfK\(tag: String\) \{\n"
        r"            if \(PERF\) android\.util\.Log\.d\(\"PERF_K\", tag\)\n"
        r"        \}\n",
        "\n",
        src,
    )
    src = re.sub(r"^\s*perfK\(\"[^\"]*\"\)\n", "", src, flags=re.M)
    if src != orig:
        kt.write_text(src)
        changed.append(str(kt.relative_to(root)))

print("stripped:")
for c in changed:
    print("  " + c)

# 3) Gate: nothing may remain under lib/ or android/.
leftovers = []
for base in (root / "lib", root / "android"):
    for f in base.rglob("*"):
        if f.suffix in (".dart", ".kt", ".java") and f.is_file():
            text = f.read_text(errors="ignore")
            for pat in ("PERF,", "PERF_K", "perfK(", "perf(", "perf_probe"):
                if pat in text:
                    leftovers.append(f"{f.relative_to(root)}: {pat}")
if leftovers:
    print("LEFTOVERS:", file=sys.stderr)
    for l in leftovers:
        print("  " + l, file=sys.stderr)
    sys.exit(1)
print("no PERF instrumentation remains in lib/ or android/")
