#!/usr/bin/env dart
// Zero-dependency self-test for diff_images.dart.

import 'dart:io';
import 'dart:typed_data';

final Uint32List _crcTable = () {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c;
  }
  return table;
}();

int _crc32(List<int> bytes) {
  var c = 0xffffffff;
  for (final b in bytes) {
    c = _crcTable[(c ^ b) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

void _writeUint32BE(BytesBuilder out, int v) {
  out.addByte((v >>> 24) & 0xff);
  out.addByte((v >>> 16) & 0xff);
  out.addByte((v >>> 8) & 0xff);
  out.addByte(v & 0xff);
}

void _writeRawPng({
  required String path,
  required int width,
  required int height,
  required int colorType,
  required int bpp,
  required Uint8List pixels,
  int filterType = 0,
}) {
  final stride = width * bpp;
  final raw = Uint8List(height * (stride + 1));
  for (var y = 0; y < height; y++) {
    final rowOff = y * (stride + 1);
    raw[rowOff] = filterType;
    for (var x = 0; x < stride; x++) {
      final cur = pixels[y * stride + x];
      final a = x >= bpp ? pixels[y * stride + x - bpp] : 0;
      final b = y > 0 ? pixels[(y - 1) * stride + x] : 0;
      if (filterType == 0) {
        raw[rowOff + 1 + x] = cur;
      } else if (filterType == 1) {
        raw[rowOff + 1 + x] = (cur - a) & 0xff;
      } else if (filterType == 2) {
        raw[rowOff + 1 + x] = (cur - b) & 0xff;
      } else {
        throw ArgumentError('Unsupported test filterType: $filterType');
      }
    }
  }
  final compressed = zlib.encode(raw);

  void writeChunk(BytesBuilder out, String type, List<int> payload) {
    final typeBytes = type.codeUnits;
    _writeUint32BE(out, payload.length);
    out.add(typeBytes);
    out.add(payload);
    final crcIn = Uint8List(4 + payload.length);
    crcIn.setRange(0, 4, typeBytes);
    crcIn.setRange(4, 4 + payload.length, payload);
    _writeUint32BE(out, _crc32(crcIn));
  }

  final out = BytesBuilder()..add(const [137, 80, 78, 71, 13, 10, 26, 10]);
  final ihdr = BytesBuilder();
  _writeUint32BE(ihdr, width);
  _writeUint32BE(ihdr, height);
  ihdr.add([8, colorType, 0, 0, 0]);
  writeChunk(out, 'IHDR', ihdr.takeBytes());
  writeChunk(out, 'IDAT', compressed);
  writeChunk(out, 'IEND', const []);
  File(path).writeAsBytesSync(out.takeBytes());
}

void _expect(bool condition, String message) {
  if (!condition) {
    stderr.writeln('FAIL: $message');
    exit(1);
  }
}

Future<ProcessResult> _runDiff(String scriptPath, List<String> args) {
  return Process.run(Platform.resolvedExecutable, [scriptPath, ...args]);
}

Future<void> main() async {
  final scriptDir = File.fromUri(Platform.script).parent.path;
  final diffScript = '$scriptDir${Platform.pathSeparator}diff_images.dart';
  final tmpDir = Directory.systemTemp.createTempSync('pixel_diff_test_');

  try {
    // 1. Identical RGBA PNGs (filter 0 vs filter 1 Sub) -> exit 0.
    final pxA = Uint8List(4 * 4 * 4);
    for (var i = 0; i < pxA.length; i += 4) {
      pxA[i] = 10;
      pxA[i + 1] = 20;
      pxA[i + 2] = 30;
      pxA[i + 3] = 255;
    }
    final baseRgba = '${tmpDir.path}/base_rgba.png';
    final subRgba = '${tmpDir.path}/sub_rgba.png';
    _writeRawPng(
      path: baseRgba,
      width: 4,
      height: 4,
      colorType: 6,
      bpp: 4,
      pixels: pxA,
      filterType: 0,
    );
    _writeRawPng(
      path: subRgba,
      width: 4,
      height: 4,
      colorType: 6,
      bpp: 4,
      pixels: pxA,
      filterType: 1,
    );

    final rIdentical = await _runDiff(
      diffScript,
      ['--baseline', baseRgba, '--candidate', subRgba],
    );
    _expect(
      rIdentical.exitCode == 0 &&
          (rIdentical.stdout as String).contains('Mismatched Pixels: 0 / 16'),
      'Expected identical Sub-filtered RGBA PNGs to pass: ${rIdentical.stdout} ${rIdentical.stderr}',
    );

    // 2. Single-pixel delta of 5 at (2, 1) -> exit 1 at threshold 0, exit 0 at threshold 5.
    final pxB = Uint8List.fromList(pxA);
    final idx = (1 * 4 + 2) * 4;
    pxB[idx] = 15; // R: 10 -> 15 (delta 5)
    final candRgba = '${tmpDir.path}/cand_rgba.png';
    _writeRawPng(
      path: candRgba,
      width: 4,
      height: 4,
      colorType: 6,
      bpp: 4,
      pixels: pxB,
      filterType: 2,
    );

    final diffOut = '${tmpDir.path}/heatmap.png';
    final rFail = await _runDiff(diffScript, [
      '--baseline',
      baseRgba,
      '--candidate',
      candRgba,
      '--diff',
      diffOut,
      '--crop',
      '1,1,4,3',
    ]);
    final outFail = rFail.stdout as String;
    _expect(
      rFail.exitCode == 1 &&
          outFail.contains('Region Size:       3x2 (6 px)') &&
          outFail.contains('Mismatched Pixels: 1 / 6') &&
          outFail.contains('Max Channel Delta: 5') &&
          outFail.contains('Diff Bounding Box: x=[1..1], y=[0..0]'),
      'Unexpected mismatch output: $outFail ${rFail.stderr}',
    );
    _expect(File(diffOut).existsSync(), 'Missing heatmap PNG');
    _expect(
      File('${tmpDir.path}/heatmap_baseline_crop.png').existsSync(),
      'Missing cropped baseline PNG',
    );
    _expect(
      File('${tmpDir.path}/heatmap_candidate_crop.png').existsSync(),
      'Missing cropped candidate PNG',
    );

    final rThresh = await _runDiff(diffScript, [
      '--baseline',
      baseRgba,
      '--candidate',
      candRgba,
      '--threshold',
      '5',
    ]);
    _expect(
      rThresh.exitCode == 0,
      'Expected threshold 5 to pass: ${rThresh.stdout}',
    );

    // 3. RGB (color type 2) compared against equivalent RGBA (color type 6) -> exit 0.
    final pxRgb = Uint8List(4 * 4 * 3);
    for (var i = 0; i < pxRgb.length; i += 3) {
      pxRgb[i] = 10;
      pxRgb[i + 1] = 20;
      pxRgb[i + 2] = 30;
    }
    final rgbPath = '${tmpDir.path}/base_rgb.png';
    _writeRawPng(
      path: rgbPath,
      width: 4,
      height: 4,
      colorType: 2,
      bpp: 3,
      pixels: pxRgb,
    );
    final rRgb = await _runDiff(
      diffScript,
      ['--baseline', baseRgba, '--candidate', rgbPath],
    );
    _expect(
      rRgb.exitCode == 0,
      'Expected RGB and RGBA with identical colors to pass: ${rRgb.stdout} ${rRgb.stderr}',
    );

    // 4. Verify generated heatmap PNG can itself be decoded back by diff_images.dart.
    final rRoundTrip = await _runDiff(
      diffScript,
      ['--baseline', diffOut, '--candidate', diffOut],
    );
    _expect(
      rRoundTrip.exitCode == 0,
      'Generated heatmap PNG failed round-trip decode: ${rRoundTrip.stderr}',
    );

    stdout.writeln('All pixel-diff-images self-tests passed.');
  } finally {
    tmpDir.deleteSync(recursive: true);
  }
}
