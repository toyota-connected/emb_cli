import 'package:emb_cli/src/emb_logger.dart';
import 'package:mason_logger/mason_logger.dart';
import 'package:test/test.dart';

class _Lines extends EmbLogger {
  _Lines({super.level}) : super(hasTerminal: () => false);

  final lines = <String>[];

  @override
  void info(String? message, {LogStyle? style}) {
    if (level.index > Level.info.index) return;
    lines.add('$message');
  }
}

void main() {
  group('EmbLogger.progress with no terminal', () {
    test('reports a step as whole lines', () {
      final logger = _Lines();
      logger.progress('Fetching engine').complete();
      expect(logger.lines, hasLength(2));
      expect(logger.lines.first, '▶ Fetching engine');
      expect(
        logger.lines.last,
        matches(r'^✓ Fetching engine \(\d+(ms|\.\ds)\)$'),
      );
    });

    test('complete and fail take a replacement message', () {
      final logger = _Lines();
      logger.progress('Engine release').complete('Engine release (cached)');
      logger.progress('Sync').fail('Sync: no network');
      expect(logger.lines[1], startsWith('✓ Engine release (cached) ('));
      expect(logger.lines[3], startsWith('✗ Sync: no network ('));
    });

    test('an update is a line of its own, once', () {
      final logger = _Lines();
      logger.progress('Installing')
        ..update('Installing 1/3')
        ..update('Installing 1/3')
        ..update('Installing 2/3')
        ..complete('Installed');
      expect(logger.lines, [
        '▶ Installing',
        '  Installing 1/3',
        '  Installing 2/3',
        startsWith('✓ Installed ('),
      ]);
    });

    test('a finished step says nothing more', () {
      final logger = _Lines();
      logger.progress('Step')
        ..complete()
        ..complete()
        ..fail()
        ..update('late');
      expect(logger.lines, hasLength(2));
    });

    test('cancel writes nothing and ends the step', () {
      final logger = _Lines();
      logger.progress('Step')
        ..cancel()
        ..complete();
      expect(logger.lines, ['▶ Step']);
    });

    test('is silent at the quiet level', () {
      final logger = _Lines(level: Level.quiet);
      logger.progress('Step')
        ..update('more')
        ..complete();
      expect(logger.lines, isEmpty);
    });

    test('no line carries a carriage return or an escape', () {
      final logger = _Lines();
      logger.progress('Step')
        ..update('more')
        ..fail();
      for (final l in logger.lines) {
        expect(l, isNot(contains('\r')));
        expect(l, isNot(contains('\x1b')));
      }
    });
  });

  test('on a terminal the stock spinner is used', () {
    final logger = EmbLogger(level: Level.quiet, hasTerminal: () => true);
    final progress = logger.progress('Step');
    addTearDown(progress.cancel);
    expect(progress.runtimeType.toString(), 'Progress');
  });
}
