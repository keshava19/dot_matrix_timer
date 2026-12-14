import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:dot_matrix_timer/main.dart';
import 'package:dot_matrix_timer/timer_clock.dart';
import 'package:dot_matrix_timer/timer_screen.dart';

/// Deterministic clock + mocked platform channel so timing can be driven
/// without real elapsed time.
class _Harness {
  int native = 1000;
  int since = 0;
  DateTime wall = DateTime(2026, 1, 1, 12);

  /// Response for `timerRestore`; null means "no active timer".
  Map<String, dynamic>? restore;

  int clockSyncs = 0;
  int restores = 0;
  int clears = 0;

  Map<String, dynamic> _state({required int remaining, required int total}) => {
        'remainingMs': remaining,
        'durationMs': total * 60 * 1000,
        'total': total,
        'generation': 1,
        'endWallMs': wall.millisecondsSinceEpoch + remaining,
        'nowElapsedMs': native,
      };

  TimerClock clock() => TimerClock(
        nativeElapsedMs: () => native,
        wallClock: () => wall,
        elapsedSinceAnchorMs: () => since,
      );

  Future<Object?> handler(MethodCall call) async {
    switch (call.method) {
      case 'clockSync':
        clockSyncs++;
        return native;
      case 'timerRestore':
        restores++;
        return restore;
      case 'timerStart':
        final args = call.arguments as Map;
        final duration = (args['durationMs'] as num).toInt();
        final remaining = (args['remainingMs'] as num?)?.toInt() ?? duration;
        return _state(remaining: remaining, total: (args['total'] as num).toInt());
      case 'timerClear':
        clears++;
        return null;
      default:
        return null;
    }
  }

  void install() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dot_matrix_timer/screen'),
      handler,
    );
    TimerScreen.debugClockFactory = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Harness h;

  setUp(() {
    h = _Harness();
    h.install();
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('dot_matrix_timer/screen'),
      null,
    );
    TimerScreen.debugClockFactory = null;
  });

  /// Pumps `ms` of monotonic time, keeping the injected clock in step with the
  /// widget tester's fake-async clock.
  Future<void> advance(WidgetTester tester, int ms) async {
    h.since += ms;
    await tester.pump(Duration(milliseconds: ms));
    await tester.pump();
  }

  Future<void> boot(WidgetTester tester) async {
    TimerScreen.debugClockFactory = h.clock;
    await tester.pumpWidget(const DotMatrixTimerApp());
    await tester.pump();
    await tester.pump();
  }

  testWidgets('countdown follows the monotonic deadline, not wall time',
      (tester) async {
    h.native = 1000;
    h.restore = {
      'remainingMs': 60000,
      'durationMs': 60000,
      'total': 1,
      'generation': 1,
      'endWallMs': h.wall.millisecondsSinceEpoch + 60000,
      'nowElapsedMs': 1000,
    };

    await boot(tester);
    expect(find.text('01:00'), findsOneWidget);

    await advance(tester, 1000);
    expect(find.text('00:59'), findsOneWidget);

    // A +10 minute wall-clock jump must not move the countdown.
    h.wall = h.wall.add(const Duration(minutes: 10));
    await advance(tester, 1000);
    expect(find.text('00:58'), findsOneWidget);

    // Nor must a -10 minute jump.
    h.wall = h.wall.subtract(const Duration(minutes: 20));
    await advance(tester, 1000);
    expect(find.text('00:57'), findsOneWidget);
  });

  testWidgets('expired same-boot restore lands in idle (D11)', (tester) async {
    h.restore = null;
    await boot(tester);

    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('Tap a dot to set minutes'), findsOneWidget);
  });

  testWidgets('deadline one-shot enters the done state on schedule',
      (tester) async {
    h.native = 1000;
    h.restore = {
      'remainingMs': 3000,
      'durationMs': 60000,
      'total': 1,
      'generation': 1,
      'endWallMs': h.wall.millisecondsSinceEpoch + 3000,
      'nowElapsedMs': 1000,
    };

    await boot(tester);
    expect(find.text('00:03'), findsOneWidget);

    await advance(tester, 3000);
    expect(find.text('Tap to dismiss'), findsOneWidget);
  });

  testWidgets('running ticks update the readout without rebuilding the tree',
      (tester) async {
    h.native = 1000;
    h.restore = {
      'remainingMs': 60000,
      'durationMs': 60000,
      'total': 1,
      'generation': 1,
      'endWallMs': h.wall.millisecondsSinceEpoch + 60000,
      'nowElapsedMs': 1000,
    };

    await boot(tester);
    final gridFinder = find.byWidgetPredicate(
      (w) => w is CustomPaint && '${w.painter.runtimeType}' == '_GridPainter',
    );
    final scaffoldBefore = tester.widget<Scaffold>(find.byType(Scaffold));
    final painterBefore = tester.widget<CustomPaint>(gridFinder).painter;

    await advance(tester, 1000);
    await advance(tester, 1000);

    expect(find.text('00:58'), findsOneWidget);

    // The surrounding tree and the painter instance are stable across ticks:
    // only the readout leaf rebuilds, and the grid repaints via its listenable.
    final scaffoldAfter = tester.widget<Scaffold>(find.byType(Scaffold));
    final painterAfter = tester.widget<CustomPaint>(gridFinder).painter;
    expect(identical(scaffoldBefore, scaffoldAfter), isTrue,
        reason: 'the Scaffold must not be rebuilt by a timer tick');
    expect(identical(painterBefore, painterAfter), isTrue,
        reason: 'the painter is stable; repaint comes from the listenable');
  });

  testWidgets('resume reconciles an overdue timer against native elapsed time',
      (tester) async {
    h.native = 1000;
    h.restore = {
      'remainingMs': 60000,
      'durationMs': 60000,
      'total': 1,
      'generation': 1,
      'endWallMs': h.wall.millisecondsSinceEpoch + 60000,
      'nowElapsedMs': 1000,
    };

    await boot(tester);
    expect(find.text('01:00'), findsOneWidget);

    // Background the app, then let 61 s of monotonic (suspend-inclusive) time
    // pass. The native record is gone because the timer expired.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    h.native = 62000;
    h.since = 0;
    h.restore = null;

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    await tester.pump();

    expect(find.text('Tap to dismiss'), findsOneWidget);
  });
}
