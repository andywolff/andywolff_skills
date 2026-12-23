#!/usr/bin/env dart
// Standalone, zero-dependency visual differential comparator for PNG images.
// Runs identically on Linux, macOS, and Windows using only dart:io zlib.
//
// Usage:
//   dart diff_images.dart --baseline <file> --candidate <file> [options]
//
// Options:
//   --baseline <path>    Path to baseline reference PNG (required)
//   --candidate <path>   Path to candidate PNG (required)
//   --diff <path>        Output path for visual diff heatmap PNG
//   --crop <l,t,r,b>     Crop coordinates: left,top,right,bottom
//   --threshold <delta>  Max channel delta tolerance before mismatch (default: 0)

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

class RgbaImage {
  RgbaImage(this.width, this.height, this.rgba);
  final int width;
  final int height;
  final Uint8List rgba;
}

class PixelDiffResult {
  const PixelDiffResult({
    required this.width,
    required this.height,
    required this.baselineWidth,
    required this.baselineHeight,
    required this.candidateWidth,
    required this.candidateHeight,
    required this.mismatchedPixels,
    required this.totalPixels,
    required this.maxDelta,
    required this.minX,
    required this.maxX,
    required this.minY,
    required this.maxY,
    required this.diffPixels,
    required this.baselineCrop,
    required this.candidateCrop,
  });

  final int width;
  final int height;
  final int baselineWidth;
  final int baselineHeight;
  final int candidateWidth;
  final int candidateHeight;
  final int mismatchedPixels;
  final int totalPixels;
  final int maxDelta;
  final int minX;
  final int maxX;
  final int minY;
  final int maxY;
  final Uint8List diffPixels;
  final Uint8List baselineCrop;
  final Uint8List candidateCrop;

  bool get dimensionsDiffer =>
      baselineWidth != candidateWidth || baselineHeight != candidateHeight;

  double get diffPercent =>
      totalPixels == 0 ? 0.0 : (mismatchedPixels / totalPixels) * 100.0;
}

final Uint32List _crcTable = _buildCrcTable();

Uint32List _buildCrcTable() {
  final table = Uint32List(256);
  for (var n = 0; n < 256; n++) {
    var c = n;
    for (var k = 0; k < 8; k++) {
      c = (c & 1) != 0 ? (0xedb88320 ^ (c >>> 1)) : (c >>> 1);
    }
    table[n] = c;
  }
  return table;
}

