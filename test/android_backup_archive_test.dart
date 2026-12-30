import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/domain/android_backup_archive.dart';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'android-backup-archive-test-',
    );
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test(
    'distinguishes an empty compressed TAR from a captured backup',
    () async {
      final empty = File('${directory.path}/empty.ab');
      await empty.writeAsBytes([
        ...ascii.encode('ANDROID BACKUP\n5\n1\nnone\n'),
        ...ZLibCodec().encode(List.filled(1024, 0)),
      ]);
      final captured = await _createBackup(
        directory,
        'captured.ab',
        packageName: 'org.example.notes',
      );
      expect(await AndroidBackupArchive.hasPayload(empty), isFalse);
      expect(await AndroidBackupArchive.hasPayload(captured), isTrue);
    },
  );

  test(
    'merges Android backups while preserving members and long-name records',
    () async {
      final longSegment = List.filled(8, 'long-backup-path-').join();
      final longMemberName =
          'apps/org.example.second/${longSegment}payload.bin';
      final first = await _createBackup(
        directory,
        'first.ab',
        packageName: 'org.example.first',
      );
      final second = await _createBackup(
        directory,
        'second.ab',
        packageName: 'org.example.second',
        compressed: false,
        memberName: longMemberName,
      );
      final output = File('${directory.path}/merged.ab');

      await AndroidBackupArchive.merge([first, second], output);

      final bytes = await output.readAsBytes();
      const header = 'ANDROID BACKUP\n5\n1\nnone\n';
      final headerLength = ascii.encode(header).length;
      expect(ascii.decode(bytes.take(headerLength).toList()), header);
      final tarBytes = ZLibCodec().decode(bytes.sublist(headerLength));
      final archive = TarDecoder().decodeBytes(tarBytes, verify: true);
      final names = archive.files.map((file) => file.name).toSet();
      expect(names, contains('apps/org.example.first/_manifest'));
      expect(names, contains(longMemberName));
    },
  );

  test('encrypted backups are rejected for merge', () async {
    final encrypted = File('${directory.path}/encrypted.ab');
    await encrypted.writeAsBytes(
      ascii.encode('ANDROID BACKUP\n5\n1\nAES-256\nsynthetic payload'),
    );
    final plain = await _createBackup(
      directory,
      'plain.ab',
      packageName: 'org.example.plain',
    );
    final output = File('${directory.path}/merged.ab');

    await expectLater(
      AndroidBackupArchive.merge([plain, encrypted], output),
      throwsA(isA<AndroidBackupMergeUnsupportedException>()),
    );
    expect(await output.exists(), isFalse);
  });

  test('different Android backup versions are rejected for merge', () async {
    final first = await _createBackup(
      directory,
      'v4.ab',
      packageName: 'org.example.first',
      version: 4,
    );
    final second = await _createBackup(
      directory,
      'v5.ab',
      packageName: 'org.example.second',
      version: 5,
    );

    await expectLater(
      AndroidBackupArchive.merge([
        first,
        second,
      ], File('${directory.path}/merged.ab')),
      throwsA(isA<AndroidBackupMergeUnsupportedException>()),
    );
  });

  test(
    'rejects invalid TAR checksums without leaving a partial output',
    () async {
      final first = await _createBackup(
        directory,
        'first.ab',
        packageName: 'org.example.first',
      );
      final second = await _createBackup(
        directory,
        'second.ab',
        packageName: 'org.example.second',
      );
      final bytes = await second.readAsBytes();
      final headerLength = ascii.encode('ANDROID BACKUP\n5\n1\nnone\n').length;
      final tarBytes = ZLibCodec().decode(bytes.sublist(headerLength));
      tarBytes[0] = tarBytes[0] ^ 1;
      await second.writeAsBytes([
        ...ascii.encode('ANDROID BACKUP\n5\n1\nnone\n'),
        ...ZLibCodec().encode(tarBytes),
      ]);
      final output = File('${directory.path}/merged.ab');

      await expectLater(
        AndroidBackupArchive.merge([first, second], output),
        throwsA(isA<FormatException>()),
      );
      expect(await output.exists(), isFalse);
    },
  );
}

Future<File> _createBackup(
  Directory directory,
  String name, {
  required String packageName,
  int version = 5,
  bool compressed = true,
  String? memberName,
}) async {
  final tar = TarEncoder().encode(
    Archive()..addFile(
      ArchiveFile.string(
        memberName ?? 'apps/$packageName/_manifest',
        'synthetic backup for $packageName',
      ),
    ),
  );
  final header = ascii.encode(
    'ANDROID BACKUP\n$version\n${compressed ? 1 : 0}\nnone\n',
  );
  final file = File('${directory.path}/$name');
  await file.writeAsBytes([
    ...header,
    ...(compressed ? ZLibCodec().encode(tar) : tar),
  ]);
  return file;
}
