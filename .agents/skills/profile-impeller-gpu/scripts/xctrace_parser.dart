// Pure-Dart parser and schema_version: 1 normalizer for Apple `xcrun xctrace`
// ("Metal System Trace") XML exports.
//
// Zero external dependencies (pure Dart, plus local trace_summary.dart).

import 'trace_summary.dart';

final RegExp _hexEntityRe = RegExp(r'&#x([0-9a-fA-F]+);');
final RegExp _decEntityRe = RegExp(r'&#([0-9]+);');
final RegExp _xmlAttrRe = RegExp(
  r'''([A-Za-z_][A-Za-z0-9_.:-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')''',
);
final RegExp _tocDurationRe = RegExp(r'<duration>([^<]+)</duration>');
final RegExp _tocTemplateRe = RegExp(r'<template-name>([^<]+)</template-name>');
final RegExp _tocDeviceRe = RegExp(r'<device\s+([^>]+?)/?>');
final RegExp _tocTableRe = RegExp(r'<table\s+([^>]+?)/?>');
final RegExp _schemaBlockRe = RegExp(r'<schema\b([^>]*)>([\s\S]*?)</schema>');
final RegExp _mnemonicRe = RegExp(r'<mnemonic>([^<]*)</mnemonic>');
final RegExp _whitespaceRe = RegExp(r'\s');
final RegExp _trailingPidRe = RegExp(r'\s*\(\d+\)$');
final RegExp _pidExtractRe = RegExp(r'\((\d+)\)$');

/// Parsed cell from an `xctrace export` XML table row.
class XctraceCell {
  const XctraceCell({
    this.rawValue = '',
    this.fmt = '',
    this.isSentinel = false,
  });

  final String rawValue;
  final String fmt;
  final bool isSentinel;

  /// Prefers human-readable `fmt` when present (e.g. process/thread names),
  /// falling back to raw text content.
  String get displayValue => fmt.isNotEmpty ? fmt : rawValue;

  /// Prefers raw numeric text content (e.g. nanosecond timestamps/durations),
  /// falling back to `fmt`.
  String get numericText => rawValue.isNotEmpty ? rawValue : fmt;

  int? get intValue => int.tryParse(numericText.trim());
  double? get doubleValue => double.tryParse(numericText.trim());
}

/// Parsed table of contents metadata from `xctrace export --toc`.
class XctraceToc {
  const XctraceToc({
    required this.durationSeconds,
    required this.schemas,
    this.devicePlatform,
    this.deviceModel,
    this.deviceName,
    this.osVersion,
    this.templateName,
  });

  final double durationSeconds;
  final Set<String> schemas;
  final String? devicePlatform;
  final String? deviceModel;
  final String? deviceName;
  final String? osVersion;
  final String? templateName;
}

/// Parsed `xctrace export --xpath ...` table.
class XctraceTable {
  const XctraceTable({
    required this.schemaName,
    required this.columns,
    required this.rows,
  });

  final String schemaName;
  final List<String> columns;
  final List<Map<String, XctraceCell>> rows;
}

/// Decodes standard XML character entities.
String decodeXmlEntities(String input) {
  if (!input.contains('&')) return input;
  return input
      .replaceAllMapped(_hexEntityRe, (m) {
        final code = int.tryParse(m.group(1)!, radix: 16);
        return code != null ? String.fromCharCode(code) : m.group(0)!;
      })
      .replaceAllMapped(_decEntityRe, (m) {
        final code = int.tryParse(m.group(1)!);
        return code != null ? String.fromCharCode(code) : m.group(0)!;
      })
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');
}

Map<String, String> _parseXmlAttributes(String attrText) {
  final attrs = <String, String>{};
  for (final m in _xmlAttrRe.allMatches(attrText)) {
    final key = m.group(1)!;
    final val = m.group(2) ?? m.group(3) ?? '';
    attrs[key] = decodeXmlEntities(val);
  }
  return attrs;
}

/// Finds the closing `>` of an XML tag starting at [ltIndex], ignoring any `>`
/// characters inside quoted attribute values.
int _findTagEnd(String text, int ltIndex) {
  String? quote;
  for (var i = ltIndex + 1; i < text.length; i++) {
    final ch = text[i];
    if (quote != null) {
      if (ch == quote) quote = null;
    } else if (ch == '"' || ch == "'") {
      quote = ch;
    } else if (ch == '>') {
      return i;
    }
  }
  return -1;
}