int _crc32(List<int> bytes, [int initial = 0xffffffff]) {
  var c = initial;
  for (var i = 0; i < bytes.length; i++) {
    c = _crcTable[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) & 0xffffffff;
}

int _readUint32BE(Uint8List data, int offset) {
  return ((data[offset] << 24) |
          (data[offset + 1] << 16) |
          (data[offset + 2] << 8) |
          data[offset + 3]) &
      0xffffffff;
}

void _writeUint32BE(BytesBuilder out, int value) {
  out.addByte((value >>> 24) & 0xff);
  out.addByte((value >>> 16) & 0xff);
  out.addByte((value >>> 8) & 0xff);
  out.addByte(value & 0xff);
}

int _paethPredictor(int a, int b, int c) {
  final p = a + b - c;
  final pa = (p - a).abs();
  final pb = (p - b).abs();
  final pc = (p - c).abs();
  if (pa <= pb && pa <= pc) return a;
  if (pb <= pc) return b;
  return c;
}

RgbaImage decodePng(String path) {
  final data = File(path).readAsBytesSync();
  const sig = [137, 80, 78, 71, 13, 10, 26, 10];
  if (data.length < 8) {
    throw FormatException('File too small to be PNG: $path');
  }
  for (var i = 0; i < 8; i++) {
    if (data[i] != sig[i]) {
      throw FormatException('Not a valid PNG signature: $path');
    }
  }

  var width = 0;
  var height = 0;
  var bitDepth = 0;
  var colorType = 0;
  var interlace = 0;
  Uint8List? palette;
  Uint8List? trns;
  final idatBuilder = BytesBuilder(copy: false);

  var offset = 8;
  while (offset + 12 <= data.length) {
    final length = _readUint32BE(data, offset);
    final type = String.fromCharCodes(data.sublist(offset + 4, offset + 8));
    final chunkStart = offset + 8;
    final chunkEnd = chunkStart + length;
    if (chunkEnd + 4 > data.length) {
      throw FormatException('Truncated PNG chunk $type in $path');
    }
    if (type == 'IHDR') {
      width = _readUint32BE(data, chunkStart);
      height = _readUint32BE(data, chunkStart + 4);
      bitDepth = data[chunkStart + 8];
      colorType = data[chunkStart + 9];
      interlace = data[chunkStart + 12];
    } else if (type == 'PLTE') {
      palette = Uint8List.sublistView(data, chunkStart, chunkEnd);
    } else if (type == 'tRNS') {
      trns = Uint8List.sublistView(data, chunkStart, chunkEnd);
    } else if (type == 'IDAT') {
      idatBuilder.add(Uint8List.sublistView(data, chunkStart, chunkEnd));
    } else if (type == 'IEND') {
      break;
    }
    offset = chunkEnd + 4;
  }

  if (width <= 0 || height <= 0) {
    throw FormatException('Missing or invalid IHDR in $path');
  }
  if (bitDepth != 8) {
    throw UnsupportedError('Unsupported PNG bit depth $bitDepth in $path (only 8-bit supported)');
  }
  if (interlace != 0) {
    throw UnsupportedError('Interlaced PNG is not supported: $path');
  }

  final int bpp;
  switch (colorType) {
    case 0:
      bpp = 1; // Grayscale
    case 2:
      bpp = 3; // RGB
    case 3:
      bpp = 1; // Indexed
    case 4:
      bpp = 2; // Grayscale + Alpha
    case 6:
      bpp = 4; // RGBA
    default:
      throw UnsupportedError('Unsupported PNG color type $colorType in $path');
  }

  final raw = Uint8List.fromList(zlib.decode(idatBuilder.takeBytes()));
  final stride = width * bpp;
  if (raw.length < height * (stride + 1)) {
    throw FormatException('Decompressed PNG data too short in $path');
  }

  final recon = Uint8List(height * stride);
  for (var y = 0; y < height; y++) {
    final filterType = raw[y * (stride + 1)];
    final srcRow = y * (stride + 1) + 1;
    final dstRow = y * stride;
    final prevRow = (y - 1) * stride;

    for (var x = 0; x < stride; x++) {
      final filt = raw[srcRow + x];
      final a = x >= bpp ? recon[dstRow + x - bpp] : 0;
      final b = y > 0 ? recon[prevRow + x] : 0;
      final c = (x >= bpp && y > 0) ? recon[prevRow + x - bpp] : 0;

      int val;
      switch (filterType) {
        case 0:
          val = filt;
        case 1:
          val = (filt + a) & 0xff;
        case 2:
          val = (filt + b) & 0xff;
        case 3:
          val = (filt + ((a + b) >> 1)) & 0xff;
        case 4:
          val = (filt + _paethPredictor(a, b, c)) & 0xff;
        default:
          throw FormatException('Unknown PNG filter type $filterType in $path');
      }
      recon[dstRow + x] = val;
    }
  }

  final rgba = Uint8List(width * height * 4);
  if (colorType == 6) {
    rgba.setAll(0, recon);
  } else if (colorType == 2) {
    for (var i = 0, j = 0; i < recon.length; i += 3, j += 4) {
      rgba[j] = recon[i];
      rgba[j + 1] = recon[i + 1];
      rgba[j + 2] = recon[i + 2];
      rgba[j + 3] = 255;
    }
  } else if (colorType == 0) {
    for (var i = 0, j = 0; i < recon.length; i++, j += 4) {
      final g = recon[i];
      rgba[j] = g;
      rgba[j + 1] = g;
      rgba[j + 2] = g;
      rgba[j + 3] = 255;
    }
  } else if (colorType == 4) {
    for (var i = 0, j = 0; i < recon.length; i += 2, j += 4) {
      final g = recon[i];
      rgba[j] = g;
      rgba[j + 1] = g;
      rgba[j + 2] = g;
      rgba[j + 3] = recon[i + 1];
    }
  } else if (colorType == 3) {
    if (palette == null) {
      throw FormatException('Indexed PNG missing PLTE chunk: $path');
    }
    for (var i = 0, j = 0; i < recon.length; i++, j += 4) {
      final idx = recon[i];
      rgba[j] = palette[idx * 3];
      rgba[j + 1] = palette[idx * 3 + 1];
      rgba[j + 2] = palette[idx * 3 + 2];
      rgba[j + 3] = (trns != null && idx < trns.length) ? trns[idx] : 255;
    }
  }

  return RgbaImage(width, height, rgba);
}

Uint8List encodePngBytes(int width, int height, Uint8List rgba) {
  final rowStride = width * 4;
  final raw = Uint8List(height * (rowStride + 1));
  for (var y = 0; y < height; y++) {
    raw[y * (rowStride + 1)] = 0; // Filter type 0 (None)
    raw.setRange(
      y * (rowStride + 1) + 1,
      y * (rowStride + 1) + 1 + rowStride,
      rgba,
      y * rowStride,
    );
  }
  final compressed = zlib.encode(raw);

  void writeChunk(BytesBuilder out, String type, List<int> payload) {
    final typeBytes = type.codeUnits;
    _writeUint32BE(out, payload.length);
    out.add(typeBytes);
    out.add(payload);
    final crcInput = Uint8List(4 + payload.length);
    crcInput.setRange(0, 4, typeBytes);
    crcInput.setRange(4, 4 + payload.length, payload);
    _writeUint32BE(out, _crc32(crcInput));
  }

  final out = BytesBuilder();
  out.add(const [137, 80, 78, 71, 13, 10, 26, 10]);

  final ihdr = BytesBuilder();
  _writeUint32BE(ihdr, width);
  _writeUint32BE(ihdr, height);
  ihdr.add(const [8, 6, 0, 0, 0]);
  writeChunk(out, 'IHDR', ihdr.takeBytes());
  writeChunk(out, 'IDAT', compressed);
  writeChunk(out, 'IEND', const []);
  return out.takeBytes();
}

void writePng(int width, int height, Uint8List rgba, String outputPath) {
  final outFile = File(outputPath);
  outFile.parent.createSync(recursive: true);
  outFile.writeAsBytesSync(encodePngBytes(width, height, rgba));
}

PixelDiffResult compareImages(
  RgbaImage img1,
  RgbaImage img2, {
  int? cropLeft,
  int? cropTop,
  int? cropRight,
  int? cropBottom,
  int threshold = 0,
}) {
  final minW = math.min(img1.width, img2.width);
  final minH = math.min(img1.height, img2.height);
  final cropL = (cropLeft ?? 0).clamp(0, minW);
  final cropT = (cropTop ?? 0).clamp(0, minH);
  final cropR = (cropRight ?? minW).clamp(cropL, minW);
  final cropB = (cropBottom ?? minH).clamp(cropT, minH);

  final regionW = cropR - cropL;
  final regionH = cropB - cropT;
  if (regionW <= 0 || regionH <= 0) {
    throw ArgumentError('Invalid crop region: ${regionW}x$regionH');
  }

  final diffPixels = Uint8List(regionW * regionH * 4);
  final baselineCrop = Uint8List(regionW * regionH * 4);
  final candidateCrop = Uint8List(regionW * regionH * 4);

  var totalDiffCount = 0;
  var maxDelta = 0;
  var minX = regionW;
  var maxX = -1;
  var minY = regionH;
  var maxY = -1;

  for (var y = 0; y < regionH; y++) {
    final srcY = cropT + y;
    final dstRow = y * regionW * 4;
    final src1Row = srcY * img1.width * 4;
    final src2Row = srcY * img2.width * 4;

    for (var x = 0; x < regionW; x++) {
      final srcX = cropL + x;
      final s1 = src1Row + srcX * 4;
      final s2 = src2Row + srcX * 4;
      final d = dstRow + x * 4;

      final r1 = img1.rgba[s1];
      final g1 = img1.rgba[s1 + 1];
      final b1 = img1.rgba[s1 + 2];
      final a1 = img1.rgba[s1 + 3];

      final r2 = img2.rgba[s2];
      final g2 = img2.rgba[s2 + 1];
      final b2 = img2.rgba[s2 + 2];
      final a2 = img2.rgba[s2 + 3];

      baselineCrop[d] = r1;
      baselineCrop[d + 1] = g1;
      baselineCrop[d + 2] = b1;
      baselineCrop[d + 3] = a1;

      candidateCrop[d] = r2;
      candidateCrop[d + 1] = g2;
      candidateCrop[d + 2] = b2;
      candidateCrop[d + 3] = a2;

      final delta = math.max(
        math.max((r1 - r2).abs(), (g1 - g2).abs()),
        math.max((b1 - b2).abs(), (a1 - a2).abs()),
      );
      if (delta > maxDelta) maxDelta = delta;

      if (delta > threshold) {
        totalDiffCount++;
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;

        diffPixels[d] = 255;
        diffPixels[d + 1] = 0;
        diffPixels[d + 2] = 128;
        diffPixels[d + 3] = 255;
      } else {
        final gray = ((r1 + g1 + b1) / 3).round();
        diffPixels[d] = gray;
        diffPixels[d + 1] = gray;
        diffPixels[d + 2] = gray;
        diffPixels[d + 3] = 60;
      }
    }
  }

  return PixelDiffResult(
    width: regionW,
    height: regionH,
    baselineWidth: img1.width,
    baselineHeight: img1.height,
    candidateWidth: img2.width,
    candidateHeight: img2.height,
    mismatchedPixels: totalDiffCount,
    totalPixels: regionW * regionH,
    maxDelta: maxDelta,
    minX: minX,
    maxX: maxX,
    minY: minY,
    maxY: maxY,
    diffPixels: diffPixels,
    baselineCrop: baselineCrop,
    candidateCrop: candidateCrop,
  );
}

void main(List<String> args) {
  String? baselinePath;
  String? candidatePath;
  String? diffPath;
  String? cropStr;
  var threshold = 0;

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    String nextVal(String flag) {
      if (i + 1 >= args.length) {
        stderr.writeln('Error: Missing value for $flag');
        exit(2);
      }
      return args[++i];
    }

    if (arg == '--baseline') {
      baselinePath = nextVal(arg);
    } else if (arg.startsWith('--baseline=')) {
      baselinePath = arg.substring('--baseline='.length);
    } else if (arg == '--candidate') {
      candidatePath = nextVal(arg);
    } else if (arg.startsWith('--candidate=')) {
      candidatePath = arg.substring('--candidate='.length);
    } else if (arg == '--diff') {
      diffPath = nextVal(arg);
    } else if (arg.startsWith('--diff=')) {
      diffPath = arg.substring('--diff='.length);
    } else if (arg == '--crop') {
      cropStr = nextVal(arg);
    } else if (arg.startsWith('--crop=')) {
      cropStr = arg.substring('--crop='.length);
    } else if (arg == '--threshold') {
      threshold = int.parse(nextVal(arg));
    } else if (arg.startsWith('--threshold=')) {
      threshold = int.parse(arg.substring('--threshold='.length));
    } else if (arg == '--help' || arg == '-h') {
      stdout.writeln(
        'Usage: dart diff_images.dart --baseline <png> --candidate <png> '
        '[--diff <png>] [--crop l,t,r,b] [--threshold <int>]',
      );
      exit(0);
    } else {
      stderr.writeln('Error: Unknown argument: $arg');
      exit(2);
    }
  }

  if (baselinePath == null || candidatePath == null) {
    stderr.writeln('Error: --baseline and --candidate are required.');
    exit(2);
  }
  if (!File(baselinePath).existsSync()) {
    stderr.writeln('Error: Baseline image not found: $baselinePath');
    exit(1);
  }
  if (!File(candidatePath).existsSync()) {
    stderr.writeln('Error: Candidate image not found: $candidatePath');
    exit(1);
  }

  final img1 = decodePng(baselinePath);
  final img2 = decodePng(candidatePath);

  if (img1.width != img2.width || img1.height != img2.height) {
    stdout.writeln(
      'Warning: Dimensions differ! '
      'Baseline: ${img1.width}x${img1.height}, '
      'Candidate: ${img2.width}x${img2.height}',
    );
  }

  int? cropL;
  int? cropT;
  int? cropR;
  int? cropB;
  if (cropStr != null) {
    final parts = cropStr.split(',').map((s) => int.tryParse(s.trim())).toList();
    if (parts.length != 4 || parts.any((p) => p == null)) {
      stderr.writeln('Error: --crop must be 4 integers: left,top,right,bottom');
      exit(2);
    }
    cropL = parts[0];
    cropT = parts[1];
    cropR = parts[2];
    cropB = parts[3];
  }

  late final PixelDiffResult res;
  try {
    res = compareImages(
      img1,
      img2,
      cropLeft: cropL,
      cropTop: cropT,
      cropRight: cropR,
      cropBottom: cropB,
      threshold: threshold,
    );
  } on ArgumentError catch (e) {
    stderr.writeln('Error: ${e.message}');
    exit(2);
  }

  stdout.writeln('------------------------------------------------------------');
  stdout.writeln('Visual Differential Results:');
  stdout.writeln(
    '  Region Size:       ${res.width}x${res.height} (${res.totalPixels} px)',
  );
  stdout.writeln(
    '  Mismatched Pixels: ${res.mismatchedPixels} / ${res.totalPixels} (${res.diffPercent.toStringAsFixed(2)}%)',
  );
  stdout.writeln('  Max Channel Delta: ${res.maxDelta}');
  if (res.mismatchedPixels > 0) {
    stdout.writeln(
      '  Diff Bounding Box: x=[${res.minX}..${res.maxX}], y=[${res.minY}..${res.maxY}]',
    );
  }
  stdout.writeln('------------------------------------------------------------');

  if (diffPath != null && diffPath.isNotEmpty) {
    final basePath = diffPath.endsWith('.png')
        ? diffPath.substring(0, diffPath.length - 4)
        : diffPath;
    writePng(res.width, res.height, res.diffPixels, diffPath);
    stdout.writeln('Diff heatmap saved to: $diffPath');

    if (cropStr != null) {
      final baseCropPath = '${basePath}_baseline_crop.png';
      final candCropPath = '${basePath}_candidate_crop.png';
      writePng(res.width, res.height, res.baselineCrop, baseCropPath);
      writePng(res.width, res.height, res.candidateCrop, candCropPath);
      stdout.writeln('Cropped baseline saved to: $baseCropPath');
      stdout.writeln('Cropped candidate saved to: $candCropPath');
    }
  }

  if (res.mismatchedPixels > 0) {
    stdout.writeln('FAILED: Images differ.');
    exit(1);
  } else {
    stdout.writeln('PASSED: Images are visually identical.');
    exit(0);
  }
}
