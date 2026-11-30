import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as path;
import 'package:xml/xml.dart';

import '../../translation/translation_models.dart';
import '../ebook_codec.dart';
import 'xhtml_segmenter.dart';

String _truncateDiagnostic(String text, [int limit = 500]) {
  final trimmed = text.trim();
  if (trimmed.length <= limit) return trimmed;
  return '${trimmed.substring(0, limit)}…(truncated)';
}

final class EpubCodec implements EbookCodec {
  const EpubCodec({XhtmlSegmenter segmenter = const XhtmlSegmenter()})
    : _segmenter = segmenter;

  static const _manifestFileName = 'epub-workspace.json';
  static const _translationLogFileName = 'translations.jsonl';
  static const _contentDirectoryName = 'content';
  static const _sourceFileName = 'source.epub';

  final XhtmlSegmenter _segmenter;

  @override
  String get format => 'epub';

  @override
  bool supports(File source) =>
      path.extension(source.path).toLowerCase() == '.epub';

  @override
  Future<EbookSession> unpack(
    File source, {
    required Directory workspace,
  }) async {
    if (!await source.exists()) {
      throw EbookCodecException('The EPUB does not exist: ${source.path}');
    }
    if (!supports(source)) {
      throw const EbookCodecException('Only EPUB files are supported.');
    }

    await workspace.create(recursive: true);
    final contentDirectory = Directory(
      path.join(workspace.path, _contentDirectoryName),
    );
    await contentDirectory.create(recursive: true);
    await source.copy(path.join(workspace.path, _sourceFileName));

    final input = InputFileStream(source.path);
    late final Archive archive;
    try {
      archive = ZipDecoder().decodeStream(input, verify: true);
    } on Object catch (error) {
      input.closeSync();
      throw EbookCodecException('Unable to read the EPUB archive: $error');
    }

    final entries = <_EpubEntryRecord>[];
    try {
      for (var index = 0; index < archive.length; index++) {
        final entry = archive[index];
        if (entry.isSymbolicLink) {
          throw EbookCodecException(
            'Symbolic links are not allowed in EPUB files: ${entry.name}',
          );
        }
        final normalizedName = _safeEntryName(entry.name);
        final outputPath = _entryFilePath(contentDirectory, normalizedName);
        entries.add(
          _EpubEntryRecord(
            name: normalizedName,
            isFile: entry.isFile,
            compression: (entry.compression ?? CompressionType.deflate).name,
            mode: entry.mode,
            order: index,
          ),
        );

        if (entry.isDirectory) {
          await Directory(outputPath).create(recursive: true);
          continue;
        }
        await File(outputPath).parent.create(recursive: true);
        final output = OutputFileStream(outputPath);
        try {
          entry.writeContent(output);
        } finally {
          output.closeSync();
        }
      }
    } finally {
      archive.clearSync();
    }

    _validateMimetype(entries, contentDirectory);
    final publication = await _readPublication(contentDirectory);
    final manifest = _EpubWorkspaceManifest(
      sourcePath: source.absolute.path,
      title: publication.title,
      identifier: publication.identifier,
      opfPath: publication.opfPath,
      contentPaths: publication.contentPaths,
      entries: entries,
    );
    await _writeJsonAtomically(
      File(path.join(workspace.path, _manifestFileName)),
      manifest.toJson(),
    );

    return EpubSession._(
      workspace: workspace,
      manifest: manifest,
      segmenter: _segmenter,
    );
  }

  @override
  Future<EbookSession> restore(Directory workspace) async {
    final manifestFile = File(path.join(workspace.path, _manifestFileName));
    if (!await manifestFile.exists()) {
      throw EbookCodecException(
        'The EPUB workspace is incomplete: ${workspace.path}',
      );
    }
    final decoded = jsonDecode(await manifestFile.readAsString());
    if (decoded is! Map<String, dynamic>) {
      throw const EbookCodecException(
        'The EPUB workspace manifest is invalid.',
      );
    }
    return EpubSession._(
      workspace: workspace,
      manifest: _EpubWorkspaceManifest.fromJson(decoded),
      segmenter: _segmenter,
    );
  }