/// Parses `xctrace export --toc` XML into [XctraceToc].
XctraceToc parseXctraceToc(String tocXml) {
  final durationMatch = _tocDurationRe.firstMatch(tocXml);
  final durationSec = durationMatch != null
      ? (double.tryParse(durationMatch.group(1)!.trim()) ?? 0.0)
      : 0.0;

  final templateMatch = _tocTemplateRe.firstMatch(tocXml);

  String? devicePlatform;
  String? deviceModel;
  String? deviceName;
  String? osVersion;
  final deviceMatch = _tocDeviceRe.firstMatch(tocXml);
  if (deviceMatch != null) {
    final attrs = _parseXmlAttributes(deviceMatch.group(1)!);
    devicePlatform = attrs['platform'];
    deviceModel = attrs['model'];
    deviceName = attrs['name'];
    osVersion = attrs['os-version'];
  }

  final schemas = <String>{};
  for (final m in _tocTableRe.allMatches(tocXml)) {
    final attrs = _parseXmlAttributes(m.group(1)!);
    final schema = attrs['schema'];
    if (schema != null && schema.isNotEmpty) {
      schemas.add(schema);
    }
  }

  return XctraceToc(
    durationSeconds: durationSec,
    schemas: schemas,
    devicePlatform: devicePlatform,
    deviceModel: deviceModel,
    deviceName: deviceName,
    osVersion: osVersion,
    templateName: templateMatch != null
        ? decodeXmlEntities(templateMatch.group(1)!.trim())
        : null,
  );
}

class _OpenXmlElement {
  _OpenXmlElement({
    required this.tag,
    required this.id,
    required this.ref,
    required this.fmt,
  });

  final String tag;
  final String? id;
  final String? ref;
  final String fmt;
  final StringBuffer text = StringBuffer();
}

/// Parses an `xctrace export --xpath` XML document containing `<schema>` and
/// `<row>` elements, resolving `id` / `ref` deduplication across rows.
XctraceTable parseXctraceTableXml(String xmlText) {
  var schemaName = '';
  final columns = <String>[];

  final schemaMatch = _schemaBlockRe.firstMatch(xmlText);
  if (schemaMatch != null) {
    final attrs = _parseXmlAttributes(schemaMatch.group(1)!);
    schemaName = attrs['name'] ?? '';
    final schemaBody = schemaMatch.group(2)!;
    for (final colMatch in _mnemonicRe.allMatches(schemaBody)) {
      columns.add(decodeXmlEntities(colMatch.group(1)!.trim()));
    }
  }

  final idTable = <String, XctraceCell>{};
  final rows = <Map<String, XctraceCell>>[];

  var pos = schemaMatch != null ? schemaMatch.end : 0;
  final len = xmlText.length;

  while (pos < len) {
    final rowStart = xmlText.indexOf('<row>', pos);
    if (rowStart < 0) break;
    final rowEnd = xmlText.indexOf('</row>', rowStart + 5);
    if (rowEnd < 0) break;

    final rowContent = xmlText.substring(rowStart + 5, rowEnd);
    final cells = _parseRowCells(rowContent, idTable);
    if (cells.isNotEmpty) {
      final rowMap = <String, XctraceCell>{};
      for (var i = 0; i < columns.length && i < cells.length; i++) {
        rowMap[columns[i]] = cells[i];
      }
      rows.add(rowMap);
    }
    pos = rowEnd + 6;
  }

  return XctraceTable(
    schemaName: schemaName,
    columns: columns,
    rows: rows,
  );
}

