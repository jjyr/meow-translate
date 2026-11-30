import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:html/parser.dart' as html_parser;

import '../../translation/translation_models.dart';

final class XhtmlSegmenter {
  const XhtmlSegmenter();

  static const _blockElements = {
    'address',
    'body',
    'div',
    'section',
    'article',
    'aside',
    'main',
    'nav',
    'pre',
    'header',
    'footer',
    'figure',
    'dt',
    'blockquote',
    'caption',
    'dd',
    'figcaption',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'li',
    'p',
    'td',
    'th',
  };

  static const _excludedElements = {'head', 'math', 'script', 'style', 'svg'};

  List<TranslationUnit> segment(String resourcePath, String source) =>
      segmentBlocks(
        resourcePath,
        source,
      ).map((block) => block.unit).toList(growable: false);

  List<XhtmlTranslationBlock> segmentBlocks(
    String resourcePath,
    String source,
  ) {
    final root = _Element('', 0, 0)
      ..closeStart = source.length
      ..end = source.length;
    final stack = [root];
    var cursor = 0;
    while (cursor < source.length) {
      final start = source.indexOf('<', cursor);
      if (start < 0) break;
      final last = _findTagEnd(source, start);
      if (last < 0) {
        throw EbookMarkupException(
          'Unterminated markup in $resourcePath at $start.',
        );
      }
      final tag = source.substring(start, last + 1);
      final match = RegExp(r'^<(/?)([^!/?\s>]+)').firstMatch(tag);
      if (match != null && match[1] == '/') {
        if (stack.length < 2 ||
            stack.last.name != match[2]!.split(':').last.toLowerCase()) {
          throw EbookMarkupException(
            'Mismatched closing tag in $resourcePath at $start.',
          );
        }
        stack.removeLast()
          ..closeStart = start
          ..end = last + 1;
      } else {
        final name = match?[2]?.split(':').last.toLowerCase() ?? '';
        final element = _Element(name, start, last + 1);
        stack.last.children.add(element);
        if (name.isEmpty || tag.endsWith('/>')) {
          element
            ..closeStart = last + 1
            ..end = last + 1;
        } else {
          stack.add(element);
        }
      }
      cursor = last + 1;
    }
    if (stack.length != 1) {
      throw EbookMarkupException('Unclosed element in $resourcePath.');
    }
    final blocks = <XhtmlTranslationBlock>[];
    var ordinal = 0;
    void visit(_Element owner, bool eligible) {
      if (_excludedElements.contains(owner.name)) return;
      eligible |= _blockElements.contains(owner.name);
      var begin = owner.openEnd;
      void emit(int start, int end) {
        if (!eligible || end <= start) return;
        final fragments = <TranslationFragment>[];
        final markup = <String, String>{};
        final marked = StringBuffer();
        final opens = <int>[];
        var number = 0;
        var pos = start;
        while (pos < end) {
          if (source[pos] == '<') {
            final last = _findTagEnd(source, pos);
            final tag = source.substring(pos, last + 1);
            final String key;
            if (tag.startsWith('</')) {
              key = '⟦/${opens.removeLast()}⟧';
            } else if (tag.endsWith('/>') ||
                tag.startsWith('<!') ||
                tag.startsWith('<?')) {
              key = '⟦${++number}/⟧';
            } else {
              opens.add(++number);
              key = '⟦$number⟧';
            }
            markup[key] = tag;
            marked.write(key);
            pos = last + 1;
          } else {
            final next = source.indexOf('<', pos);
            final stop = next < 0 || next > end ? end : next;
            final raw = source.substring(pos, stop);
            final text = decodeXmlText(raw);
            fragments.add(
              TranslationFragment(
                id: 'f${ordinal++}',
                sourceText: text,
                sourceHash: sha256.convert(utf8.encode(raw)).toString(),
                startOffset: pos,
                endOffset: stop,
              ),
            );
            marked.write(
              text.replaceAllMapped(RegExp(r'⟦/?[0-9]+/?⟧'), (m) {
                final key = '⟦${++number}/⟧';
                markup[key] = encodeXmlText(m[0]!);
                return key;
              }),
            );
            pos = stop;
          }
        }
        if (!fragments.any((f) => f.sourceText.trim().isNotEmpty)) return;
        final identity = [
          resourcePath,
          owner.name,
          fragments.first.startOffset,
          ...fragments.map((f) => f.sourceHash),
          if (markup.isNotEmpty) stableTranslationId(jsonEncode(markup)),
        ].join(':');
        blocks.add(
          XhtmlTranslationBlock(
            unit: TranslationUnit(
              id: stableTranslationId(identity),
              resourcePath: resourcePath,
              kind: owner.name,
              fragments: fragments,
              markedText: marked.toString(),
              markup: markup,
            ),
            startOffset: owner.name == 'body' ? start : owner.start,
            endOffset: owner.name == 'body' ? end : owner.end,
            contentStart: start,
            contentEnd: end,
          ),
        );
      }

      // Split long text only between XML entities and complete Unicode scalars.
      void limitText(int from, int to) {
        var pos = from;
        while (to - pos > 2000) {
          var cut = pos + 2000;
          final boundary = RegExp(
            r'[.!?。！？\s]',
          ).allMatches(source.substring(pos + 1000, cut)).lastOrNull;
          if (boundary != null) cut = pos + 1000 + boundary.end;
          if (source.codeUnitAt(cut) >= 0xdc00 &&
              source.codeUnitAt(cut) <= 0xdfff) {
            cut++;
          }
          final amp = source.lastIndexOf('&', cut - 1);
          final entity = amp < pos
              ? null
              : RegExp(
                  r'&(?:#(?:x[0-9a-fA-F]+|[0-9]+)|[A-Za-z][A-Za-z0-9]*);',
                ).matchAsPrefix(source, amp);
          if (entity != null && entity.end > cut) {
            cut = amp > pos ? amp : entity.end;
          }
          emit(begin, cut);
          begin = cut;
          pos = cut;
        }
      }

      var previous = begin;
      for (final child in owner.children) {
        limitText(previous, child.start);
        if (!eligible ||
            child.containsBlock ||
            child.end - child.start > 2000 &&
                child.openEnd < child.closeStart) {
          emit(begin, child.start);
          visit(child, eligible);
          begin = child.end;
        } else if (child.end - begin > 2000 && child.start > begin) {
          emit(begin, child.start);
          begin = child.start;
        }
        previous = child.end;
      }
      limitText(previous, owner.closeStart);
      emit(begin, owner.closeStart);
    }

    visit(root, false);
    return blocks;
  }
}