  static String _safeEntryName(String value) {
    final normalized = path.posix.normalize(value.replaceAll(r'\', '/'));
    if (normalized.isEmpty ||
        normalized == '.' ||
        normalized.startsWith('/') ||
        normalized == '..' ||
        normalized.startsWith('../')) {
      throw EbookCodecException('Unsafe EPUB entry path: $value');
    }
    return normalized;
  }

  static String _entryFilePath(Directory root, String entryName) =>
      path.joinAll([root.path, ...path.posix.split(entryName)]);

  static void _validateMimetype(
    List<_EpubEntryRecord> entries,
    Directory contentDirectory,
  ) {
    final mimetype = entries.where((entry) => entry.name == 'mimetype');
    if (mimetype.length != 1) {
      throw const EbookCodecException(
        'The EPUB must contain exactly one mimetype entry.',
      );
    }
    final value = File(
      _entryFilePath(contentDirectory, 'mimetype'),
    ).readAsStringSync();
    if (value != 'application/epub+zip') {
      throw const EbookCodecException('The EPUB mimetype is invalid.');
    }
  }

  static Future<_Publication> _readPublication(
    Directory contentDirectory,
  ) async {
    final containerFile = File(
      _entryFilePath(contentDirectory, 'META-INF/container.xml'),
    );
    if (!await containerFile.exists()) {
      throw const EbookCodecException(
        'The EPUB is missing META-INF/container.xml.',
      );
    }

    final container = XmlDocument.parse(await containerFile.readAsString());
    final rootfile = _elementsNamed(container, 'rootfile').firstOrNull;
    final rawOpfPath = rootfile?.getAttribute('full-path');
    if (rawOpfPath == null || rawOpfPath.isEmpty) {
      throw const EbookCodecException(
        'The EPUB container does not identify an OPF package.',
      );
    }
    final opfPath = _safeEntryName(Uri.decodeComponent(rawOpfPath));
    final opfFile = File(_entryFilePath(contentDirectory, opfPath));
    if (!await opfFile.exists()) {
      throw EbookCodecException('The OPF package does not exist: $opfPath');
    }

    final package = XmlDocument.parse(await opfFile.readAsString());
    final packageElement = _elementsNamed(package, 'package').firstOrNull;
    final uniqueIdentifierId = packageElement?.getAttribute(
      'unique-identifier',
    );
    final identifiers = _elementsNamed(package, 'identifier');
    final identifier =
        identifiers
            .where(
              (element) =>
                  uniqueIdentifierId != null &&
                  element.getAttribute('id') == uniqueIdentifierId,
            )
            .firstOrNull
            ?.innerText
            .trim() ??
        identifiers.firstOrNull?.innerText.trim() ??
        '';
    final title =
        _elementsNamed(package, 'title').firstOrNull?.innerText.trim() ?? '';

    final manifestItems = <String, _ManifestItem>{};
    for (final item in _elementsNamed(package, 'item')) {
      final id = item.getAttribute('id');
      final href = item.getAttribute('href');
      final mediaType = item.getAttribute('media-type');
      if (id == null || href == null || mediaType == null) {
        continue;
      }
      final uri = Uri.parse(href);
      final decodedPath = Uri.decodeComponent(uri.path);
      final resolvedPath = _safeEntryName(
        path.posix.normalize(
          path.posix.join(path.posix.dirname(opfPath), decodedPath),
        ),
      );
      manifestItems[id] = _ManifestItem(
        path: resolvedPath,
        mediaType: mediaType,
      );
    }

    final contentPaths = <String>[];
    for (final itemRef in _elementsNamed(package, 'itemref')) {
      final id = itemRef.getAttribute('idref');
      final item = id == null ? null : manifestItems[id];
      if (item?.mediaType == 'application/xhtml+xml' &&
          !contentPaths.contains(item!.path)) {
        contentPaths.add(item.path);
      }
    }
    for (final item in manifestItems.values) {
      if (item.mediaType == 'application/xhtml+xml' &&
          !contentPaths.contains(item.path)) {
        contentPaths.add(item.path);
      }
    }
    if (contentPaths.isEmpty) {
      throw const EbookCodecException(
        'The EPUB package contains no XHTML resources.',
      );
    }

    return _Publication(
      title: title,
      identifier: identifier,
      opfPath: opfPath,
      contentPaths: contentPaths,
    );
  }

  static Iterable<XmlElement> _elementsNamed(XmlNode node, String localName) =>
      node.descendants.whereType<XmlElement>().where(
        (element) => element.name.local == localName,
      );

  static Future<void> _writeJsonAtomically(
    File file,
    Map<String, Object?> value,
  ) async {
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      const JsonEncoder.withIndent('  ').convert(value),
      flush: true,
    );
    await temporary.rename(file.path);
  }
}

final class EpubSession implements EbookSession {
  EpubSession._({
    required this.workspace,
    required _EpubWorkspaceManifest manifest,
    required XhtmlSegmenter segmenter,
  }) : _manifest = manifest,
       _segmenter = segmenter;