List<XctraceCell> _parseRowCells(
  String rowContent,
  Map<String, XctraceCell> idTable,
) {
  final cells = <XctraceCell>[];
  final stack = <_OpenXmlElement>[];

  var i = 0;
  final len = rowContent.length;

  XctraceCell finalizeElement(_OpenXmlElement elem) {
    if (elem.tag == 'sentinel') {
      return const XctraceCell(isSentinel: true);
    }
    if (elem.ref != null && elem.ref!.isNotEmpty) {
      return idTable[elem.ref!] ?? const XctraceCell();
    }
    final cell = XctraceCell(
      rawValue: decodeXmlEntities(elem.text.toString()),
      fmt: elem.fmt,
    );
    if (elem.id != null && elem.id!.isNotEmpty) {
      idTable[elem.id!] = cell;
    }
    return cell;
  }

  while (i < len) {
    final lt = rowContent.indexOf('<', i);
    if (lt < 0) {
      if (stack.isNotEmpty) {
        stack.last.text.write(rowContent.substring(i));
      }
      break;
    }
    if (lt > i && stack.isNotEmpty) {
      stack.last.text.write(rowContent.substring(i, lt));
    }

    final gt = _findTagEnd(rowContent, lt);
    if (gt < 0) break;

    final inside = rowContent.substring(lt + 1, gt);
    i = gt + 1;

    if (inside.isEmpty || inside.startsWith('!') || inside.startsWith('?')) {
      continue;
    }

    if (inside.startsWith('/')) {
      if (stack.isNotEmpty) {
        final elem = stack.removeLast();
        final cell = finalizeElement(elem);
        if (stack.isEmpty) {
          cells.add(cell);
        }
      }
      continue;
    }

    final selfClosing = inside.endsWith('/');
    final header = selfClosing
        ? inside.substring(0, inside.length - 1).trim()
        : inside.trim();
    final spaceIdx = header.indexOf(_whitespaceRe);
    final tag = spaceIdx < 0 ? header : header.substring(0, spaceIdx);
    final attrPart = spaceIdx < 0 ? '' : header.substring(spaceIdx + 1);
    final attrs = attrPart.isEmpty
        ? const <String, String>{}
        : _parseXmlAttributes(attrPart);

    final elem = _OpenXmlElement(
      tag: tag,
      id: attrs['id'],
      ref: attrs['ref'],
      fmt: attrs['fmt'] ?? '',
    );

    if (selfClosing) {
      final cell = finalizeElement(elem);
      if (stack.isEmpty) {
        cells.add(cell);
      }
    } else {
      stack.add(elem);
    }
  }

  return cells;
}

/// Returns true if a process label like `"Runner (12345)"` matches [filter].
bool matchesXctraceProcess(String processDisplay, String? filter) {
  final trimmedFilter = filter?.trim() ?? '';
  if (trimmedFilter.isEmpty) return true;
  final lowerProc = processDisplay.trim().toLowerCase();
  if (lowerProc.isEmpty) return false;
  final lowerFilter = trimmedFilter.toLowerCase();

  final stripped = lowerProc.replaceFirst(_trailingPidRe, '').trim();
  if (stripped == lowerFilter || lowerProc == lowerFilter) return true;

  final pidMatch = _pidExtractRe.firstMatch(lowerProc);
  if (pidMatch != null && pidMatch.group(1) == lowerFilter) return true;

  return lowerProc.contains(lowerFilter);
}

Map<String, String> _buildCmdBufferProcessMap(XctraceTable? appIntervalsTable) {
  final cmdBufProcess = <String, String>{};
  if (appIntervalsTable == null) return cmdBufProcess;
  for (final row in appIntervalsTable.rows) {
    final cmdBufId = row['cmdbuffer-id']?.numericText.trim() ?? '';
    final proc = row['process']?.displayValue.trim() ?? '';
    if (cmdBufId.isNotEmpty && cmdBufId != '0' && proc.isNotEmpty) {
      cmdBufProcess.putIfAbsent(cmdBufId, () => proc);
    }
  }
  return cmdBufProcess;
}

List<Map<String, String>> _extractGpuStageRows(
  XctraceTable? gpuIntervalsTable,
  Map<String, String> cmdBufProcess,
  String? filter,
) {
  final rows = <Map<String, String>>[];
  if (gpuIntervalsTable == null) return rows;
  final hasFilter = filter != null && filter.isNotEmpty;

  for (final row in gpuIntervalsTable.rows) {
    final durNs = row['duration']?.intValue ?? 0;
    if (durNs <= 0) continue;

    final cmdBufId = row['cmdbuffer-id']?.numericText.trim() ?? '';
    var proc = row['process']?.displayValue.trim() ?? '';
    if (proc.isEmpty && cmdBufId.isNotEmpty) {
      proc = cmdBufProcess[cmdBufId] ?? '';
    }
    if (hasFilter && !matchesXctraceProcess(proc, filter)) continue;

    var stageName = row['channel-name']?.displayValue.trim() ?? '';
    if (stageName.isEmpty) {
      stageName = row['event-label']?.displayValue.trim() ?? '';
    }
    if (stageName.isEmpty) continue;

    final tsNs = row['start']?.intValue ?? 0;
    final subIdRaw = row['gpu-submission-id']?.numericText.trim() ?? '';
    final submissionId = (subIdRaw.isNotEmpty && subIdRaw != '0')
        ? subIdRaw
        : ((cmdBufId.isNotEmpty && cmdBufId != '0') ? cmdBufId : '');
    final renderTarget = row['channel-subtitle']?.displayValue.trim() ?? '';

    rows.add(<String, String>{
      'stage_name': stageName,
      'ts_ns': '$tsNs',
      'dur_ns': '$durNs',
      'submission_id': submissionId,
      'render_target': renderTarget,
    });
  }
  return rows;
}

