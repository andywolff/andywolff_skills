#!/usr/bin/env dart
// Zero-dependency unit tests for frame_debug.dart diffing logic and the
// pure-Dart Metal gpudebug adapter parsers (runs cross-platform on Linux/macOS).

import 'dart:convert';
import 'dart:io';

import 'adapters/host_env.dart' as host_env;
import 'adapters/metal_gpudebug.dart' as metal;
import 'frame_diff.dart';
import 'html_report.dart' as html_report;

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
  await _testWindowsPortabilityHelpers();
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

    // 3. Metal MTLBuffer ring-buffer rotation (MTLBuffer 1 -> MTLBuffer 4) -> zero deltas.
    final metalA = jsonDecode(jsonEncode(frameA)) as Map<String, dynamic>;
    metalA['backend'] = 'metal';
    metalA['graphics_api'] = 'Metal';
    metalA['capture_path'] = '/tmp/metal_a.gputrace';
    metalA['buffers'] = [
      {'id': 'buf0', 'name': 'MTLBuffer 1', 'byte_size': 1024000},
    ];
    final metalB = jsonDecode(jsonEncode(metalA)) as Map<String, dynamic>;
    metalB['capture_path'] = '/tmp/metal_b.gputrace';
    metalB['buffers'] = [
      {'id': 'buf3', 'name': 'MTLBuffer 4', 'byte_size': 1024000},
    ];
    final pathMetalA = '${tmpDir.path}/metal_a.json';
    final pathMetalB = '${tmpDir.path}/metal_b.json';
    File(pathMetalA).writeAsStringSync(jsonEncode(metalA));
    File(pathMetalB).writeAsStringSync(jsonEncode(metalB));
    final diffMetalRot = await _runDiff(frameDebugScript, pathMetalA, pathMetalB);
    _expect(
      (diffMetalRot['buffer_deltas'] as List).isEmpty,
      'Expected MTLBuffer ID rotation to produce empty buffer_deltas: ${diffMetalRot['buffer_deltas']}',
    );

    // 4. Metal gpudebug parser unit tests (cross-platform fixture data).
    _testMetalParsers();

    // 5. Fake-client integration tests for overview, inspect, and dump.
    await _testMetalClientIntegration(tmpDir);

    // 6. CLI auto-detection for .gputrace (including trailing slash) -> Metal backend.
    final phProc = await Process.run(
      Platform.resolvedExecutable,
      [
        frameDebugScript,
        'pixel-history',
        '/tmp/nonexistent_trace.gputrace/',
        '--x',
        '10',
        '--y',
        '20',
      ],
    );
    _expect(
      phProc.exitCode != 0 &&
          (phProc.stderr as String).contains('gpudebug (v1.0)'),
      'Expected .gputrace/ pixel-history to auto-select Metal and report UnsupportedError, got: ${phProc.stderr}',
    );

    // 7. CLI validation rejects --count 0 on Metal capture.
    final badCountProc = await Process.run(
      Platform.resolvedExecutable,
      [
        frameDebugScript,
        'capture',
        '--backend',
        'metal',
        '--exe',
        '/bin/true',
        '--output-prefix',
        '/tmp/bad_count',
        '--count',
        '0',
      ],
    );
    _expect(
      badCountProc.exitCode == 2 &&
          (badCountProc.stderr as String).contains('--count must be an integer'),
      'Expected --count 0 to fail with exit 2, got ${badCountProc.exitCode}: ${badCountProc.stderr}',
    );

    // 8. Self-contained HTML visual reports (overview filmstrip, diff, pixel-history, escaping, CLI report).
    await _testHtmlReports(frameDebugScript, tmpDir);

    stdout.writeln('All debug-impeller-frames tests passed.');
  } finally {
    tmpDir.deleteSync(recursive: true);
  }
}

