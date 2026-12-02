// @license
// Copyright (c) ggsuite
//
// Use of this source code is governed by terms that can be
// found in the LICENSE file in the root of this package.

import 'dart:convert';
import 'dart:io';

import 'package:gg_args/gg_args.dart';
import 'package:gg_lang/gg_lang.dart';
import 'package:gg_log/gg_log.dart';
import 'package:gg_version/gg_version.dart';
import 'package:mocktail/mocktail.dart' as mocktail;
import 'package:path/path.dart' show canonicalize;

// #############################################################################
/// Writes the package version into a generated source file.
///
/// Creates `lib/src/<slug>_version.dart` for Dart and Flutter packages and
/// `src/<slug>_version.ts` for TypeScript packages, plus a self-healing mirror
/// test that keeps the file in sync whenever the test suite runs.
///
/// A cross-language bridge gets both files, each named after its own manifest.
/// Projects without a manifest are skipped.
class WriteVersionFile extends DirCommand<void> {
  /// Constructor.
  WriteVersionFile({
    required super.ggLog,
    this._catalog,
    super.name = 'write-version-file',
    super.description =
        'Writes the package version into a generated source file.',
  });

  // ...........................................................................
  @override
  Future<void> get({required Directory directory, required GgLog ggLog}) async {
    await check(directory: directory);
    await apply(directory: directory, ggLog: ggLog);
  }

  // ...........................................................................
  /// Writes the version file and its mirror test, and returns every file that
  /// was created, changed or deleted.
  ///
  /// Pass [version] to write a specific version instead of the one currently
  /// in the manifest. The publish flow uses this so the generated file already
  /// carries the version being released.
  ///
  /// Files whose content is already correct are left untouched, so calling this
  /// repeatedly does not churn the working tree. The mirror test is only
  /// rewritten when it is missing or does not carry [versionFileMarker] — that
  /// is what distinguishes a real generated test from the boilerplate stub
  /// `gg_test` plants for any `lib/src` file without a test. A generated test
  /// only gets what an older gg wrote wrong repaired.
  ///
  /// Generated TypeScript files left where an older gg put them — `src/` and
  /// `test/` of a bridge that keeps its code in `typescript/`, a mirror test
  /// under the other suffix — are deleted in favor of the current layout. A
  /// hybrid without `tsconfig.json` gets no TypeScript version file at all,
  /// and its old generated ones are deleted.
  Future<List<File>> apply({
    required Directory directory,
    required GgLog ggLog,
    String? version,
  }) async => (await sync(
    directory: directory,
    ggLog: ggLog,
    version: version,
  )).written;

  // ...........................................................................
  /// Like [apply], and also names the files of the current layout, whether
  /// they changed or not.
  Future<({List<File> written, List<File> layout})> sync({
    required Directory directory,
    required GgLog ggLog,
    String? version,
  }) async {
    await check(directory: directory);

    final type = checkProjectType(directory);
    if (type == ProjectType.none) {
      ggLog('No manifest found - no version file is written.');
      return (written: <File>[], layout: <File>[]);
    }

    final catalog = _catalog ?? await LanguageCatalog.load();
    final written = <File>[];
    final layout = <File>[];

    for (final projectType in _typesOf(directory, type)) {
      // Null only for TypeScript in a hybrid without TypeScript code: its old
      // generated files are still cleaned up.
      final spec = VersionFileSpec.forDirectory(projectType, directory);

      final result = await _writeFor(
        directory: directory,
        projectType: projectType,
        spec: spec,
        catalog: catalog,
        version: version,
        ggLog: ggLog,
      );
      written.addAll(result.written);
      layout.addAll(result.layout);
    }

    return (written: written, layout: layout);
  }

  // ######################
  // Private
  // ######################

  final LanguageCatalog? _catalog;

  // ...........................................................................
  /// A bridge publishes as TypeScript, but its Dart side must stay in
  /// lock-step, so both languages get their own version file.
  static List<ProjectType> _typesOf(Directory directory, ProjectType type) => [
    type,
    if (isBridgeProject(directory)) detectProjectType(directory),
  ];

