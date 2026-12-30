import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/archive/pocket_archive.dart';
import 'package:pocket_archive/domain/backup_coordinator.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/device_adapter.dart';

import 'support/tar_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late PocketArchiveService archiveService;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'restore-selection-test-',
    );
    messenger.setMockMethodCallHandler(
      pathProviderChannel,
      (call) async => directory.path,
    );
    archiveService = PocketArchiveService(
      temporaryDirectoryProvider: () async => directory,
    );
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('restores only the selected artifact types for an app', () async {
    const app = InstalledApp(
      packageName: 'org.example.notes',
      label: 'Example Notes',
      versionName: '1.2',
      versionCode: 12,
    );
    const device = DeviceInfo(
      id: 'device',
      displayName: 'Rooted device',
      connectionState: DeviceConnectionState.ready,
      accessMode: DeviceAccessMode.suRoot,
      capabilities: DeviceCapabilities(
        apkBackup: true,
        apkRestore: true,
        sharedExternalFiles: true,
        androidManagedBackup: true,
        privateAppData: true,
      ),
    );
    final payload = File('${directory.path}/payload.tar');
    await payload.writeAsBytes(tarWithFile(name: 'files/notes.db'));
    final managedBackup = File('${directory.path}/backup.ab');
    await managedBackup.writeAsBytes(List<int>.filled(1024, 0x41));
    final apk = File('${directory.path}/base.apk');
    await apk.writeAsBytes([1, 2, 3]);
    final destination = File('${directory.path}/restore.pocket');
    await archiveService.createArchive(
      destination: destination,
      device: device,
      apps: [
        ArchiveAppInput(
          app: app,
          requestedArtifacts: const [
            ArtifactType.apk,
            ArtifactType.androidManagedBackup,
            ArtifactType.privateAppData,
            ArtifactType.sharedExternalFiles,
          ],
          assets: [
            ArchiveApkAsset(
              packageName: app.packageName,
              apk: ApkFile(file: apk, splitName: 'base'),
              sha256: await sha256File(apk),
              size: 3,
            ),
          ],
          androidBackupAsset: ArchiveAndroidBackupAsset(
            packageName: app.packageName,
            file: managedBackup,
            sha256: await sha256File(managedBackup),
            size: await managedBackup.length(),
          ),
          rootDataAssets: [
            ArchiveRootDataAsset(
              packageName: app.packageName,
              artifactType: ArtifactType.privateAppData,
              partName: 'private-credential',
              file: payload,
              sha256: await sha256File(payload),
              size: await payload.length(),
            ),
            ArchiveRootDataAsset(
              packageName: app.packageName,
              artifactType: ArtifactType.sharedExternalFiles,
              partName: 'shared-data',
              file: payload,
              sha256: await sha256File(payload),
              size: await payload.length(),
            ),
          ],
        ),
      ],
      password: null,
    );

    final archive = await archiveService.openArchive(
      file: destination,
      password: null,
    );
    final adapter = _RestoreAdapter();
    final coordinator = BackupCoordinator(
      adapter: adapter,
      archiveService: archiveService,
    );

    final unrootedDevice = DeviceInfo(
      id: device.id,
      displayName: device.displayName,
      connectionState: device.connectionState,
      accessMode: DeviceAccessMode.adb,
      capabilities: device.capabilities,
    );
    await expectLater(
      coordinator.restoreApps(
        device: unrootedDevice,
        archive: archive,
        selectedArtifacts: const {
          'org.example.notes': {ArtifactType.sharedExternalFiles},
        },
      ),
      throwsA(isA<DeviceAdapterException>()),
    );
    expect(adapter.rootRestoreTypes, isEmpty);

    await expectLater(
      coordinator.restoreApps(
        device: device,
        archive: archive,
        selectedArtifacts: const {
          'org.example.notes': {ArtifactType.sharedExternalFiles},
        },
      ),
      throwsA(isA<DeviceAdapterException>()),
    );
    expect(adapter.rootRestoreTypes, isEmpty);
    expect(adapter.androidRestoreCount, 0);

    final managedBackupOnly = await coordinator.restoreApps(
      device: device,
      archive: archive,
      selectedArtifacts: const {
        'org.example.notes': {ArtifactType.androidManagedBackup},
      },
    );
    expect(managedBackupOnly.restoredSharedData, 0);
    expect(managedBackupOnly.restoredPrivateData, 0);
    expect(managedBackupOnly.restoredAndroidBackups, 1);
    expect(adapter.rootRestoreTypes, isEmpty);
    expect(adapter.androidRestoreCount, 1);
    adapter.failApkInstall = true;
    final failedInstall = await coordinator.restoreApps(
      device: device,
      archive: archive,
      selectedArtifacts: const {
        'org.example.notes': {
          ArtifactType.apk,
          ArtifactType.androidManagedBackup,
        },
      },
    );
    expect(failedInstall.failedApps, 1);
    expect(failedInstall.restoredAndroidBackups, 0);
    expect(adapter.androidRestoreCount, 1);
    await archive.close();
  });

  test(
    'merges selected unencrypted .ab files into one restore operation',
    () async {
      const device = DeviceInfo(
        id: 'device',
        displayName: 'Test device',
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
      const apps = [
        InstalledApp(packageName: 'org.example.notes', label: 'Example Notes'),
        InstalledApp(
          packageName: 'org.example.calendar',
          label: 'Example Calendar',
        ),
      ];
      final backupFiles = <File>[
        await _createAndroidBackup(directory, 'notes.ab', apps[0].packageName),
        await _createAndroidBackup(
          directory,
          'calendar.ab',
          apps[1].packageName,
        ),
      ];
      final destination = File('${directory.path}/multiple-ab.pocket');
      await archiveService.createArchive(
        destination: destination,
        device: device,
        apps: [
          for (var index = 0; index < apps.length; index++)
            ArchiveAppInput(
              app: apps[index],
              requestedArtifacts: const [ArtifactType.androidManagedBackup],
              androidBackupAsset: ArchiveAndroidBackupAsset(
                packageName: apps[index].packageName,
                file: backupFiles[index],
                sha256: await sha256File(backupFiles[index]),
                size: await backupFiles[index].length(),
              ),
            ),
        ],
        password: null,
      );
      final archive = await archiveService.openArchive(
        file: destination,
        password: null,
      );
      final adapter = _RestoreAdapter();

      final summary =
          await BackupCoordinator(
            adapter: adapter,
            archiveService: archiveService,
          ).restoreApps(
            device: device,
            archive: archive,
            selectedArtifacts: const {
              'org.example.notes': {ArtifactType.androidManagedBackup},
              'org.example.calendar': {ArtifactType.androidManagedBackup},
            },
          );

      expect(summary.restoredApps, 0);
      expect(summary.restoredAndroidBackups, 2);
      expect(summary.failedApps, 0);
      expect(adapter.androidRestoreCount, 1);
      expect(adapter.restoreOperationLabels, ['2 selected apps']);
      final mergedBytes = adapter.androidRestoredBackupBytes.single;
      const header = 'ANDROID BACKUP\n5\n1\nnone\n';
      final headerLength = ascii.encode(header).length;
      expect(ascii.decode(mergedBytes.take(headerLength).toList()), header);
      final tarBytes = ZLibCodec().decode(mergedBytes.sublist(headerLength));
      final entries = TarDecoder().decodeBytes(tarBytes, verify: true).files;
      expect(
        entries.map((entry) => entry.name),
        containsAll([
          'apps/org.example.notes/_manifest',
          'apps/org.example.calendar/_manifest',
        ]),
      );
      await archive.close();
    },
  );

  test(
    'falls back to separate restores for selected encrypted .ab files',
    () async {
      const device = DeviceInfo(
        id: 'device',
        displayName: 'Test device',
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
      const apps = [
        InstalledApp(packageName: 'org.example.notes', label: 'Example Notes'),
        InstalledApp(
          packageName: 'org.example.calendar',
          label: 'Example Calendar',
        ),
      ];
      final backupFiles = <File>[];
      for (final app in apps) {
        final file = File('${directory.path}/${app.packageName}.ab');
        await file.writeAsString(
          'ANDROID BACKUP\n5\n1\nAES-256\nsynthetic encrypted payload',
        );
        backupFiles.add(file);
      }
      final destination = File(
        '${directory.path}/encrypted-multiple-ab.pocket',
      );
      await archiveService.createArchive(
        destination: destination,
        device: device,
        apps: [
          for (var index = 0; index < apps.length; index++)
            ArchiveAppInput(
              app: apps[index],
              requestedArtifacts: const [ArtifactType.androidManagedBackup],
              androidBackupAsset: ArchiveAndroidBackupAsset(
                packageName: apps[index].packageName,
                file: backupFiles[index],
                sha256: await sha256File(backupFiles[index]),
                size: await backupFiles[index].length(),
              ),
            ),
        ],
        password: null,
      );
      final archive = await archiveService.openArchive(
        file: destination,
        password: null,
      );
      final adapter = _RestoreAdapter();

      final summary =
          await BackupCoordinator(
            adapter: adapter,
            archiveService: archiveService,
          ).restoreApps(
            device: device,
            archive: archive,
            selectedArtifacts: const {
              'org.example.notes': {ArtifactType.androidManagedBackup},
              'org.example.calendar': {ArtifactType.androidManagedBackup},
            },
          );

      expect(summary.restoredAndroidBackups, 2);
      expect(summary.failedApps, 0);
      expect(adapter.androidRestoreCount, 2);
      expect(adapter.restoreOperationLabels, [null, null]);
      await archive.close();
    },
  );

  test(
    'inspects each app once when backing up multiple root artifact types',
    () async {
      const device = DeviceInfo(
        id: 'device',
        displayName: 'Rooted device',
        connectionState: DeviceConnectionState.ready,
        accessMode: DeviceAccessMode.suRoot,
        capabilities: DeviceCapabilities(
          apkBackup: true,
          apkRestore: true,
          sharedExternalFiles: true,
          androidManagedBackup: true,
          privateAppData: true,
        ),
      );
      const apps = [
        InstalledApp(packageName: 'org.example.notes', label: 'Example Notes'),
        InstalledApp(
          packageName: 'org.example.calendar',
          label: 'Example Calendar',
        ),
      ];
      final adapter = _BackupAdapter();
      final destination = File('${directory.path}/multiple-apps.pocket');
      final summary =
          await BackupCoordinator(
            adapter: adapter,
            archiveService: archiveService,
          ).createBackup(
            device: device,
            selections: [
              for (final app in apps)
                AppSelection(
                  app: app,
                  backupArtifacts: const {
                    ArtifactType.privateAppData,
                    ArtifactType.sharedExternalFiles,
                  },
                  availableBackupArtifacts: const {
                    ArtifactType.privateAppData,
                    ArtifactType.sharedExternalFiles,
                  },
                ),
            ],
            destination: destination,
            password: null,
          );

      expect(adapter.inspectCalls, {
        for (final app in apps) app.packageName: 1,
      });
      expect(adapter.rootExportCalls, apps.length * 2);
      expect(summary.capturedApps, apps.length);
      expect(summary.rootDataCount, apps.length * 2);
      expect(await destination.exists(), isTrue);
    },
  );
}

class _RestoreAdapter implements DeviceAdapter {
  final List<ArtifactType> rootRestoreTypes = [];
  final List<List<int>> androidRestoredBackupBytes = [];
  final List<String?> restoreOperationLabels = [];
  int androidRestoreCount = 0;
  bool failApkInstall = false;

  @override
  Future<DeviceDiscovery> discover() async =>
      const DeviceDiscovery(devices: []);

  @override
  Future<List<InstalledApp>> listApps(DeviceInfo device) async => const [];

  @override
  Future<InstalledApp> inspectApp(DeviceInfo device, InstalledApp app) async =>
      app;

  @override
  Future<List<String>?> signingCertificateSha256(File apk) async => null;

  @override
  Future<ApkIdentity> inspectApk(File apk) async =>
      const ApkIdentity(packageName: 'org.example.notes');

  @override
  Future<List<ApkFile>> exportApks(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory,
  ) async => const [];

  @override
  Future<File> exportAndroidManagedBackup(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory, {
    void Function(JobProgress progress)? onProgress,
  }) => throw UnimplementedError();

  @override
  Future<List<RootDataFile>> exportRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    Directory workingDirectory,
  ) => throw UnimplementedError();

  @override
  Future<void> installApks(DeviceInfo device, List<File> apks) async {
    if (failApkInstall) {
      throw const DeviceAdapterException('Test install failure');
    }
  }

  @override
  Future<void> restoreAndroidManagedBackup(
    DeviceInfo device,
    InstalledApp app,
    File backup, {
    void Function(JobProgress progress)? onProgress,
    String? operationLabel,
  }) async {
    androidRestoreCount++;
    androidRestoredBackupBytes.add(await backup.readAsBytes());
    restoreOperationLabels.add(operationLabel);
  }

  @override
  Future<void> restoreRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    List<RootDataFile> archives,
  ) async {
    rootRestoreTypes.add(artifactType);
  }

  @override
  Future<DeviceInfo> checkRoot(DeviceInfo device) async => device;

  @override
  Future<void> requestShizukuPermission() async {}
}

