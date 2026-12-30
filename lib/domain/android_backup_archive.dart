import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Indicates that valid Android backup files cannot be combined into one
/// restore stream without additional credentials or format conversion.
class AndroidBackupMergeUnsupportedException implements Exception {
  const AndroidBackupMergeUnsupportedException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Merges unencrypted Android `.ab` files while preserving the original TAR
/// member headers and order. Re-encoding these TARs can drop PAX metadata that
/// Android's restore parser relies on.
class AndroidBackupArchive {
  const AndroidBackupArchive._();

  static const _backupHeader = 'ANDROID BACKUP\n';
  static const _maximumHeaderPrefixBytes = 8192;
  static const _tarBlockSize = 512;
  static const _tarEndMarkerSize = _tarBlockSize * 2;
  static const _maximumTarMembers = 1000000;

  /// Detects an empty plaintext TAR returned by Android after an omission.
  /// Encrypted backups remain opaque.
  static Future<bool> hasPayload(File backup) async {
    final _AndroidBackupParameters parameters;
    try {
      parameters = await _readParameters(backup);
    } on AndroidBackupMergeUnsupportedException {
      return true;
    }
    final reader = _TarStreamReader(_payloadStream(backup, parameters));
    try {
      final header = await reader._readExactly(
        _tarBlockSize,
        allowCleanEof: true,
      );
      if (header == null || _isZeroBlock(header)) return false;
      _validateTarHeader(header);
      return true;
    } finally {
      await reader.close();
    }
  }

  static Stream<List<int>> _payloadStream(
    File backup,
    _AndroidBackupParameters parameters,
  ) {
    final stream = backup.openRead(parameters.payloadOffset);
    return parameters.compression == 1 ? ZLibDecoder().bind(stream) : stream;
  }

  /// Writes [backups] into one compressed, unencrypted `.ab` file.
  ///
  /// Backups must use the same Android backup format version. Encryption is
  /// not stripped: encrypted inputs must be restored separately by Android.
  static Future<void> merge(List<File> backups, File destination) async {
    if (backups.length < 2) {
      throw ArgumentError.value(
        backups.length,
        'backups.length',
        'At least two Android backups are required to merge.',
      );
    }

    final canonicalDestination = destination.absolute.path;
    if (backups.any((backup) => backup.absolute.path == canonicalDestination)) {
      throw ArgumentError('The merged backup must not overwrite an input.');
    }

    final parameters = <_AndroidBackupParameters>[];
    for (final backup in backups) {
      parameters.add(await _readParameters(backup));
    }

    final version = parameters.first.version;
    if (parameters.any((item) => item.version != version)) {
      throw const AndroidBackupMergeUnsupportedException(
        'These .ab files use different Android backup versions and must be restored separately.',
      );
    }
    await destination.parent.create(recursive: true);
    final output = destination.openWrite();
    output.add(ascii.encode('$_backupHeader$version\n1\nnone\n'));
    final compressor = ZLibEncoder().startChunkedConversion(
      _NonClosingSink(output),
    );
    var compressorClosed = false;
    var completed = false;

    try {
      for (var index = 0; index < backups.length; index++) {
        final backup = backups[index];
        final item = parameters[index];
        final reader = _TarStreamReader(_payloadStream(backup, item));
        try {
          await reader.writeMembersTo(compressor);
        } finally {
          await reader.close();
        }
      }

      compressor.add(Uint8List(_tarEndMarkerSize));
      compressor.close();
      compressorClosed = true;
      await output.flush();
      await output.close();
      completed = true;
    } catch (_) {
      if (!compressorClosed) {
        try {
          compressor.close();
        } catch (_) {
          // The output is discarded below.
        }
      }
      try {
        await output.close();
      } catch (_) {
        // The output is discarded below.
      }
      rethrow;
    } finally {
      if (!completed && await destination.exists()) {
        await destination.delete();
      }
    }
  }

