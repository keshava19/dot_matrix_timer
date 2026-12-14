// Measures per-class allocation counts through the Dart VM service.
//
// Phase 4 claims a paint pass allocates no Paint/MaskFilter. This confirms it
// from the runtime's own allocator instead of by inspection.
//
// Usage:
//   dart run tools/alloc_probe.dart <vm-service-http-uri> <window-seconds>
//
// The URI is the "Dart VM Service ... is available at:" line printed by
// `flutter run --profile`. The probe snapshots the allocation profile, waits
// for a steady-state window, then reports allocations attributed to Paint and
// MaskFilter (and the totals, for context).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

const _watchClasses = <String>{};

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('usage: alloc_probe.dart <vm-service-uri> <window-seconds>');
    exit(64);
  }
  final httpUri = Uri.parse(args[0]);
  final window = int.parse(args[1]);

  final wsUri = httpUri.replace(
    scheme: 'ws',
    path: '${httpUri.path}ws',
  );
  final socket = await WebSocket.connect(wsUri.toString());
  var nextId = 0;
  final pending = <int, Completer<Map<String, dynamic>>>{};
  socket.listen((raw) {
    final msg = jsonDecode(raw as String) as Map<String, dynamic>;
    final id = msg['id'];
    if (id is int) {
      pending.remove(id)?.complete(msg);
    }
  });

  Future<Map<String, dynamic>> rpc(String method,
      [Map<String, dynamic> params = const {}]) {
    final id = ++nextId;
    final completer = Completer<Map<String, dynamic>>();
    pending[id] = completer;
    socket.add(jsonEncode({
      'jsonrpc': '2.0',
      'id': id,
      'method': method,
      'params': params,
    }));
    return completer.future;
  }

  final vm = await rpc('getVM');
  final isolates = (vm['result']['isolates'] as List).cast<Map>();
  final isolateId = isolates.first['id'] as String;

  /// Returns {className: allocatedSinceLastGC}.
  Future<Map<String, int>> snapshot({required bool gc}) async {
    final res = await rpc('getAllocationProfile', {
      'isolateId': isolateId,
      // The service accepts `gc` only when true; sending false is rejected.
      if (gc) 'gc': true,
    });
    if (res['error'] != null) {
      stderr.writeln('getAllocationProfile failed: ${jsonEncode(res['error'])}');
      stderr.writeln('isolateId=$isolateId');
      throw StateError('rpc error');
    }
    final result = res['result'] as Map<String, dynamic>?;
    if (result == null) {
      stderr.writeln('no result: ${jsonEncode(res)}');
      throw StateError('no result');
    }
    final members = (result['members'] as List).cast<Map>();
    final out = <String, int>{};
    var paint = 0, mask = 0, all = 0;
    for (final m in members) {
      final cls = m['class'] as Map;
      final name = cls['name'] as String? ?? '<anon>';
      // Prefer the explicit since-last-GC field; fall back to accumulated.
      final allocated =
          (m['allocatedSinceLastGC'] as num?)?.toInt() ??
              (m['instancesAccumulated'] as num?)?.toInt() ??
              0;
      all += allocated;
      if (name.contains('Paint') || name.contains('Mask')) {
        out[name] = (out[name] ?? 0) + allocated;
        if (name.contains('Paint')) paint += allocated;
        if (name.contains('Mask')) mask += allocated;
      }
    }
    out['__all__'] = all;
    out['__members__'] = members.length;
    out['__paint_total__'] = paint;
    out['__mask_total__'] = mask;
    return out;
  }

  // Reset the counters with a GC, then measure a steady-state window.
  await snapshot(gc: true);
  await Future<void>.delayed(Duration(seconds: window));
  final after = await snapshot(gc: false);

  stdout.writeln('window=${window}s');
  final nonEmpty = after.entries
      .where((e) => !e.key.startsWith('__') && e.value > 0)
      .toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  for (final entry in nonEmpty.take(12)) {
    stdout.writeln('class.${entry.key}=${entry.value}');
  }
  stdout.writeln('classes.with.allocations=${nonEmpty.length}');
  stdout.writeln('paint.allocations=${after['__paint_total__']}');
  stdout.writeln('maskfilter.allocations=${after['__mask_total__']}');
  stdout.writeln('all.allocations=${after['__all__']}');
  stdout.writeln('classes.reported=${after['__members__']}');

  await socket.close();
  exit(0);
}