void _testMetalParsers() {
  // Stream of mixed spinner banner, stray `{`, single-line NDJSON, and multi-line pretty JSON.
  const rawStream = '''
| loading trace  (ctrl+b to run in background) { stray preamble brace
Session 42 created.
{"children":[{"actions":"go","name":"cb0","values":[{"type":"string","value":"1 encoder"}]}],"totalCount":1}
{
  "allocatedSize" : "0 bytes",
  "dimensions" : "2048x1536",
  "label" : "EntityPass Color Texture (Multisample)",
  "pixelFormat" : "BGRA8Unorm",
  "sampleCount" : "4",
  "storageMode" : "Memoryless"
}
''';
  _expect(metal.parseSessionId(rawStream) == '42', 'parseSessionId failed');
  final objs = metal.parseJsonObjects(rawStream);
  _expect(objs.length == 2, 'Expected 2 JSON objects, got ${objs.length}');
  _expect(objs[0]['totalCount'] == 1, 'First JSON object mismatch');
  _expect(
    objs[1]['pixelFormat'] == 'BGRA8Unorm',
    'Second pretty JSON object mismatch',
  );

  // Byte size parsing (including commas and TiB).
  _expect(metal.parseByteSize('0 bytes') == 0, '0 bytes');
  _expect(metal.parseByteSize('1,048,576 bytes') == 1048576, 'commas');
  _expect(metal.parseByteSize('1000 KiB') == 1024000, '1000 KiB');
  _expect(metal.parseByteSize('12.5 MiB') == 13107200, '12.5 MiB');
  _expect(metal.parseByteSize('512 B') == 512, '512 B');
  _expect(metal.parseByteSize('1 TiB') == 1099511627776, '1 TiB');

  // Dimensions (2D, Unicode x, trailing annotation, 1D), EID links, and resource refs.
  final dims = metal.parseDimensions('2048×1536 [4x MSAA]');
  _expect(dims[0] == 2048 && dims[1] == 1536 && dims[2] == 1, '2D dims');
  final dims1d = metal.parseDimensions('256');
  _expect(dims1d[0] == 256 && dims1d[1] == 1 && dims1d[2] == 1, '1D dims');
  _expect(metal.parseEidFromApiLink('api_calls/api22') == 22, 'api22 EID');
  _expect(metal.parseEidFromApiLink('fooapi22') == null, 'reject fooapi22');
  _expect(
    metal.extractResourceRef('@tex3 2048x1536 BGRA8Unorm') == 'tex3',
    'extract @tex3',
  );
  _expect(
    metal.extractResourceRef('user@v2 @dss1 "MTLDepthStencilState 2"') == 'dss1',
    'extract @dss1 skipping email-like token',
  );

  // Texture and buffer info parsing.
  final tex = metal.parseTextureInfo('tex3', objs[1]);
  _expect(
    tex['id'] == 'tex3' &&
        tex['name'] == 'EntityPass Color Texture (Multisample)' &&
        tex['width'] == 2048 &&
        tex['height'] == 1536 &&
        tex['ms_samp'] == 4 &&
        tex['byte_size'] == 0,
    'parseTextureInfo mismatch: $tex',
  );

  final buf = metal.parseBufferInfo(
    'buf0',
    {'allocatedSize': '1008 KiB', 'label': '(none)', 'length': '1000 KiB'},
    fallbackName: 'MTLBuffer 1',
  );
  _expect(
    buf['id'] == 'buf0' &&
        buf['name'] == 'MTLBuffer 1' &&
        buf['byte_size'] == 1024000,
    'parseBufferInfo mismatch: $buf',
  );

  // Color attachment blend parsing (RenderDoc-compatible nested shape + int mask).
  const colorAttachmentsRaw = '''
  color0:
    format:       BGRA8Unorm
    blendEnabled: True
    srcRGB:       One
    dstRGB:       OneMinusSourceAlpha
    opRGB:        Add
    srcAlpha:     One
    dstAlpha:     OneMinusSourceAlpha
    opAlpha:      Add
    writeMask:    RGBA
''';
  final blends = metal.parseColorAttachments(colorAttachmentsRaw);
  _expect(
    blends.length == 1 &&
        blends[0]['enabled'] == true &&
        blends[0]['color_blend']['dst'] == 'OneMinusSourceAlpha' &&
        blends[0]['write_mask'] == 15 &&
        blends[0]['format'] == 'BGRA8Unorm',
    'parseColorAttachments mismatch: $blends',
  );

  // Stencil face parsing.
  final stencil = metal.parseStencilFace(
    'Equal, fail=Keep, zFail=Replace, pass=IncrementClamp, readMask=0xff',
  );
  _expect(
    stencil['func'] == 'Equal' &&
        stencil['fail_op'] == 'Keep' &&
        stencil['depth_fail_op'] == 'Replace' &&
        stencil['pass_op'] == 'IncrementClamp' &&
        stencil['compare_mask'] == 255,
    'parseStencilFace mismatch: $stencil',
  );
  _expect(metal.parseStencilFace('(none)').isEmpty, '(none) stencil');

  // Device table parsing with 5th UDID column omitted.
  const devicesRaw = '''
ID  Name             Model    OS          UDID
0   local-mac.local  Mac15,9  macOS 27.2  00001111-22223333
Remote device browsing requires Xcode to be running.
''';
  final devices = metal.parseDevicesTable(devicesRaw);
  _expect(
    devices.length == 1 &&
        devices[0]['id'] == 0 &&
        devices[0]['model'] == 'Mac15,9' &&
        devices[0]['os'] == 'macOS 27.2',
    'parseDevicesTable mismatch: $devices',
  );

  // Shell-style arg splitting (empty quoted args and unclosed quote error).
  final split = metal.splitCommandArgs('--flag "" \'a b\' plain');
  _expect(
    split.length == 4 && split[1] == '' && split[2] == 'a b',
    'splitCommandArgs mismatch: $split',
  );
  var threwUnclosed = false;
  try {
    metal.splitCommandArgs('--flag "unclosed');
  } on FormatException {
    threwUnclosed = true;
  }
  _expect(threwUnclosed, 'Expected FormatException on unclosed quote');

  // Boundary row detection.
  _expect(
    metal.hasCapturableBoundaries(
      'boundaries for 123 (app)\n  12  Layer  (null)  8.33  10\n',
      123,
    ),
    'Expected capturable boundary detection',
  );
  _expect(
    !metal.hasCapturableBoundaries('0 boundaries for 123\n', 123),
    'Expected empty boundaries to return false',
  );
}

class _FakeGpudebugClient implements metal.GpudebugClient {
  _FakeGpudebugClient(this._tree, this._infos, this._fetchDir);

  final Map<String, Map<String, dynamic>> _tree;
  final Map<String, Map<String, dynamic>> _infos;
  final Directory _fetchDir;
  String _cwd = '/';

