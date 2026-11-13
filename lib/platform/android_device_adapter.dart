import 'dart:io';

import 'package:flutter/services.dart';

import '../domain/models.dart';
import 'device_adapter.dart';

class AndroidDeviceAdapter implements DeviceAdapter {
  static const _channel = MethodChannel('dev.pocketarchive/device');

  @override
  Future<DeviceDiscovery> discover() async {
    try {
      final values = await _channel.invokeMapMethod<String, dynamic>(
        'deviceInfo',
      );
      if (values == null) {
        return const DeviceDiscovery(
          devices: [],
          message: 'Android device information is unavailable.',
        );
      }
      final uid = values['shizukuUid'] as int?;
      final shizukuAvailable = values['shizukuAvailable'] as bool? ?? false;
      final shizukuPermission =
          values['shizukuPermissionGranted'] as bool? ?? false;
      final accessMode = !shizukuAvailable || !shizukuPermission
          ? DeviceAccessMode.onDevice
          : uid == 0
          ? DeviceAccessMode.shizukuRoot
          : DeviceAccessMode.shizukuShell;
      final rootObserved = accessMode == DeviceAccessMode.shizukuRoot;
      final device = DeviceInfo(
        id: 'on-device',
        displayName: (values['model'] as String?) ?? 'This Android device',
        model: values['model'] as String?,
        androidRelease: values['androidRelease'] as String?,
        androidSdk: values['androidSdk'] as int?,
        buildType: values['buildType'] as String?,
        connectionState: DeviceConnectionState.ready,
        accessMode: accessMode,
        shizukuAvailable: shizukuAvailable,
        shizukuPermissionGranted: shizukuPermission,
        capabilities: DeviceCapabilities(
          apkBackup: true,
          apkRestore: false,
          sharedExternalFiles: false,
          androidManagedBackup: false,
          privateAppData: false,
          privateDataNote: rootObserved
              ? 'Shizuku is running as root, but private-data backup and safe ownership/SELinux restore are not implemented yet.'
              : 'Shizuku started through ADB has shell-level privileges and cannot read other apps’ /data/user/0 data. Private-data backup is not implemented.',
        ),
      );
      return DeviceDiscovery(devices: [device]);
    } on MissingPluginException {
      return const DeviceDiscovery(
        devices: [],
        message: 'The Android device adapter is not available in this build.',
      );
    } on PlatformException catch (error) {
      return DeviceDiscovery(
        devices: const [],
        message: 'Could not inspect this Android device: ${error.message}',
      );
    }
  }

  @override
  Future<List<InstalledApp>> listApps(DeviceInfo device) async {
    final values = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'listApps',
    );
    return (values ?? const [])
        .map((value) {
          final certificates = (value['signingCertificateSha256'] as List?)
              ?.whereType<String>()
              .toList(growable: false);
          return InstalledApp(
            packageName: value['packageName']! as String,
            label: value['label']! as String,
            versionName: value['versionName'] as String?,
            versionCode: value['versionCode'] as int?,
            targetSdk: value['targetSdk'] as int?,
            signingCertificateSha256: certificates,
            systemApp: value['systemApp'] as bool? ?? false,
          );
        })
        .toList(growable: false);
  }

  @override
  Future<InstalledApp> inspectApp(DeviceInfo device, InstalledApp app) async =>
      app;

  @override
  Future<List<String>?> signingCertificateSha256(File apk) async => null;

  @override
  Future<ApkIdentity> inspectApk(File apk) => Future<ApkIdentity>.error(
    const DeviceAdapterException(
      'On-device APK inspection for restore is not implemented.',
    ),
  );

  @override
  Future<List<ApkFile>> exportApks(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory,
  ) async {
    final values = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'exportApks',
      {
        'packageName': app.packageName,
        'targetDirectory': workingDirectory.path,
      },
    );
    final files = <ApkFile>[];
    for (final value in values ?? const []) {
      final path = value['path'] as String?;
      final splitName = value['splitName'] as String?;
      if (path == null || splitName == null) continue;
      final file = File(path);
      if (!await file.exists() || await file.length() == 0) {
        throw DeviceAdapterException(
          'Android did not return a readable APK for ${app.packageName}.',
        );
      }
      files.add(ApkFile(file: file, splitName: splitName));
    }
    if (files.isEmpty) {
      throw DeviceAdapterException(
        'No readable APK files were found for ${app.packageName}.',
      );
    }
    return files;
  }

  @override
  Future<void> installApks(DeviceInfo device, List<File> apks) =>
      Future<void>.error(
        const DeviceAdapterException(
          'On-device APK installation is not implemented yet. Restore this archive from a desktop connected over ADB.',
        ),
      );

  @override
  Future<DeviceInfo> checkRoot(DeviceInfo device) async {
    final discovery = await discover();
    return discovery.devices.isEmpty ? device : discovery.devices.single;
  }

  @override
  Future<void> requestShizukuPermission() async {
    try {
      await _channel.invokeMethod<void>('requestShizukuPermission');
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Could not request Shizuku permission.',
      );
    }
  }
}
