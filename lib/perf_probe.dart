// Temporary measurement instrumentation for the perf harness.
//
// Gated behind `--dart-define=PERF=true` so normal debug/profile runs are
// unaffected, and removed from the tree before release (see Phase 6 of the
// kernel-grade optimization plan).
//
// Log format matches the v1 audit so `tools/perf.sh` can slice logcat the
// same way: `I flutter : PERF,<event>[,<args>]`.

import 'package:flutter/foundation.dart';

const bool perfEnabled = bool.fromEnvironment('PERF');

void perf(String event, [Object? args]) {
  if (!perfEnabled) return;
  if (args == null) {
    debugPrint('PERF,$event');
  } else {
    debugPrint('PERF,$event,$args');
  }
}
