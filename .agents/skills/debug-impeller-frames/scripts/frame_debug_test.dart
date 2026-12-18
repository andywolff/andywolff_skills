#!/usr/bin/env dart
// Zero-dependency unit tests for frame_debug.dart diffing logic.

import 'dart:convert';
import 'dart:io';

void _expect(bool condition, String message) {
  if (!condition) {
    stderr.writeln('FAIL: $message');
    exit(1);
  }
}

Future<Map<String, dynamic>> _runDiff(
  String scriptPath,
  String basePath,
  String candPath,
) async {
  final proc = await Process.run(
    Platform.resolvedExecutable,
    [scriptPath, 'diff', basePath, candPath],
  );
  _expect(
    proc.exitCode == 0,
    'frame_debug.dart diff failed (exit ${proc.exitCode}): ${proc.stderr}',
  );
  return jsonDecode(proc.stdout as String) as Map<String, dynamic>;
}

Future<void> main() async {
  final scriptDir = File.fromUri(Platform.script).parent.path;
  final frameDebugScript = '$scriptDir${Platform.pathSeparator}frame_debug.dart';
  final tmpDir = Directory.systemTemp.createTempSync('frame_debug_test_');

  try {
    final frameA = {
      'schema_version': 1,
      'backend': 'renderdoc',
      'capture_path': '/tmp/frame_a.rdc',
      'graphics_api': 'Vulkan',
      'summary': {
        'render_pass_count': 2,
        'draw_call_count': 3,
        'clear_count': 0,
        'copy_count': 0,
        'resolve_count': 0,
        'texture_count': 1,
        'total_texture_bytes': 1024,
        'buffer_count': 1,
        'total_buffer_bytes': 1024000,
      },
      'render_passes': [
        {
          'index': 0,
          'label': 'EntityPass Color Texture (Multisample)',
          'draw_count': 2,
          'draws': [
            {'eid': 10, 'name': 'vkCmdDraw()', 'markers': ['Intersect Clip']},
            {'eid': 20, 'name': 'vkCmdDraw()', 'markers': ['Solid Fill']},
          ],
        },
        {
          'index': 1,
          'label': 'SwapchainMSAA',
          'draw_count': 1,
          'draws': [
            {
              'eid': 30,
              'name': 'vkCmdDraw()',
              'markers': ['Texture Fill: Root pass blit'],
            },
          ],
        },
      ],
      'textures': [
        {'id': 'ResourceId::1', 'name': 'SwapchainMSAA', 'byte_size': 1024},
      ],
      'buffers': [
        {'id': 'ResourceId::221', 'name': 'Buffer 221', 'byte_size': 1024000},
      ],
    };

    // 1. Ring-buffer rotation only (Buffer 221 -> Buffer 223, same bytes) -> zero deltas.
    final frameRotated = jsonDecode(jsonEncode(frameA)) as Map<String, dynamic>;
    frameRotated['capture_path'] = '/tmp/frame_rotated.rdc';
    frameRotated['buffers'] = [
      {'id': 'ResourceId::223', 'name': 'Buffer 223', 'byte_size': 1024000},
    ];

    final pathA = '${tmpDir.path}/a.json';
    final pathRot = '${tmpDir.path}/rot.json';
    File(pathA).writeAsStringSync(jsonEncode(frameA));
    File(pathRot).writeAsStringSync(jsonEncode(frameRotated));

    final diffRot = await _runDiff(frameDebugScript, pathA, pathRot);
    _expect(
      (diffRot['buffer_deltas'] as List).isEmpty,
      'Expected ring-buffer ID rotation to produce empty buffer_deltas: ${diffRot['buffer_deltas']}',
    );
    _expect(
      (diffRot['draw_deltas_by_marker'] as List).isEmpty,
      'Expected identical draws to produce empty draw_deltas_by_marker',
    );

    // 2. HostBuffer leak (+1024000 bytes) and missing Intersect Clip draw.
    final frameRegressed =
        jsonDecode(jsonEncode(frameA)) as Map<String, dynamic>;
    frameRegressed['capture_path'] = '/tmp/frame_regressed.rdc';
    (frameRegressed['summary'] as Map<String, dynamic>)['draw_call_count'] = 2;
    (frameRegressed['summary'] as Map<String, dynamic>)['buffer_count'] = 2;
    (frameRegressed['summary'] as Map<String, dynamic>)['total_buffer_bytes'] =
        2048000;
    ((frameRegressed['render_passes'] as List)[0]
        as Map<String, dynamic>)['draw_count'] = 1;
    ((frameRegressed['render_passes'] as List)[0]
        as Map<String, dynamic>)['draws'] = [
      {'eid': 20, 'name': 'vkCmdDraw()', 'markers': ['Solid Fill']},
    ];
    frameRegressed['buffers'] = [
      {'id': 'ResourceId::221', 'name': 'Buffer 221', 'byte_size': 1024000},
      {'id': 'ResourceId::225', 'name': 'Buffer 225', 'byte_size': 1024000},
    ];

    final pathReg = '${tmpDir.path}/reg.json';
    File(pathReg).writeAsStringSync(jsonEncode(frameRegressed));

    final diffReg = await _runDiff(frameDebugScript, pathA, pathReg);
    final summaryDeltas = diffReg['summary_deltas'] as Map<String, dynamic>;
    _expect(
      summaryDeltas['total_buffer_bytes']['delta'] == 1024000,
      'Expected +1024000 total_buffer_bytes delta',
    );
    final bufDeltas = diffReg['buffer_deltas'] as List;
    _expect(
      bufDeltas.length == 1 &&
          bufDeltas[0]['name'] == '<unnamed buffer>' &&
          bufDeltas[0]['delta'] == 1024000,
      'Expected normalized <unnamed buffer> +1024000 delta: $bufDeltas',
    );
    final markerDeltas = diffReg['draw_deltas_by_marker'] as List;
    _expect(
      markerDeltas.length == 1 &&
          markerDeltas[0]['marker'] == 'Intersect Clip' &&
          markerDeltas[0]['delta'] == -1,
      'Expected Intersect Clip -1 draw delta: $markerDeltas',
    );

    stdout.writeln('All debug-impeller-frames diff tests passed.');
  } finally {
    tmpDir.deleteSync(recursive: true);
  }
}