  // ...........................................................................
  Future<({List<File> written, List<File> layout})> _writeFor({
    required Directory directory,
    required ProjectType projectType,
    required VersionFileSpec? spec,
    required LanguageCatalog catalog,
    required String? version,
    required GgLog ggLog,
  }) async {
    final manifestSpec = catalog.spec(projectType).manifest;
    final manifest = Manifest(directory: directory, spec: manifestSpec);

    // Without a name there is no slug and therefore no file to write. This is
    // a degenerate manifest rather than an error: the generator also runs as a
    // side effect of other commands and must never break its host.
    final String packageName;
    try {
      packageName = await manifest.readName();
    } on ManifestException {
      ggLog('No "name" in ${manifestSpec.file} - no version file is written.');
      return (written: <File>[], layout: <File>[]);
    }

    final resolvedVersion = version ?? await manifest.readVersionString();
    if (resolvedVersion == null) {
      throw ManifestException('"version:" not found in ${manifestSpec.file}');
    }

    final slug = versionFileSlug(packageName);
    final written = <File>[];

    if (spec == null) {
      ggLog('No tsconfig.json - no TypeScript version file is written.');
      final deleted = await _deleteStale(
        candidates: VersionFileSpec.typeScriptSpec.typeScriptLocations(
          directory,
          slug,
        ),
        keep: const [],
      );
      return (written: deleted, layout: <File>[]);
    }

    // The version file - rewritten whenever the version literal changed.
    final sourceFile = spec.sourceFile(directory, slug);
    final source = spec.renderSource(
      slug: slug,
      version: resolvedVersion,
      packageName: packageName,
    );
    if (await _writeIfChanged(sourceFile, source)) {
      written.add(sourceFile);
    }

    // The mirror test - when missing or not generated by us; else repaired.
    final testFile = spec.testFile(directory, slug);
    final generated = await _generatedContent(testFile);
    if (generated != null) {
      final repaired = spec.repairTest(generated, slug: slug);
      if (repaired != null) {
        await testFile.writeAsString(repaired);
        written.add(testFile);
      }
    } else {
      final test = spec.renderTest(slug: slug, manifestFile: manifestSpec.file);
      await _writeIfChanged(testFile, test);
      written.add(testFile);

      if (!spec.isDart) {
        final typesFile = await _ensureNodeTypes(directory, ggLog);
        if (typesFile != null) {
          written.add(typesFile);
        }
      }
    }

    // Files an older gg generated elsewhere - under an older name, or in a
    // folder the package does not keep its TypeScript in.
    if (!spec.isDart) {
      written.addAll(
        await _deleteStale(
          candidates: spec.typeScriptLocations(directory, slug),
          keep: [sourceFile, testFile],
        ),
      );
    }

    return (written: written, layout: [sourceFile, testFile]);
  }

  // ...........................................................................
  /// Deletes every file of [candidates] that we generated and that is not in
  /// [keep], and returns the deleted ones.
  Future<List<File>> _deleteStale({
    required List<File> candidates,
    required List<File> keep,
  }) async {
    final kept = keep.map((f) => canonicalize(f.path)).toSet();
    final deleted = <File>[];

    for (final file in candidates) {
      if (kept.contains(canonicalize(file.path))) {
        continue;
      }
      if (await _isGenerated(file)) {
        await file.delete();
        deleted.add(file);
      }
    }

    return deleted;
  }

  // ...........................................................................
  /// Whether [file] exists and carries [versionFileMarker].
  ///
  /// A file without the marker was written by hand and is never touched.
  Future<bool> _isGenerated(File file) async =>
      await _generatedContent(file) != null;

  // ...........................................................................
  /// The content of [file] when it exists and carries [versionFileMarker].
  Future<String?> _generatedContent(File file) async {
    if (!await file.exists()) return null;
    final content = await file.readAsString();
    return content.contains(versionFileMarker) ? content : null;
  }

  // ...........................................................................
  /// Writes [content] to [file] unless it already holds exactly that content.
  ///
  /// Returns whether anything was written. A single write, never
  /// delete-then-write, so a concurrent reader never observes a missing file.
  Future<bool> _writeIfChanged(File file, String content) async {
    if (await file.exists() && await file.readAsString() == content) {
      return false;
    }

    await file.parent.create(recursive: true);
    await file.writeAsString(content);
    return true;
  }

  // ...........................................................................
  /// Adds `@types/node` to the TypeScript package's dev dependencies.
  ///
  /// The generated mirror test reads and writes the version file through
  /// `node:fs`, which does not type check without those types. Returns the
  /// manifest when it was changed, null when the entry was already there.
  Future<File?> _ensureNodeTypes(Directory directory, GgLog ggLog) async {
    final file = File('${directory.path}/package.json');
    if (!await file.exists()) {
      return null;
    }

    final json = jsonDecode(await file.readAsString());
    if (json is! Map<String, dynamic>) {
      return null;
    }

    final devDependencies = json['devDependencies'];
    final deps = devDependencies is Map<String, dynamic>
        ? devDependencies
        : <String, dynamic>{};

    if (deps.containsKey('@types/node')) {
      return null;
    }

    deps['@types/node'] = '^22.0.0';
    json['devDependencies'] = deps;

    const encoder = JsonEncoder.withIndent('  ');
    await file.writeAsString('${encoder.convert(json)}\n');
    ggLog('Added "@types/node" to package.json');

    return file;
  }
}

// .............................................................................
/// Mock class for WriteVersionFile
class MockWriteVersionFile extends mocktail.Mock implements WriteVersionFile {}
