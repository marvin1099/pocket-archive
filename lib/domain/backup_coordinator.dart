import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'android_backup_archive.dart';
import '../archive/pocket_archive.dart';
import '../platform/device_adapter.dart';
import 'models.dart';
import 'root_data_archive.dart';

class BackupSummary {
  const BackupSummary({
    required this.archive,
    required this.capturedApps,
    required this.failedApps,
    required this.apkCount,
    required this.androidBackupCount,
    required this.rootDataCount,
    required this.failures,
  });

  final ArchiveCreateResult archive;
  final int capturedApps;
  final int failedApps;
  final int apkCount;
  final int androidBackupCount;
  final int rootDataCount;
  final List<String> failures;

  bool get partial => failedApps > 0 || !archive.manifest.complete;
}

class RestoreSummary {
  const RestoreSummary({
    required this.restoredApps,
    required this.restoredAndroidBackups,
    required this.restoredPrivateData,
    required this.restoredSharedData,
    required this.failedApps,
    required this.failures,
  });

  final int restoredApps;
  final int restoredAndroidBackups;
  final int restoredPrivateData;
  final int restoredSharedData;
  final int failedApps;
  final List<String> failures;

  bool get partial => failedApps > 0 || restoredAndroidBackups > 0;
}

class BackupCoordinator {
  BackupCoordinator({
    required this.adapter,
    PocketArchiveService? archiveService,
  }) : archiveService = archiveService ?? PocketArchiveService();

  final DeviceAdapter adapter;
  final PocketArchiveService archiveService;

  static const rootRestoreEnabled = bool.fromEnvironment(
    'POCKET_ARCHIVE_EXPERIMENTAL_ROOT_RESTORE',
  );