  Map<String, dynamic> _execOne(String cmd) {
    if (cmd.startsWith('go ')) {
      final target = cmd.substring(3).trim();
      if (target == ':d') {
        final cur = _tree[_cwd];
        final link = (cur?['links'] as Map<String, dynamic>?)?['d']?.toString();
        if (link == null) return {'error': 'no :d link'};
        _cwd = link.startsWith('/') ? link : '/$link';
      } else {
        _cwd = target;
      }
      return _tree[_cwd] ?? {'error': 'not found: $_cwd'};
    }
    if (cmd == 'list --all' || cmd == 'list') {
      return _tree[_cwd] ?? {'children': const [], 'totalCount': 0};
    }
    if (cmd == 'info') {
      return _infos[_cwd] ?? {'error': 'no info for $_cwd'};
    }
    if (cmd.startsWith('info ')) {
      final target = cmd.substring(5).trim();
      if (target.startsWith('@')) {
        return _infos[target] ?? {'error': 'no info for $target'};
      }
      return _infos['$_cwd/$target'] ?? {'error': 'no info for $_cwd/$target'};
    }
    if (cmd.startsWith('fetch ')) {
      final outIdx = cmd.indexOf(' --out ');
      if (outIdx > 0) {
        final outPath = cmd.substring(outIdx + 7).trim();
        File(outPath).writeAsBytesSync([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]);
        return {'path': outPath, 'size': 8};
      }
      final fallback = '${_fetchDir.path}/out.png';
      File(fallback).writeAsBytesSync([0x89, 0x50, 0x4E, 0x47]);
      return {'path': fallback, 'size': 4};
    }
    return {'error': 'unknown cmd: $cmd'};
  }

  @override
  Future<List<Map<String, dynamic>>> runCommands(
    List<String> commands, {
    bool allowPartialErrors = false,
  }) async {
    final out = <Map<String, dynamic>>[];
    for (final cmd in commands) {
      final res = _execOne(cmd);
      if (res.containsKey('error') && !allowPartialErrors) {
        throw StateError('Fake gpudebug error: ${res['error']}');
      }
      out.add(res);
    }
    return out;
  }

  @override
  Future<metal.GpudebugCommandResult> runSingleCommand(String command) async {
    final res = _execOne(command);
    final isErr = res.containsKey('error');
    return metal.GpudebugCommandResult(
      exitCode: isErr ? 1 : 0,
      objects: [res],
      stderr: isErr ? res['error'].toString() : '',
    );
  }

  @override
  Future<void> close() async {}
}