List<Map<String, String>> _extractRasterSliceRows(
  XctraceTable? appIntervalsTable,
  String? filter,
) {
  if (appIntervalsTable == null) return const <Map<String, String>>[];
  final hasFilter = filter != null && filter.isNotEmpty;
  final rasterThreadRows = <Map<String, String>>[];
  final fallbackCmdBufRows = <Map<String, String>>[];

  for (final row in appIntervalsTable.rows) {
    final durNs = row['duration']?.intValue ?? 0;
    if (durNs <= 0) continue;

    final proc = row['process']?.displayValue.trim() ?? '';
    if (hasFilter && !matchesXctraceProcess(proc, filter)) continue;

    final encoderId = row['encoder-id']?.numericText.trim() ?? '';
    final label = row['event-label']?.displayValue.trim() ?? '';
    final isCommandBufferLevel = encoderId.isEmpty ||
        encoderId == '18446744073709551615' ||
        encoderId == '0xffffffffffffffff' ||
        label.startsWith('Command Buffer');
    if (!isCommandBufferLevel) continue;

    final thread = row['thread']?.displayValue.trim() ?? '';
    final tsNs = row['start']?.intValue ?? 0;
    final eventType = row['event-type']?.displayValue.trim() ?? '';
    final sliceName = eventType.isNotEmpty
        ? 'Metal $eventType'
        : (label.isNotEmpty ? label : 'Metal Command Buffer');

    final entry = <String, String>{
      'slice_name': sliceName,
      'ts_ns': '$tsNs',
      'dur_ns': '$durNs',
      'process_name': proc,
    };

    if (thread.toLowerCase().contains('.raster')) {
      rasterThreadRows.add(entry);
    } else {
      fallbackCmdBufRows.add(entry);
    }
  }
  return rasterThreadRows.isNotEmpty ? rasterThreadRows : fallbackCmdBufRows;
}

List<Map<String, String>> _extractFrameTimelineRows(
  XctraceTable? surfaceSwapTable,
  XctraceTable? compositorTable,
) {
  final rows = <Map<String, String>>[];
  if (surfaceSwapTable != null && surfaceSwapTable.rows.isNotEmpty) {
    int? prevTsNs;
    for (final row in surfaceSwapTable.rows) {
      final tsNs = row['timestamp']?.intValue ?? 0;
      final delayNs = row['delay']?.intValue ?? 0;
      final desiredNs = row['desired-presentation-time']?.intValue ?? 0;

      var durNs = delayNs;
      if (durNs <= 0 && prevTsNs != null && tsNs > prevTsNs) {
        durNs = tsNs - prevTsNs;
      }
      if (tsNs > 0) prevTsNs = tsNs;
      if (durNs <= 0) continue;

      // Normal ProMotion presentation jitter is ~1ms; flag > 4ms past desired
      // presentation time as a missed display deadline.
      final missedDeadline =
          desiredNs > 0 && tsNs > desiredNs && (tsNs - desiredNs) > 4000000;
      rows.add(<String, String>{
        'dur_ns': '$durNs',
        'jank_type': missedDeadline ? 'Display Deadline Missed' : 'None',
        'jank_tag': missedDeadline ? 'Self Jank' : 'No Jank',
      });
    }
    return rows;
  }

  if (compositorTable != null && compositorTable.rows.isNotEmpty) {
    for (final row in compositorTable.rows) {
      final durNs = row['duration']?.intValue ?? 0;
      if (durNs <= 0) continue;
      rows.add(<String, String>{
        'dur_ns': '$durNs',
        'jank_type': 'None',
        'jank_tag': 'No Jank',
      });
    }
  }
  return rows;
}

