import 'dart:io';

import 'package:mason_logger/mason_logger.dart';

bool _stdoutHasTerminal() =>
    (IOOverrides.current?.stdout ?? stdout).hasTerminal;

/// emb's logger: mason_logger's, except for what [progress] does when stdout
/// is not a terminal.
///
/// There the stock spinner writes its first frame with no newline
/// (`⠋ Fetching…`) and the result after a carriage return. Piped to a file
/// or a CI log, whatever is written in between (a warning, a child's output,
/// the next record of a program reading the pipe) lands on the same line,
/// behind the frame. So with no terminal a step is reported as whole lines:
///
/// ```text
/// ▶ Fetching engine (release/arm64)
/// ✓ Fetching engine (release/arm64) (4.2s)
/// ```
///
/// On a terminal nothing changes.
class EmbLogger extends Logger {
  /// [hasTerminal] replaces the look at stdout, for tests.
  EmbLogger({super.level, bool Function()? hasTerminal})
    : _hasTerminal = hasTerminal ?? _stdoutHasTerminal;

  final bool Function() _hasTerminal;

  @override
  Progress progress(String message, {ProgressOptions? options}) =>
      _hasTerminal()
      ? super.progress(message, options: options)
      : _LineProgress(this, message);
}

/// A [Progress] of whole lines, through the logger and so at its level.
class _LineProgress implements Progress {
  _LineProgress(this._logger, this._message) : _sw = Stopwatch()..start() {
    _logger.info('▶ $_message');
  }

  final Logger _logger;
  final Stopwatch _sw;
  String _message;
  bool _done = false;

  String get _elapsed {
    final ms = _sw.elapsedMilliseconds;
    return ms < 100 ? '${ms}ms' : '${(ms / 1000).toStringAsFixed(1)}s';
  }

  void _end(String mark, String? update) {
    if (_done) return;
    _done = true;
    _sw.stop();
    _logger.info('$mark ${update ?? _message} ($_elapsed)');
  }

  @override
  void complete([String? update]) => _end('✓', update);

  // On stdout, as the spinner's own failure line is.
  @override
  void fail([String? update]) => _end('✗', update);

  // A caller that updates on every line of a child's output would otherwise
  // repeat itself.
  @override
  void update(String update) {
    if (_done || update == _message) return;
    _message = update;
    _logger.info('  $update');
  }

  // There is no line to take back.
  @override
  void cancel() {
    _done = true;
    _sw.stop();
  }
}