class _BackupAdapter extends _RestoreAdapter {
  final Map<String, int> inspectCalls = {};
  int rootExportCalls = 0;

  @override
  Future<InstalledApp> inspectApp(DeviceInfo device, InstalledApp app) async {
    inspectCalls.update(
      app.packageName,
      (count) => count + 1,
      ifAbsent: () => 1,
    );
    return app;
  }

  @override
  Future<List<RootDataFile>> exportRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    Directory workingDirectory,
  ) async {
    rootExportCalls++;
    final partName = switch (artifactType) {
      ArtifactType.privateAppData => 'private-credential',
      ArtifactType.sharedExternalFiles => 'shared-data',
      ArtifactType.apk || ArtifactType.androidManagedBackup => throw StateError(
        'Unexpected root-data artifact type: $artifactType',
      ),
    };
    final file = File(
      '${workingDirectory.path}${Platform.pathSeparator}${app.packageName}-$partName.tar',
    );
    await file.writeAsBytes(tarWithFile(name: 'files/data.db'));
    return [RootDataFile(file: file, partName: partName)];
  }
}

Future<File> _createAndroidBackup(
  Directory directory,
  String name,
  String packageName,
) async {
  final tar = TarEncoder().encode(
    Archive()..addFile(
      ArchiveFile.string(
        'apps/$packageName/_manifest',
        'synthetic backup for $packageName',
      ),
    ),
  );
  final file = File('${directory.path}/$name');
  await file.writeAsBytes([
    ...ascii.encode('ANDROID BACKUP\n5\n1\nnone\n'),
    ...ZLibCodec().encode(tar),
  ]);
  return file;
}
