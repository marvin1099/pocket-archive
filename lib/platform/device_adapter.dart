import 'dart:io';

import '../domain/models.dart';
import 'android_device_adapter.dart';
import 'desktop_adb_adapter.dart';

class DeviceDiscovery {
  const DeviceDiscovery({
    required this.devices,
    this.message,
    this.adbExecutable,
  });

  final List<DeviceInfo> devices;
  final String? message;
  final String? adbExecutable;
}

class ApkFile {
  const ApkFile({required this.file, required this.splitName});

  final File file;
  final String splitName;
}

class ApkIdentity {
  const ApkIdentity({
    required this.packageName,
    this.versionName,
    this.versionCode,
    this.signingCertificateSha256,
  });

  final String packageName;
  final String? versionName;
  final int? versionCode;
  final List<String>? signingCertificateSha256;
}

class DeviceAdapterException implements Exception {
  const DeviceAdapterException(this.message);

  final String message;

  @override
  String toString() => message;
}

abstract interface class DeviceAdapter {
  Future<DeviceDiscovery> discover();

  Future<List<InstalledApp>> listApps(DeviceInfo device);

  Future<InstalledApp> inspectApp(DeviceInfo device, InstalledApp app);

  Future<List<String>?> signingCertificateSha256(File apk);

  Future<ApkIdentity> inspectApk(File apk);

  Future<List<ApkFile>> exportApks(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory,
  );

  Future<void> installApks(DeviceInfo device, List<File> apks);

  Future<DeviceInfo> checkRoot(DeviceInfo device);

  Future<void> requestShizukuPermission();
}

DeviceAdapter createDeviceAdapter({String? adbExecutable}) {
  if (Platform.isAndroid) {
    return AndroidDeviceAdapter();
  }
  return DesktopAdbAdapter(adbExecutable: adbExecutable);
}