  Future<BackupSummary> createBackup({
    required DeviceInfo device,
    required List<AppSelection> selections,
    required File destination,
    required String? password,
    ArchiveFormat format = ArchiveFormat.pocket,
    bool replaceExisting = false,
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
        'Select at least one backup artifact.',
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
    final failedPackages = <String>{};
    final inspectedApps = <String, InstalledApp>{};

    Future<InstalledApp> inspectAppOnce(InstalledApp app) async {
      final cached = inspectedApps[app.packageName];
      if (cached != null) return cached;

      final inspected = await adapter.inspectApp(device, app);
      inspectedApps[app.packageName] = inspected;
      return inspected;
    }

    var apkCount = 0;
    var androidBackupCount = 0;
    var rootDataCount = 0;
    try {
      for (var index = 0; index < requested.length; index++) {
        final selection = requested[index];
        final packageName = selection.app.packageName;
        final selectedApk = selection.backupArtifacts.contains(
          ArtifactType.apk,
        );
        final selectedAndroidBackup = selection.backupArtifacts.contains(
          ArtifactType.androidManagedBackup,
        );
        final selectedRootArtifacts = selection.backupArtifacts
            .where(
              (artifact) =>
                  artifact == ArtifactType.sharedExternalFiles ||
                  artifact == ArtifactType.privateAppData,
            )
            .toSet();
        onProgress?.call(
          JobProgress(
            status: JobStatus.copying,
            message:
                'Copying selected APK and app-data artifacts for ${selection.app.label}',
            completed: index,
            total: requested.length,
          ),
        );
        final workingApp = Directory(
          '${workDirectory.path}${Platform.pathSeparator}app-$index',
        );
        await workingApp.create(recursive: true);
        var app = inspectedApps[packageName] ?? selection.app;
        final assets = <ArchiveApkAsset>[];
        final rootDataAssets = <ArchiveRootDataAsset>[];
        ArchiveAndroidBackupAsset? androidBackupAsset;
        final appFailures = <String>[];
        if (selectedApk) {
          try {
            app = await inspectAppOnce(app);
            final apkFiles = await adapter.exportApks(device, app, workingApp);
            if (apkFiles.isEmpty) {
              throw const DeviceAdapterException('No APK files were captured.');
            }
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
                inspectedApps[packageName] = app;
              }
            }
          } on Object catch (error) {
            assets.clear();
            final message = 'APK backup: ${_conciseError(error)}';
            appFailures.add(message);
            failures.add('$packageName: $message');
            failedPackages.add(packageName);
          }
          apkCount += assets.length;
        }
        if (selectedAndroidBackup) {
          try {
            app = await inspectAppOnce(app);
            final backup = await adapter.exportAndroidManagedBackup(
              device,
              app,
              workingApp,
              onProgress: onProgress,
            );
            final size = await backup.length();
            if (size == 0 || !await AndroidBackupArchive.hasPayload(backup)) {
              throw const DeviceAdapterException(
                'Android returned no .ab data. The request may have been declined or the app data omitted.',
              );
            }
            androidBackupAsset = ArchiveAndroidBackupAsset(
              packageName: packageName,
              file: backup,
              size: size,
              sha256: await sha256File(backup),
            );
            androidBackupCount++;
          } on Object catch (error) {
            final message = 'Android-managed backup: ${_conciseError(error)}';
            appFailures.add(message);
            failures.add('$packageName: $message');
            failedPackages.add(packageName);
          }
        }
        for (final artifact in selectedRootArtifacts) {
          try {
            if (!device.hasVerifiedRoot ||
                !device.capabilities.supports(artifact)) {
              throw DeviceAdapterException(
                device.hasVerifiedRoot
                    ? device.capabilities.reasonUnavailable(artifact)
                    : 'Root access must be confirmed before backing up app data.',
              );
            }
            app = await inspectAppOnce(app);
            final parts = await adapter.exportRootData(
              device,
              app,
              artifact,
              workingApp,
            );
            if (parts.isEmpty) {
              throw DeviceAdapterException(
                'No ${artifact.label.toLowerCase()} were found for this app.',
              );
            }
            final capturedParts = <ArchiveRootDataAsset>[];
            for (final part in parts) {
              if (!_rootPartBelongsToArtifact(part.partName, artifact)) {
                throw const DeviceAdapterException(
                  'Root backup returned an invalid app-data part name.',
                );
              }
              final size = await part.file.length();
              if (size == 0) {
                throw DeviceAdapterException('${part.partName} is empty.');
              }
              await validateRootDataTar(part.file);
              capturedParts.add(
                ArchiveRootDataAsset(
                  packageName: packageName,
                  artifactType: artifact,
                  partName: part.partName,
                  file: part.file,
                  size: size,
                  sha256: await sha256File(part.file),
                ),
              );
            }
            rootDataAssets.addAll(capturedParts);
            rootDataCount++;
          } on Object catch (error) {
            final message = '${artifact.label}: ${_conciseError(error)}';
            appFailures.add(message);
            failures.add('$packageName: $message');
            failedPackages.add(packageName);
          }
        }
        inputs.add(
          ArchiveAppInput(
            app: app,
            requestedArtifacts: selection.backupArtifacts.toList(),
            assets: assets,
            androidBackupAsset: androidBackupAsset,
            rootDataAssets: rootDataAssets,
            failure: appFailures.isEmpty ? null : appFailures.join(' '),
          ),
        );
      }
      if (apkCount == 0 && androidBackupCount == 0 && rootDataCount == 0) {
        throw DeviceAdapterException(
          failures.isEmpty
              ? 'No selected backup artifacts were captured; no archive was created.'
              : 'No selected backup artifacts were captured. ${failures.join(' ')}',
        );
      }
      final capturedCount = apkCount + androidBackupCount + rootDataCount;
      if (replaceExisting && (failures.isNotEmpty || androidBackupCount > 0)) {
        throw const DeviceAdapterException(
          'The existing archive was kept. Save to a new filename when the backup has omissions or includes unverified legacy app data.',
        );
      }
      onProgress?.call(
        JobProgress(
          status: JobStatus.encrypting,
          message: format == ArchiveFormat.zip
              ? password == null
                    ? 'Packaging $capturedCount backup file${capturedCount == 1 ? '' : 's'} in a standard ZIP…'
                    : 'Encrypting $capturedCount backup file${capturedCount == 1 ? '' : 's'} with WinZip AES…'
              : password == null
              ? 'Packaging $capturedCount backup file${capturedCount == 1 ? '' : 's'} in a Pocket archive…'
              : 'Encrypting $capturedCount backup file${capturedCount == 1 ? '' : 's'}…',
          completed: requested.length,
          total: requested.length,
        ),
      );
      final archive = await archiveService.createArchive(
        destination: destination,
        device: device,
        apps: inputs,
        password: password,
        format: format,
        replaceExisting: replaceExisting,
        onProgress: onProgress,
      );
      final successfulApps = inputs
          .where((entry) => entry.payloadAssets.isNotEmpty)
          .length;
      return BackupSummary(
        archive: archive,
        capturedApps: successfulApps,
        failedApps: failedPackages.length,
        apkCount: apkCount,
        androidBackupCount: androidBackupCount,
        rootDataCount: rootDataCount,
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
    required Map<String, Set<ArtifactType>> selectedArtifacts,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (!device.isReady) {
      throw const DeviceAdapterException(
        'Connect and authorize an Android device first.',
      );
    }
    final selectedPackages = selectedArtifacts.entries
        .where((entry) => entry.value.isNotEmpty)
        .map((entry) => entry.key)
        .toSet();
    if (selectedPackages.isEmpty) {
      throw const DeviceAdapterException(
        'Select at least one restore artifact.',
      );
    }

    final selectedEntries = archive.manifest.apps
        .where((entry) => selectedPackages.contains(entry.packageName))
        .toList(growable: false);
    if (selectedEntries.length != selectedPackages.length) {
      throw const DeviceAdapterException(
        'The restore selection contains an app that is not in this archive.',
      );
    }
    for (final entry in selectedEntries) {
      final wanted = selectedArtifacts[entry.packageName] ?? const {};
      for (final artifact in wanted) {
        if (!entry.assets.any((asset) => asset.artifactType == artifact)) {
          throw DeviceAdapterException(
            '${entry.packageName}: the archive has no ${artifact.label.toLowerCase()} artifact.',
          );
        }
        final supported = switch (artifact) {
          ArtifactType.apk => device.capabilities.apkRestore,
          ArtifactType.androidManagedBackup =>
            device.capabilities.androidManagedRestore,
          ArtifactType.sharedExternalFiles ||
          ArtifactType.privateAppData => device.capabilities.supports(artifact),
        };
        final rootArtifact =
            artifact == ArtifactType.sharedExternalFiles ||
            artifact == ArtifactType.privateAppData;
        if (rootArtifact && !rootRestoreEnabled) {
          throw const DeviceAdapterException(
            'Root-data restore is disabled in this build. No device data was changed.',
          );
        }
        if (!supported || (rootArtifact && !device.hasVerifiedRoot)) {
          throw DeviceAdapterException(
            '${entry.packageName}: ${rootArtifact && !device.hasVerifiedRoot ? 'Root access must be confirmed before restoring app data.' : device.capabilities.reasonUnavailable(artifact)}',
          );
        }
      }
    }

    final extractedByPackage = await archive.extractApps(
      selectedPackages,
      artifactType: null,
      selectedArtifacts: selectedArtifacts,
      onProgress: (message) => onProgress?.call(
        JobProgress(status: JobStatus.verifying, message: message),
      ),
    );
    final failures = <String>[];
    final failedPackages = <String>{};
    final failedInstalls = <String>{};
    final restoredPackages = <String>{};
    var restoredAndroidBackups = 0;
    var restoredPrivateData = 0;
    var restoredSharedData = 0;
    var completed = 0;
    final managedBackups = <({InstalledApp app, File file})>[];
    for (final packageName in selectedPackages) {
      final selected = selectedArtifacts[packageName] ?? const {};
      final files = extractedByPackage[packageName] ?? const <File>[];
      if (files.isEmpty) {
        failures.add(
          '$packageName: no selected files were found in the archive.',
        );
        failedPackages.add(packageName);
        continue;
      }
      onProgress?.call(
        JobProgress(
          status: JobStatus.restoring,
          message: 'Restoring selected artifacts for $packageName…',
          completed: completed,
          total: selectedPackages.length,
        ),
      );
      final manifestApp = archive.manifest.apps.firstWhere(
        (entry) => entry.packageName == packageName,
      );
      final app = InstalledApp(
        packageName: manifestApp.packageName,
        label: manifestApp.label,
        versionName: manifestApp.versionName,
        versionCode: manifestApp.versionCode,
        targetSdk: manifestApp.targetSdk,
        signingCertificateSha256: manifestApp.signingCertificateSha256,
      );
      var restoredAnything = false;
      final apkFiles = selected.contains(ArtifactType.apk)
          ? files.where((file) => file.path.endsWith('.apk')).toList()
          : const <File>[];
      if (selected.contains(ArtifactType.apk)) {
        try {
          if (apkFiles.isEmpty) {
            throw const DeviceAdapterException(
              'No selected APK files were found.',
            );
          }
          await _verifyAndInstallApks(device, manifestApp, apkFiles);
          restoredAnything = true;
        } on Object catch (error) {
          failures.add('$packageName: APK install: ${_conciseError(error)}');
          failedPackages.add(packageName);
          failedInstalls.add(packageName);
        }
      }
      if (failedInstalls.contains(packageName)) {
        if (selected.any((artifact) => artifact != ArtifactType.apk)) {
          failures.add(
            '$packageName: app-data restore skipped because APK installation failed.',
          );
        }
        completed++;
        continue;
      }
      if (selected.contains(ArtifactType.androidManagedBackup)) {
        final backups = files
            .where((file) => file.path.endsWith('.ab'))
            .toList(growable: false);
        if (backups.length != 1) {
          failures.add(
            '$packageName: the archive must contain exactly one .ab file for the selected app.',
          );
          failedPackages.add(packageName);
        } else {
          managedBackups.add((app: app, file: backups.single));
        }
      }

      if (restoredAnything) restoredPackages.add(packageName);
      completed++;
    }

    if (managedBackups.isNotEmpty) {
      onProgress?.call(
        JobProgress(
          status: JobStatus.restoring,
          message: managedBackups.length == 1
              ? 'Restoring the selected Android-managed backup…'
              : 'Preparing one Android-managed restore for ${managedBackups.length} selected apps…',
          completed: completed,
          total: selectedPackages.length,
        ),
      );
      if (managedBackups.length == 1) {
        final item = managedBackups.single;
        try {
          await adapter.restoreAndroidManagedBackup(
            device,
            item.app,
            item.file,
            onProgress: onProgress,
          );
          restoredAndroidBackups++;
        } on Object catch (error) {
          failures.add(
            '${item.app.packageName}: Android-managed backup: ${_conciseError(error)}',
          );
          failedPackages.add(item.app.packageName);
        }
      } else {
        Directory? mergeDirectory;
        try {
          mergeDirectory = await createPrivateWorkingDirectory(
            'pocket-archive-ab-restore-',
            baseDirectoryProvider: Platform.isAndroid
                ? getTemporaryDirectory
                : getApplicationSupportDirectory,
          );
          final mergedBackup = File(
            '${mergeDirectory.path}${Platform.pathSeparator}selected-apps.ab',
          );
          var mergeSupported = false;
          try {
            await AndroidBackupArchive.merge(
              managedBackups.map((item) => item.file).toList(growable: false),
              mergedBackup,
            );
            mergeSupported = true;
          } on AndroidBackupMergeUnsupportedException catch (error) {
            onProgress?.call(
              JobProgress(
                status: JobStatus.restoring,
                message:
                    '${error.message} Android will ask for confirmation for each selected backup.',
                completed: completed,
                total: selectedPackages.length,
              ),
            );
            for (final item in managedBackups) {
              try {
                await adapter.restoreAndroidManagedBackup(
                  device,
                  item.app,
                  item.file,
                  onProgress: onProgress,
                );
                restoredAndroidBackups++;
              } on Object catch (restoreError) {
                failures.add(
                  '${item.app.packageName}: Android-managed backup: ${_conciseError(restoreError)}',
                );
                failedPackages.add(item.app.packageName);
              }
            }
          } on Object catch (error) {
            final packages = managedBackups
                .map((item) => item.app.packageName)
                .join(', ');
            failures.add(
              'Android-managed backups for $packages: ${_conciseError(error)}',
            );
            failedPackages.addAll(
              managedBackups.map((item) => item.app.packageName),
            );
          }
          if (mergeSupported) {
            try {
              await adapter.restoreAndroidManagedBackup(
                device,
                managedBackups.first.app,
                mergedBackup,
                onProgress: onProgress,
                operationLabel: '${managedBackups.length} selected apps',
              );
              restoredAndroidBackups += managedBackups.length;
            } on Object catch (error) {
              final packages = managedBackups
                  .map((item) => item.app.packageName)
                  .join(', ');
              failures.add(
                'Android-managed backups for $packages: ${_conciseError(error)}',
              );
              failedPackages.addAll(
                managedBackups.map((item) => item.app.packageName),
              );
            }
          }
        } on Object catch (error) {
          final packages = managedBackups
              .map((item) => item.app.packageName)
              .join(', ');
          failures.add(
            'Android-managed backups for $packages: ${_conciseError(error)}',
          );
          failedPackages.addAll(
            managedBackups.map((item) => item.app.packageName),
          );
        } finally {
          if (mergeDirectory != null && await mergeDirectory.exists()) {
            await mergeDirectory.delete(recursive: true);
          }
        }
      }
    }

    for (final packageName in selectedPackages) {
      if (failedInstalls.contains(packageName)) continue;
      final selected = selectedArtifacts[packageName] ?? const {};
      final files = extractedByPackage[packageName] ?? const <File>[];
      if (files.isEmpty) continue;
      final manifestApp = archive.manifest.apps.firstWhere(
        (entry) => entry.packageName == packageName,
      );
      final app = InstalledApp(
        packageName: manifestApp.packageName,
        label: manifestApp.label,
        versionName: manifestApp.versionName,
        versionCode: manifestApp.versionCode,
        targetSdk: manifestApp.targetSdk,
        signingCertificateSha256: manifestApp.signingCertificateSha256,
      );
      for (final artifact in const [
        ArtifactType.privateAppData,
        ArtifactType.sharedExternalFiles,
      ]) {
        if (!selected.contains(artifact)) continue;
        final rootFiles = files
            .where((file) => _rootPartMatchesArtifact(file, artifact))
            .map(
              (file) => RootDataFile(
                file: file,
                partName: file.uri.pathSegments.last.replaceFirst(
                  RegExp(r'\.tar$'),
                  '',
                ),
              ),
            )
            .toList(growable: false);
        try {
          if (rootFiles.isEmpty) {
            throw DeviceAdapterException(
              'The archive contains no ${artifact.label.toLowerCase()} parts.',
            );
          }
          for (final rootFile in rootFiles) {
            await validateRootDataTar(rootFile.file);
          }
          await adapter.restoreRootData(device, app, artifact, rootFiles);
          if (artifact == ArtifactType.privateAppData) {
            restoredPrivateData++;
          } else {
            restoredSharedData++;
          }
          restoredPackages.add(packageName);
        } on Object catch (error) {
          failures.add(
            '$packageName: ${artifact.label}: ${_conciseError(error)}',
          );
          failedPackages.add(packageName);
        }
      }
    }
    return RestoreSummary(
      restoredApps: restoredPackages.length,
      restoredAndroidBackups: restoredAndroidBackups,
      restoredPrivateData: restoredPrivateData,
      restoredSharedData: restoredSharedData,
      failedApps: failedPackages.length,
      failures: failures,
    );
  }

  Future<void> _verifyAndInstallApks(
    DeviceInfo device,
    ArchiveManifestApp manifestApp,
    List<File> apkFiles,
  ) async {
    final installer = adapter;
    final identities = installer is ApkSetInspector
        ? [await (installer as ApkSetInspector).inspectApkSet(apkFiles)]
        : await Future.wait(apkFiles.map(installer.inspectApk));
    for (final identity in identities) {
      if (identity.packageName != manifestApp.packageName) {
        throw const DeviceAdapterException(
          'An APK package does not match the selected manifest app.',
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
          expectedSigners.isNotEmpty &&
          actualSigners != null &&
          !_sameValues(expectedSigners, actualSigners)) {
        throw const DeviceAdapterException(
          'APK signing-certificate hash does not match the archive manifest.',
        );
      }
    }
    await adapter.installApks(device, apkFiles);
  }
}

bool _rootPartMatchesArtifact(File file, ArtifactType artifact) {
  final name = file.uri.pathSegments.last;
  return switch (artifact) {
    ArtifactType.privateAppData =>
      name == 'private-credential.tar' || name == 'private-device.tar',
    ArtifactType.sharedExternalFiles =>
      name == 'shared-data.tar' ||
          name == 'shared-obb.tar' ||
          name == 'shared-media.tar',
    ArtifactType.apk || ArtifactType.androidManagedBackup => false,
  };
}

bool _rootPartBelongsToArtifact(String partName, ArtifactType artifact) =>
    switch (artifact) {
      ArtifactType.privateAppData =>
        partName == 'private-credential' || partName == 'private-device',
      ArtifactType.sharedExternalFiles =>
        partName == 'shared-data' ||
            partName == 'shared-obb' ||
            partName == 'shared-media',
      ArtifactType.apk || ArtifactType.androidManagedBackup => false,
    };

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
