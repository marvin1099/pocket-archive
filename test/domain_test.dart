import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/desktop_adb_adapter.dart';

void main() {
  group('app artifact selection', () {
    test('tracks available artifact choices independently', () {
      const app = InstalledApp(
        packageName: 'org.example.app',
        label: 'Example',
      );
      final selection =
          AppSelection(
                app: app,
                availableBackupArtifacts: {
                  ArtifactType.apk,
                  ArtifactType.sharedExternalFiles,
                },
              )
              .withBackupArtifact(ArtifactType.apk, true)
              .withBackupArtifact(ArtifactType.sharedExternalFiles, true);

      expect(selection.backupArtifacts, contains(ArtifactType.apk));
      expect(
        selection.backupArtifacts,
        contains(ArtifactType.sharedExternalFiles),
      );
      expect(selection.selectedForBackup, isTrue);
      expect(
        selection.withBackupArtifact(ArtifactType.apk, false).backupArtifacts,
        contains(ArtifactType.sharedExternalFiles),
      );
    });

    test('does not select unsupported artifacts by default', () {
      const app = InstalledApp(
        packageName: 'org.example.app',
        label: 'Example',
      );
      final selection = AppSelection(app: app)
          .withBackupArtifact(ArtifactType.privateAppData, true);

      expect(selection.backupArtifacts, isEmpty);
    });

    test(
      'refreshes available artifacts without selecting newly available ones',
      () {
        const app = InstalledApp(
          packageName: 'org.example.app',
          label: 'Example',
        );
        final selection = AppSelection(
          app: app,
          backupArtifacts: const {ArtifactType.apk},
          availableBackupArtifacts: const {ArtifactType.apk},
        );

        final refreshed = selection.withAvailableBackupArtifacts(const {
          ArtifactType.apk,
          ArtifactType.androidManagedBackup,
        });

        expect(
          refreshed.availableBackupArtifacts,
          contains(ArtifactType.androidManagedBackup),
        );
        expect(refreshed.backupArtifacts, {ArtifactType.apk});
        expect(
          refreshed
              .withBackupArtifact(ArtifactType.androidManagedBackup, true)
              .backupArtifacts,
          {ArtifactType.apk, ArtifactType.androidManagedBackup},
        );
      },
    );

    test(
      'private data is available only when the root capability is enabled',
      () {
        const capabilities = DeviceCapabilities(
          apkBackup: true,
          apkRestore: true,
          sharedExternalFiles: false,
          androidManagedBackup: false,
          privateAppData: false,
          privateDataNote: 'Root access is not confirmed.',
        );

        expect(capabilities.supports(ArtifactType.privateAppData), isFalse);
        expect(
          capabilities.reasonUnavailable(ArtifactType.privateAppData),
          contains('not confirmed'),
        );

        const rootedCapabilities = DeviceCapabilities(
          apkBackup: true,
          apkRestore: true,
          sharedExternalFiles: true,
          androidManagedBackup: false,
          privateAppData: true,
        );
        expect(
          rootedCapabilities.supports(ArtifactType.privateAppData),
          isTrue,
        );
        expect(
          rootedCapabilities.supports(ArtifactType.sharedExternalFiles),
          isTrue,
        );
      },
    );
  });

  test('parses authorized, unauthorized, and offline ADB devices', () {
    final devices = DesktopAdbAdapter.parseDevicesOutput('''
List of devices attached
R58M000000A\tdevice product:bluejay model:Pixel_6a transport_id:1
emulator-5554 offline transport_id:2
ZX1G22 unauthorized usb:1-1
''');

    expect(devices, hasLength(3));
    expect(devices[0].serial, 'R58M000000A');
    expect(devices[0].state, 'device');
    expect(devices[1].state, 'offline');
    expect(devices[2].state, 'unauthorized');
  });

  test('parses APK package metadata before restore', () {
    final apk = DesktopAdbAdapter.parseApkBadging('''
package: name='org.example.notes' versionCode='123' versionName='1.2.3' platformBuildVersionCode='36'
sdkVersion:'24'
targetSdkVersion:'35'
''');

    expect(apk.packageName, 'org.example.notes');
    expect(apk.versionCode, 123);
    expect(apk.versionName, '1.2.3');
  });
}
