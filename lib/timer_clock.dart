// The private optional fields below cannot use initializing formals because Dart
// does not allow private named parameters.
// ignore_for_file: prefer_initializing_formals

/// Monotonic time source for countdown decisions.
///
/// All interval logic (remaining time, hold-to-end, burn-in ages, done-phase
/// age) runs on [monotonicMs], which is immune to wall-clock changes. On
/// Android it is anchored to the platform's `SystemClock.elapsedRealtime()`
/// (see `clockSync` in MainActivity), so it also keeps advancing through
/// suspend. On other platforms it is simply a [Stopwatch] started when the
/// timer starts, and the persisted wall-clock deadline is the authority across
/// process death, matching the previous behavior.
///
/// Wall time is exposed separately ([wallNow]) and is used only for display,
/// persistence, and legacy/reboot fallback.
class TimerClock {
  TimerClock({
    int Function()? nativeElapsedMs,
    DateTime Function()? wallClock,
    int Function()? elapsedSinceAnchorMs,
  })  : _nativeElapsedMs = nativeElapsedMs,
        _wallClock = wallClock ?? DateTime.now,
        _elapsedSinceAnchorMs = elapsedSinceAnchorMs;

  final int Function()? _nativeElapsedMs;

  final DateTime Function() _wallClock;

  /// Test seam: replaces [Stopwatch.elapsedMilliseconds].
  final int Function()? _elapsedSinceAnchorMs;

  final Stopwatch _stopwatch = Stopwatch();
  int _anchorNative = 0;
  bool _anchored = false;

  int _sinceAnchor() =>
      _elapsedSinceAnchorMs?.call() ?? _stopwatch.elapsedMilliseconds;

  /// Re-read the platform clock and restart the local stopwatch. Called on
  /// start, resume, and restore — never on every tick.
  void anchor() {
    _anchorNative = _nativeElapsedMs?.call() ?? 0;
    _stopwatch
      ..reset()
      ..start();
    _anchored = true;
  }

  /// Current monotonic time in milliseconds. Comparable only to other values
  /// from this clock within the same anchor lifetime.
  int get monotonicMs => _anchored ? _anchorNative + _sinceAnchor() : 0;

  DateTime get wallNow => _wallClock();

  void stop() => _stopwatch.stop();
}