Future<void> _testMetalClientIntegration(Directory tmpDir) async {
  final fetchTemp = Directory('${tmpDir.path}/fetch_tmp')..createSync();
  // Tree with:
  // - cb0/grp_cb/re0 (command-buffer debug group containing a render encoder!)
  // - re0 has grouped draw0 at EID 10 AND direct draw1 at EID 20 (tests chronological sort!)
  // - cb0/be0/grp_blit/blit0 (grouped blit inside blit encoder!)
  // - cb0/re1 depth-only pass (tests default dump skipping depth-only pass!)
  final tree = <String, Map<String, dynamic>>{
    '/commands': {
      'children': [
        {'name': 'cb0', 'values': [{'value': '2 encoders'}]},
      ],
    },
    '/resources/textures': {
      'children': [
        {'name': 'tex0', 'values': [{'value': '"ColorRT"'}, {'value': '100x100 BGRA8Unorm'}]},
      ],
    },
    '/resources/buffers': {
      'children': [
        {'name': 'buf0', 'values': [{'value': '"MTLBuffer 1"'}, {'value': '1000 KiB'}]},
      ],
    },
    '/commands/cb0': {
      'children': [
        {'name': 'grp0', 'values': [{'value': '"FrameGroup"'}]},
        {'name': 'be0', 'values': [{'value': '"BlitPass"'}]},
        {'name': 're1', 'values': [{'value': '"DepthOnlyPass"'}]},
      ],
    },
    '/commands/cb0/grp0': {
      'children': [
        {'name': 're0', 'values': [{'value': '"EntityPass"'}]},
      ],
    },
    '/commands/cb0/be0': {
      'children': [
        {'name': 'grp0', 'values': [{'value': '"UploadGroup"'}]},
      ],
    },
    '/commands/cb0/be0/grp0': {
      'children': [
        {'name': 'blit0', 'values': [{'value': 'copyFromBuffer'}]},
      ],
    },
    '/commands/cb0/grp0/re0': {
      'children': [
        {'name': 'color0', 'values': [{'value': '"ColorRT"'}, {'value': '@tex0 100x100 BGRA8Unorm'}]},
        {'name': 'grp0', 'values': [{'value': '"ClipGroup"'}]},
        {'name': 'draw1', 'values': [{'value': '"final_draw"'}]},
      ],
    },
    '/commands/cb0/grp0/re0/grp0': {
      'children': [
        {'name': 'draw0', 'values': [{'value': '"clip_draw"'}]},
      ],
    },
    '/commands/cb0/grp0/re0/grp0/draw0': {
      'children': [
        {'name': 'color0', 'values': [{'value': '"ColorRT"'}, {'value': '@tex0 100x100 BGRA8Unorm'}]},
        {'name': 'vertex', 'values': [{'value': '"vs_main"'}]},
        {'name': 'fragment', 'values': [{'value': '"fs_main"'}]},
      ],
      'links': {'a': 'api_calls/api10'},
    },
    '/commands/cb0/grp0/re0/grp0/draw0/vertex': {
      'children': [
        {'name': 'buf[0]', 'values': [{'value': '"MTLBuffer 1"'}, {'value': '@buf0 1000 KiB'}]},
      ],
    },
    '/commands/cb0/grp0/re0/grp0/draw0/fragment': {
      'children': [
        {'name': 'buf[1]', 'values': [{'value': '"MTLBuffer 1"'}, {'value': '@buf0 1000 KiB'}]},
      ],
    },
    '/commands/cb0/grp0/re0/draw1': {
      'children': [
        {'name': 'color0', 'values': [{'value': '"ColorRT"'}, {'value': '@tex0 100x100 BGRA8Unorm'}]},
      ],
      'links': {'a': 'api_calls/api20'},
    },
    '/commands/cb0/re1': {
      'children': [
        {'name': 'depth', 'values': [{'value': '"DepthOnly"'}, {'value': '@tex1 100x100 Depth32Float'}]},
      ],
    },
    '/api_calls/api10': {
      'children': const [],
      'links': {'d': 'commands/cb0/grp0/re0/grp0/draw0'},
    },
  };

  final infos = <String, Map<String, dynamic>>{
    '@tex0': {'label': 'ColorRT', 'dimensions': '100x100', 'pixelFormat': 'BGRA8Unorm', 'allocatedSize': '40000 bytes'},
    '@buf0': {'label': '(none)', 'length': '1000 KiB', 'allocatedSize': '1008 KiB'},
    '@dss1': {
      'depthCompareFunction': 'GreaterEqual',
      'depthWriteEnabled': 'yes',
      'frontFaceStencil': 'Equal, fail=Keep, zFail=Keep, pass=Replace',
      'backFaceStencil': '(none)',
    },
    '/commands/cb0/grp0/re0/color0': {'loadAction': 'Clear', 'storeAction': 'Store', 'dimensions': '100x100'},
    '/commands/cb0/re1/depth': {'loadAction': 'Clear', 'storeAction': 'DontCare'},
    '/commands/cb0/grp0/re0/grp0/draw0': {
      'text': '-[MTLRenderCommandEncoder drawPrimitives:]',
      'Depth stencil state': '@dss1 "MTLDepthStencilState 1"',
      'Stencil reference value': '2',
      'Cull mode': 'None',
    },
    '/commands/cb0/grp0/re0/grp0/draw0/pipeline': {
      'label': 'ClipPipeline',
      'vertex': 'vs_main (lib0)',
      'fragment': 'fs_main (lib0)',
      'colorAttachments': '  color0:\n    format: BGRA8Unorm\n    blendEnabled: yes\n    srcRGB: One\n    dstRGB: OneMinusSourceAlpha\n    opRGB: Add\n    writeMask: RGBA',
    },
    '/commands/cb0/grp0/re0/grp0/draw0/color0': {'dimensions': '100x100'},
    '/commands/cb0/grp0/re0/draw1': {'text': '-[MTLRenderCommandEncoder drawIndexedPrimitives:]'},
  };

  final client = _FakeGpudebugClient(tree, infos, fetchTemp);

  // 1. overviewMetalWithClient: verifies cb-level groups, grouped blits, and chronological EID sort!
  final ov = await metal.overviewMetalWithClient(client, '/tmp/fake.gputrace');
  final summary = ov['summary'] as Map<String, dynamic>;
  _expect(summary['render_pass_count'] == 2, 'Expected 2 render passes: $summary');
  _expect(summary['copy_count'] == 1, 'Expected 1 grouped blit copy: $summary');
  _expect(summary['clear_count'] == 2, 'Expected 2 clears (color + depth): $summary');

  final pass0 = (ov['render_passes'] as List)[0] as Map<String, dynamic>;
  final draws0 = pass0['draws'] as List;
  _expect(
    draws0.length == 2 && draws0[0]['eid'] == 10 && draws0[1]['eid'] == 20,
    'Expected chronological EID ordering [10, 20], got: $draws0',
  );
  _expect(
    pass0['start_eid'] == 10 && pass0['last_draw_eid'] == 20,
    'Expected start_eid=10, last_draw_eid=20, got: $pass0',
  );
  _expect(
    (draws0[0]['markers'] as List).join('/') == 'FrameGroup/ClipGroup',
    'Expected propagated cb+re markers, got: ${draws0[0]['markers']}',
  );
  final pass1 = (ov['render_passes'] as List)[1] as Map<String, dynamic>;
  _expect(pass1['last_draw_eid'] == null, 'Expected null last_draw_eid on drawless pass');

  // 2. inspectMetalWithClient: verifies null viewport/scissor (not fabricated), stencil ref, and RenderDoc blend shape.
  final insp = await metal.inspectMetalWithClient(client, '/tmp/fake.gputrace', eid: 10);
  _expect(insp['viewport'] == null && insp['scissor'] == null, 'Expected null viewport/scissor on Metal');
  final ds = insp['depth_stencil'] as Map<String, dynamic>;
  _expect(
    ds['depth_function'] == 'GreaterEqual' &&
        ds['stencil_test_enable'] == true &&
        ds['front_face']['ref'] == 2,
    'Unexpected depth_stencil: $ds',
  );
  final blends = insp['color_blends'] as List;
  _expect(
    blends.length == 1 && blends[0]['write_mask'] == 15 && blends[0]['color_blend']['dst'] == 'OneMinusSourceAlpha',
    'Unexpected color_blends: $blends',
  );

  // 3. dumpMetalWithClient: default mode skips depth-only pass1 and exports into an out-dir WITH SPACES!
  final spaceOutDir = '${tmpDir.path}/My Metal Captures';
  final dumpRes = await metal.dumpMetalWithClient(
    client,
    '/tmp/fake.gputrace',
    outDir: spaceOutDir,
    fetchTempDir: fetchTemp,
  );
  final exported = dumpRes['exported'] as List;
  _expect(
    exported.length == 1 &&
        exported[0]['saved'] == true &&
        exported[0]['eid'] == 20 &&
        File(exported[0]['png_path'] as String).existsSync(),
    'Expected default dump to skip depth-only pass and export to space path: $exported',
  );
}

