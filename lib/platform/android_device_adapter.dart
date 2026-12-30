import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../domain/root_data_archive.dart';
import '../domain/models.dart';
import 'device_adapter.dart';

class AndroidDeviceAdapter implements DeviceAdapter, ApkSetInspector {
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
      final accessMode = switch ((shizukuAvailable, shizukuPermission, uid)) {
        (true, true, 0) => DeviceAccessMode.shizukuRoot,
        (true, true, 2000) => DeviceAccessMode.shizukuShell,
        _ => DeviceAccessMode.onDevice,
      };
      final rootObserved = accessMode == DeviceAccessMode.shizukuRoot;
      final canRequestAndroidManagedBackup =
          accessMode == DeviceAccessMode.shizukuRoot ||
          accessMode == DeviceAccessMode.shizukuShell;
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
          apkRestore: true,
          sharedExternalFiles: rootObserved,
          androidManagedBackup: canRequestAndroidManagedBackup,
          privateAppData: rootObserved,
          privateDataNote: rootObserved
              ? 'Root data is copied directly and restored with the installed app UID and current SELinux labels; device-bound secrets may not transfer.'
              : 'Shizuku shell access is not root and cannot read other apps’ private data. Verify root access to enable direct app-data backup.',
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
  Future<ApkIdentity> inspectApk(File apk) async {
    try {
      final values = await _channel.invokeMapMethod<String, dynamic>(
        'inspectApk',
        {'path': apk.absolute.path},
      );
      if (values == null) {
        throw const DeviceAdapterException(
          'Android could not inspect the APK.',
        );
      }
      return ApkIdentity(
        packageName: values['packageName'] as String,
        versionCode: values['versionCode'] as int?,
        signingCertificateSha256: (values['signingCertificateSha256'] as List?)
            ?.cast<String>(),
      );
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Android could not inspect the APK.',
      );
    }
  }

  @override
  Future<ApkIdentity> inspectApkSet(List<File> apks) {
    if (apks.length == 1) return inspectApk(apks.single);
    final bases = apks.where((apk) => apk.uri.pathSegments.last == 'base.apk');
    if (bases.length != 1) {
      throw const DeviceAdapterException(
        'The split APK set must contain one base.apk.',
      );
    }
    return inspectApk(bases.single);
  }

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
  Future<File> exportAndroidManagedBackup(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory, {
    void Function(JobProgress progress)? onProgress,
  }) async {
    onProgress?.call(
      JobProgress(
        status: JobStatus.copying,
        message:
            'Waiting for Android backup confirmation for ${app.label}. Approve it on the phone.',
      ),
    );
    try {
      final path = await _channel.invokeMethod<String>(
        'exportAndroidManagedBackup',
        {
          'packageName': app.packageName,
          'targetDirectory': workingDirectory.path,
        },
      );
      if (path == null) {
        throw const DeviceAdapterException(
          'Android did not return a legacy .ab backup file.',
        );
      }
      final file = File(path);
      await _validateAndroidBackupFile(file);
      return file;
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Android-managed backup failed.',
      );
    }
  }

  @override
  Future<List<RootDataFile>> exportRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    Directory workingDirectory,
  ) async {
    _requireRoot(device, artifactType);
    try {
      final values = await _channel.invokeListMethod<Map<Object?, Object?>>(
        'exportRootData',
        {
          'packageName': app.packageName,
          'artifactType': artifactType.archiveName,
          'targetDirectory': workingDirectory.path,
          'accessMode': device.accessMode.name,
        },
      );
      final parts = <RootDataFile>[];
      for (final value in values ?? const []) {
        final path = value['path'] as String?;
        final partName = value['partName'] as String?;
        if (path == null ||
            partName == null ||
            !_isExpectedRootPart(artifactType, partName)) {
          throw const DeviceAdapterException(
            'Android returned an invalid root-data archive part.',
          );
        }
        final file = File(path);
        if (!await file.exists() || await file.length() == 0) {
          throw DeviceAdapterException(
            'Android did not return a readable archive for $partName.',
          );
        }
        parts.add(RootDataFile(file: file, partName: partName));
      }
      return parts;
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Root app-data backup failed.',
      );
    }
  }

  @override
  Future<void> installApks(DeviceInfo device, List<File> apks) async {
    try {
      final installed = await _channel.invokeMethod<bool>('installApks', {
        'paths': apks.map((apk) => apk.absolute.path).toList(),
      });
      if (installed != true) {
        throw const DeviceAdapterException(
          'Android did not confirm APK installation.',
        );
      }
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Android APK installation failed.',
      );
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
    await _validateAndroidBackupFile(backup);
    onProgress?.call(
      JobProgress(
        status: JobStatus.restoring,
        message: operationLabel == null
            ? 'Waiting for Android to confirm restoration for ${app.label}. Approve it on the phone.'
            : 'Waiting for Android to confirm restoration for $operationLabel. Approve it on the phone.',
      ),
    );
    try {
      await _channel.invokeMethod<bool>('restoreAndroidManagedBackup', {
        'archivePath': backup.absolute.path,
      });
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Android-managed restore failed.',
      );
    }
  }

  @override
  Future<void> restoreRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    List<RootDataFile> archives,
  ) async {
    _requireRoot(device, artifactType);
    for (final archive in archives) {
      if (!_isExpectedRootPart(artifactType, archive.partName) ||
          archive.file.uri.pathSegments.last != '${archive.partName}.tar') {
        throw const DeviceAdapterException(
          'The selected root-data archive part is invalid.',
        );
      }
      await validateRootDataTar(archive.file);
    }
    try {
      await _channel.invokeMethod<bool>('restoreRootData', {
        'packageName': app.packageName,
        'artifactType': artifactType.archiveName,
        'archivePaths': archives
            .map((archive) => archive.file.absolute.path)
            .toList(),
        'partNames': archives.map((archive) => archive.partName).toList(),
        'accessMode': device.accessMode.name,
      });
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Root app-data restore failed.',
      );
    }
  }

  @override
  Future<DeviceInfo> checkRoot(DeviceInfo device) async {
    try {
      final result = await _channel.invokeMapMethod<String, dynamic>(
        'checkRoot',
      );
      final mode = switch (result?['rootMode'] as String?) {
        'suRoot' => DeviceAccessMode.suRoot,
        'shizukuRoot' => DeviceAccessMode.shizukuRoot,
        _ => null,
      };
      if (mode == null) {
        final discovery = await discover();
        return discovery.devices.isEmpty ? device : discovery.devices.single;
      }
      return _withRootMode(device, mode);
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Root access check failed.',
      );
    }
  }

  @override
  Future<void> requestShizukuPermission() async {
    try {
      await _channel.invokeMethod<bool>('requestShizukuPermission');
    } on PlatformException catch (error) {
      throw DeviceAdapterException(
        error.message ?? 'Could not request Shizuku permission.',
      );
    }
  }

  Future<void> _validateAndroidBackupFile(File file) async {
    if (!await file.exists() || await file.length() <= 24) {
      throw const DeviceAdapterException(
        'The Android-managed .ab backup is missing or has no backup payload.',
      );
    }
    final header = await file
        .openRead(0, 15)
        .fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
    if (utf8.decode(header, allowMalformed: true) != 'ANDROID BACKUP\n') {
      throw const DeviceAdapterException(
        'The file is not a valid Android .ab backup.',
      );
    }
  }

  static bool _isExpectedRootPart(ArtifactType artifactType, String name) =>
      switch (artifactType) {
        ArtifactType.privateAppData =>
          name == 'private-credential' || name == 'private-device',
        ArtifactType.sharedExternalFiles =>
          name == 'shared-data' ||
              name == 'shared-obb' ||
              name == 'shared-media',
        ArtifactType.apk || ArtifactType.androidManagedBackup => false,
      };

  static void _requireRoot(DeviceInfo device, ArtifactType artifactType) {
    if (!device.isReady ||
        !device.hasVerifiedRoot ||
        !device.capabilities.supports(artifactType)) {
      throw DeviceAdapterException(
        device.capabilities.reasonUnavailable(artifactType),
      );
    }
  }

  static DeviceInfo _withRootMode(DeviceInfo device, DeviceAccessMode mode) =>
      DeviceInfo(
        id: device.id,
        displayName: device.displayName,
        model: device.model,
        androidRelease: device.androidRelease,
        androidSdk: device.androidSdk,
        buildType: device.buildType,
        connectionState: device.connectionState,
        accessMode: mode,
        shizukuAvailable: device.shizukuAvailable,
        shizukuPermissionGranted: device.shizukuPermissionGranted,
        capabilities: DeviceCapabilities(
          apkBackup: device.capabilities.apkBackup,
          apkRestore: device.capabilities.apkRestore,
          sharedExternalFiles: true,
          androidManagedBackup: device.capabilities.androidManagedBackup,
          privateAppData: true,
          privateDataNote: 'Root data is copied directly and restored with the installed app UID and current SELinux labels; device-bound secrets may not transfer.',
        ),
      );
}
