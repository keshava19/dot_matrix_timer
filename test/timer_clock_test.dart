import 'package:flutter_test/flutter_test.dart';

import 'package:dot_matrix_timer/timer_clock.dart';

void main() {
  group('TimerClock', () {
    test('anchors to the native clock and advances monotonically', () {
      var native = 5000;
      var since = 0;
      final clock = TimerClock(
        nativeElapsedMs: () => native,
        elapsedSinceAnchorMs: () => since,
      );

      clock.anchor();
      expect(clock.monotonicMs, 5000);

      since = 250;
      expect(clock.monotonicMs, 5250);

      // A second anchor re-reads the platform clock (resume/restore).
      native = 120000;
      since = 0;
      clock.anchor();
      expect(clock.monotonicMs, 120000);

      since = 1000;
      expect(clock.monotonicMs, 121000);
    });

    test('monotonic time is unaffected by wall-clock jumps', () {
      var since = 0;
      var wall = DateTime(2026, 1, 1, 12);
      final clock = TimerClock(
        nativeElapsedMs: () => 0,
        wallClock: () => wall,
        elapsedSinceAnchorMs: () => since,
      );
      clock.anchor();

      since = 30000;
      expect(clock.monotonicMs, 30000);

      // Wall clock jumps forward ten minutes; monotonic does not move.
      wall = wall.add(const Duration(minutes: 10));
      expect(clock.monotonicMs, 30000);
      expect(clock.wallNow, wall);
    });

    test('reads zero before the first anchor', () {
      final clock = TimerClock(elapsedSinceAnchorMs: () => 1234);
      expect(clock.monotonicMs, 0);
    });
  });
}