List<int> _minimalPngBytes(int width, int height) {
  // Valid PNG signature + 13-byte IHDR chunk carrying width and height.
  return <int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, // IHDR length
    0x49, 0x48, 0x44, 0x52, // 'IHDR'
    (width >> 24) & 0xFF,
    (width >> 16) & 0xFF,
    (width >> 8) & 0xFF,
    width & 0xFF,
    (height >> 24) & 0xFF,
    (height >> 16) & 0xFF,
    (height >> 8) & 0xFF,
    height & 0xFF,
    0x08, 0x06, 0x00, 0x00, 0x00, // 8-bit RGBA
    0x00, 0x00, 0x00, 0x00, // CRC placeholder
  ];
}

Future<void> _testHtmlReports(String frameDebugScript, Directory tmpDir) async {
  final htmlDir = Directory('${tmpDir.path}/html_reports')..createSync(recursive: true);
  final dumpA = Directory('${htmlDir.path}/dump_a')..createSync();
  final dumpB = Directory('${htmlDir.path}/dump_b')..createSync();
  final heatDir = Directory('${htmlDir.path}/heatmaps')..createSync();

  final pngA = File('${dumpA.path}/pass_00_eid_20_EntityPass.png')
    ..writeAsBytesSync(_minimalPngBytes(64, 48));
  File('${dumpB.path}/pass_00_eid_22_EntityPass.png')
    ..writeAsBytesSync(_minimalPngBytes(64, 48));
  File('${heatDir.path}/pass_00_heatmap.png')
    ..writeAsBytesSync(_minimalPngBytes(64, 48));

  final dims = html_report.readPngDimensions(pngA.readAsBytesSync());
  _expect(dims != null && dims.width == 64 && dims.height == 48, 'readPngDimensions failed: $dims');
  // Reject non-IHDR chunk and >31-bit width.
  final badChunk = List<int>.from(_minimalPngBytes(64, 48))..[12] = 0x58;
  _expect(html_report.readPngDimensions(badChunk) == null, 'bad IHDR type must return null');
  _expect(html_report.readPngDimensions(_minimalPngBytes(0x80000001, 10)) == null, 'MSB-set width must return null');

  final overview = <String, dynamic>{
    'schema_version': 1,
    'backend': 'renderdoc',
    'capture_path': '/tmp/<script>bad</script>_frame.rdc',
    'graphics_api': 'Vulkan',
    'summary': {
      'render_pass_count': 1,
      'draw_call_count': 2,
      'clear_count': 0,
      'copy_count': 0,
      'resolve_count': 1,
      'texture_count': 1,
      'total_texture_bytes': 12582912,
      'buffer_count': 1,
      'total_buffer_bytes': 1024000,
    },
    'render_passes': [
      {
        'index': 0,
        'label': 'EntityPass <Color> "MSAA"',
        'start_eid': 10,
        'end_eid': 20,
        'last_draw_eid': 20,
        'draw_count': 2,
        'color_targets': [
          {'id': 'ResourceId::524', 'name': 'EntityPass <Color> "MSAA"'},
        ],
        'draws': [
          {'eid': 10, 'name': 'vkCmdDraw()', 'markers': ['Clip <Stencil>']},
          {'eid': 20, 'name': 'vkCmdDraw()', 'markers': ['Solid Fill']},
        ],
      },
    ],
    'textures': [
      {
        'id': 'ResourceId::524',
        'name': 'EntityPass <Color> "MSAA"',
        'width': 1024,
        'height': 768,
        'ms_samp': 4,
        'format': 'B8G8R8A8_UNORM',
        'byte_size': 12582912,
      },
    ],
    'buffers': [
      {'id': 'ResourceId::221', 'name': 'Buffer 221', 'byte_size': 1024000},
    ],
  };

  final ovHtml = html_report.renderOverviewHtmlReport(
    overview,
    dumpDir: dumpA.path,
  );
  _expect(ovHtml.contains('checker-box'), 'overview HTML missing checkerboard transparency backdrop');
  _expect(ovHtml.contains('data:image/png;base64,'), 'overview HTML should embed PNG data URI by default');
  _expect(ovHtml.contains('1024x768 · 4x MSAA · B8G8R8A8_UNORM'), 'overview HTML missing attachment metadata');
  _expect(ovHtml.contains('zoom-modal'), 'overview HTML missing click-to-zoom lightbox');
  _expect(!ovHtml.contains('innerHTML'), 'inline JS must not use innerHTML');
  _expect(!ovHtml.contains('<script>bad</script>'), 'capture path must be HTML-escaped');
  _expect(ovHtml.contains('EntityPass &lt;Color&gt; &quot;MSAA&quot;'), 'pass label must be HTML-escaped');

  // Metal clear-only pass matching + non-PNG / saved:false rejection.
  final metalDumpDir = Directory('${htmlDir.path}/metal_dump')..createSync();
  File('${metalDumpDir.path}/pass_00_clear_only_ClearPass.png')
      .writeAsBytesSync(_minimalPngBytes(32, 32));
  final secretTxt = File('${metalDumpDir.path}/secret.txt')..writeAsStringSync('top-secret');
  final metalOverview = <String, dynamic>{
    'schema_version': 1,
    'backend': 'metal',
    'capture_path': '/tmp/m.gputrace',
    'summary': {'render_pass_count': 1, 'draw_call_count': 0},
    'render_passes': [
      {'index': 0, 'label': 'ClearPass', 'start_eid': 0, 'end_eid': 0, 'last_draw_eid': null, 'draw_count': 0, 'draws': []},
    ],
  };
  final metalOvHtml = html_report.renderOverviewHtmlReport(metalOverview, dumpDir: metalDumpDir.path);
  _expect(metalOvHtml.contains('data:image/png;base64,'), 'Metal clear-only PNG should match pass 0');
  _expect(!metalOvHtml.contains('Additional Exported Attachments'), 'matched Metal clear-only PNG should not spill to Additional');

  final dumpWithFailedAndSecret = <String, dynamic>{
    'schema_version': 1,
    'backend': 'renderdoc',
    'capture_path': '/tmp/f.rdc',
    'exported': [
      {'eid': null, 'rt_index': 0, 'texture_name': 'FailedRT', 'png_path': pngA.path, 'saved': false},
      {'eid': 12, 'rt_index': 0, 'texture_name': 'Secret', 'png_path': secretTxt.path, 'saved': true},
    ],
  };
  final dumpHtml = html_report.renderDumpHtmlReport(dumpWithFailedAndSecret);
  _expect(dumpHtml.contains('EID n/a'), 'null eid should render EID n/a');
  _expect(dumpHtml.contains('saved: false'), 'saved: false should not embed PNG');
  _expect(!dumpHtml.contains('data:image/png;base64,'), 'non-PNG secret.txt must never be base64-embedded');

  // --link-images mode omits data URI and computes sibling relative paths.
  final reportsDir = Directory('${htmlDir.path}/reports_out')..createSync();
  final linkedHtml = html_report.renderOverviewHtmlReport(
    overview,
    dumpDir: dumpA.path,
    embedImages: false,
    htmlOutPath: '${reportsDir.path}/linked.html',
  );
  _expect(!linkedHtml.contains('data:image/png;base64,'), 'linked mode should not embed base64 PNGs');
  _expect(linkedHtml.contains('../dump_a/pass_00_eid_20_EntityPass.png'), 'linked mode should emit sibling relative PNG path');

  // Diff HTML with matched passes, slider orientation, deduplicated base64, and crop-sidecar filtering.
  File('${heatDir.path}/pass_00_heatmap_candidate_crop.png')
      .writeAsBytesSync(_minimalPngBytes(64, 48));
  final candOverview = jsonDecode(jsonEncode(overview)) as Map<String, dynamic>;
  (candOverview['summary'] as Map<String, dynamic>)['draw_call_count'] = 3;
  ((candOverview['render_passes'] as List)[0] as Map<String, dynamic>)['draw_count'] = 3;
  final diff = diffOverviews(overview, candOverview);
  final diffHtml = html_report.renderDiffHtmlReport(
    diff,
    baselineDumpDir: dumpA.path,
    candidateDumpDir: dumpB.path,
    heatmapDir: heatDir.path,
  );
  _expect(diffHtml.contains('cmp-range'), 'diff HTML missing interactive slider control');
  _expect(diffHtml.contains('class="slider-base" alt="Baseline EntityPass" style="clip-path:inset(0 50% 0 0)"'), 'slider baseline must clip right side');
  _expect(diffHtml.contains('class="slider-cand" alt="Candidate EntityPass" style="clip-path:inset(0 0 0 50%)"'), 'slider candidate must clip left side');
  _expect(diffHtml.contains('Diff Heatmap (pass_00_heatmap.png)'), 'crop sidecar must not clobber heatmap');
  _expect(diffHtml.contains('MATCHED'), 'diff HTML missing matched pass badge');
  final b64Matches = 'data:image/png;base64,'.allMatches(diffHtml).length;
  _expect(b64Matches == 3, 'expected 3 base64 PNGs (base+cand+heatmap, no slider dupes), got $b64Matches');

  // Pixel-history HTML with crosshair overlay at (18.5, 27.5) and multi-marker chain.
  final ph = <String, dynamic>{
    'schema_version': 1,
    'backend': 'renderdoc',
    'capture_path': '/tmp/frame.rdc',
    'x': 18,
    'y': 27,
    'reference_eid': 20,
    'texture': {'id': 'ResourceId::524', 'name': 'Swapchain <RT>'},
    'events': [
      {
        'eid': 10,
        'name': 'vkCmdDraw()',
        'markers': ['Root <Pass>', 'Intersect Clip'],
        'passed': false,
        'failed_reasons': {
          'scissor': false,
          'backface': false,
          'depth_clip': false,
          'depth_test': false,
          'stencil_test': true,
          'shader_discard': false,
          'sample_masked': false,
        },
        'pre_mod': {'rgba': [0.0, 0.0, 0.0, 0.0], 'depth': null, 'stencil': null},
        'shader_out': {'rgba': [1.0, 0.0, 0.0, 1.0], 'depth': 0.5},
        'post_mod': {'rgba': [0.0, 0.0, 0.0, 0.0], 'depth': 1.0, 'stencil': 0},
      },
      {
        'eid': 20,
        'name': 'vkCmdDraw()',
        'markers': ['Solid Fill'],
        'passed': true,
        'failed_reasons': {'stencil_test': false},
        'pre_mod': {'rgba': [0.0, 0.0, 0.0, 0.0], 'depth': 1.0, 'stencil': 1},
        'shader_out': {'rgba': [0.2, 0.6, 1.0, 1.0], 'depth': 0.4},
        'post_mod': {'rgba': [0.2, 0.6, 1.0, 1.0], 'depth': 0.4, 'stencil': 1},
      },
    ],
  };
  final phHtml = html_report.renderPixelHistoryHtmlReport(
    ph,
    imagePath: pngA.path,
  );
  _expect(phHtml.contains('data-crosshair-x="18"'), 'pixel-history HTML missing crosshair x');
  _expect(phHtml.contains('data-crosshair-y="27"'), 'pixel-history HTML missing crosshair y');
  _expect(phHtml.contains('viewBox="0 0 64 48"'), 'pixel-history SVG viewBox should match PNG dimensions');
  _expect(phHtml.contains('cx="18.5" cy="27.5"'), 'pixel-history crosshair reticle should center on pixel');
  _expect(phHtml.contains('Root &lt;Pass&gt; &rsaquo; Intersect Clip'), 'multi-marker chain must not double-escape &rsaquo;');
  _expect(!phHtml.contains('&amp;rsaquo;'), 'double-escaped &amp;rsaquo; found');
  _expect(phHtml.contains('stencil_test'), 'pixel-history HTML missing failed stencil_test badge');
  _expect(phHtml.contains('Swapchain &lt;RT&gt;'), 'pixel-history texture name must be escaped');

  // CLI end-to-end: `report` subcommand, unrecognized JSON rejection, and missing --image failure.
  final ovJsonPath = '${htmlDir.path}/overview.json';
  final phJsonPath = '${htmlDir.path}/pixel_history.json';
  final badJsonPath = '${htmlDir.path}/bad.json';
  final ovOutHtml = '${htmlDir.path}/overview.html';
  final phOutHtml = '${htmlDir.path}/pixel_history.html';
  File(ovJsonPath).writeAsStringSync(jsonEncode(overview));
  File(phJsonPath).writeAsStringSync(jsonEncode(ph));
  File(badJsonPath).writeAsStringSync('{}');

  final ovProc = await Process.run(
    Platform.resolvedExecutable,
    [frameDebugScript, 'report', ovJsonPath, '--dump-dir', dumpA.path, '--html-out', ovOutHtml],
  );
  _expect(
    ovProc.exitCode == 0 && File(ovOutHtml).existsSync(),
    'CLI report overview failed: ${ovProc.stderr}',
  );

  final phProc = await Process.run(
    Platform.resolvedExecutable,
    [frameDebugScript, 'report', phJsonPath, '--image', pngA.path, '--html-out', phOutHtml],
  );
  _expect(
    phProc.exitCode == 0 && File(phOutHtml).existsSync(),
    'CLI report pixel-history failed: ${phProc.stderr}',
  );

  final badJsonProc = await Process.run(
    Platform.resolvedExecutable,
    [frameDebugScript, 'report', badJsonPath, '--html-out', '${htmlDir.path}/bad.html'],
  );
  _expect(badJsonProc.exitCode != 0, 'CLI report must reject unrecognized JSON');

  final missingImgProc = await Process.run(
    Platform.resolvedExecutable,
    [frameDebugScript, 'report', phJsonPath, '--image', '${htmlDir.path}/nope.png', '--html-out', '${htmlDir.path}/nope.html'],
  );
  _expect(missingImgProc.exitCode != 0, 'CLI report must fail fast on nonexistent --image');
}

