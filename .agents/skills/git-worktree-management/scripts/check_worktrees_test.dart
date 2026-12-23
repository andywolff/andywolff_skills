#!/usr/bin/env dart
import 'dart:io';

import 'check_worktrees.dart';

void _expect(bool condition, String message) {
  if (!condition) {
    throw AssertionError('FAILED: $message');
  }
}

Future<void> main() async {
  var passed = 0;

  void test(String name, void Function() body) {
    body();
    passed++;
    stdout.writeln('  PASS: $name');
  }

  Future<void> asyncTest(String name, Future<void> Function() body) async {
    await body();
    passed++;
    stdout.writeln('  PASS: $name');
  }

  stdout.writeln('Running check_worktrees unit tests...');

  test('formatBaseAge flags unmerged stale and approaching branches', () {
    final now = DateTime.utc(2026, 12, 23, 12, 0);

    _expect(
      formatBaseAge(null, isMerged: false, now: now) == '-',
      'null date should format as -',
    );
    _expect(
      formatBaseAge(
            now.subtract(const Duration(hours: 6)),
            isMerged: false,
            now: now,
          ) ==
          '<1d',
      'sub-day age should format as <1d',
    );
    _expect(
      formatBaseAge(
            now.subtract(const Duration(days: 3)),
            isMerged: false,
            now: now,
          ) ==
          '3d',
      '3-day unmerged base should have no warning',
    );
    _expect(
      formatBaseAge(
            now.subtract(const Duration(days: 5)),
            isMerged: false,
            now: now,
          ) ==
          '5d [SOON]',
      '5-day unmerged base should warn [SOON]',
    );
    _expect(
      formatBaseAge(
            now.subtract(const Duration(days: 7)),
            isMerged: false,
            now: now,
          ) ==
          '7d [STALE]',
      '7-day unmerged base should warn [STALE]',
    );
    _expect(
      formatBaseAge(
            now.subtract(const Duration(days: 12)),
            isMerged: true,
            now: now,
          ) ==
          '12d',
      'merged branch should not show [STALE]',
    );
  });

  await asyncTest('getBaseCommitDate reads merge-base committer date', () async {
    final tmp = Directory.systemTemp.createTempSync('check_worktrees_test_');
    try {
      Process.runSync('git', ['init', '-q', '-b', 'main', tmp.path]);
      Process.runSync('git', ['-C', tmp.path, 'config', 'user.email', 't@e.com']);
      Process.runSync('git', ['-C', tmp.path, 'config', 'user.name', 'Test']);

      File('${tmp.path}/a.txt').writeAsStringSync('base\n');
      Process.runSync('git', ['-C', tmp.path, 'add', 'a.txt']);
      final baseEnv = {
        ...Platform.environment,
        'GIT_AUTHOR_DATE': '2026-12-10T10:00:00Z',
        'GIT_COMMITTER_DATE': '2026-12-10T10:00:00Z',
      };
      Process.runSync(
        'git',
        ['-C', tmp.path, '-c', 'commit.gpgsign=false', 'commit', '-q', '-m', 'base'],
        environment: baseEnv,
      );

      Process.runSync('git', ['-C', tmp.path, 'checkout', '-q', '-b', 'feat']);
      File('${tmp.path}/b.txt').writeAsStringSync('feat\n');
      Process.runSync('git', ['-C', tmp.path, 'add', 'b.txt']);
      final featEnv = {
        ...Platform.environment,
        'GIT_AUTHOR_DATE': '2026-12-23T10:00:00Z',
        'GIT_COMMITTER_DATE': '2026-12-23T10:00:00Z',
      };
      Process.runSync(
        'git',
        ['-C', tmp.path, '-c', 'commit.gpgsign=false', 'commit', '-q', '-m', 'feat'],
        environment: featEnv,
      );

      final date = await getBaseCommitDate(tmp.path, 'main');
      _expect(date != null, 'base commit date should resolve');
      _expect(
        date!.toUtc() == DateTime.utc(2026, 12, 10, 10, 0),
        'expected 2026-12-10T10:00:00Z, got $date',
      );
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  stdout.writeln('All $passed tests passed!');
}
