import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/archive/pocket_archive.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/device_adapter.dart';

import 'support/tar_fixture.dart';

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

  test('a corrupt replacement leaves the previous archive intact', () async {
    final destination = File('${testDirectory.path}/backup.zip');
    final source = File('${testDirectory.path}/base.apk');
    await source.writeAsBytes([1, 2, 3]);
    const app = InstalledApp(packageName: 'org.example.notes', label: 'Notes');
    final inputs = [
      ArchiveAppInput(
        app: app,
        requestedArtifacts: const [ArtifactType.apk],
        assets: [
          ArchiveApkAsset(
            packageName: app.packageName,
            apk: ApkFile(file: source, splitName: 'base'),
            sha256: await sha256File(source),
            size: 3,
          ),
        ],
      ),
    ];
    await service.createArchive(
      destination: destination,
      device: _fixtureDevice,
      apps: inputs,
      password: null,
      format: ArchiveFormat.zip,
    );
    final original = await destination.readAsBytes();
    await source.writeAsBytes([4, 5, 6]);
    await expectLater(
      service.createArchive(
        destination: destination,
        device: _fixtureDevice,
        apps: inputs,
        password: null,
        format: ArchiveFormat.zip,
        replaceExisting: true,
      ),
      throwsA(isA<FormatException>()),
    );
    expect(await destination.readAsBytes(), original);
    expect(
      await testDirectory.list().map((entry) => entry.path).toList(),
      unorderedEquals([source.path, destination.path]),
    );
    final oldArchive = await service.openArchive(
      file: destination,
      password: null,
    );
    try {
      final replacementSource = File(
        '${testDirectory.path}/replacement.pocket',
      );
      await service.convertArchive(
        source: oldArchive,
        destination: replacementSource,
        format: ArchiveFormat.pocket,
        password: null,
      );
      final replacement = await service.openArchive(
        file: replacementSource,
        password: null,
      );
      try {
        await service.convertArchive(
          source: replacement,
          destination: destination,
          format: ArchiveFormat.pocket,
          password: null,
          replaceExisting: true,
        );
      } finally {
        await replacement.close();
      }
    } finally {
      await oldArchive.close();
    }
    final published = await service.openArchive(
      file: destination,
      password: null,
    );
    try {
      expect(published.format, ArchiveFormat.pocket);
      await published.extractApps(const {});
    } finally {
      await published.close();
    }
  });

  test(
    'conversion preserves root TARs and rejects replacing its own source',
    () async {
      final tar = File('${testDirectory.path}/private-credential.tar');
      final bytes = tarWithFile(name: 'databases/example.db');
      await tar.writeAsBytes(bytes);
      const app = InstalledApp(
        packageName: 'org.example.notes',
        label: 'Notes',
      );
      final original = File('${testDirectory.path}/backup.zip');
      await service.createArchive(
        destination: original,
        device: _fixtureDevice,
        password: null,
        format: ArchiveFormat.zip,
        apps: [
          ArchiveAppInput(
            app: app,
            requestedArtifacts: const [ArtifactType.privateAppData],
            rootDataAssets: [
              ArchiveRootDataAsset(
                packageName: app.packageName,
                artifactType: ArtifactType.privateAppData,
                partName: 'private-credential',
                file: tar,
                sha256: await sha256File(tar),
                size: bytes.length,
              ),
            ],
          ),
        ],
      );
      final opened = await service.openArchive(file: original, password: null);
      try {
        await expectLater(
          service.convertArchive(
            source: opened,
            destination: original,
            format: ArchiveFormat.pocket,
            password: null,
            replaceExisting: true,
          ),
          throwsA(isA<FileSystemException>()),
        );
        final destination = File('${testDirectory.path}/converted.pocket');
        await service.convertArchive(
          source: opened,
          destination: destination,
          format: ArchiveFormat.pocket,
          password: null,
        );
        final converted = await service.openArchive(
          file: destination,
          password: null,
        );
        try {
          final files = await converted.extractApps({
            app.packageName,
          }, artifactType: ArtifactType.privateAppData);
          expect(await files[app.packageName]!.single.readAsBytes(), bytes);
        } finally {
          await converted.close();
        }
      } finally {
        await opened.close();
      }
    },
  );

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
      password: 'short',
    );

    expect(await destination.exists(), isTrue);
    expect(created.encrypted, isTrue);
    expect(await service.requiresPassword(destination), isTrue);
    expect(created.manifest.complete, isFalse);
    expect(created.manifest.result, 'partial');
    expect(created.manifest.apps.single.signingCertificateSha256, [
      certificate,
    ]);

    final opened = await service.openArchive(
      file: destination,
      password: 'short',
    );
    expect(opened.manifest.apps.single.packageName, app.packageName);
    final files = await opened.extractApps({app.packageName});
    final restored = files[app.packageName]!.single;
    expect(await restored.readAsBytes(), await source.readAsBytes());
    await opened.close();
  });

  test('writes a no-password archive as a standard, readable ZIP', () async {
    final source = File('${testDirectory.path}/example.apk');
    await source.writeAsBytes(List<int>.generate(4096, (index) => index % 251));
    const app = InstalledApp(
      packageName: 'org.example.notes',
      label: 'Example Notes',
    );
    const device = DeviceInfo(
      id: 'device-serial',
      displayName: 'Pixel',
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
    final destination = File('${testDirectory.path}/open.zip.pocket');
    final apps = [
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
    ];
    final created = await service.createArchive(
      destination: destination,
      device: device,
      apps: apps,
      password: null,
      format: ArchiveFormat.zip,
    );

    expect(created.encrypted, isFalse);
    expect(await destination.openRead(0, 4).first, [0x50, 0x4b, 0x03, 0x04]);
    expect(await service.requiresPassword(destination), isFalse);
    if (Platform.isLinux) {
      try {
        final result = await Process.run('unzip', ['-t', destination.path]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } on ProcessException {
        // unzip is optional on minimal Linux test environments.
      }
    }

    final opened = await service.openArchive(file: destination, password: null);
    expect(opened.encrypted, isFalse);
    expect(opened.manifest.apps.single.packageName, app.packageName);
    final extracted = await opened.extractApps({app.packageName});
    expect(
      await extracted[app.packageName]!.single.readAsBytes(),
      await source.readAsBytes(),
    );
    await opened.close();

    final zip64File = File('${testDirectory.path}/zip64.pocket');
    final zip64Service = PocketArchiveService.forceZip64ForTesting(
      temporaryDirectoryProvider: () async => testDirectory,
    );
    await zip64Service.createArchive(
      destination: zip64File,
      device: device,
      apps: apps,
      password: null,
      format: ArchiveFormat.zip,
    );
    final zip64Opened = await service.openArchive(
      file: zip64File,
      password: null,
    );
    expect(zip64Opened.manifest.apps.single.packageName, app.packageName);
    final zip64Extracted = await zip64Opened.extractApps({app.packageName});
    expect(
      await zip64Extracted[app.packageName]!.single.readAsBytes(),
      await source.readAsBytes(),
    );
    await zip64Opened.close();
    if (Platform.isLinux) {
      try {
        final result = await Process.run('unzip', ['-t', zip64File.path]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } on ProcessException {
        // unzip is optional on minimal Linux test environments.
      }
    }
  });

  test('supports all format and encryption combinations and converts both ways', () async {
    final source = File('${testDirectory.path}/example.apk');
    final sourceBytes = List<int>.generate(4099, (index) => index % 251);
    await source.writeAsBytes(sourceBytes);
    const app = InstalledApp(
      packageName: 'org.example.notes',
      label: 'Example Notes',
      versionName: '1.2.3',
      versionCode: 123,
    );
    const device = DeviceInfo(
      id: 'device-serial',
      displayName: 'Pixel',
      model: 'Pixel',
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
    final appInput = ArchiveAppInput(
      app: app,
      requestedArtifacts: const [ArtifactType.apk],
      assets: [
        ArchiveApkAsset(
          packageName: app.packageName,
          apk: ApkFile(file: source, splitName: 'base'),
          sha256: await sha256File(source),
          size: sourceBytes.length,
        ),
      ],
    );
    final createdFiles = <ArchiveFormat, Map<bool, File>>{};
    for (final format in ArchiveFormat.values) {
      createdFiles[format] = {};
      for (final encrypted in [false, true]) {
        final destination = File(
          '${testDirectory.path}/combination-${format.extension}-${encrypted ? 'encrypted' : 'open'}.${format.extension}',
        );
        final password = encrypted ? 'a suitably long test phrase' : null;
        final created = await service.createArchive(
          destination: destination,
          device: device,
          apps: [appInput],
          password: password,
          format: format,
        );
        createdFiles[format]![encrypted] = destination;
        expect(created.format, format);
        expect(created.encrypted, encrypted);
        expect(await service.requiresPassword(destination), encrypted);
        final signature = await destination.openRead(0, 8).first;
        if (format == ArchiveFormat.zip) {
          expect(signature.take(4).toList(), [0x50, 0x4b, 0x03, 0x04]);
        } else if (!encrypted) {
          expect(signature, 'POCKPAY1'.codeUnits);
        }
        if (format == ArchiveFormat.zip && encrypted) {
          if (Platform.isLinux) {
            try {
              final result = await Process.run('7z', [
                't',
                '-p${password!}',
                destination.path,
              ]);
              expect(
                result.exitCode,
                0,
                reason: '${result.stdout}\n${result.stderr}',
              );

              final externalDirectory = Directory(
                '${testDirectory.path}/seven-zip-source',
              );
              await externalDirectory.create();
              final unpacked = await Process.run('7z', [
                'x',
                '-y',
                '-o${externalDirectory.path}',
                createdFiles[ArchiveFormat.zip]![false]!.path,
              ]);
              expect(
                unpacked.exitCode,
                0,
                reason: '${unpacked.stdout}\n${unpacked.stderr}',
              );
              final externalEncrypted = File(
                '${testDirectory.path}/seven-zip-created.zip',
              );
              final repacked = await Process.run('7z', [
                'a',
                '-tzip',
                '-p$password',
                '-mem=AES256',
                externalEncrypted.path,
                'manifest.json',
                'apps/${app.packageName}/base.apk',
              ], workingDirectory: externalDirectory.path);
              expect(
                repacked.exitCode,
                0,
                reason: '${repacked.stdout}\n${repacked.stderr}',
              );
              final externallyCreated = await service.openArchive(
                file: externalEncrypted,
                password: password,
              );
              final externalFiles = await externallyCreated.extractApps({
                app.packageName,
              });
              expect(
                await externalFiles[app.packageName]!.single.readAsBytes(),
                sourceBytes,
              );
              await externallyCreated.close();
              await externalDirectory.delete(recursive: true);
            } on ProcessException {
              // 7-Zip is optional on minimal Linux test environments.
            }
            try {
              final extractionDirectory = Directory(
                '${testDirectory.path}/libarchive-extract',
              );
              await extractionDirectory.create();
              final result = await Process.run('bsdtar', [
                '--passphrase=$password',
                '-xf',
                destination.path,
                '-C',
                extractionDirectory.path,
                'apps/${app.packageName}/base.apk',
              ]);
              expect(
                result.exitCode,
                0,
                reason: '${result.stdout}\n${result.stderr}',
              );
              final extracted = File(
                '${extractionDirectory.path}/apps/${app.packageName}/base.apk',
              );
              expect(await extracted.readAsBytes(), sourceBytes);
              await extractionDirectory.delete(recursive: true);
            } on ProcessException {
              // libarchive / bsdtar is optional on minimal Linux environments.
            }
          }
          await expectLater(
            service.openArchive(
              file: destination,
              password: 'the wrong password',
            ),
            throwsA(isA<FormatException>()),
          );
        }

        final opened = await service.openArchive(
          file: destination,
          password: password,
        );
        expect(opened.format, format);
        expect(opened.encrypted, encrypted);
        final extracted = await opened.extractApps({app.packageName});
        expect(
          await extracted[app.packageName]!.single.readAsBytes(),
          sourceBytes,
        );
        await opened.close();
      }
    }

    final zip64Service = PocketArchiveService.forceZip64ForTesting(
      temporaryDirectoryProvider: () async => testDirectory,
    );
    final zip64Encrypted = File('${testDirectory.path}/zip64-aes.zip');
    await zip64Service.createArchive(
      destination: zip64Encrypted,
      device: device,
      apps: [appInput],
      password: 'a suitably long test phrase',
      format: ArchiveFormat.zip,
    );
    final zip64Opened = await service.openArchive(
      file: zip64Encrypted,
      password: 'a suitably long test phrase',
    );
    final zip64Assets = await zip64Opened.extractApps({app.packageName});
    expect(
      await zip64Assets[app.packageName]!.single.readAsBytes(),
      sourceBytes,
    );
    await zip64Opened.close();
    if (Platform.isLinux) {
      try {
        final result = await Process.run('7z', [
          't',
          '-pa suitably long test phrase',
          zip64Encrypted.path,
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
      } on ProcessException {
        // 7-Zip is optional on minimal Linux test environments.
      }
    }

    final zipEncrypted = await service.openArchive(
      file: createdFiles[ArchiveFormat.zip]![true]!,
      password: 'a suitably long test phrase',
    );
    final sourceCreatedAt = zipEncrypted.manifest.createdAt;
    final convertedPocket = File('${testDirectory.path}/converted.pocket');
    await service.convertArchive(
      source: zipEncrypted,
      destination: convertedPocket,
      format: ArchiveFormat.pocket,
      password: null,
    );
    await zipEncrypted.close();

    final pocketOpened = await service.openArchive(
      file: convertedPocket,
      password: null,
    );
    expect(pocketOpened.manifest.createdAt, sourceCreatedAt);
    final convertedZip = File('${testDirectory.path}/converted.zip');
    await service.convertArchive(
      source: pocketOpened,
      destination: convertedZip,
      format: ArchiveFormat.zip,
      password: 'another long test phrase',
    );
    await pocketOpened.close();

    final zipOpened = await service.openArchive(
      file: convertedZip,
      password: 'another long test phrase',
    );
    final convertedFiles = await zipOpened.extractApps({app.packageName});
    expect(
      await convertedFiles[app.packageName]!.single.readAsBytes(),
      sourceBytes,
    );
    await zipOpened.close();
  });

  test('round-trips an Android-managed .ab artifact', () async {
    final source = File('${testDirectory.path}/legacy.ab');
    final bytes = <int>[...'ANDROID BACKUP\n1\n0\nnone\n'.codeUnits, 1, 2, 3];
    await source.writeAsBytes(bytes);
    const app = InstalledApp(
      packageName: 'org.example.notes',
      label: 'Example Notes',
      versionName: '1.2.3',
      versionCode: 123,
    );
    const device = DeviceInfo(
      id: 'device-serial',
      displayName: 'Pixel',
      connectionState: DeviceConnectionState.ready,
      accessMode: DeviceAccessMode.adb,
      capabilities: DeviceCapabilities(
        apkBackup: true,
        apkRestore: true,
        sharedExternalFiles: false,
        androidManagedBackup: true,
        privateAppData: false,
      ),
    );
    final destination = File('${testDirectory.path}/managed-backup.pocket');
    final created = await service.createArchive(
      destination: destination,
      device: device,
      apps: [
        ArchiveAppInput(
          app: app,
          requestedArtifacts: const [ArtifactType.androidManagedBackup],
          androidBackupAsset: ArchiveAndroidBackupAsset(
            packageName: app.packageName,
            file: source,
            size: await source.length(),
            sha256: await sha256File(source),
          ),
        ),
      ],
      password: 'a long, memorable password',
    );

    expect(created.manifest.apps.single.capturedArtifacts, [
      ArtifactType.androidManagedBackup.archiveName,
    ]);
    final opened = await service.openArchive(
      file: destination,
      password: 'a long, memorable password',
    );
    final extracted = await opened.extractApps({
      app.packageName,
    }, artifactType: ArtifactType.androidManagedBackup);
    expect(await extracted[app.packageName]!.single.readAsBytes(), bytes);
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

const _fixtureDevice = DeviceInfo(
  id: 'archive-test',
  displayName: 'Archive test',
  connectionState: DeviceConnectionState.ready,
  accessMode: DeviceAccessMode.suRoot,
  capabilities: DeviceCapabilities(
    apkBackup: true,
    apkRestore: true,
    sharedExternalFiles: true,
    androidManagedBackup: false,
    privateAppData: true,
  ),
);
