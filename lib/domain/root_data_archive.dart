import 'dart:convert';
import 'dart:io';

const _gnuLongNameType = 76;
const _maximumTarPathBytes = 4096;

/// Validates a root-data tar before it is handed to a privileged extractor.
///
/// Root payloads are one directory tree per tar and are extracted beneath a
/// package-owned destination. Absolute paths, traversal, hard links, device
/// nodes, and links that could escape that destination are rejected.
Future<void> validateRootDataTar(File file) async {
  if (!await file.exists() || await file.length() < 1024) {
    throw const FormatException('The root-data archive is missing or empty.');
  }
  final input = await file.open(mode: FileMode.read);
  final names = <String, int>{};
  var offset = 0;
  var zeroBlocks = 0;
  String? pendingLongName;
  try {
    while (offset + 512 <= await input.length()) {
      final header = await input.read(512);
      if (header.length != 512) break;
      offset += 512;
      if (header.every((byte) => byte == 0)) {
        zeroBlocks++;
        if (zeroBlocks == 2) {
          if (pendingLongName != null) {
            throw const FormatException(
              'Root-data archive has a GNU long-name entry without a file.',
            );
          }
          return;
        }
        continue;
      }
      zeroBlocks = 0;
      _validateChecksum(header);
      final size = _parseOctal(header, 124, 12, 'file size');
      final type = header[156] == 0 ? 48 : header[156];
      if (type == _gnuLongNameType) {
        if (pendingLongName != null) {
          throw const FormatException(
            'Root-data archive contains consecutive GNU long-name entries.',
          );
        }
        if (size == 0 || size > _maximumTarPathBytes) {
          throw const FormatException(
            'Root-data archive contains an invalid GNU long-name entry.',
          );
        }
        _normalizeRelativePath(_tarName(header));
        final paddedSize = ((size + 511) ~/ 512) * 512;
        if (paddedSize > await input.length() - offset) {
          throw const FormatException(
            'Root-data archive has a truncated file payload.',
          );
        }
        final pathBytes = await input.read(size);
        if (pathBytes.length != size) {
          throw const FormatException(
            'Root-data archive has a truncated GNU long-name entry.',
          );
        }
        var pathLength = pathBytes.length;
        if (pathBytes.last == 0) pathLength--;
        if (pathLength == 0 || pathBytes.sublist(0, pathLength).contains(0)) {
          throw const FormatException(
            'Root-data archive contains an invalid GNU long-name entry.',
          );
        }
        final longName = utf8.decode(pathBytes.sublist(0, pathLength));
        _normalizeRelativePath(longName);
        pendingLongName = longName;
        await input.setPosition(offset + paddedSize);
        offset += paddedSize;
        continue;
      }
      if (type != 48 && type != 53 && type != 50) {
        throw const FormatException(
          'Root-data archive contains an unsupported tar entry type.',
        );
      }
      final name = pendingLongName ?? _tarName(header);
      pendingLongName = null;
      final normalized = _normalizeRelativePath(name);
      final isDirectory = type == 53;
      if (names.containsKey(normalized)) {
        throw const FormatException(
          'Root-data archive contains duplicate paths.',
        );
      }
      final pathParts = normalized == '.'
          ? const <String>[]
          : normalized.split('/');
      for (var index = 1; index < pathParts.length; index++) {
        final parent = pathParts.take(index).join('/');
        if (names[parent] == 50) {
          throw const FormatException(
            'Root-data archive contains a path beneath a symbolic link.',
          );
        }
      }
      names[normalized] = type;
      if (type == 50) {
        final linkTarget = _readField(header, 157, 100);
        _validateLinkTarget(normalized, linkTarget);
      }
      if (isDirectory && size != 0) {
        throw const FormatException(
          'Root-data archive contains an invalid directory entry.',
        );
      }
      final paddedSize = ((size + 511) ~/ 512) * 512;
      if (paddedSize > await input.length() - offset) {
        throw const FormatException(
          'Root-data archive has a truncated file payload.',
        );
      }
      await input.setPosition(offset + paddedSize);
      offset += paddedSize;
    }
  } finally {
    await input.close();
  }
  throw const FormatException(
    'Root-data archive has no valid end-of-archive marker.',
  );
}

String _tarName(List<int> header) {
  final name = _readField(header, 0, 100);
  final prefix = _readField(header, 345, 155);
  return prefix.isEmpty ? name : '$prefix/$name';
}

String _readField(List<int> bytes, int start, int length) {
  final field = bytes.sublist(start, start + length);
  final end = field.indexOf(0);
  return utf8.decode(end < 0 ? field : field.sublist(0, end));
}

String _normalizeRelativePath(String path) {
  if (path.isEmpty || path.startsWith('/') || path.contains('\\')) {
    throw const FormatException(
      'Root-data archive contains an absolute or invalid path.',
    );
  }
  var value = path;
  while (value.startsWith('./')) {
    value = value.substring(2);
  }
  value = value.replaceFirst(RegExp(r'/+$'), '');
  if (value.isEmpty || value == '.') return '.';
  final parts = value.split('/');
  if (parts.any((part) => part.isEmpty || part == '..')) {
    throw const FormatException(
      'Root-data archive contains a path traversal entry.',
    );
  }
  return parts.where((part) => part != '.').join('/');
}

void _validateLinkTarget(String path, String target) {
  if (target.isEmpty || target.startsWith('/') || target.contains('\\')) {
    throw const FormatException(
      'Root-data archive contains an unsafe symbolic link.',
    );
  }
  final resolved = <String>[if (path != '.') ...path.split('/')..removeLast()];
  for (final part in target.split('/')) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      if (resolved.isEmpty) {
        throw const FormatException(
          'Root-data archive contains a symbolic link outside its data folder.',
        );
      }
      resolved.removeLast();
    } else {
      resolved.add(part);
    }
  }
}

void _validateChecksum(List<int> header) {
  final expected = _parseOctal(header, 148, 8, 'checksum');
  var actual = 0;
  for (var index = 0; index < header.length; index++) {
    actual += index >= 148 && index < 156 ? 32 : header[index];
  }
  if (actual != expected) {
    throw const FormatException('Root-data archive has an invalid tar header.');
  }
}

int _parseOctal(List<int> bytes, int start, int length, String field) {
  final value = bytes.sublist(start, start + length);
  if (value.any((byte) => byte > 127)) {
    throw FormatException('Root-data archive has an invalid $field field.');
  }
  final text = ascii.decode(value).replaceAll('\u0000', '').trim();
  if (text.isEmpty) return 0;
  if (!RegExp(r'^[0-7]+$').hasMatch(text)) {
    throw FormatException('Root-data archive has an invalid $field field.');
  }
  return int.parse(text, radix: 8);
}
