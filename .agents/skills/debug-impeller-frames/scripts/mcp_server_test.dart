#!/usr/bin/env dart
// Integration and protocol tests for mcp_server.dart.
//
// Always tests MCP stdio JSON-RPC handshake, tools/list, ping, check_environment,
// list_sessions, and unknown-session error handling. If --rdc <path> is passed,
// also benchmarks opening a warm session and running multiple follow-up queries.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

void _expect(bool condition, String message) {
  if (!condition) {
    stderr.writeln('FAIL: $message');
    exit(1);
  }
}

Future<void> main(List<String> args) async {
  String? rdcPath;
  String? icdPath;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--rdc' && i + 1 < args.length) {
      rdcPath = args[++i];
    } else if (args[i] == '--icd' && i + 1 < args.length) {
      icdPath = args[++i];
    }
  }

  final scriptDir = File.fromUri(Platform.script).parent.path;
  final mcpScript = '$scriptDir${Platform.pathSeparator}mcp_server.dart';

  final proc = await Process.start(Platform.resolvedExecutable, [mcpScript]);
  final responses = StreamIterator(
    proc.stdout.transform(utf8.decoder).transform(const LineSplitter()),
  );
  final stderrSub = proc.stderr.transform(utf8.decoder).listen((s) => stderr.write(s));

  Future<Map<String, dynamic>> rpc(
    int id,
    String method, [
    Map<String, dynamic>? params,
  ]) async {
    proc.stdin.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        if (params != null) 'params': params,
      }),
    );
    await proc.stdin.flush();
    final hasNext = await responses.moveNext();
    _expect(hasNext, 'MCP server closed stdout before replying to $method');
    return jsonDecode(responses.current) as Map<String, dynamic>;
  }

  try {
    // 1. initialize
    final initRes = await rpc(1, 'initialize', {
      'protocolVersion': '2024-11-05',
      'capabilities': <String, dynamic>{},
      'clientInfo': {'name': 'mcp-test', 'version': '0.1.0'},
    });
    _expect(
      initRes['result']?['serverInfo']?['name'] == 'debug-impeller-frames',
      'Unexpected initialize response: $initRes',
    );

    // Send initialized notification (expects no reply).
    proc.stdin.writeln(
      jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/initialized'}),
    );
    await proc.stdin.flush();

    // 2. ping
    final pingRes = await rpc(2, 'ping');
    _expect(pingRes['result'] is Map, 'Unexpected ping response: $pingRes');

    // 3. tools/list
    final listRes = await rpc(3, 'tools/list');
    final tools = (listRes['result']?['tools'] as List<dynamic>?) ?? const [];
    final names = tools.map((t) => (t as Map)['name']).toSet();
    for (final requiredTool in const [
      'check_environment',
      'open_capture',
      'close_capture',
      'list_sessions',
      'get_overview',
      'inspect_event',
      'pixel_history',
      'dump_attachments',
      'diff_captures',
    ]) {
      _expect(names.contains(requiredTool), 'Missing MCP tool: $requiredTool');
    }

    // 4. check_environment
    final checkRes = await rpc(4, 'tools/call', {
      'name': 'check_environment',
      'arguments': <String, dynamic>{},
    });
    _expect(
      checkRes['result']?['isError'] == false,
      'check_environment returned error: $checkRes',
    );

    // 5. list_sessions (empty)
    final sessionsRes = await rpc(5, 'tools/call', {
      'name': 'list_sessions',
      'arguments': <String, dynamic>{},
    });
    final sessionsText =
        (sessionsRes['result']['content'] as List).first['text'] as String;
    final sessionsJson = jsonDecode(sessionsText) as Map<String, dynamic>;
    _expect(
      (sessionsJson['sessions'] as List).isEmpty,
      'Expected 0 open sessions initially: $sessionsJson',
    );

    // 6. Unknown session error is returned cleanly as isError: true
    final errRes = await rpc(6, 'tools/call', {
      'name': 'get_overview',
      'arguments': {'session_id': 'nonexistent'},
    });
    _expect(
      errRes['result']?['isError'] == true,
      'Expected isError: true for unknown session: $errRes',
    );

    // Optional live warm-session benchmark if --rdc is provided.
    if (rdcPath != null) {
      final swOpen = Stopwatch()..start();
      final openRes = await rpc(7, 'tools/call', {
        'name': 'open_capture',
        'arguments': {
          'capture_path': rdcPath,
          if (icdPath != null) 'icd_path': icdPath,
        },
      });
      swOpen.stop();
      _expect(
        openRes['result']?['isError'] == false,
        'open_capture failed: $openRes',
      );
      final openJson = jsonDecode(
        (openRes['result']['content'] as List).first['text'] as String,
      ) as Map<String, dynamic>;
      final sid = openJson['session_id'] as String;

      final swOv = Stopwatch()..start();
      final ovRes = await rpc(8, 'tools/call', {
        'name': 'get_overview',
        'arguments': {'session_id': sid},
      });
      swOv.stop();
      _expect(ovRes['result']?['isError'] == false, 'get_overview failed');

      final closeRes = await rpc(9, 'tools/call', {
        'name': 'close_capture',
        'arguments': {'session_id': sid},
      });
      _expect(closeRes['result']?['isError'] == false, 'close_capture failed');

      stdout.writeln(
        'Warm session verified: open=${swOpen.elapsedMilliseconds}ms, '
        'cached get_overview=${swOv.elapsedMilliseconds}ms',
      );
    }

    await proc.stdin.close();
    final code = await proc.exitCode.timeout(const Duration(seconds: 5));
    _expect(code == 0, 'MCP server exited with code $code');
    stdout.writeln('All debug-impeller-frames MCP server tests passed.');
  } finally {
    await responses.cancel();
    await stderrSub.cancel();
    proc.kill();
  }
}