  @override
  final Directory workspace;
  final _EpubWorkspaceManifest _manifest;
  final XhtmlSegmenter _segmenter;

  Directory get _contentDirectory =>
      Directory(path.join(workspace.path, EpubCodec._contentDirectoryName));

  File get _translationLog =>
      File(path.join(workspace.path, EpubCodec._translationLogFileName));

  @override
  EbookPackageInfo get packageInfo => EbookPackageInfo(
    format: 'epub',
    title: _manifest.title,
    identifier: _manifest.identifier,
    sourcePath: _manifest.sourcePath,
    resourceCount: _manifest.entries.where((entry) => entry.isFile).length,
  );

  @override
  Stream<TranslationUnit> readTranslationUnits() async* {
    for (final resourcePath in _manifest.contentPaths) {
      final resource = File(
        EpubCodec._entryFilePath(_contentDirectory, resourcePath),
      );
      if (!await resource.exists()) {
        throw EbookCodecException(
          'The XHTML resource is missing: $resourcePath',
        );
      }
      final source = await resource.readAsString();
      for (final unit in _segmenter.segment(resourcePath, source)) {
        yield unit;
      }
    }
  }

  @override
  Future<Set<String>> recordedTranslationUnitIds() async {
    if (!await _translationLog.exists()) {
      return {};
    }
    await _repairIncompleteTranslationTail();
    final unitIds = <String>{};
    await for (final line
        in _translationLog
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (line.trim().isEmpty) {
        continue;
      }
      unitIds.add(_decodeTranslationRecord(line).unitId);
    }
    return unitIds;
  }

  @override
  Future<Map<String, TranslatedUnit>> readRecordedTranslations() async => {
    for (final entry in (await _readTranslations()).values)
      entry.unitId: TranslatedUnit(
        unitId: entry.unitId,
        text: entry.text,
        batchId: entry.batchId,
        responseLine: entry.responseLine,
      ),
  };