List<Map<String, String>> _extractGpuCounterRows({
  required XctraceTable? allocatedSizeTable,
  required XctraceTable? surfacesPerSecondTable,
  required XctraceTable? gpuCounterValueTable,
  required String? filter,
}) {
  final counters = <Map<String, String>>[];
  final hasFilter = filter != null && filter.isNotEmpty;

  if (allocatedSizeTable != null && allocatedSizeTable.rows.isNotEmpty) {
    final memValues = <double>[];
    for (final row in allocatedSizeTable.rows) {
      final proc = row['process']?.displayValue.trim() ?? '';
      if (hasFilter && !matchesXctraceProcess(proc, filter)) continue;
      final bytes = row['current-allocated-size']?.doubleValue;
      if (bytes != null && bytes >= 0) memValues.add(bytes);
    }
    if (memValues.isNotEmpty) {
      counters.add(_aggregateCounterRow(
        hasFilter ? 'GPU Memory (app)' : 'Metal Allocated Memory',
        'bytes',
        memValues,
      ));
    }
  }

  if (surfacesPerSecondTable != null && surfacesPerSecondTable.rows.isNotEmpty) {
    final fpsValues = <double>[];
    for (final row in surfacesPerSecondTable.rows) {
      final count = row['count']?.doubleValue;
      if (count != null && count >= 0) fpsValues.add(count);
    }
    if (fpsValues.isNotEmpty) {
      counters.add(_aggregateCounterRow(
        'Displayed Surfaces/sec',
        'fps',
        fpsValues,
      ));
    }
  }

  if (gpuCounterValueTable != null && gpuCounterValueTable.rows.isNotEmpty) {
    final byCounter = <String, List<double>>{};
    for (final row in gpuCounterValueTable.rows) {
      final name = (row['name'] ?? row['counter-name'] ?? row['label'])
              ?.displayValue
              .trim() ??
          '';
      final value = (row['value'] ?? row['counter-value'])?.doubleValue;
      if (name.isEmpty || value == null) continue;
      byCounter.putIfAbsent(name, () => <double>[]).add(value);
    }
    for (final entry in byCounter.entries) {
      counters.add(_aggregateCounterRow(entry.key, '', entry.value));
    }
  }

  return counters;
}

Map<String, String> _aggregateCounterRow(
  String name,
  String unit,
  List<double> values,
) {
  var minVal = values.first;
  var maxVal = values.first;
  var sum = 0.0;
  for (final v in values) {
    if (v < minVal) minVal = v;
    if (v > maxVal) maxVal = v;
    sum += v;
  }
  return <String, String>{
    'counter_name': name,
    'unit': unit,
    'sample_count': '${values.length}',
    'min_val': '$minVal',
    'avg_val': '${sum / values.length}',
    'max_val': '$maxVal',
  };
}

/// Normalizes parsed `Metal System Trace` tables into the canonical
/// `schema_version: 1` summary document (`backend: "xctrace"`).
Map<String, dynamic> buildXctraceSummary({
  required String tracePath,
  required double traceDurationMs,
  String? processFilter,
  XctraceTable? gpuIntervalsTable,
  XctraceTable? appIntervalsTable,
  XctraceTable? surfaceSwapTable,
  XctraceTable? compositorTable,
  XctraceTable? allocatedSizeTable,
  XctraceTable? surfacesPerSecondTable,
  XctraceTable? gpuCounterValueTable,
  int topSlowestCount = 10,
}) {
  final filter = processFilter?.trim();
  final cmdBufProcess = _buildCmdBufferProcessMap(appIntervalsTable);

  return buildTraceSummary(
    backend: 'xctrace',
    tracePath: tracePath,
    traceDurationMs: traceDurationMs,
    packageFilter: processFilter,
    gpuStageRows: _extractGpuStageRows(gpuIntervalsTable, cmdBufProcess, filter),
    rasterSliceRows: _extractRasterSliceRows(appIntervalsTable, filter),
    frameTimelineRows: _extractFrameTimelineRows(surfaceSwapTable, compositorTable),
    gpuCounterRows: _extractGpuCounterRows(
      allocatedSizeTable: allocatedSizeTable,
      surfacesPerSecondTable: surfacesPerSecondTable,
      gpuCounterValueTable: gpuCounterValueTable,
      filter: filter,
    ),
    topSlowestCount: topSlowestCount,
  );
}