final class _Element {
  _Element(this.name, this.start, this.openEnd);
  final String name;
  final int start, openEnd;
  late final int closeStart, end;
  final children = <_Element>[];
  late final bool containsBlock =
      XhtmlSegmenter._blockElements.contains(name) ||
      XhtmlSegmenter._excludedElements.contains(name) ||
      children.any((child) => child.containsBlock);
}

final class XhtmlTranslationBlock {
  const XhtmlTranslationBlock({
    required this.unit,
    required this.startOffset,
    required this.endOffset,
    required this.contentStart,
    required this.contentEnd,
  });
  final TranslationUnit unit;
  final int startOffset, endOffset, contentStart, contentEnd;
}

String decodeXmlText(String source) =>
    html_parser.parseFragment(source).text ?? '';

String encodeXmlText(String source) => source
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

String stripXmlIdentifiers(String source) {
  final output = StringBuffer();
  var cursor = 0;
  while (cursor < source.length) {
    final tagStart = source.indexOf('<', cursor);
    if (tagStart < 0) {
      output.write(source.substring(cursor));
      break;
    }
    output.write(source.substring(cursor, tagStart));
    final tagEnd = _findTagEnd(source, tagStart);
    if (tagEnd < 0) {
      output.write(source.substring(tagStart));
      break;
    }
    final tag = source.substring(tagStart, tagEnd + 1);
    if (tag.startsWith('</') || tag.startsWith('<!') || tag.startsWith('<?')) {
      output.write(tag);
    } else {
      output.write(_stripIdentifierAttributesFromTag(tag));
    }
    cursor = tagEnd + 1;
  }
  return output.toString();
}