  @override
  Future<void> saveTranslation(
    TranslationUnit source,
    TranslatedUnit translation,
  ) async {
    if (source.id != translation.unitId) {
      throw const EbookCodecException(
        'The translated unit does not match its source unit.',
      );
    }
    if (translation.text.trim().isEmpty) {
      throw EbookCodecException(
        'The translated unit is empty. '
        'unitId=${source.id} '
        'source=${_truncateDiagnostic(source.sourceText)}',
      );
    }

    if (!source.accepts(translation.text)) {
      throw EbookCodecException('Invalid inline markup for ${source.id}.');
    }
    await _translationLog.parent.create(recursive: true);
    final record = {
      'unit_id': source.id,
      'resource_path': source.resourcePath,
      'protocol_version': 2,
      'source': source.sourceText,
      'translation': translation.text,
      'batch_id': translation.batchId,
      'response_line': translation.responseLine,
    };
    await _translationLog.writeAsString(
      '${jsonEncode(record)}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  @override
  Future<File> repack(File output, {bool keepOriginal = false}) async {
    final translations = await _readTranslations();
    final patchedFiles = await _materializePatches(
      translations,
      keepOriginal: keepOriginal,
    );
    await output.parent.create(recursive: true);

    final outputStream = OutputFileStream(output.path);
    final encoder = ZipEncoder()..startEncode(outputStream);
    try {
      final orderedEntries = [..._manifest.entries]
        ..sort((left, right) {
          if (left.name == 'mimetype') {
            return -1;
          }
          if (right.name == 'mimetype') {
            return 1;
          }
          return left.order.compareTo(right.order);
        });
      for (final record in orderedEntries) {
        if (!record.isFile) {
          final directory = ArchiveFile.directory(record.name)
            ..mode = record.mode;
          encoder.add(directory, autoClose: true);
          continue;
        }

        final sourceFile =
            patchedFiles[record.name] ??
            File(EpubCodec._entryFilePath(_contentDirectory, record.name));
        if (!await sourceFile.exists()) {
          throw EbookCodecException(
            'The unpacked EPUB entry is missing: ${record.name}',
          );
        }
        final input = InputFileStream(sourceFile.path);
        final archiveFile = ArchiveFile.stream(record.name, input)
          ..mode = record.mode
          ..compression = record.name == 'mimetype'
              ? CompressionType.none
              : CompressionType.values.byName(record.compression);
        encoder.add(archiveFile, autoClose: true);
      }
      encoder.endEncode();
    } finally {
      outputStream.closeSync();
    }
    return output;
  }

  Future<Map<String, _StoredTranslation>> _readTranslations() async {
    if (!await _translationLog.exists()) {
      return {};
    }
    await _repairIncompleteTranslationTail();
    final translations = <String, _StoredTranslation>{};
    await for (final line
        in _translationLog
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (line.trim().isEmpty) {
        continue;
      }
      final translation = _decodeTranslationRecord(line);
      translations[translation.unitId] = translation;
    }
    return translations;
  }

  Future<void> _repairIncompleteTranslationTail() async {
    final length = await _translationLog.length();
    if (length == 0) {
      return;
    }

    final reader = await _translationLog.open();
    late final int validLength;
    late final List<int> tail;
    try {
      await reader.setPosition(length - 1);
      if (await reader.readByte() == 0x0a) {
        return;
      }

      var lastNewline = -1;
      var chunkEnd = length;
      const chunkSize = 8192;
      while (chunkEnd > 0 && lastNewline < 0) {
        final chunkStart = chunkEnd > chunkSize ? chunkEnd - chunkSize : 0;
        await reader.setPosition(chunkStart);
        final bytes = await reader.read(chunkEnd - chunkStart);
        for (var index = bytes.length - 1; index >= 0; index--) {
          if (bytes[index] == 0x0a) {
            lastNewline = chunkStart + index;
            break;
          }
        }
        chunkEnd = chunkStart;
      }
      validLength = lastNewline + 1;
      await reader.setPosition(validLength);
      tail = await reader.read(length - validLength);
    } finally {
      await reader.close();
    }

    var completeRecord = false;
    try {
      _decodeTranslationRecord(utf8.decode(tail));
      completeRecord = true;
    } on Object {
      completeRecord = false;
    }

    final writer = await _translationLog.open(mode: FileMode.append);
    try {
      if (completeRecord) {
        await writer.writeByte(0x0a);
      } else {
        await writer.truncate(validLength);
      }
      await writer.flush();
    } finally {
      await writer.close();
    }
  }

  _StoredTranslation _decodeTranslationRecord(String line) {
    final decoded = jsonDecode(line);
    if (decoded is! Map<String, dynamic> ||
        decoded['unit_id'] is! String ||
        decoded['resource_path'] is! String ||
        decoded['translation'] is! String) {
      throw const EbookCodecException('The translation transcript is invalid.');
    }
    return _StoredTranslation(
      unitId: decoded['unit_id'] as String,
      resourcePath: decoded['resource_path'] as String,
      text: decoded['translation'] as String,
      legacy: !decoded.containsKey('protocol_version'),
      batchId: decoded['batch_id'] as String?,
      responseLine: decoded['response_line'] as String?,
    );
  }

  Future<Map<String, File>> _materializePatches(
    Map<String, _StoredTranslation> translations, {
    required bool keepOriginal,
  }) async {
    if (translations.isEmpty) {
      return {};
    }
    final byResource = <String, List<_StoredTranslation>>{};
    for (final translation in translations.values) {
      byResource
          .putIfAbsent(translation.resourcePath, () => [])
          .add(translation);
    }

    final patchedRoot = Directory(path.join(workspace.path, 'patched'));
    final files = <String, File>{};
    for (final resourceEntry in byResource.entries) {
      final original = File(
        EpubCodec._entryFilePath(_contentDirectory, resourceEntry.key),
      );
      var source = await original.readAsString();
      final blocks = {
        for (final block in _segmenter.segmentBlocks(resourceEntry.key, source))
          block.unit.id: block,
      };
      final patches = <(XhtmlTranslationBlock, _TextReplacement)>[];

      for (final translation in resourceEntry.value) {
        final block = blocks[translation.unitId];
        if (block == null) {
          // Legacy segmentation can split into several current units.
          if (translation.legacy &&
              blocks.isNotEmpty &&
              blocks.keys.every(translations.containsKey)) {
            continue;
          }
          throw EbookCodecException(
            'Translation unit ${translation.unitId} no longer matches '
            '${translation.resourcePath}.',
          );
        }
        final unit = block.unit;
        if (!unit.accepts(translation.text)) {
          throw EbookCodecException('Invalid inline markup for ${unit.id}.');
        }
        final body = encodeXmlText(translation.text).replaceAllMapped(
          RegExp(r'⟦/?[0-9]+/?⟧'),
          (match) => unit.markup[match[0]] ?? match[0]!,
        );
        final originalText = unit.modelText;
        final leading =
            RegExp(r'^\s+').firstMatch(originalText)?.group(0) ?? '';
        final trailing =
            RegExp(r'\s+$').firstMatch(originalText)?.group(0) ?? '';
        patches.add((
          block,
          _TextReplacement(
            start: block.contentStart,
            end: block.contentEnd,
            value: '$leading${body.trim()}$trailing',
          ),
        ));
      }

      patches.sort((a, b) {
        final order = a.$1.startOffset.compareTo(b.$1.startOffset);
        if (order != 0) return order;
        final outerFirst = b.$1.endOffset.compareTo(a.$1.endOffset);
        return outerFirst != 0 ? outerFirst : a.$2.start.compareTo(b.$2.start);
      });
      final replacements = <_TextReplacement>[];
      if (keepOriginal) {
        // A split paragraph or nested list is cloned once, after its complete
        // original. Apply all descendant patches inside that same clone.
        var i = 0;
        while (i < patches.length) {
          final block = patches[i].$1;
          final inside = <_TextReplacement>[];
          do {
            inside.add(patches[i++].$2);
          } while (i < patches.length &&
              patches[i].$1.startOffset < block.endOffset);
          final clone = _patchRange(
            source,
            block.startOffset,
            block.endOffset,
            inside,
          );
          replacements.add(
            _TextReplacement(
              start: block.endOffset,
              end: block.endOffset,
              value: '\n${stripXmlIdentifiers(clone)}',
            ),
          );
        }
      } else {
        replacements.addAll(patches.map((pair) => pair.$2));
      }
      source = _patchRange(source, 0, source.length, replacements);

      final patchedFile = File(
        EpubCodec._entryFilePath(patchedRoot, resourceEntry.key),
      );
      await patchedFile.parent.create(recursive: true);
      await patchedFile.writeAsString(source, flush: true);
      files[resourceEntry.key] = patchedFile;
    }
    return files;
  }
}

final class _EpubWorkspaceManifest {
  const _EpubWorkspaceManifest({
    required this.sourcePath,
    required this.title,
    required this.identifier,
    required this.opfPath,
    required this.contentPaths,
    required this.entries,
  });

  factory _EpubWorkspaceManifest.fromJson(Map<String, dynamic> json) {
    return _EpubWorkspaceManifest(
      sourcePath: json['source_path'] as String,
      title: json['title'] as String,
      identifier: json['identifier'] as String,
      opfPath: json['opf_path'] as String,
      contentPaths: (json['content_paths'] as List<dynamic>).cast<String>(),
      entries: (json['entries'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .map(_EpubEntryRecord.fromJson)
          .toList(growable: false),
    );
  }

  final String sourcePath;
  final String title;
  final String identifier;
  final String opfPath;
  final List<String> contentPaths;
  final List<_EpubEntryRecord> entries;

  Map<String, Object?> toJson() => {
    'version': 1,
    'source_path': sourcePath,
    'title': title,
    'identifier': identifier,
    'opf_path': opfPath,
    'content_paths': contentPaths,
    'entries': entries.map((entry) => entry.toJson()).toList(),
  };
}

final class _EpubEntryRecord {
  const _EpubEntryRecord({
    required this.name,
    required this.isFile,
    required this.compression,
    required this.mode,
    required this.order,
  });

  factory _EpubEntryRecord.fromJson(Map<String, dynamic> json) =>
      _EpubEntryRecord(
        name: json['name'] as String,
        isFile: json['is_file'] as bool,
        compression: json['compression'] as String,
        mode: json['mode'] as int,
        order: json['order'] as int,
      );

  final String name;
  final bool isFile;
  final String compression;
  final int mode;
  final int order;

  Map<String, Object> toJson() => {
    'name': name,
    'is_file': isFile,
    'compression': compression,
    'mode': mode,
    'order': order,
  };
}

final class _Publication {
  const _Publication({
    required this.title,
    required this.identifier,
    required this.opfPath,
    required this.contentPaths,
  });

  final String title;
  final String identifier;
  final String opfPath;
  final List<String> contentPaths;
}

final class _ManifestItem {
  const _ManifestItem({required this.path, required this.mediaType});

  final String path;
  final String mediaType;
}

final class _StoredTranslation {
  const _StoredTranslation({
    required this.unitId,
    required this.legacy,
    required this.resourcePath,
    required this.text,
    this.responseLine,
    this.batchId,
  });

  final bool legacy;
  final String unitId;
  final String resourcePath;
  final String text;
  final String? batchId, responseLine;
}

String _patchRange(
  String source,
  int start,
  int end,
  List<_TextReplacement> replacements,
) {
  final buffer = StringBuffer();
  var cursor = start;
  replacements.sort((a, b) => a.start.compareTo(b.start));
  for (final patch in replacements) {
    buffer.write(source.substring(cursor, patch.start));
    buffer.write(patch.value);
    cursor = patch.end;
  }
  buffer.write(source.substring(cursor, end));
  return buffer.toString();
}

final class _TextReplacement {
  const _TextReplacement({
    required this.start,
    required this.end,
    required this.value,
  });

  final int start;
  final int end;
  final String value;
}

extension<T> on Iterable<T> {
  T? get firstOrNull => isEmpty ? null : first;
}
