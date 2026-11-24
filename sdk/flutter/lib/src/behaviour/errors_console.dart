// Error and log capture.
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../privacy/redact.dart';
import 'navigation.dart' show AppEventSink;

/// Spec §2: `level` values.
const consoleLevels = {'debug', 'info', 'log', 'warn', 'error'};

class ErrorConsoleRecorder {
  ErrorConsoleRecorder(this._sink);

  final AppEventSink _sink;
  bool _errorsInstalled = false;
  bool _debugPrintInstalled = false;
  bool _inErrorReport = false;
  final List<String> _fromDebugPrint = [];

  /// Applied to every message and argument (always-masked rules).
  Redactor redactor = Redactor();

  /// Automatic capture (`print`, `debugPrint`) on; explicit calls are
  /// always recorded.
  bool captureAuto = true;

  /// A `console` event (Recording API v1.2 §2). [data] becomes `args`.
  void log(
    String message, {
    String level = 'log',
    Object? data,
    StackTrace? stack,
    String? logger,
    String? source,
    bool auto = false,
  }) {
    if (auto && !captureAuto) return;
    final lvl = level == 'trace'
        ? 'debug'
        : (consoleLevels.contains(level) ? level : 'log');
    var text = redactor.cards(message);
    if (text.length > 4000) text = '${text.substring(0, 4000)}…';
    _sink('console', {
      'level': lvl,
      'message': text,
      if (data != null) 'args': redactor.json(serializeArgs([data])),
      'source': ?source,
      'logger': ?logger,
      if (stack != null) 'stack': redactor.cards(_cap(stack.toString())),
    });
  }

  /// `ReplayIQ.log`: an explicit line, with the caller as `source`.
  void explicit(
    String message, {
    String level = 'log',
    Object? data,
    String? logger,
  }) {
    final frame = firstAppFrame(StackTrace.current);
    log(
      message,
      level: level,
      data: data,
      logger: logger,
      source: frame == null
          ? null
          : '${frame.file}${frame.line == null ? '' : ':${frame.line}'}',
    );
  }

  /// `ReplayIQ.logError`: level `error` with the error's stack.
  void logError(Object error, {StackTrace? stack, Object? data}) {
    final st =
        stack ?? (error is Error ? error.stackTrace : null) ?? StackTrace.current;
    final frame = firstAppFrame(st);
    log(
      '$error',
      level: 'error',
      data: data,
      stack: st,
      source: frame == null
          ? null
          : '${frame.file}${frame.line == null ? '' : ':${frame.line}'}',
    );
  }

  static String _cap(String s) => s.length > 8000 ? s.substring(0, 8000) : s;

  /// An error for the Console tab and the AI analysis.
  void recordError(Object error, StackTrace? stack, {String? context}) {
    final frame = firstAppFrame(stack);
    _sink('js_error', {
      'message': redactor.cards(context == null ? '$error' : '$context: $error'),
      if (stack != null) 'stack': _cap(stack.toString()),
      if (frame != null) 'filename': frame.file,
      if (frame?.line != null) 'lineno': frame!.line,
      if (frame?.column != null) 'colno': frame!.column,
    });
  }

  /// Records Flutter framework errors and uncaught async errors, then hands
  /// them to whatever handlers were installed before.
  void installErrorHandlers() {
    if (_errorsInstalled) return;
    _errorsInstalled = true;
    final previousFlutter = FlutterError.onError;
    FlutterError.onError = (details) {
      _guard(
        () => recordError(
          details.exception,
          details.stack,
          context: details.library,
        ),
      );
      (previousFlutter ?? FlutterError.presentError)(details);
    };
    final previousPlatform = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      _guard(() => recordError(error, stack, context: 'Uncaught'));
      return previousPlatform?.call(error, stack) ?? false;
    };
  }

  /// Records `debugPrint` output. (`print` needs [runZoned].)
  void installDebugPrint() {
    if (_debugPrintInstalled) return;
    _debugPrintInstalled = true;
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) {
        _guard(() {
          for (final line in message.split('\n')) {
            _line(line, 'debug');
            // debugPrint ends in print; don't record that line twice.
            _fromDebugPrint.add(line);
            if (_fromDebugPrint.length > 500) _fromDebugPrint.removeAt(0);
          }
        });
      }
      previous(message, wrapWidth: wrapWidth);
    };
  }

  /// Runs [body] with `print` output recorded as console logs.
  R runZoned<R>(R Function() body) {
    return Zone.current
        .fork(
          specification: ZoneSpecification(
            print: (self, parent, zone, line) {
              _guard(() {
                if (!_fromDebugPrint.remove(line)) _line(line, 'log');
              });
              parent.print(zone, line);
            },
          ),
        )
        .run(body);
  }

  void _line(String line, String level) {
    if (keepLine(line)) log(line, level: level, auto: true);
  }

  /// Skips the multi-line report Flutter prints for each error
  /// ("══╡ EXCEPTION CAUGHT BY ... ╞══" up to a closing "════" rule): the
  /// error handlers already record that error, with its stack, as one event.
  @visibleForTesting
  bool keepLine(String line) {
    if (line.startsWith('══╡')) {
      _inErrorReport = true;
      return false;
    }
    if (_inErrorReport) {
      if (RegExp(r'^═+$').hasMatch(line.trim())) _inErrorReport = false;
      return false;
    }
    return !line.startsWith('[replayiq]');
  }

  void _guard(void Function() fn) {
    try {
      fn();
    } catch (_) {
      // Never let recording break the app's own error handling.
    }
  }
}

class StackFrameRef {
  StackFrameRef(this.file, this.line, this.column);
  final String file;
  final int? line;
  final int? column;
}

final _frameRe = RegExp(r'\((\S+?):(\d+)(?::(\d+))?\)');

/// The first frame of a Dart stack trace in app code (not dart: or Flutter):
/// `#0  main.<fn> (package:app/main.dart:42:7)`.
StackFrameRef? firstAppFrame(StackTrace? stack) {
  if (stack == null) return null;
  for (final line in stack.toString().split('\n')) {
    final m = _frameRe.firstMatch(line);
    if (m == null) continue;
    final file = m.group(1)!;
    if (file.startsWith('dart:') ||
        file.startsWith('package:flutter/') ||
        file.startsWith('package:replayiq_flutter/')) {
      continue;
    }
    return StackFrameRef(
      file,
      int.tryParse(m.group(2)!),
      int.tryParse(m.group(3) ?? ''),
    );
  }
  return null;
}
