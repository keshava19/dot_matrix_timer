import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart'
    show ValueListenable, kDebugMode, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'burn_in_policy.dart';
import 'perf_probe.dart';
import 'timer_clock.dart';

const int cols = 6;
const int rows = 10;
const Color neon = Color(0xFF39FF14);
const Duration holdToEnd = Duration(milliseconds: 700);
const Duration endFlash = Duration(seconds: 8);
const Duration doneTimeout = Duration(seconds: 60);
const Duration lateEnd = Duration(milliseconds: 1500);
const Duration autoResetGrace = Duration(milliseconds: 1500);

enum _NativeRestore { unsupported, idle, active }

class TimerScreen extends StatefulWidget {
  const TimerScreen({super.key, this.initialEndMs, this.initialTotal});

  final int? initialEndMs;
  final int? initialTotal;

  /// Test seam: replaces the clock source. Reset to null after each test.
  @visibleForTesting
  static TimerClock Function()? debugClockFactory;

  @override
  State<TimerScreen> createState() => _TimerScreenState();
}

class _TimerScreenState extends State<TimerScreen> with WidgetsBindingObserver {
  static const MethodChannel _screenChannel = MethodChannel(
    'dot_matrix_timer/screen',
  );

  final GlobalKey _gridKey = GlobalKey();

  static const bool _burnInDemo =
      kDebugMode && bool.fromEnvironment('BURN_IN_DEMO');

  Timer? _uiTimer;
  Timer? _doneDimTimer;
  Timer? _doneSleepTimer;
  Timer? _deadlineTimer;
  Duration? _uiTimerPeriod;
  double? _lastBrightnessRequest;
  bool _hasBrightnessRequest = false;

  BurnInConfig get _burnConfig =>
      _burnInDemo ? BurnInConfig.demo() : BurnInConfig.normal;

  // ---- clocks ---------------------------------------------------------------
  // `_clock` is the single monotonic source for every interval decision.
  // `_nativeElapsedMs` is the last value read from the platform and is only
  // re-read when the clock is (re)anchored: start, resume, restore.
  int _nativeElapsedMs = 0;
  bool _hasNativeClock = false;

  late final TimerClock _clock = (TimerScreen.debugClockFactory ??
      () => TimerClock(nativeElapsedMs: () => _nativeElapsedMs))();

  /// Android only: absolute deadline on the platform's elapsed-realtime clock.
  /// When set it is authoritative and is never decremented.
  int? _deadlineElapsedMs;

  // Timer model
  int total = 0; // minutes chosen (active dots)
  int preview = 0;
  DateTime? end; // wall-clock estimate, for display/persist/fallback only
  int? _endingSinceMs;
  int? _holdSinceMs;
  int? _lastPointerDownMs;
  bool calm = false;

  bool get isEnding => _endingSinceMs != null;
  bool get isRunning => end != null && !isEnding;
  int get monotonicMs => _clock.monotonicMs;

  // ---- scoped view state ----------------------------------------------------
  // Rebuilds are confined to the leaves that consume these; the surrounding
  // Scaffold/Column is built once.
  final ValueNotifier<_Readout> _readout = ValueNotifier(
    const _Readout(
      minutes: '00',
      seconds: '00',
      opacity: 1.0,
      preview: 0,
      previewActive: false,
    ),
  );
  final ValueNotifier<GridSnapshot> _grid =
      ValueNotifier(GridSnapshot.initial);
  final ValueNotifier<_Hint> _hint =
      ValueNotifier(const _Hint('Tap a dot to set minutes', 0.55));
  final ValueNotifier<Offset> _shift = ValueNotifier(Offset.zero);
  late final _GridPainter _gridPainter = _GridPainter(_grid);

  static const String _prefActiveKey = 'timer_active';
  static const String _prefEndMsKey = 'timer_end_ms';
  static const String _prefTotalKey = 'timer_total';

  int get remainingMs {
    final d = _deadlineElapsedMs;
    if (d != null) return math.max(0, d - _clock.monotonicMs);
    final e = end;
    if (e == null) return 0;
    return math.max(0, e.difference(_clock.wallNow).inMilliseconds);
  }

  bool get _isDue {
    if (end == null || isEnding) return false;
    final d = _deadlineElapsedMs;
    if (d != null) return _clock.monotonicMs >= d;
    return !_clock.wallNow.isBefore(end!);
  }

  Duration get _overdue {
    final d = _deadlineElapsedMs;
    if (d != null) {
      return Duration(milliseconds: math.max(0, _clock.monotonicMs - d));
    }
    final e = end;
    if (e == null) return Duration.zero;
    return Duration(
      milliseconds: math.max(0, _clock.wallNow.difference(e).inMilliseconds),
    );
  }

  Duration get _timeSinceTouch {
    final t = _lastPointerDownMs;
    if (t == null) return Duration.zero;
    return Duration(milliseconds: math.max(0, _clock.monotonicMs - t));
  }