String _stripIdentifierAttributesFromTag(String tag) {
  var cursor = 1;
  while (cursor < tag.length && _isXmlWhitespace(tag.codeUnitAt(cursor))) {
    cursor++;
  }
  while (cursor < tag.length &&
      !_isXmlWhitespace(tag.codeUnitAt(cursor)) &&
      tag[cursor] != '/' &&
      tag[cursor] != '>') {
    cursor++;
  }

  final removals = <_OffsetRange>[];
  while (cursor < tag.length) {
    final whitespaceStart = cursor;
    while (cursor < tag.length && _isXmlWhitespace(tag.codeUnitAt(cursor))) {
      cursor++;
    }
    if (cursor >= tag.length || tag[cursor] == '/' || tag[cursor] == '>') {
      break;
    }

    final nameStart = cursor;
    while (cursor < tag.length &&
        !_isXmlWhitespace(tag.codeUnitAt(cursor)) &&
        tag[cursor] != '=' &&
        tag[cursor] != '/' &&
        tag[cursor] != '>') {
      cursor++;
    }
    final nameEnd = cursor;
    while (cursor < tag.length && _isXmlWhitespace(tag.codeUnitAt(cursor))) {
      cursor++;
    }

    var attributeEnd = nameEnd;
    if (cursor < tag.length && tag[cursor] == '=') {
      cursor++;
      while (cursor < tag.length && _isXmlWhitespace(tag.codeUnitAt(cursor))) {
        cursor++;
      }
      if (cursor < tag.length && (tag[cursor] == '"' || tag[cursor] == "'")) {
        final quote = tag[cursor++];
        while (cursor < tag.length && tag[cursor] != quote) {
          cursor++;
        }
        if (cursor < tag.length) {
          cursor++;
        }
      } else {
        while (cursor < tag.length &&
            !_isXmlWhitespace(tag.codeUnitAt(cursor)) &&
            tag[cursor] != '>') {
          cursor++;
        }
      }
      attributeEnd = cursor;
    } else {
      cursor = nameEnd;
    }

    final name = tag.substring(nameStart, nameEnd).toLowerCase();
    if (name == 'id' || name == 'xml:id') {
      removals.add(_OffsetRange(start: whitespaceStart, end: attributeEnd));
    }
  }

  var result = tag;
  for (final removal in removals.reversed) {
    result = result.replaceRange(removal.start, removal.end, '');
  }
  return result;
}

bool _isXmlWhitespace(int codeUnit) =>
    codeUnit == 0x20 ||
    codeUnit == 0x09 ||
    codeUnit == 0x0a ||
    codeUnit == 0x0d;

int _findTagEnd(String source, int start) {
  if (source.startsWith('<!--', start)) {
    final end = source.indexOf('-->', start + 4);
    return end < 0 ? -1 : end + 2;
  }
  if (source.startsWith('<![CDATA[', start)) {
    final end = source.indexOf(']]>', start + 9);
    return end < 0 ? -1 : end + 2;
  }

  String? quote;
  for (var index = start + 1; index < source.length; index++) {
    final character = source[index];
    if (quote != null) {
      if (character == quote) {
        quote = null;
      }
    } else if (character == '"' || character == "'") {
      quote = character;
    } else if (character == '>') {
      return index;
    }
  }
  return -1;
}

final class EbookMarkupException implements Exception {
  const EbookMarkupException(this.message);

  final String message;

  @override
  String toString() => 'EbookMarkupException: $message';
}

final class _OffsetRange {
  const _OffsetRange({required this.start, required this.end});

  final int start;
  final int end;
}
