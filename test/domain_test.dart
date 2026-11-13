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
      'private data stays unavailable even when a root capability is noted',
      () {
        const capabilities = DeviceCapabilities(
          apkBackup: true,
          apkRestore: true,
          sharedExternalFiles: false,
          androidManagedBackup: false,
          privateAppData: false,
          privateDataNote:
              'Root is detected, but this feature is not implemented.',
        );

        expect(capabilities.supports(ArtifactType.privateAppData), isFalse);
        expect(
          capabilities.reasonUnavailable(ArtifactType.privateAppData),
          contains('not implemented'),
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