  static Future<_AndroidBackupParameters> _readParameters(File file) async {
    if (!await file.exists()) {
      throw FormatException('An Android .ab backup is missing: ${file.path}');
    }
    final length = await file.length();
    if (length <= _backupHeader.length) {
      throw FormatException('An Android .ab backup is empty: ${file.path}');
    }

    final handle = await file.open();
    final prefix = <int>[];
    try {
      final limit = math.min(length, _maximumHeaderPrefixBytes).toInt();
      while (prefix.length < limit) {
        final chunk = await handle.read(
          math.min(1024, limit - prefix.length).toInt(),
        );
        if (chunk.isEmpty) break;
        prefix.addAll(chunk);
      }
    } finally {
      await handle.close();
    }

    var offset = 0;
    String readLine(String field) {
      final newline = prefix.indexOf(10, offset);
      if (newline < 0) {
        throw FormatException('The Android .ab $field header is truncated.');
      }
      var value = ascii.decode(prefix.sublist(offset, newline));
      offset = newline + 1;
      if (value.endsWith('\r')) value = value.substring(0, value.length - 1);
      return value;
    }

    if (readLine('magic') != 'ANDROID BACKUP') {
      throw FormatException('The file is not a valid Android .ab backup.');
    }
    final version = int.tryParse(readLine('version'));
    if (version == null || version < 1 || version > 5) {
      throw FormatException('The Android .ab backup version is unsupported.');
    }
    final compression = int.tryParse(readLine('compression'));
    if (compression == null || (compression != 0 && compression != 1)) {
      throw FormatException('The Android .ab compression mode is unsupported.');
    }
    final encryption = readLine('encryption');
    if (encryption != 'none' && encryption != 'AES-256') {
      throw const AndroidBackupMergeUnsupportedException(
        'The Android .ab encryption mode is unsupported; restore these files separately.',
      );
    }
    if (encryption == 'AES-256') {
      throw const AndroidBackupMergeUnsupportedException(
        'Encrypted .ab files cannot be merged without their passphrases; restore them separately.',
      );
    }
    if (offset >= length) {
      throw FormatException('The Android .ab backup has no payload.');
    }

    return _AndroidBackupParameters(
      version: version,
      compression: compression,
      payloadOffset: offset,
    );
  }

  static int _parseTarNumber(Uint8List field, {bool allowBase256 = true}) {
    if (field.isEmpty) {
      throw const FormatException('An empty TAR number field.');
    }
    if (allowBase256 && (field.first & 0x80) != 0) {
      if ((field.first & 0x40) != 0) {
        throw const FormatException('Negative TAR member sizes are invalid.');
      }
      var value = field.first & 0x7f;
      for (final byte in field.skip(1)) {
        value = (value << 8) | byte;
      }
      return value;
    }

    var index = 0;
    while (index < field.length &&
        (field[index] == 0 || field[index] == 0x20)) {
      index++;
    }
    var value = 0;
    var foundDigit = false;
    for (; index < field.length; index++) {
      final byte = field[index];
      if (byte == 0 || byte == 0x20) break;
      if (byte < 0x30 || byte > 0x37) {
        throw const FormatException('An Android .ab TAR number is invalid.');
      }
      foundDigit = true;
      value = (value << 3) | (byte - 0x30);
    }
    return foundDigit ? value : 0;
  }

  static bool _isZeroBlock(Uint8List block) => block.every((byte) => byte == 0);

  static void _validateTarHeader(Uint8List header) {
    final expected = _parseTarNumber(
      Uint8List.sublistView(header, 148, 156),
      allowBase256: false,
    );
    var actual = 0;
    for (var index = 0; index < header.length; index++) {
      actual += index >= 148 && index < 156 ? 0x20 : header[index];
    }
    if (actual != expected) {
      throw const FormatException(
        'An Android .ab TAR header checksum is invalid.',
      );
    }
  }
}

class _AndroidBackupParameters {
  const _AndroidBackupParameters({
    required this.version,
    required this.compression,
    required this.payloadOffset,
  });

  final int version;
  final int compression;
  final int payloadOffset;
}

class _NonClosingSink implements Sink<List<int>> {
  const _NonClosingSink(this._sink);

