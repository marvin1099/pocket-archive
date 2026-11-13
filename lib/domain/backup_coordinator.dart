import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../archive/pocket_archive.dart';
import '../platform/device_adapter.dart';
import 'models.dart';

class BackupSummary {
  const BackupSummary({
    required this.archive,
    required this.capturedApps,
    required this.failedApps,
    required this.apkCount,
    required this.failures,
  });

  final ArchiveCreateResult archive;
  final int capturedApps;
  final int failedApps;
  final int apkCount;
  final List<String> failures;

  bool get partial => failedApps > 0 || !archive.manifest.complete;
}

class RestoreSummary {
  const RestoreSummary({
    required this.restoredApps,
    required this.failedApps,
    required this.failures,
  });

  final int restoredApps;
  final int failedApps;
  final List<String> failures;

  bool get partial => failedApps > 0;
}

class BackupCoordinator {
  BackupCoordinator({
    required this.adapter,
    PocketArchiveService? archiveService,
  }) : archiveService = archiveService ?? PocketArchiveService();

  final DeviceAdapter adapter;
  final PocketArchiveService archiveService;

  Future<BackupSummary> createBackup({
    required DeviceInfo device,
    required List<AppSelection> selections,
    required File destination,
    required String password,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (!device.isReady) {
      throw const DeviceAdapterException(
        'Connect and authorize an Android device first.',
      );
    }
    final requested = selections
        .where((selection) => selection.selectedForBackup)
        .toList(growable: false);
    if (requested.isEmpty) {
      throw const DeviceAdapterException(
        'Select at least one app APK to back up.',
      );
    }

    final workDirectory = await createPrivateWorkingDirectory(
      'pocket-export',
      baseDirectoryProvider: Platform.isAndroid
          ? getTemporaryDirectory
          : getApplicationSupportDirectory,
    );
    final inputs = <ArchiveAppInput>[];
    final failures = <String>[];
    var apkCount = 0;
    try {
      for (var index = 0; index < requested.length; index++) {
        final selection = requested[index];
        final packageName = selection.app.packageName;
        onProgress?.call(
          JobProgress(
            status: JobStatus.copying,
            message: 'Copying APKs for ${selection.app.label}',
            completed: index,
            total: requested.length,
          ),
        );
        final workingApp = Directory(
          '${workDirectory.path}${Platform.pathSeparator}app-$index',
        );
        await workingApp.create(recursive: true);
        try {
          var app = await adapter.inspectApp(device, selection.app);
          final apkFiles = await adapter.exportApks(device, app, workingApp);
          final assets = <ArchiveApkAsset>[];
          for (final apk in apkFiles) {
            final size = await apk.file.length();
            if (size == 0) {
              throw DeviceAdapterException('${apk.splitName} APK is empty.');
            }
            assets.add(
              ArchiveApkAsset(
                packageName: packageName,
                apk: apk,
                size: size,
                sha256: await sha256File(apk.file),
              ),
            );
          }
          if (app.signingCertificateSha256 == null && apkFiles.isNotEmpty) {
            final certificate = await adapter.signingCertificateSha256(
              apkFiles.first.file,
            );
            if (certificate != null) {
              app = app.copyWith(signingCertificateSha256: certificate);
            }
          }
          apkCount += assets.length;
          inputs.add(
            ArchiveAppInput(
              app: app,
              requestedArtifacts: selection.backupArtifacts.toList(),
              assets: assets,
            ),
          );
        } on Object catch (error) {
          final message = _conciseError(error);
          failures.add('$packageName: $message');
          inputs.add(
            ArchiveAppInput(
              app: selection.app,
              requestedArtifacts: selection.backupArtifacts.toList(),
              failure: message,
            ),
          );
        }
      }
      if (apkCount == 0) {
        throw DeviceAdapterException(
          failures.isEmpty
              ? 'No APK files were captured; no archive was created.'
              : 'No APK files were captured. ${failures.join(' ')}',
        );
      }
      onProgress?.call(
        JobProgress(
          status: JobStatus.encrypting,
          message: 'Encrypting $apkCount APK file${apkCount == 1 ? '' : 's'}…',
          completed: requested.length,
          total: requested.length,
        ),
      );
      final archive = await archiveService.createArchive(
        destination: destination,
        device: device,
        apps: inputs,
        password: password,
        onProgress: onProgress,
      );
      final successfulApps = inputs
          .where((entry) => entry.assets.isNotEmpty)
          .length;
      return BackupSummary(
        archive: archive,
        capturedApps: successfulApps,
        failedApps: failures.length,
        apkCount: apkCount,
        failures: failures,
      );
    } finally {
      if (await workDirectory.exists()) {
        await workDirectory.delete(recursive: true);
      }
    }
  }

  Future<RestoreSummary> restoreApps({
    required DeviceInfo device,
    required LoadedArchive archive,
    required Set<String> selectedPackages,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (!device.isReady) {
      throw const DeviceAdapterException(
        'Connect and authorize an Android device first.',
      );
    }
    if (!device.capabilities.apkRestore) {
      throw DeviceAdapterException(
        'APK installation is unavailable on this target. ${device.capabilities.reasonUnavailable(ArtifactType.apk)}',
      );
    }
    if (selectedPackages.isEmpty) {
      throw const DeviceAdapterException('Select at least one app to restore.');
    }

    final filesByPackage = await archive.extractApps(
      selectedPackages,
      onProgress: (message) => onProgress?.call(
        JobProgress(status: JobStatus.verifying, message: message),
      ),
    );
    final failures = <String>[];
    var restoredApps = 0;
    var completed = 0;
    for (final packageName in selectedPackages) {
      final files = filesByPackage[packageName];
      if (files == null || files.isEmpty) {
        failures.add('$packageName: no APK files were found in the archive.');
        continue;
      }
      onProgress?.call(
        JobProgress(
          status: JobStatus.restoring,
          message: 'Installing $packageName through Android Package Manager…',
          completed: completed,
          total: selectedPackages.length,
        ),
      );
      try {
        final manifestApp = archive.manifest.apps.firstWhere(
          (entry) => entry.packageName == packageName,
        );
        final identities = await Future.wait(
          files.map((file) => adapter.inspectApk(file)),
        );
        for (final identity in identities) {
          if (identity.packageName != packageName) {
            throw DeviceAdapterException(
              'APK package ${identity.packageName} does not match the selected manifest app.',
            );
          }
          if (manifestApp.versionCode != null &&
              identity.versionCode != null &&
              manifestApp.versionCode != identity.versionCode) {
            throw DeviceAdapterException(
              'APK version ${identity.versionCode} does not match the archived version ${manifestApp.versionCode}.',
            );
          }
          final expectedSigners = manifestApp.signingCertificateSha256;
          final actualSigners = identity.signingCertificateSha256;
          if (expectedSigners != null &&
              actualSigners != null &&
              !_sameValues(expectedSigners, actualSigners)) {
            throw const DeviceAdapterException(
              'APK signing-certificate hash does not match the archive manifest.',
            );
          }
        }
        await adapter.installApks(device, files);
        restoredApps++;
      } on Object catch (error) {
        failures.add('$packageName: ${_conciseError(error)}');
      }
      completed++;
    }
    return RestoreSummary(
      restoredApps: restoredApps,
      failedApps: failures.length,
      failures: failures,
    );
  }
}

String _conciseError(Object error) {
  if (error is DeviceAdapterException) return error.message;
  if (error is FileSystemException) return error.message;
  return '$error';
}

bool _sameValues(List<String> first, List<String> second) {
  final left = [...first]..sort();
  final right = [...second]..sort();
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}
