import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/domain/root_data_archive.dart';

import 'support/tar_fixture.dart';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('root-tar-test-');
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('accepts a regular relative file in a tar archive', () async {
    final file = File('${directory.path}/safe.tar');
    await file.writeAsBytes(tarWithFile(name: 'databases/notes.db'));

    await expectLater(validateRootDataTar(file), completes);
  });

  test('accepts and validates a GNU long-name extension', () async {
    final safe = File('${directory.path}/long-name.tar');
    await safe.writeAsBytes(tarWithLongName(name: 'files/${'n' * 110}.db'));
    await expectLater(validateRootDataTar(safe), completes);

    final traversal = File('${directory.path}/long-name-traversal.tar');
    await traversal.writeAsBytes(tarWithLongName(name: '../outside'));
    await expectLater(validateRootDataTar(traversal), throwsFormatException);
  });

  test('rejects traversal and unsupported tar entry types', () async {
    final traversal = File('${directory.path}/traversal.tar');
    await traversal.writeAsBytes(tarWithFile(name: '../outside'));
    await expectLater(validateRootDataTar(traversal), throwsFormatException);

    final hardLink = File('${directory.path}/hard-link.tar');
    await hardLink.writeAsBytes(tarWithFile(name: 'linked', type: 49));
    await expectLater(validateRootDataTar(hardLink), throwsFormatException);
  });
}