Future<void> _testWindowsPortabilityHelpers() async {
  _expect(
    host_env.resolveUserHome(
          env: const {'HOME': '', 'USERPROFILE': r'C:\Users\dev'},
        ) ==
        r'C:\Users\dev',
    'resolveUserHome falls back to USERPROFILE when HOME is empty',
  );
  _expect(
    host_env.resolveUserHome(
          env: const {'HOME': '/home/dev', 'USERPROFILE': r'C:\Users\dev'},
        ) ==
        '/home/dev',
    'resolveUserHome prefers non-empty HOME',
  );
  _expect(
    host_env.prependPathEntry(
          r'C:\existing',
          r'C:\rd',
          isWindows: true,
        ) ==
        r'C:\rd;C:\existing',
    'prependPathEntry uses semicolon on Windows',
  );
  _expect(
    host_env.prependPathEntry('/existing', '/rd', isWindows: false) ==
        '/rd:/existing',
    'prependPathEntry uses colon on POSIX',
  );

  // resolvePythonCommand returns full resolved paths, wraps .bat shims, and skips failed probes.
  final winDirect = host_env.resolvePythonCommand(
    isWindows: true,
    whichLookup: (bin) => bin == 'python' ? r'C:\Python311\python.exe' : null,
  );
  _expect(
    winDirect.exe == r'C:\Python311\python.exe' && winDirect.prefixArgs.isEmpty,
    'Windows launches full resolved python.exe path (got ${winDirect.exe})',
  );
  final winBat = host_env.resolvePythonCommand(
    isWindows: true,
    whichLookup: (bin) => bin == 'python' ? r'C:\pyenv\shims\python.bat' : null,
  );
  _expect(
    winBat.exe == 'cmd.exe' &&
        winBat.prefixArgs.length == 3 &&
        winBat.prefixArgs[0] == '/d' &&
        winBat.prefixArgs[1] == '/c' &&
        winBat.prefixArgs[2] == r'C:\pyenv\shims\python.bat',
    'Windows wraps .bat Python shims via cmd.exe /d /c (got $winBat)',
  );
  final winSkipStub = host_env.resolvePythonCommand(
    isWindows: true,
    whichLookup: (bin) => switch (bin) {
      'python' => r'C:\WindowsApps\python.exe',
      'py' => r'C:\Windows\py.exe',
      _ => null,
    },
    probeVersion: (exe, _) => !exe.contains('WindowsApps'),
  );
  _expect(
    winSkipStub.exe == r'C:\Windows\py.exe' &&
        winSkipStub.prefixArgs.length == 1 &&
        winSkipStub.prefixArgs[0] == '-3',
    'Windows skips failing Store stub and falls back to resolved py.exe -3 (got $winSkipStub)',
  );
  final posixPy = host_env.resolvePythonCommand(isWindows: false);
  _expect(
    posixPy.exe == 'python3' && posixPy.prefixArgs.isEmpty,
    'POSIX uses python3',
  );

  // buildRenderDocBridgeEnv sets PYTHONUTF8=1 and both VK_ICD_FILENAMES + VK_DRIVER_FILES.
  final icdPath = File(
    '${Directory.systemTemp.path}${Platform.pathSeparator}vk_swiftshader_icd.json',
  ).absolute.path;
  final bridgeEnv = host_env.buildRenderDocBridgeEnv(
    baseEnv: const {'HOME': '/tmp/none'},
    icdPath: icdPath,
    isWindows: false,
  );
  _expect(
    bridgeEnv['PYTHONUTF8'] == '1' &&
        bridgeEnv['VK_ICD_FILENAMES'] == icdPath &&
        bridgeEnv['VK_DRIVER_FILES'] == icdPath,
    'buildRenderDocBridgeEnv sets PYTHONUTF8 and both Vulkan ICD env vars',
  );

  // Verify renderdoc_bridge.py Windows pymodules/ parent layout and DLL deduplication.
  final scriptDir = File.fromUri(Platform.script).parent.path;
  final adaptersDir = '$scriptDir${Platform.pathSeparator}adapters';
  final pyTmp = Directory.systemTemp.createTempSync('rd_win_layout_');
  try {
    final sep = Platform.pathSeparator;
    final releaseDir = '${pyTmp.path}${sep}x64${sep}Release';
    final pyModules = Directory('$releaseDir${sep}pymodules')
      ..createSync(recursive: true);
    File('$releaseDir${sep}renderdoc.dll').writeAsStringSync('stub');
    final checkScript = File('${pyTmp.path}${sep}check_layout.py')
      ..writeAsStringSync('''
import os, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import renderdoc_bridge as rb
rb._is_windows = lambda: True
added = []
rb.os.add_dll_directory = lambda p: (added.append(p), p)[1]
os.environ["RENDERDOC_PYTHON_DIR"] = sys.argv[2]
os.environ["PYTHONPATH"] = sys.argv[2]
rb._register_windows_dll_dirs()
rb._register_windows_dll_dirs()
assert len(added) == 1, f"expected 1 deduplicated DLL dir, got {added}"
assert Path(added[0]).name == "Release", f"expected parent Release dir, got {added}"
class FakeRd:
  __file__ = str(Path(sys.argv[2]) / "renderdoc.pyd")
found = rb._find_librenderdoc(FakeRd())
assert found is not None and found.name == "renderdoc.dll", f"expected renderdoc.dll, got {found}"
''');
    final pyCmd = host_env.resolvePythonCommand(isWindows: Platform.isWindows);
    final pyRes = await Process.run(pyCmd.exe, <String>[
      ...pyCmd.prefixArgs,
      '-B',
      checkScript.path,
      adaptersDir,
      pyModules.path,
    ]);
    _expect(
      pyRes.exitCode == 0,
      'renderdoc_bridge.py Windows pymodules layout test failed: ${pyRes.stderr}',
    );
  } finally {
    pyTmp.deleteSync(recursive: true);
  }
}
