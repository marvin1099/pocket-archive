import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/archive/pocket_archive.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/device_adapter.dart';

void main() {
  late Directory testDirectory;
  late PocketArchiveService service;

  setUp(() async {
    testDirectory = await Directory.systemTemp.createTemp(
      'pocket-archive-test-',
    );
    service = PocketArchiveService(
      temporaryDirectoryProvider: () async => testDirectory,
    );
  });

  tearDown(() async {
    if (await testDirectory.exists()) {
      await testDirectory.delete(recursive: true);
    }
  });

  test('round-trips an authenticated encrypted APK archive', () async {
    final source = File('${testDirectory.path}/example.apk');
    await source.writeAsBytes(List<int>.generate(2048, (index) => index % 251));
    final certificate = List.filled(64, 'b').join();
    final app = InstalledApp(
      packageName: 'org.example.notes',
      label: 'Example Notes',
      versionName: '1.2.3',
      versionCode: 123,
      targetSdk: 35,
      signingCertificateSha256: [certificate],
    );
    const device = DeviceInfo(
      id: 'device-serial',
      displayName: 'Pixel',
      model: 'Pixel',
      androidRelease: '15',
      androidSdk: 35,
      buildType: 'user',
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
    final asset = ArchiveApkAsset(
      packageName: app.packageName,
      apk: ApkFile(file: source, splitName: 'base'),
      sha256: await sha256File(source),
      size: await source.length(),
    );
    final destination = File('${testDirectory.path}/sample.pocket');

    final created = await service.createArchive(
      destination: destination,
      device: device,
      apps: [
        ArchiveAppInput(
          app: app,
          requestedArtifacts: const [ArtifactType.apk],
          assets: [asset],
        ),
      ],
      password: 'a long, memorable password',
    );

    expect(await destination.exists(), isTrue);
    expect(created.manifest.complete, isFalse);
    expect(created.manifest.result, 'partial');
    expect(created.manifest.apps.single.signingCertificateSha256, [
      certificate,
    ]);

    final opened = await service.openArchive(
      file: destination,
      password: 'a long, memorable password',
    );
    expect(opened.manifest.apps.single.packageName, app.packageName);
    final files = await opened.extractApps({app.packageName});
    final restored = files[app.packageName]!.single;
    expect(await restored.readAsBytes(), await source.readAsBytes());
    await opened.close();
  });

  test(
    'rejects an incorrect archive password without exposing a payload',
    () async {
      final source = File('${testDirectory.path}/example.apk');
      await source.writeAsBytes([1, 2, 3, 4]);
      const app = InstalledApp(
        packageName: 'org.example.app',
        label: 'Example',
      );
      const device = DeviceInfo(
        id: 'device',
        displayName: 'Device',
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
      final destination = File('${testDirectory.path}/wrong-password.pocket');
      await service.createArchive(
        destination: destination,
        device: device,
        apps: [
          ArchiveAppInput(
            app: app,
            requestedArtifacts: const [ArtifactType.apk],
            assets: [
              ArchiveApkAsset(
                packageName: app.packageName,
                apk: ApkFile(file: source, splitName: 'base'),
                sha256: await sha256File(source),
                size: await source.length(),
              ),
            ],
          ),
        ],
        password: 'correct horse battery staple',
      );

      await expectLater(
        service.openArchive(file: destination, password: 'wrong password'),
        throwsA(isA<SecretBoxAuthenticationError>()),
      );
    },
  );
}
