import 'dart:convert';

import 'gpx_import_limits.dart';

/// Why a picked file was rejected before upload.
enum GpxCheckFailure { notXml, wrongRoot, noPoints, oversize }

/// Bounded GPX check: UTF-8 XML, `<gpx>` root, and at least one `trkpt` or
/// `rtept`. Does not resolve entities or fetch external DTDs. Markup such as
/// `<!DOCTYPE` / `<!ENTITY` is rejected, matching the server parser.
abstract final class GpxDocumentCheck {
  static const int maxDepth = 64;

  static GpxCheckFailure? validate(List<int> bytes, {int? maxBytes}) {
    final limit = maxBytes ?? GpxImportLimits.maxBytes;
    if (bytes.length > limit) return GpxCheckFailure.oversize;
    if (bytes.isEmpty) return GpxCheckFailure.notXml;
    final String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      return GpxCheckFailure.notXml;
    }
    return _scan(text);
  }

  static GpxCheckFailure? _scan(String s) {
    var i = 0;
    var depth = 0;
    String? root;
    var sawPoint = false;
    var started = false;

    while (i < s.length) {
      if (s.codeUnitAt(i) != 0x3c) {
        i++;
        continue;
      }
      if (i + 1 >= s.length) return GpxCheckFailure.notXml;
      if (s.startsWith('<!--', i)) {
        final end = s.indexOf('-->', i + 4);
        if (end < 0) return GpxCheckFailure.notXml;
        i = end + 3;
        continue;
      }
      if (s.startsWith('<![CDATA[', i)) {
        final end = s.indexOf(']]>', i + 9);
        if (end < 0) return GpxCheckFailure.notXml;
        i = end + 3;
        continue;
      }
      if (s.startsWith('<?', i)) {
        final end = s.indexOf('?>', i + 2);
        if (end < 0) return GpxCheckFailure.notXml;
        i = end + 2;
        continue;
      }
      // DOCTYPE, ENTITY, or any other declaration. Never expanded.
      if (s.startsWith('<!', i)) return GpxCheckFailure.notXml;

      final isEnd = s.startsWith('</', i);
      final nameStart = isEnd ? i + 2 : i + 1;
      final name = _readName(s, nameStart);
      if (name == null) return GpxCheckFailure.notXml;
      final local = _localName(name);
      i = nameStart + name.length;
      if (isEnd) {
        while (i < s.length && _isSpace(s.codeUnitAt(i))) {
          i++;
        }
        if (i >= s.length || s.codeUnitAt(i) != 0x3e) {
          return GpxCheckFailure.notXml;
        }
        i++;
        depth--;
        if (depth < 0) return GpxCheckFailure.notXml;
        continue;
      }
      final tagEnd = _skipToTagEnd(s, i);
      if (tagEnd == null) return GpxCheckFailure.notXml;
      i = tagEnd.next;
      if (!started) {
        root = local;
        started = true;
      } else if (depth == 0) {
        return GpxCheckFailure.notXml;
      }
      if (local == 'trkpt' || local == 'rtept') sawPoint = true;
      if (!tagEnd.selfClosing) {
        depth++;
        if (depth > maxDepth) return GpxCheckFailure.notXml;
      }
    }

    if (!started || depth != 0) return GpxCheckFailure.notXml;
    if (root != 'gpx') return GpxCheckFailure.wrongRoot;
    if (!sawPoint) return GpxCheckFailure.noPoints;
    return null;
  }

  static String? _readName(String s, int i) {
    if (i >= s.length || !_isNameStart(s.codeUnitAt(i))) return null;
    var j = i + 1;
    while (j < s.length && _isNameChar(s.codeUnitAt(j))) {
      j++;
    }
    return s.substring(i, j);
  }

  static String _localName(String name) {
    final colon = name.lastIndexOf(':');
    return colon < 0 ? name : name.substring(colon + 1);
  }

  static _TagEnd? _skipToTagEnd(String s, int i) {
    var quote = 0;
    while (i < s.length) {
      final c = s.codeUnitAt(i);
      if (quote != 0) {
        if (c == quote) quote = 0;
        i++;
        continue;
      }
      if (c == 0x22 || c == 0x27) {
        quote = c;
        i++;
        continue;
      }
      if (c == 0x3e) {
        var k = i - 1;
        while (k >= 0 && _isSpace(s.codeUnitAt(k))) {
          k--;
        }
        final selfClosing = k >= 0 && s.codeUnitAt(k) == 0x2f;
        return _TagEnd(i + 1, selfClosing);
      }
      i++;
    }
    return null;
  }

  static bool _isSpace(int c) =>
      c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d;

  static bool _isNameStart(int c) =>
      (c >= 0x41 && c <= 0x5a) ||
      (c >= 0x61 && c <= 0x7a) ||
      c == 0x5f ||
      c == 0x3a;

  static bool _isNameChar(int c) =>
      _isNameStart(c) || (c >= 0x30 && c <= 0x39) || c == 0x2d || c == 0x2e;
}

class _TagEnd {
  const _TagEnd(this.next, this.selfClosing);
  final int next;
  final bool selfClosing;
}