  Duration get _doneElapsed {
    final s = _endingSinceMs;
    if (s == null) return Duration.zero;
    return Duration(milliseconds: math.max(0, _clock.monotonicMs - s));
  }

  bool _notificationsAllowed = false;
  bool _swallow = false;
  DateTime? _lockedUntil;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _screenChannel.setMethodCallHandler((call) async {
      if (call.method == 'notificationPermissionResult') {
        final granted = call.arguments == true;
        _notificationsAllowed = granted;
      } else if (call.method == 'timerCompleted') {
        // Pushed by EndNotificationReceiver when the app is foregrounded, so the
        // in-app completion path stays single-sourced and idempotent.
        if (mounted && end != null && !isEnding) {
          _completeTimer(_overdue);
        }
      }
      return null;
    });
    _requestNotificationPermission();
    unawaited(_setScreenBrightness(null));
    unawaited(_initTimer());
    _startUiTimer();
  }

  /// Restores an active timer, preferring the native elapsed-realtime record on
  /// Android and falling back to the legacy SharedPreferences path elsewhere.
  Future<void> _initTimer() async {
    final nativeRestored = await _tryNativeRestore();
    if (nativeRestored == _NativeRestore.active) {
      _startUiTimer();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _afterTimerActivated();
      });
      return;
    }
    if (nativeRestored == _NativeRestore.idle) {
      // Native clock is authoritative and nothing is running.
      _publish();
      _startUiTimer();
      return;
    }

    // Non-Android (or channel unavailable): legacy behavior.
    _clock.anchor();
    _publish();
    final ie = widget.initialEndMs;
    final it = widget.initialTotal;
    if (ie != null && it != null) {
      final e = DateTime.fromMillisecondsSinceEpoch(ie);
      if (_clock.wallNow.isBefore(e)) {
        end = e;
        total = it;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || end == null) return;
          _afterTimerActivated();
        });
        return;
      }
    }
    await _restorePersisted();
  }

  void _afterTimerActivated() {
    _publish();
    _setKeepScreenOn(true);
    _setLowRefresh(isEnding ? false : true);
    _applyBurnInState();
    _showNotificationForTimer();
    if (_notificationsAllowed && !_hasNativeClock) {
      unawaited(_scheduleEndNotification());
    }
    _armDeadlineTimer();
    _startUiTimer();
  }

  Future<_NativeRestore> _tryNativeRestore() async {
    try {
      final now = await _screenChannel.invokeMethod<int>('clockSync');
      if (now == null) return _NativeRestore.unsupported;
      _hasNativeClock = true;
      _nativeElapsedMs = now;
      _clock.anchor();

      final state = await _screenChannel.invokeMapMethod<String, dynamic>(
        'timerRestore',
      );
      if (state == null) {
        // No native record: adopt a pre-upgrade SharedPreferences timer once,
        // then drop the legacy copy.
        final migrated = await _migrateLegacyTimer();
        if (migrated != null) {
          _applyNativeState(migrated);
          return _NativeRestore.active;
        }
        return _NativeRestore.idle;
      }
      _applyNativeState(state);
      return _NativeRestore.active;
    } catch (_) {
      return _NativeRestore.unsupported;
    }
  }

  void _applyNativeState(Map<String, dynamic> state) {
    final nowElapsed = (state['nowElapsedMs'] as num).toInt();
    final remaining = (state['remainingMs'] as num).toInt();
    final endWallMs = (state['endWallMs'] as num).toInt();
    _nativeElapsedMs = nowElapsed;
    _clock.anchor();
    _deadlineElapsedMs = nowElapsed + remaining;
    end = DateTime.fromMillisecondsSinceEpoch(endWallMs);
    total = (state['total'] as num).toInt();
    _endingSinceMs = null;
    preview = 0;
    _holdSinceMs = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    calm = MediaQuery.of(context).disableAnimations;
  }

  /// Adopts a pre-upgrade SharedPreferences timer as a native record. Runs once;
  /// the legacy keys are removed on success.
  Future<Map<String, dynamic>?> _migrateLegacyTimer() async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool(_prefActiveKey) ?? false)) return null;
    final em = prefs.getInt(_prefEndMsKey);
    final tt = prefs.getInt(_prefTotalKey);
    if (em == null || tt == null || tt <= 0) {
      await _clearPersisted();
      return null;
    }
    final remaining = em - DateTime.now().millisecondsSinceEpoch;
    if (remaining <= 0) {
      await _clearPersisted();
      return null;
    }
    try {
      final state = await _screenChannel.invokeMapMethod<String, dynamic>(
        'timerStart',
        {
          'durationMs': tt * 60 * 1000,
          'remainingMs': remaining,
          'total': tt,
        },
      );
      if (state == null) return null;
      await _clearPersisted();
      return state;
    } catch (_) {
      return null;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    // Release this State from the static channel so it can be collected.
    _screenChannel.setMethodCallHandler(null);
    _uiTimer?.cancel();
    _doneDimTimer?.cancel();
    _doneSleepTimer?.cancel();
    _deadlineTimer?.cancel();
    _readout.dispose();
    _grid.dispose();
    _hint.dispose();
    _shift.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _uiTimer?.cancel();
      _deadlineTimer?.cancel();
      _setScreenBrightness(null);
      if (isRunning && _notificationsAllowed && !_hasNativeClock) {
        _showNotificationForTimer();
        _scheduleEndNotification();
      }
    } else if (state == AppLifecycleState.resumed) {
      // With the native clock the alarm is authoritative and must not be
      // cancelled on resume; timerRestore re-arms it. Legacy RTC alarms are
      // cancelled here as before.
      if (!_hasNativeClock) _cancelEndNotification();
      _cancelNotification();
      unawaited(_onResumed());
    }
  }

  Future<void> _onResumed() async {
    if (end == null) {
      unawaited(_setScreenBrightness(null));
      return;
    }

    if (_hasNativeClock) {
      final prevDeadline = _deadlineElapsedMs;
      try {
        final now = await _screenChannel.invokeMethod<int>('clockSync');
        if (now != null) {
          _nativeElapsedMs = now;
          _clock.anchor();
        }
        final state = await _screenChannel.invokeMapMethod<String, dynamic>(
          'timerRestore',
        );
        if (state != null) {
          if (!mounted) return;
          _applyNativeState(state);
          _publish();
        } else if (prevDeadline != null && !isEnding && mounted) {
          // The record is gone: it either expired while we were away or was
          // cleared. Either way, reconcile against the last known deadline.
          final overdueMs = now == null ? 0 : now - prevDeadline;
          if (overdueMs >= 0) {
            await _onTimerExpiredWhileAway(Duration(milliseconds: overdueMs));
          } else {
            _reset();
            return;
          }
        }
      } catch (_) {
        // Fall through to the wall-clock reconciliation below.
      }
    }

    if (!mounted || end == null) return;
    if (_isDue) {
      await _onTimerExpiredWhileAway(_overdue);
    } else if (isEnding) {
      // Re-evaluate the done phase from its true age.
      _applyBurnInState();
      _setLowRefresh(_tickPeriod() == const Duration(seconds: 1));
    }
    if (!mounted || end == null) return;
    _publish();
    _setKeepScreenOn(true);
    if (!isEnding) _setLowRefresh(true);
    _applyBurnInState();
    if (_notificationsAllowed && isRunning) {
      // Refresh the ongoing notification so its chronometer reflects the
      // freshly derived wall deadline.
      _showNotificationForTimer();
    }
    _armDeadlineTimer();
    _startUiTimer();
  }

  Future<void> _onTimerExpiredWhileAway(Duration overdue) async {
    // Same late-end rule as the foreground path: if we were away for longer
    // than `lateEnd`, the timer ended at its deadline without a live chime.
    _completeTimer(overdue);
  }

  Future<void> _restorePersisted() async {
    final prefs = await SharedPreferences.getInstance();
    if (!(prefs.getBool(_prefActiveKey) ?? false)) {
      await _setScreenBrightness(null);
      return;
    }
    final em = prefs.getInt(_prefEndMsKey);
    final tt = prefs.getInt(_prefTotalKey);
    if (em == null || tt == null) {
      await _clearPersisted();
      await _setScreenBrightness(null);
      return;
    }
    final e = DateTime.fromMillisecondsSinceEpoch(em);
    if (!_clock.wallNow.isBefore(e)) {
      // Possibly finished while away: dismiss to idle.
      await _clearPersisted();
      await _setScreenBrightness(null);
      return;
    }
    if (!mounted) return;
    end = e;
    total = tt;
    _endingSinceMs = null;
    preview = 0;
    _holdSinceMs = null;
    _publish();
    _afterTimerActivated();
  }

  Future<void> _persistStart() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefActiveKey, true);
    await prefs.setInt(_prefEndMsKey, end!.millisecondsSinceEpoch);
    await prefs.setInt(_prefTotalKey, total);
  }

  Future<void> _clearPersisted() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefActiveKey);
    await prefs.remove(_prefEndMsKey);
    await prefs.remove(_prefTotalKey);
  }

  // ---- deadline handling ----------------------------------------------------

  /// One-shot at the exact deadline, independent of the 1 Hz visual sample, so
  /// completion cues are not delayed by up to a second.
  void _armDeadlineTimer() {
    _deadlineTimer?.cancel();
    if (end == null || isEnding) return;
    final d = _deadlineElapsedMs;
    int waitMs;
    if (d != null) {
      waitMs = d - _clock.monotonicMs;
    } else {
      waitMs = end!.difference(_clock.wallNow).inMilliseconds;
    }
    if (waitMs <= 0) {
      _deadlineTimer = Timer(Duration.zero, () {
        if (mounted && _isDue) _completeTimer(_overdue);
      });
      return;
    }
    _deadlineTimer = Timer(Duration(milliseconds: waitMs), () {
      if (mounted && _isDue) _completeTimer(_overdue);
    });
  }

  void _onTick() {
    perf('tick');
    if (end == null && !isEnding && preview == 0) {
      _stopUiTimer();
      return;
    }
    if (isEnding) {
      final doneElapsed = _doneElapsed;
      _applyBurnInState();
      if (doneElapsed > endFlash + doneTimeout) {
        _doneDimTimer?.cancel();
        _doneSleepTimer?.cancel();
        _reset(auto: true);
      } else if (_tickPeriod() != _uiTimerPeriod) {
        // Leave the fast animated window and settle to the 1s watch tick.
        _startUiTimer();
      }
      return;
    }
    if (end == null) {
      _applyBurnInState();
      return;
    }
    if (_isDue) {
      _completeTimer(_overdue);
    } else if (_holdSinceMs != null &&
        _clock.monotonicMs - _holdSinceMs! >= holdToEnd.inMilliseconds) {
      HapticFeedback.heavyImpact();
      _swallow = true;
      _reset();
      return;
    }
    _applyBurnInState();
  }

  /// Single idempotent completion path used by the tick, the deadline one-shot,
  /// and the native alarm hand-off.
  void _completeTimer(Duration overdue) {
    if (isEnding || end == null) return;
    final d = _deadlineElapsedMs;
    if (overdue > lateEnd) {
      _endingSinceMs = d ?? (_clock.monotonicMs - overdue.inMilliseconds);
    } else {
      _endingSinceMs = _clock.monotonicMs;
      HapticFeedback.heavyImpact();
      _playSound('end');
    }
    _deadlineTimer?.cancel();
    _doneDimTimer?.cancel();
    _doneSleepTimer?.cancel();
    _doneDimTimer = Timer(
      _burnConfig.doneGlow,
      () {
        perf('doneTimerFired');
        if (!mounted || !isEnding) return;
        _applyBurnInState();
      },
    );
    _doneSleepTimer = Timer(
      _burnConfig.doneSleep,
      () {
        perf('doneTimerFired');
        if (!mounted || !isEnding) return;
        _setKeepScreenOn(false);
      },
    );
    _setLowRefresh(false);
    // Completion is now owned by the app: drop the native record and its alarm
    // so a redelivered alarm cannot produce a duplicate notification (D5/D11).
    if (_hasNativeClock) {
      _screenChannel.invokeMethod('timerClear').catchError((_) => null);
    }
    if (mounted) _publish();
    _startUiTimer();
  }

  // Interaction helpers
  int _dotAt(Offset global) {
    final box = _gridKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null) return 0;
    final p = box.globalToLocal(global);
    final s = box.size;
    if (p.dx < 0 || p.dy < 0 || p.dx > s.width || p.dy > s.height) return 0;
    final c = (p.dx / (s.width / cols)).floor().clamp(0, cols - 1);
    final r = (p.dy / (s.height / rows)).floor().clamp(0, rows - 1);
    return r * cols + c + 1;
  }

  void _scrub(Offset g) {
    final n = _dotAt(g);
    if (n != preview) {
      if (n > 0) HapticFeedback.selectionClick();
      preview = n;
      _publish();
    }
  }

  void _handlePointerDown(PointerDownEvent e) {
    _swallow = false;
    if (_lockedUntil != null) {
      final lock = _lockedUntil!;
      _lockedUntil = null;
      if (_clock.wallNow.isBefore(lock)) {
        _swallow = true;
        return;
      }
    }
    if (isEnding) {
      _swallow = true;
      _reset();
      return;
    }
    if (end != null) {
      _lastPointerDownMs = _clock.monotonicMs;
      _holdSinceMs = _clock.monotonicMs;
      _applyBurnInState();
      _publish();
    } else {
      _scrub(e.position);
    }
  }

  void _handlePointerMove(PointerMoveEvent e) {
    if (_swallow || end != null) return;
    _scrub(e.position);
  }

  void _handlePointerUp(PointerEvent e) {
    if (_swallow) {
      _swallow = false;
      return;
    }
    if (end != null) {
      _holdSinceMs = null;
      _applyBurnInState();
      _publish();
    } else if (preview > 0 && e is PointerUpEvent) {
      _beginTimer(preview);
    } else {
      preview = 0;
      _publish();
    }
  }

  void _handlePointerCancel(PointerCancelEvent e) {
    if (end != null) {
      _holdSinceMs = null;
      _applyBurnInState();
      _publish();
    } else {
      preview = 0;
      _publish();
    }
  }

  Future<void> _beginTimer(int minutes) async {
    final duration = Duration(minutes: minutes);
    total = minutes;
    end = _clock.wallNow.add(duration);
    preview = 0;
    _endingSinceMs = null;
    _holdSinceMs = null;
    _publish();

    if (_hasNativeClock) {
      try {
        final state = await _screenChannel.invokeMapMethod<String, dynamic>(
          'timerStart',
          {'durationMs': duration.inMilliseconds, 'total': minutes},
        );
        if (state != null) {
          final nowElapsed = (state['nowElapsedMs'] as num).toInt();
          final remaining = (state['remainingMs'] as num).toInt();
          _nativeElapsedMs = nowElapsed;
          _clock.anchor();
          _deadlineElapsedMs = nowElapsed + remaining;
          end = DateTime.fromMillisecondsSinceEpoch(
            (state['endWallMs'] as num).toInt(),
          );
        }
      } catch (_) {
        // Keep the optimistic wall-clock estimate; the timer still runs.
      }
    } else {
      _clock.anchor();
      await _persistStart();
    }

    _setKeepScreenOn(true);
    _setLowRefresh(true);
    unawaited(_setScreenBrightness(null));
    _applyBurnInState();
    _showNotificationForTimer();
    if (_notificationsAllowed && !_hasNativeClock) {
      unawaited(_scheduleEndNotification());
    }
    _armDeadlineTimer();
    _startUiTimer();
    _playSound('start');
    HapticFeedback.mediumImpact();
  }

  void _reset({bool auto = false}) {
    final wasEnding = isEnding;
    if (auto) {
      _lockedUntil = _clock.wallNow.add(autoResetGrace);
      _swallow = false;
    }
    total = 0;
    preview = 0;
    end = null;
    _endingSinceMs = null;
    _holdSinceMs = null;
    _deadlineElapsedMs = null;
    _publish();
    // No dangling done-phase timers after a manual dismiss.
    _doneDimTimer?.cancel();
    _doneDimTimer = null;
    _doneSleepTimer?.cancel();
    _doneSleepTimer = null;
    _deadlineTimer?.cancel();
    _deadlineTimer = null;
    if (_hasNativeClock) {
      _screenChannel.invokeMethod('timerClear').catchError((_) => null);
    } else {
      _clearPersisted();
    }
    _cancelNotification();
    _cancelEndNotification();
    _setKeepScreenOn(false);
    _setLowRefresh(false);
    _setScreenBrightness(null);
    _stopUiTimer();
    _lastPointerDownMs = null;
    if (wasEnding) _stopSound();
  }

  BurnInLifecycle _burnLifecycle() {
    if (isEnding) return BurnInLifecycle.done;
    if (end != null) return BurnInLifecycle.running;
    if (preview > 0) return BurnInLifecycle.set;
    return BurnInLifecycle.idle;
  }

  DateTime? get _startTime {
    if (end == null || total <= 0) return null;
    final seconds = _burnInDemo ? total * 2 : total * 60;
    return end!.subtract(Duration(seconds: seconds));
  }

  /// Time since the timer started, from the monotonic clock when available.
  Duration get _runningElapsed {
    if (!isRunning) return Duration.zero;
    final d = _deadlineElapsedMs;
    if (d != null) {
      final durationMs = (_burnInDemo ? total * 2 : total * 60) * 1000;
      final startMs = d - durationMs;
      return Duration(milliseconds: math.max(0, _clock.monotonicMs - startMs));
    }
    final s = _startTime;
    if (s == null) return Duration.zero;
    return _clock.wallNow.difference(s);
  }

  // Glow/fade window plus a couple of extra fast ticks to land the final frame.
  Duration get _doneAnimationWindow =>
      _burnConfig.doneGlow + const Duration(milliseconds: 200);

  Duration _tickPeriod() {
    if (!isEnding) return const Duration(seconds: 1);
    // The done phase only animates through the glow/fade window. After that
    // the tick exists only to watch the auto-reset deadline
    // (endFlash + doneTimeout) at 1 Hz granularity.
    return _doneElapsed <= _doneAnimationWindow
        ? const Duration(milliseconds: 100)
        : const Duration(seconds: 1);
  }

  void _startUiTimer() {
    _uiTimer?.cancel();
    final period = _tickPeriod();
    _uiTimerPeriod = period;
    _uiTimer = Timer.periodic(period, (_) {
      if (!mounted) return;
      _onTick();
      // Skip rebuilds while the done visual is static (post-glow).
      final doneAnimating = isEnding && _doneElapsed <= _doneAnimationWindow;
      if (isRunning || preview > 0 || doneAnimating) _publish();
    });
  }

  void _stopUiTimer() {
    _uiTimer?.cancel();
    _uiTimer = null;
    _uiTimerPeriod = null;
  }

  /// Publishes the current visual state to the scoped notifiers. Called once
  /// per tick and immediately on every transition.
  void _publish() {
    final burn = _burnVisual();
    final rem = remainingMs;
    final secs = (rem / 1000).ceil();
    final idle = end == null && preview == 0;
    _readout.value = _Readout(
      minutes: (secs ~/ 60).toString().padLeft(2, '0'),
      seconds: (secs % 60).toString().padLeft(2, '0'),
      opacity: idle ? 0.25 : burn.readoutOpacity,
      preview: preview,
      previewActive: end == null && preview > 0,
    );
    _grid.value = GridSnapshot(
      isEnding: isEnding,
      isRunning: isRunning,
      hasEnd: end != null,
      total: total,
      preview: preview,
      remainingMs: rem,
      burn: burn,
      monotonicMs: _clock.monotonicMs,
      calm: calm,
    );
    _hint.value = _Hint(_hintText(), burn.hintOpacity);
    _shift.value = BurnInPolicy.shiftFor(burn.shiftIndex);
  }

  String _hintText() {
    if (isEnding) return 'Tap to dismiss';
    if (_holdSinceMs != null) return 'Holding to end…';
    if (end != null) return 'Hold to end';
    return 'Tap a dot to set minutes';
  }

  Future<void> _setScreenBrightness(double? level) async {
    // Dedupe: skip the platform call when the requested level is unchanged.
    // The first request after State creation is always sent so a hot restart
    // re-syncs with whatever the window currently shows.
    if (_hasBrightnessRequest && level == _lastBrightnessRequest) return;
    _lastBrightnessRequest = level;
    _hasBrightnessRequest = true;
    perf('setDimmed');
    try {
      if (level == null) {
        await _screenChannel.invokeMethod('setDimmed', {'on': false});
      } else {
        await _screenChannel.invokeMethod('setDimmed', {'on': true, 'level': level});
      }
    } catch (_) {}
  }

  void _applyBurnInState() {
    if (!mounted) return;
    final burn = _burnVisual();
    // Fire-and-forget: brightness must not block the visual state.
    unawaited(_setScreenBrightness(burn.brightnessOverride));
  }

  BurnInVisual _burnVisual() {
    final lifecycle = _burnLifecycle();
    return BurnInPolicy.calculate(
      state: lifecycle,
      elapsed: lifecycle == BurnInLifecycle.running
          ? _runningElapsed
          : Duration.zero,
      doneElapsed: _doneElapsed,
      timeSinceTouch: _lastPointerDownMs == null ? null : _timeSinceTouch,
      reducedMotion: calm,
      config: _burnConfig,
    );
  }

  // Platform channel helpers
  Future<void> _setKeepScreenOn(bool on) async {
    try {
      await _screenChannel.invokeMethod('setKeepScreenOn', {'on': on});
    } catch (_) {}
  }

  Future<void> _setLowRefresh(bool on) async {
    try {
      await _screenChannel.invokeMethod('setLowRefresh', {'on': on});
    } catch (_) {}
  }

  Future<void> _requestNotificationPermission() async {
    try {
      final granted = await _screenChannel.invokeMethod<bool>(
        'requestNotificationPermission',
      );
      _notificationsAllowed = granted ?? true;
    } catch (_) {
      _notificationsAllowed = false;
    }
  }

  Future<void> _showNotificationForTimer({DateTime? end}) async {
    if (!_notificationsAllowed) return;
    final e = end ?? this.end;
    if (e == null) return;
    try {
      await _screenChannel.invokeMethod('showTimerNotification', {
        'endMs': e.millisecondsSinceEpoch,
      });
    } catch (_) {}
  }

  Future<void> _cancelNotification() async {
    if (!_notificationsAllowed) return;
    try {
      await _screenChannel.invokeMethod('cancelTimerNotification');
    } catch (_) {}
  }

  Future<void> _scheduleEndNotification() async {
    if (!_notificationsAllowed || end == null) return;
    try {
      await _screenChannel.invokeMethod('scheduleEndNotification', {
        'endMs': end!.millisecondsSinceEpoch,
      });
    } catch (_) {}
  }

  Future<void> _cancelEndNotification() async {
    if (!_notificationsAllowed) return;
    try {
      await _screenChannel.invokeMethod('cancelEndNotification');
    } catch (_) {}
  }

  Future<void> _playSound(String sfx) async {
    try {
      await _screenChannel.invokeMethod('playSound', {'sfx': sfx});
    } catch (_) {}
  }

  Future<void> _stopSound() async {
    try {
      await _screenChannel.invokeMethod('stopSound');
    } catch (_) {}
  }

  @override
  @override
  Widget build(BuildContext context) {
    perf('rebuild');
    return Scaffold(
      backgroundColor: Colors.black,
      body: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _handlePointerDown,
        onPointerMove: _handlePointerMove,
        onPointerUp: _handlePointerUp,
        onPointerCancel: _handlePointerCancel,
        child: SafeArea(
          // The burn-in shift moves the whole layout but changes at most once
          // per shift tick, so it gets its own listenable: the subtree is
          // rebuilt per burst (1/min), never per second.
          child: ListenableBuilder(
            listenable: _shift,
            builder: (context, child) => Transform.translate(
              offset: _shift.value,
              child: child,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Column(
                children: [
                  const SizedBox(height: 28),
                  _ReadoutLabel(notifier: _readout),
                  const SizedBox(height: 28),
                  Expanded(
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: cols / rows,
                        child: RepaintBoundary(
                          child: CustomPaint(
                            key: _gridKey,
                            painter: _gridPainter,
                          ),
                        ),
                      ),
                    ),
                  ),
                  _HintLabel(notifier: _hint),
                  const SizedBox(height: 20),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Scoped rebuild of the mm:ss readout only.
class _ReadoutLabel extends StatelessWidget {
  const _ReadoutLabel({required this.notifier});

  final ValueListenable<_Readout> notifier;

  static const TextStyle _base = TextStyle(
    fontSize: 56,
    fontWeight: FontWeight.w300,
    letterSpacing: 4,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<_Readout>(
      valueListenable: notifier,
      builder: (context, r, _) {
        if (r.previewActive) {
          return Text('${r.preview} min', style: _base.copyWith(color: neon));
        }
        final a = r.opacity;
        return Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: r.minutes,
                style: _base.copyWith(color: neon.withValues(alpha: a)),
              ),
              TextSpan(
                text: ':',
                style: _base.copyWith(color: neon.withValues(alpha: a * 0.5)),
              ),
              TextSpan(
                text: r.seconds,
                style: _base.copyWith(color: neon.withValues(alpha: a * 0.6)),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Scoped rebuild of the hint line only.
class _HintLabel extends StatelessWidget {
  const _HintLabel({required this.notifier});

  final ValueListenable<_Hint> notifier;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<_Hint>(
      valueListenable: notifier,
      builder: (context, h, _) => Text(
        h.text,
        style: TextStyle(
          fontSize: 13,
          color: neon.withValues(alpha: h.opacity),
          letterSpacing: 0.5,
        ),
      ),
    );
  }
}

/// Immutable inputs for the dot-grid painter. The painter never reads mutable
/// [State]; it repaints from this snapshot at the tick cadence.
@immutable
class GridSnapshot {
  const GridSnapshot({
    required this.isEnding,
    required this.isRunning,
    required this.hasEnd,
    required this.total,
    required this.preview,
    required this.remainingMs,
    required this.burn,
    required this.monotonicMs,
    required this.calm,
  });

  final bool isEnding;
  final bool isRunning;
  final bool hasEnd;
  final int total;
  final int preview;
  final int remainingMs;
  final BurnInVisual burn;
  final int monotonicMs;
  final bool calm;

  static const GridSnapshot initial = GridSnapshot(
    isEnding: false,
    isRunning: false,
    hasEnd: false,
    total: 0,
    preview: 0,
    remainingMs: 0,
    burn: BurnInVisual(),
    monotonicMs: 0,
    calm: false,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is GridSnapshot &&
          other.isEnding == isEnding &&
          other.isRunning == isRunning &&
          other.hasEnd == hasEnd &&
          other.total == total &&
          other.preview == preview &&
          other.remainingMs == remainingMs &&
          other.burn == burn &&
          other.monotonicMs == monotonicMs &&
          other.calm == calm;

  @override
  int get hashCode => Object.hash(
        isEnding,
        isRunning,
        hasEnd,
        total,
        preview,
        remainingMs,
        burn,
        monotonicMs,
        calm,
      );
}

@immutable
class _Readout {
  const _Readout({
    required this.minutes,
    required this.seconds,
    required this.opacity,
    required this.preview,
    required this.previewActive,
  });

  final String minutes;
  final String seconds;
  final double opacity;
  final int preview;
  final bool previewActive;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _Readout &&
          other.minutes == minutes &&
          other.seconds == seconds &&
          other.opacity == opacity &&
          other.preview == preview &&
          other.previewActive == previewActive;

  @override
  int get hashCode =>
      Object.hash(minutes, seconds, opacity, preview, previewActive);
}

@immutable
class _Hint {
  const _Hint(this.text, this.opacity);

  final String text;
  final double opacity;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _Hint && other.text == text && other.opacity == opacity;

  @override
  int get hashCode => Object.hash(text, opacity);
}

class _GridPainter extends CustomPainter {
  _GridPainter(this.snapshot) : super(repaint: snapshot);

  final ValueListenable<GridSnapshot> snapshot;

  // Preallocated for the painter's lifetime; only colors are mutated per draw.
  // This keeps a paint pass allocation-free (no Paint()/MaskFilter.blur in the
  // per-dot loop or in paint() itself).
  final Paint _off = Paint();
  final Paint _litGlow = Paint();
  final Paint _litCore = Paint();
  final Paint _passedCore = Paint();
  final Paint _passedRing = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 1.5;
  final Paint _headGlow = Paint();
  final Paint _headCore = Paint();
  final Paint _headTrack = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2
    ..strokeCap = StrokeCap.round;
  final Paint _headFill = Paint()
    ..style = PaintingStyle.stroke
    ..strokeWidth = 2
    ..strokeCap = StrokeCap.round;

  // Blur filters depend only on the cell radius; rebuilt only when it changes.
  double _blurRadius = -1;

  void _ensureBlur(double r) {
    if (r == _blurRadius) return;
    _blurRadius = r;
    _litGlow.maskFilter = MaskFilter.blur(BlurStyle.normal, r * 0.45);
    _headGlow.maskFilter = MaskFilter.blur(BlurStyle.normal, r * 0.6);
  }

  @override
  void paint(Canvas c, Size s) {
    perf('paint');
    perf('gridRect', '${s.width},${s.height}');
    final v = snapshot.value;
    final burnIn = v.burn;
    final cell = s.width / cols;
    final r = cell * 0.40;
    _ensureBlur(r);

    _passedCore.color = neon.withValues(alpha: 0.08);
    _passedRing.color = neon.withValues(alpha: 0.30);

    final remMs = v.remainingMs;
    final running = v.isRunning;
    final cur = running ? (remMs / 60000).ceil() - 1 : -1;
    final inMin = remMs % 60000 == 0 ? 60000 : remMs % 60000;
    final minuteFrac = running ? 1 - inMin / 60000 : 0.0;

    final pulse = v.calm || !burnIn.pulse
        ? 1.0
        : 0.5 +
              0.5 *
                  math.sin(
                    2 * math.pi * v.monotonicMs / 1000.0 / 2.0,
                  );

    for (var i = 0; i < cols * rows; i++) {
      final o = Offset((i % cols + 0.5) * cell, (i ~/ cols + 0.5) * cell);
      if (v.isEnding) {
        if (i < v.total) {
          _lit(c, o, r, burnIn.litIntensity.clamp(0.0, 1.0));
        } else {
          _offDot(c, o, r, burnIn.unlitColor);
        }
      } else if (v.hasEnd) {
        if (i < cur) {
          _lit(c, o, r, burnIn.litIntensity.clamp(0.0, 1.0));
        } else if (i == cur) {
          if (burnIn.pulse) {
            _current(c, o, r, pulse, minuteFrac);
          } else {
            _currentStatic(c, o, r, minuteFrac, burnIn.headIntensity);
          }
        } else if (i < v.total) {
          _passed(c, o, r);
        } else {
          _offDot(c, o, r, burnIn.unlitColor);
        }
      } else {
        i < v.preview
            ? _lit(c, o, r, 0.6)
            : _offDot(c, o, r, burnIn.unlitColor);
      }
    }
  }

  void _offDot(Canvas c, Offset o, double r, Color color) {
    _off.color = color;
    c.drawCircle(o, r * 0.55, _off);
  }

  void _lit(Canvas c, Offset o, double r, double a) {
    _litGlow.color = neon.withValues(alpha: 0.45 * a);
    c.drawCircle(o, r * 1.05, _litGlow);
    _litCore.color = neon.withValues(alpha: a);
    c.drawCircle(o, r, _litCore);
  }

  void _passed(Canvas c, Offset o, double r) {
    c.drawCircle(o, r, _passedCore);
    c.drawCircle(o, r - 0.75, _passedRing);
  }

  void _current(Canvas c, Offset o, double r, double p, double frac) {
    _headGlow.color = neon.withValues(alpha: 0.20 + 0.40 * p);
    c.drawCircle(o, r * (1.15 + 0.45 * p), _headGlow);
    _headCore.color = neon.withValues(alpha: 0.75 + 0.25 * p);
    c.drawCircle(o, r, _headCore);
    final ring = Rect.fromCircle(center: o, radius: r * 1.22);
    _headTrack.color = neon.withValues(alpha: 0.12);
    c.drawArc(ring, 0, 2 * math.pi, false, _headTrack);
    _headFill.color = neon;
    c.drawArc(ring, -math.pi / 2, 2 * math.pi * frac, false, _headFill);
  }

  void _currentStatic(Canvas c, Offset o, double r, double frac,
      double intensity) {
    final alpha = intensity.clamp(0.0, 1.0);
    _headCore.color = neon.withValues(alpha: alpha);
    c.drawCircle(o, r, _headCore);
    final ring = Rect.fromCircle(center: o, radius: r * 1.22);
    _headTrack.color = neon.withValues(alpha: 0.12 * alpha);
    c.drawArc(ring, 0, 2 * math.pi, false, _headTrack);
    _headFill.color = neon.withValues(alpha: alpha);
    c.drawArc(ring, -math.pi / 2, 2 * math.pi * frac, false, _headFill);
  }

  /// Repainting is driven by the [snapshot] listenable, and the painter
  /// instance is stable, so a rebuild never needs to diff inputs.
  @override
  bool shouldRepaint(covariant _GridPainter old) => false;
}
