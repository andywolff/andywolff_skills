import 'dart:convert';
import 'dart:io';

import '../lib/workspace_utils.dart';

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

  stdout.writeln('Running flutter-engine-build unit tests...');

  test('classifyLiveness handles all four liveness classes', () {
    final now = DateTime.utc(2026, 11, 24, 20, 0);

    _expect(
      classifyLiveness(
            lease: LeaseInfo(
              sessionId: 's1',
              state: 'idle',
              lastHeartbeat: now.subtract(const Duration(hours: 3)),
            ),
            hasLiveBuildPid: true,
            hasOpenSession: false,
            hasActiveSessionInventory: true,
            idleMinutes: 60,
            now: now,
          ) ==
          LivenessClass.hardActive,
      'Live build PID must always be hardActive',
    );

    _expect(
      classifyLiveness(
            lease: LeaseInfo(
              sessionId: 's1',
              state: 'busy',
              lastHeartbeat: now.subtract(const Duration(minutes: 20)),
            ),
            hasLiveBuildPid: false,
            hasOpenSession: true,
            hasActiveSessionInventory: true,
            idleMinutes: 60,
            now: now,
          ) ==
          LivenessClass.hardActive,
      'Busy heartbeat within 60m must be hardActive',
    );

    _expect(
      classifyLiveness(
            lease: LeaseInfo(
              sessionId: 's1',
              state: 'released',
              lastHeartbeat: now.subtract(const Duration(minutes: 5)),
            ),
            hasLiveBuildPid: false,
            hasOpenSession: true,
            hasActiveSessionInventory: true,
            idleMinutes: 60,
            now: now,
          ) ==
          LivenessClass.released,
      'Released state must override idle window',
    );

    _expect(
      classifyLiveness(
            lease: LeaseInfo(
              sessionId: 's1',
              state: 'idle',
              lastHeartbeat: now.subtract(const Duration(minutes: 90)),
            ),
            hasLiveBuildPid: false,
            hasOpenSession: true,
            hasActiveSessionInventory: true,
            idleMinutes: 60,
            now: now,
          ) ==
          LivenessClass.softActive,
      'Open session beyond 60m must be softActive',
    );

    _expect(
      classifyLiveness(
            lease: LeaseInfo(
              sessionId: 's1',
              state: 'idle',
              lastHeartbeat: now.subtract(const Duration(minutes: 90)),
            ),
            hasLiveBuildPid: false,
            hasOpenSession: false,
            hasActiveSessionInventory: true,
            idleMinutes: 60,
            now: now,
          ) ==
          LivenessClass.inactive,
      'Closed session beyond 60m must be inactive',
    );
  });

  test('parseGclientEntries strips CIPD suffixes and skips root dot', () {
    const sample = '''
entries = {
  '.': 'https://github.com/flutter/flutter.git',
  'engine/src/flutter/prebuilts/linux-x64/dart-sdk:flutter/dart-sdk/linux-amd64': 'https://example.com',
  'engine/src/flutter/third_party/skia': 'https://skia.googlesource.com/skia.git@abc',
}
''';
    final parsed = parseGclientEntries(sample);
    _expect(!parsed.contains('.'), 'Root dot should be excluded');
    _expect(
      parsed.contains('engine/src/flutter/prebuilts/linux-x64/dart-sdk'),
      'CIPD suffix should be stripped',
    );
    _expect(
      parsed.contains('engine/src/flutter/third_party/skia'),
      'Git entry should be preserved',
    );
  });

  test('LeaseInfo round-trips sessionId and legacy conversationId', () {
    final legacy = LeaseInfo.fromJson(const <String, dynamic>{
      'conversationId': 'legacy-123',
      'branch': 'main',
      'state': 'busy',
    });
    _expect(legacy.sessionId == 'legacy-123', 'Legacy conversationId parsed');
    final encoded = legacy.toJson();
    _expect(encoded['sessionId'] == 'legacy-123', 'Serialized as sessionId');
  });

  test('atomicWriteJson writes valid JSON without leaving temp files', () {
    final tmp = Directory.systemTemp.createTempSync('atomic_json_test_');
    try {
      final target = File('${tmp.path}/agent_session.json');
      atomicWriteJson(target, const <String, dynamic>{'state': 'busy'});
      final readBack = readJsonMap(target.path);
      _expect(readBack?['state'] == 'busy', 'Read back written JSON');
      final entries = tmp.listSync();
      _expect(entries.length == 1, 'No leftover .tmp files');
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  await asyncTest('session_hook.dart obeys PostToolUse, Stop, PreInvocation, PreToolUse contracts', () async {
    final tmp = Directory.systemTemp.createTempSync('session_hook_test_');
    try {
      final wt = Directory('${tmp.path}/feature-a');
      Directory('${wt.path}/engine/src/flutter').createSync(recursive: true);
      Directory('${wt.path}/.git').createSync(recursive: true);
      File('${wt.path}/.git/HEAD').writeAsStringSync('ref: refs/heads/feature-a\n');

      final scriptPath = File(
        '${File(Platform.script.toFilePath()).parent.parent.path}/session_hook.dart',
      ).resolveSymbolicLinksSync();

      Future<Map<String, dynamic>> runHook(
        String mode,
        Map<String, dynamic> payload,
      ) async {
        final proc = await Process.start(Platform.resolvedExecutable, <String>[
          scriptPath,
          mode,
        ]);
        proc.stdin.writeln(jsonEncode(payload));
        await proc.stdin.close();
        final out = await proc.stdout.transform(utf8.decoder).join();
        final code = await proc.exitCode;
        _expect(code == 0, 'Hook $mode exited with $code');
        return jsonDecode(out.trim()) as Map<String, dynamic>;
      }

      // 1. PostToolUse reads toolCall.args and stamps busy lease
      await runHook('post', <String, dynamic>{
        'conversationId': 'sess-9999',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'edit_file',
          'args': <String, dynamic>{
            'Path': '${wt.path}/engine/src/flutter/impeller/a.cc',
          },
        },
      });
      final lease1 = readJsonMap('${wt.path}/.git/agent_session.json');
      _expect(lease1?['state'] == 'busy', 'PostToolUse sets busy');
      _expect(lease1?['sessionId'] == 'sess-9999', 'PostToolUse sets sessionId');
      _expect(lease1?['branch'] == 'feature-a', 'PostToolUse sets branch');

      // 2. Stop returns decision: stop and flips busy -> idle
      final stopOut = await runHook('stop', <String, dynamic>{
        'conversationId': 'sess-9999',
        'workspacePaths': <String>[tmp.path],
      });
      _expect(stopOut['decision'] == 'stop', 'Stop returns decision: stop');
      final lease2 = readJsonMap('${wt.path}/.git/agent_session.json');
      _expect(lease2?['state'] == 'idle', 'Stop flips busy to idle');

      // 3. PreToolUse allows non-build commands
      final preAllow = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-9999',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{'CommandLine': 'git status'},
        },
      });
      _expect(preAllow['decision'] == 'allow', 'PreToolUse allows non-build cmd');

      // 4. With eviction_state.json, PreInvocation injects systemMessage and PreToolUse denies raw ninja
      atomicWriteJson(File('${wt.path}/.git/eviction_state.json'), const <String, dynamic>{
        'action': 'dehydrated',
        'at': '2026-11-24T19:00:00Z',
        'reclaimedHuman': '38.0G',
      });
      final preInv = await runHook('pre-invocation', <String, dynamic>{
        'conversationId': 'sess-9999',
        'workspacePaths': <String>[wt.path],
      });
      final steps = preInv['injectSteps'] as List<dynamic>?;
      _expect(
        steps != null && steps.isNotEmpty,
        'PreInvocation injects systemMessage on eviction_state.json',
      );

      final preDeny = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-9999',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine': 'ninja -C ${wt.path}/engine/src/out/host_debug_unopt',
          },
        },
      });
      _expect(preDeny['decision'] == 'deny', 'PreToolUse denies raw ninja on dehydrated wt');

      // 5. PreToolUse allows engine_build.dart-wrapped build on dehydrated wt
      final preWrappedAllow = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-9999',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine':
                'dart engine_build.dart --workspace feature-a -- et build -c host_debug_unopt',
          },
        },
      });
      _expect(
        preWrappedAllow['decision'] == 'allow',
        'PreToolUse allows engine_build.dart wrapped build on dehydrated wt',
      );

      // 6. PreToolUse denies foreign session --release / --dehydrate / rm out,
      //    but allows owning session --release.
      final preForeignRelease = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine':
                'dart engine_build.dart --release --workspace feature-a',
          },
        },
      });
      _expect(
        preForeignRelease['decision'] == 'deny',
        'PreToolUse denies foreign session --release',
      );

      final preOwnRelease = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-9999',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine':
                'dart engine_build.dart --release --workspace feature-a --session-id sess-9999',
          },
        },
      });
      _expect(
        preOwnRelease['decision'] == 'allow',
        'PreToolUse allows owning session --release',
      );

      // 7. PostToolUse does not steal foreign active lease or stamp on read-only commands
      await runHook('post', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'edit_file',
          'args': <String, dynamic>{
            'Path': '${wt.path}/engine/src/flutter/impeller/a.cc',
          },
        },
      });
      final leaseAfterForeignEdit = readJsonMap('${wt.path}/.git/agent_session.json');
      _expect(
        leaseAfterForeignEdit?['sessionId'] == 'sess-9999',
        'PostToolUse does not steal foreign active lease',
      );

      final wt2 = Directory('${tmp.path}/feature-b');
      Directory('${wt2.path}/engine/src/flutter').createSync(recursive: true);
      Directory('${wt2.path}/.git').createSync(recursive: true);
      File('${wt2.path}/.git/HEAD').writeAsStringSync('ref: refs/heads/feature-b\n');
      await runHook('post', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{'CommandLine': 'git -C ${wt2.path} status'},
        },
      });
      _expect(
        readJsonMap('${wt2.path}/.git/agent_session.json') == null,
        'PostToolUse ignores read-only run_command',
      );

      // 7b. PostToolUse ignores read-only commands with 2>&1 or 2>/dev/null
      //     and ignores read-only file inspection tools like read_file.
      await runHook('post', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine': 'ls -la ${wt2.path}/engine/src/out 2>&1 || true',
          },
        },
      });
      _expect(
        readJsonMap('${wt2.path}/.git/agent_session.json') == null,
        'PostToolUse ignores read-only ls with 2>&1',
      );

      await runHook('post', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine': 'ls -la ${wt2.path}/engine/src/out 2>/dev/null',
          },
        },
      });
      _expect(
        readJsonMap('${wt2.path}/.git/agent_session.json') == null,
        'PostToolUse ignores read-only ls with 2>/dev/null',
      );

      await runHook('post', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'read_file',
          'args': <String, dynamic>{'Path': '${wt2.path}/.gclient'},
        },
      });
      _expect(
        readJsonMap('${wt2.path}/.git/agent_session.json') == null,
        'PostToolUse ignores read_file tool',
      );

      // Verify genuine file-write redirection still claims a lease.
      await runHook('post', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine': 'echo hi > ${wt2.path}/note.txt',
          },
        },
      });
      _expect(
        readJsonMap('${wt2.path}/.git/agent_session.json')?['sessionId'] ==
            'sess-other',
        'PostToolUse still claims lease on file-write redirection',
      );
      File('${wt2.path}/.git/agent_session.json').deleteSync();

      // 8. PreToolUse scopes `git -C <host> worktree remove <target>` to <target>
      final preRemoveUnleasedViaLeasedHost = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine':
                'git -C ${wt.path} worktree remove ${wt2.path} && git -C ${wt.path} worktree prune',
          },
        },
      });
      _expect(
        preRemoveUnleasedViaLeasedHost['decision'] == 'allow',
        'PreToolUse allows removing unleased worktree via leased -C host repo',
      );

      final preRemoveLeasedTarget = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine': 'git -C ${wt2.path} worktree remove --force ${wt.path}',
          },
        },
      });
      _expect(
        preRemoveLeasedTarget['decision'] == 'deny',
        'PreToolUse denies removing worktree leased by another session',
      );

      final preCompoundRemoveAndRm = await runHook('pre', <String, dynamic>{
        'conversationId': 'sess-other',
        'workspacePaths': <String>[tmp.path],
        'toolCall': <String, dynamic>{
          'name': 'run_command',
          'args': <String, dynamic>{
            'CommandLine':
                'git -C ${wt.path} worktree remove ${wt2.path} && rm -rf ${wt.path}/engine/src/out',
          },
        },
      });
      _expect(
        preCompoundRemoveAndRm['decision'] == 'deny',
        'PreToolUse still denies compound command with destructive rm on leased host',
      );
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  await asyncTest('engine_build.dart enforces lease ownership on --release and --dehydrate', () async {
    final tmp = Directory.systemTemp.createTempSync('engine_build_owner_test_');
    try {
      final wt = Directory('${tmp.path}/feature-own');
      Directory('${wt.path}/engine/src/flutter').createSync(recursive: true);
      final initRes = await Process.run('git', <String>['init', wt.path]);
      _expect(initRes.exitCode == 0, 'git init succeeded');

      atomicWriteJson(
        File('${wt.path}/.git/agent_session.json'),
        <String, dynamic>{
          'sessionId': 'owner-1',
          'branch': 'main',
          'state': 'busy',
          'lastHeartbeat': DateTime.now().toUtc().toIso8601String(),
        },
      );

      final engineBuildScript = File(
        '${File(Platform.script.toFilePath()).parent.parent.path}/engine_build.dart',
      ).resolveSymbolicLinksSync();

      // Missing --session-id must fail.
      final noSid = await Process.run(Platform.resolvedExecutable, <String>[
        engineBuildScript,
        '--release',
        '--workspace',
        wt.path,
      ]);
      _expect(noSid.exitCode != 0, '--release without --session-id rejected');

      // Wrong --session-id must fail for both --release and --dehydrate.
      final wrongSid = await Process.run(Platform.resolvedExecutable, <String>[
        engineBuildScript,
        '--release',
        '--workspace',
        wt.path,
        '--session-id',
        'intruder-2',
      ]);
      _expect(wrongSid.exitCode != 0, '--release by wrong session rejected');

      final wrongDehydrate = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          engineBuildScript,
          '--dehydrate',
          '--dry-run',
          '--workspace',
          wt.path,
          '--session-id',
          'intruder-2',
        ],
      );
      _expect(
        wrongDehydrate.exitCode != 0,
        '--dehydrate by wrong session rejected',
      );

      // Matching --session-id succeeds.
      final rightSid = await Process.run(Platform.resolvedExecutable, <String>[
        engineBuildScript,
        '--release',
        '--workspace',
        wt.path,
        '--session-id',
        'owner-1',
      ]);
      _expect(rightSid.exitCode == 0, '--release by owner succeeds');
      final released = readJsonMap('${wt.path}/.git/agent_session.json');
      _expect(released?['state'] == 'released', 'Lease marked released');
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  await asyncTest('engine_build.dart bootstraps missing .gclient before gclient sync', () async {
    final tmp = Directory.systemTemp.createTempSync('engine_build_gclient_test_');
    try {
      // Simulate a parent .gclient that targets a different directory name ("flutter").
      File('${tmp.path}/.gclient').writeAsStringSync(
        'solutions = [{"managed": False, "name": "flutter"}]\n',
      );
      final wt = Directory('${tmp.path}/feature-sync');
      Directory('${wt.path}/engine/src/flutter').createSync(recursive: true);
      final initRes = await Process.run('git', <String>['init', wt.path]);
      _expect(initRes.exitCode == 0, 'git init succeeded');

      // Fake gclient on PATH that succeeds immediately if .gclient exists in cwd.
      final binDir = Directory('${tmp.path}/bin')..createSync();
      final fakeGclient = File('${binDir.path}/gclient')
        ..writeAsStringSync(
          '#!/bin/sh\ntest -f .gclient || exit 99\nexit 0\n',
        );
      final chmodRes = await Process.run('chmod', <String>['+x', fakeGclient.path]);
      _expect(chmodRes.exitCode == 0, 'chmod fake gclient succeeded');

      final engineBuildScript = File(
        '${File(Platform.script.toFilePath()).parent.parent.path}/engine_build.dart',
      ).resolveSymbolicLinksSync();

      // Dry-run should report bootstrap without writing .gclient.
      final dryRes = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          engineBuildScript,
          '--workspace',
          wt.path,
          '--min-free-gb',
          '0',
          '--headroom-gb',
          '0',
          '--dry-run',
          '--',
          'gclient',
          'sync',
          '-D',
        ],
      );
      _expect(dryRes.exitCode == 0, 'dry-run gclient sync succeeded');
      _expect(
        !File('${wt.path}/.gclient').existsSync(),
        'dry-run must not write .gclient',
      );

      // Real run must bootstrap .gclient with name "." before invoking gclient.
      final env = Map<String, String>.from(Platform.environment);
      env['PATH'] = '${binDir.path}:${env['PATH'] ?? ''}';
      final runRes = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          engineBuildScript,
          '--workspace',
          wt.path,
          '--session-id',
          'sync-test-1',
          '--min-free-gb',
          '0',
          '--headroom-gb',
          '0',
          '--',
          'gclient',
          'sync',
          '-D',
        ],
        environment: env,
      );
      _expect(
        runRes.exitCode == 0,
        'gclient sync run succeeded (stderr=${runRes.stderr})',
      );
      final wtGclient = File('${wt.path}/.gclient');
      _expect(wtGclient.existsSync(), 'worktree .gclient was bootstrapped');
      _expect(
        wtGclient.readAsStringSync().contains('"name": "."'),
        'worktree .gclient isolates solution to "."',
      );
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  stdout.writeln('All $passed tests passed!');
}
