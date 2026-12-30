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

class RootDataFile {
  const RootDataFile({required this.file, required this.partName});

  final File file;

  /// One of the fixed app-data areas (for example `private-credential` or
  /// `shared-obb`), never a path supplied by the archive.
  final String partName;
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

/// Some platforms validate the base APK up front and validate the other
/// members together when the system commits the install session.
abstract interface class ApkSetInspector {
  Future<ApkIdentity> inspectApkSet(List<File> apks);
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

  Future<File> exportAndroidManagedBackup(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory, {
    void Function(JobProgress progress)? onProgress,
  });

  Future<List<RootDataFile>> exportRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    Directory workingDirectory,
  );

  Future<void> installApks(DeviceInfo device, List<File> apks);

  Future<void> restoreAndroidManagedBackup(
    DeviceInfo device,
    InstalledApp app,
    File backup, {
    void Function(JobProgress progress)? onProgress,
    String? operationLabel,
  });

  Future<void> restoreRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    List<RootDataFile> archives,
  );

  Future<DeviceInfo> checkRoot(DeviceInfo device);

  Future<void> requestShizukuPermission();
}

DeviceAdapter createDeviceAdapter({String? adbExecutable}) {
  if (Platform.isAndroid) {
    return AndroidDeviceAdapter();
  }
  return DesktopAdbAdapter(adbExecutable: adbExecutable);
}
