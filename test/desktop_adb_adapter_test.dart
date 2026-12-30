import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/desktop_adb_adapter.dart';
import 'package:pocket_archive/platform/device_adapter.dart';

void main() {
  late Directory directory;
  late File source;

  const device = DeviceInfo(
    id: 'test-device',
    displayName: 'Test device',
    connectionState: DeviceConnectionState.ready,
    accessMode: DeviceAccessMode.adb,
    capabilities: DeviceCapabilities(
      apkBackup: true,
      apkRestore: true,
      sharedExternalFiles: false,
      androidManagedBackup: false,
      privateAppData: false,
    ),
  );
  const app = InstalledApp(
    packageName: 'org.example.notes',
    label: 'Example Notes',
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'desktop-adb-export-apks-test-',
    );
    source = File('${directory.path}/source.apk');
    await source.writeAsBytes(const [1, 2, 3, 4]);
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('detects argument errors for legacy commands omitted from help', () {
    expect(
      DesktopAdbAdapter.recognizesLegacyCommand(
        'backup',
        'adb: backup either needs a list of packages or -all/-shared',
      ),
      isTrue,
    );
    expect(
      DesktopAdbAdapter.recognizesLegacyCommand(
        'restore',
        'adb: usage: adb restore FILENAME [ARG]...',
      ),
      isTrue,
    );
    expect(
      DesktopAdbAdapter.recognizesLegacyCommand(
        'backup',
        'adb: unknown command backup',
      ),
      isFalse,
    );
  });

  test('accepts valid Android APK paths containing equals signs', () async {
    const remotePath =
        '/data/app/~~install-id==/org.example.notes-build-id==/base.apk';
    final adapter = await _adapterReporting(directory, source, remotePath);

    final apks = await adapter.exportApks(device, app, directory);

    expect(apks, hasLength(1));
    expect(apks.single.splitName, 'base');
    expect(await apks.single.file.readAsBytes(), [1, 2, 3, 4]);
  });

  test('continues rejecting APK paths that traverse directories', () async {
    final adapter = await _adapterReporting(
      directory,
      source,
      '/data/app/../outside/org.example.notes/base.apk',
    );

    await expectLater(
      adapter.exportApks(device, app, directory),
      throwsA(isA<DeviceAdapterException>()),
    );
  });
}

Future<DesktopAdbAdapter> _adapterReporting(
  Directory directory,
  File source,
  String remotePath,
) async {
  final executable = File('${directory.path}/fake-adb.sh');
  await executable.writeAsString('''#!/bin/sh
case "\$3" in
  shell)
    printf '%s\\n' 'package:$remotePath'
    ;;
  pull)
    cp '${source.path}' "\$5"
    ;;
  *)
    exit 99
    ;;
esac
''');
  final chmod = await Process.run('chmod', ['+x', executable.path]);
  if (chmod.exitCode != 0) {
    throw StateError('Could not make the fake ADB executable.');
  }
  return DesktopAdbAdapter(adbExecutable: executable.path);
}
