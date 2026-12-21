import 'dart:io';

void main(List<String> args) async {
  final outDir = _findOutDirectory();
  if (outDir == null) {
    stderr.writeln(
      'Error: Could not locate engine output directory (engine/src/out).',
    );
    exit(1);
  }

  if (args.isEmpty || args.contains('--help') || args.contains('-h')) {
    _printUsage(outDir.path);
    exit(1);
  }

  if (args.contains('--list') || args.contains('-l')) {
    _listVariants(outDir);
    exit(0);
  }

  if (args.contains('--clean-all')) {
    _cleanVariants(outDir, null);
    exit(0);
  }

  if (args.contains('--clean')) {
    final idx = args.indexOf('--clean');
    if (idx + 1 >= args.length) {
      stderr.writeln(
        'Error: Specify a variant name after --clean (or use --clean-all).',
      );
      exit(1);
    }
    _cleanVariants(outDir, args[idx + 1]);
    exit(0);
  }

  final variantName = args[0];
  final sourceDir = _findSourceDirectory(
    outDir,
    args.length > 1 ? args[1] : null,
  );

  if (sourceDir == null || !sourceDir.existsSync()) {
    stderr.writeln(
      'Error: Source engine directory does not exist in ${outDir.path}.',
    );
    stderr.writeln('Build the engine first (e.g. et build -c host_debug).');
    exit(1);
  }

  final sourceName = sourceDir.uri.pathSegments.where((s) => s.isNotEmpty).last;
  final targetName = '${sourceName}_$variantName';
  final targetDir = Directory('${outDir.path}/$targetName');

  stdout.writeln(
    '📦 Snapshotting engine variant: $sourceName -> $targetName...',
  );
  if (targetDir.existsSync()) {
    targetDir.deleteSync(recursive: true);
  }

  await _copyDirectory(sourceDir, targetDir);
  File('${targetDir.path}/.snapshot_variant')
      .writeAsStringSync('$variantName\n');
  stdout.writeln('✅ Snapshot created at: ${targetDir.path}');
}

const _standardBaseTargets = {
  'host_debug',
  'host_debug_arm64',
  'host_debug_unopt',
  'host_debug_unopt_arm64',
  'host_profile',
  'host_profile_arm64',
  'host_release',
  'host_release_arm64',
  'android_debug',
  'android_debug_arm64',
  'android_debug_unopt',
  'android_debug_unopt_arm64',
  'android_profile',
  'android_profile_arm64',
  'android_release',
  'android_release_arm64',
};

bool _isSnapshotDirectory(Directory dir, String name) {
  if (File('${dir.path}/.snapshot_variant').existsSync()) {
    return true;
  }
  if (_standardBaseTargets.contains(name)) {
    return false;
  }
  return _standardBaseTargets.any((base) => name.startsWith('${base}_'));
}

void _cleanVariants(Directory outDir, String? variantFilter) {
  var removed = 0;
  for (final dir in outDir.listSync().whereType<Directory>()) {
    final name = dir.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (!_isSnapshotDirectory(dir, name)) {
      continue;
    }
    if (variantFilter != null &&
        name != variantFilter &&
        !name.endsWith('_$variantFilter')) {
      continue;
    }
    stdout.writeln('🗑️  Removing snapshot variant: ${dir.path}');
    dir.deleteSync(recursive: true);
    removed++;
  }
  if (removed == 0) {
    stdout.writeln('No matching snapshot variants found in ${outDir.path}.');
  } else {
    stdout.writeln('✅ Removed $removed snapshot variant(s).');
  }
}

void _printUsage(String outPath) {
  stdout.writeln(
    'Usage: dart snapshot_variant.dart <variant_name> [source_dir] | --list | --clean <variant> | --clean-all',
  );
  stdout.writeln('');
  stdout.writeln('Examples:');
  stdout.writeln('  dart snapshot_variant.dart full_fix');
  stdout.writeln('  dart snapshot_variant.dart baseline');
  stdout.writeln('  dart snapshot_variant.dart --list');
  stdout.writeln('  dart snapshot_variant.dart --clean baseline');
  stdout.writeln('  dart snapshot_variant.dart --clean-all');
  stdout.writeln('');
  stdout.writeln('Output Directory: $outPath');
}

void _listVariants(Directory outDir) {
  stdout.writeln('Available engine build variants in ${outDir.path}:');
  final entries =
      outDir
          .listSync()
          .whereType<Directory>()
          .map((d) => d.uri.pathSegments.where((s) => s.isNotEmpty).last)
          .where((name) => name.startsWith('host_'))
          .toList()
        ..sort();

  for (final name in entries) {
    stdout.writeln('  - $name');
  }
}

Directory? _findSourceDirectory(Directory outDir, String? specified) {
  if (specified != null && specified.isNotEmpty) {
    final dir = Directory('${outDir.path}/$specified');
    if (dir.existsSync()) {
      return dir;
    }
  }

  final candidates = ['host_debug_unopt_arm64', 'host_debug', 'host_release'];
  for (final name in candidates) {
    final dir = Directory('${outDir.path}/$name');
    if (dir.existsSync()) {
      return dir;
    }
  }
  return null;
}

Directory? _findOutDirectory() {
  final envOut =
      Platform.environment['FLUTTER_ENGINE_OUT'] ??
      Platform.environment['ENGINE_OUT'];
  if (envOut != null && envOut.isNotEmpty) {
    final dir = Directory(envOut);
    if (dir.existsSync()) {
      return dir;
    }
  }

  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  if (flutterRoot != null && flutterRoot.isNotEmpty) {
    final candidate = Directory('$flutterRoot/engine/src/out');
    if (candidate.existsSync()) {
      return candidate;
    }
  }

  var current = Directory.current;
  for (var i = 0; i < 5; i++) {
    final candidate = Directory('${current.path}/engine/src/out');
    if (candidate.existsSync()) {
      return candidate;
    }
    final directOut = Directory('${current.path}/out');
    if (directOut.existsSync() && current.path.endsWith('engine/src')) {
      return directOut;
    }
    final parent = current.parent;
    if (parent.path == current.path) break;
    current = parent;
  }

  return null;
}

Future<void> _copyDirectory(Directory source, Directory destination) async {
  if (Platform.isMacOS) {
    await destination.parent.create(recursive: true);
    for (final cpBin in ['cp', '/bin/cp']) {
      try {
        final result = await Process.run(cpBin, [
          '-ac',
          source.path,
          destination.path,
        ]);
        if (result.exitCode == 0) {
          return;
        }
        break;
      } on ProcessException {
        continue;
      }
    }
  }

  await destination.create(recursive: true);
  await for (final entity in source.list(
    recursive: false,
    followLinks: false,
  )) {
    final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
    final newPath = '${destination.path}/$name';
    if (entity is Link) {
      final target = await entity.target();
      await Link(newPath).create(target);
    } else if (entity is Directory) {
      await _copyDirectory(entity, Directory(newPath));
    } else if (entity is File) {
      await entity.copy(newPath);
    }
  }
}
