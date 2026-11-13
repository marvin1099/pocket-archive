import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/device_adapter.dart';
import 'package:pocket_archive/ui/home_screen.dart';

void main() {
  testWidgets('shows the connected device and app inventory', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: HomeScreen(adapter: _FakeAdapter())),
    );
    await tester.pumpAndSettle();

    expect(find.text('Pocket Archive'), findsOneWidget);
    expect(find.text('Pixel Test'), findsOneWidget);
    expect(find.text('Example Notes'), findsOneWidget);
    expect(find.textContaining('APK files'), findsWidgets);
  });
}

class _FakeAdapter implements DeviceAdapter {
  const _FakeAdapter();

  static const _device = DeviceInfo(
    id: 'test-device',
    displayName: 'Pixel Test',
    model: 'Pixel Test',
    androidRelease: '15',
    androidSdk: 35,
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

  @override
  Future<DeviceDiscovery> discover() async =>
      const DeviceDiscovery(devices: [_device]);

  @override
  Future<List<InstalledApp>> listApps(DeviceInfo device) async => const [
    InstalledApp(
      packageName: 'org.example.notes',
      label: 'Example Notes',
      versionName: '1.2',
      versionCode: 12,
    ),
  ];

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
  Future<void> installApks(DeviceInfo device, List<File> apks) async {}

  @override
  Future<DeviceInfo> checkRoot(DeviceInfo device) async => device;

  @override
  Future<void> requestShizukuPermission() async {}
}