  final IOSink _sink;

  @override
  void add(List<int> data) => _sink.add(data);

  @override
  void close() {}
}

class _TarStreamReader {
  _TarStreamReader(Stream<List<int>> stream)
    : _iterator = StreamIterator<List<int>>(stream);

  final StreamIterator<List<int>> _iterator;
  List<int> _chunk = const [];
  int _chunkOffset = 0;
  bool _ended = false;

  Future<void> writeMembersTo(Sink<List<int>> destination) async {
    var memberCount = 0;
    while (true) {
      final header = await _readExactly(
        AndroidBackupArchive._tarBlockSize,
        allowCleanEof: true,
      );
      if (header == null) {
        throw const FormatException('An Android .ab TAR has no end marker.');
      }
      if (AndroidBackupArchive._isZeroBlock(header)) {
        final secondEndBlock = await _readExactly(
          AndroidBackupArchive._tarBlockSize,
        );
        if (!AndroidBackupArchive._isZeroBlock(secondEndBlock!)) {
          throw const FormatException(
            'An Android .ab TAR end marker is invalid.',
          );
        }
        await _requireZeroTail();
        return;
      }

      AndroidBackupArchive._validateTarHeader(header);
      final size = AndroidBackupArchive._parseTarNumber(
        Uint8List.sublistView(header, 124, 136),
      );
      final paddedSize =
          ((size + AndroidBackupArchive._tarBlockSize - 1) ~/
              AndroidBackupArchive._tarBlockSize) *
          AndroidBackupArchive._tarBlockSize;

      destination.add(header);
      await _copyExactly(paddedSize, destination);
      memberCount++;
      if (memberCount > AndroidBackupArchive._maximumTarMembers) {
        throw const FormatException(
          'The Android .ab TAR contains too many entries.',
        );
      }
    }
  }

  Future<Uint8List?> _readExactly(
    int count, {
    bool allowCleanEof = false,
  }) async {
    final result = Uint8List(count);
    var copied = 0;
    while (copied < count) {
      if (_chunkOffset >= _chunk.length) {
        if (!await _moveNext()) {
          if (copied == 0 && allowCleanEof) return null;
          throw const FormatException('An Android .ab TAR is truncated.');
        }
        if (_chunk.isEmpty) continue;
      }
      final amount = math
          .min(count - copied, _chunk.length - _chunkOffset)
          .toInt();
      result.setRange(copied, copied + amount, _chunk, _chunkOffset);
      copied += amount;
      _chunkOffset += amount;
    }
    return result;
  }

  Future<void> _copyExactly(int count, Sink<List<int>> destination) async {
    var remaining = count;
    while (remaining > 0) {
      if (_chunkOffset >= _chunk.length) {
        if (!await _moveNext()) {
          throw const FormatException(
            'An Android .ab TAR member is truncated.',
          );
        }
        if (_chunk.isEmpty) continue;
      }
      final amount = math.min(remaining, _chunk.length - _chunkOffset).toInt();
      final chunk = _chunk;
      if (chunk is Uint8List) {
        destination.add(
          Uint8List.sublistView(chunk, _chunkOffset, _chunkOffset + amount),
        );
      } else {
        destination.add(chunk.sublist(_chunkOffset, _chunkOffset + amount));
      }
      _chunkOffset += amount;
      remaining -= amount;
    }
  }

  Future<void> _requireZeroTail() async {
    while (true) {
      while (_chunkOffset < _chunk.length) {
        if (_chunk[_chunkOffset] != 0) {
          throw const FormatException(
            'Unexpected data follows the Android .ab TAR end marker.',
          );
        }
        _chunkOffset++;
      }
      if (!await _moveNext()) return;
    }
  }

  Future<bool> _moveNext() async {
    if (_ended) return false;
    _ended = !await _iterator.moveNext();
    if (_ended) return false;
    _chunk = _iterator.current;
    _chunkOffset = 0;
    return true;
  }

  Future<void> close() async {
    await _iterator.cancel();
  }
}
