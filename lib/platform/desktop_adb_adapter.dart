import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../domain/models.dart';
import '../domain/root_data_archive.dart';
import 'device_adapter.dart';

class AdbDeviceLine {
  const AdbDeviceLine(this.serial, this.state, this.details);

  final String serial;
  final String state;
  final String details;
}

class DesktopAdbAdapter implements DeviceAdapter {
  DesktopAdbAdapter({String? adbExecutable})
    : adbExecutable =
          adbExecutable ?? Platform.environment['ADB_PATH'] ?? 'adb';

  final String adbExecutable;

  static const _packagePattern = r'^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+$';

  static bool recognizesLegacyCommand(String command, String diagnostic) =>
      switch (command) {
        'backup' => diagnostic.contains(
          'backup either needs a list of packages',
        ),
        'restore' => diagnostic.contains('usage: adb restore'),
        _ => false,
      };

  static List<AdbDeviceLine> parseDevicesOutput(String output) {
    final devices = <AdbDeviceLine>[];
    for (final line in const LineSplitter().convert(output)) {
      final trimmed = line.trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith('List of devices') ||
          trimmed.startsWith('* daemon')) {
        continue;
      }
      final match = RegExp(
        r'^(\S+)\s+(device|unauthorized|offline)(?:\s+(.*))?$',
      ).firstMatch(trimmed);
      if (match != null) {
        devices.add(
          AdbDeviceLine(match.group(1)!, match.group(2)!, match.group(3) ?? ''),
        );
      }
    }
    return devices;
  }

  @override
  Future<DeviceDiscovery> discover() async {
    late final ProcessResult result;
    try {
      result = await _run(const ['devices', '-l']);
    } on Object catch (error) {
      return DeviceDiscovery(
        devices: const [],
        adbExecutable: adbExecutable,
        message:
            'Could not run ADB (${_friendlyError(error)}). Install Android platform-tools or choose the adb executable in setup.',
      );
    }
    if (result.exitCode != 0) {
      return DeviceDiscovery(
        devices: const [],
        adbExecutable: adbExecutable,
        message: _commandError(result, 'ADB device discovery failed'),
      );
    }

    // Recent ADB builds omit these commands from `help` even when they work.
    // Both handlers reject missing arguments without contacting the device.
    final (legacyBackup, legacyRestore) = await (
      _probeLegacyCommand('backup'),
      _probeLegacyCommand('restore'),
    ).wait;
    final devices = <DeviceInfo>[];
    for (final item in parseDevicesOutput(result.stdout as String)) {
      if (item.state != 'device') {
        devices.add(
          DeviceInfo(
            id: item.serial,
            displayName: item.state == 'unauthorized'
                ? 'Approval needed'
                : 'Android device',
            connectionState: item.state == 'unauthorized'
                ? DeviceConnectionState.unauthorized
                : DeviceConnectionState.offline,
            accessMode: DeviceAccessMode.adb,
            capabilities: _adbCapabilities(),
          ),
        );
        continue;
      }

      final properties = await _readProperties(item.serial);
      final identity = await _shell(item.serial, const ['id']);
      final isAdbdRoot =
          identity.exitCode == 0 &&
          RegExp(r'uid=0(?:\(|\s)').hasMatch(identity.stdout as String);
      final mode = isAdbdRoot
          ? DeviceAccessMode.adbdRoot
          : DeviceAccessMode.adb;
      final model = properties['ro.product.model']?.trim();
      final release = properties['ro.build.version.release']?.trim();
      final sdk = int.tryParse(properties['ro.build.version.sdk'] ?? '');
      final buildType = properties['ro.build.type']?.trim();
      devices.add(
        DeviceInfo(
          id: item.serial,
          displayName: (model == null || model.isEmpty) ? item.serial : model,
          connectionState: DeviceConnectionState.ready,
          accessMode: mode,
          capabilities: _adbCapabilities(
            rootDetected: isAdbdRoot,
            legacyBackup: legacyBackup,
            legacyRestore: legacyRestore,
          ),
          model: model,
          androidRelease: release,
          androidSdk: sdk,
          buildType: buildType,
        ),
      );
    }
    return DeviceDiscovery(
      devices: devices,
      adbExecutable: adbExecutable,
      message: devices.isEmpty
          ? 'No Android devices found. Connect by USB, unlock the phone, and enable USB debugging.'
          : null,
    );
  }

  @override
  Future<List<InstalledApp>> listApps(DeviceInfo device) async {
    _requireReady(device);
    var result = await _shell(device.id, const [
      'pm',
      'list',
      'packages',
      '-3',
      '--user',
      '0',
      '--show-versioncode',
    ]);
    if (result.exitCode != 0) {
      result = await _shell(device.id, const [
        'pm',
        'list',
        'packages',
        '-3',
        '--user',
        '0',
      ]);
    }
    if (result.exitCode != 0) {
      throw DeviceAdapterException(
        _commandError(result, 'Could not read the installed-app list'),
      );
    }

    final apps = <InstalledApp>[];
    for (final line in const LineSplitter().convert(result.stdout as String)) {
      final value = line.trim();
      if (!value.startsWith('package:')) continue;
      final details = value.substring('package:'.length).split(' ');
      final packageName = details.first.trim();
      if (!RegExp(_packagePattern).hasMatch(packageName)) continue;
      final versionCodeMatch = RegExp(r'versionCode:(\d+)').firstMatch(value);
      apps.add(
        InstalledApp(
          packageName: packageName,
          label: packageName,
          versionCode: int.tryParse(versionCodeMatch?.group(1) ?? ''),
        ),
      );
    }
    apps.sort(
      (a, b) =>
          a.packageName.toLowerCase().compareTo(b.packageName.toLowerCase()),
    );
    return apps;
  }

  @override
  Future<InstalledApp> inspectApp(DeviceInfo device, InstalledApp app) async {
    _validatePackage(app.packageName);
    final result = await _shell(device.id, [
      'dumpsys',
      'package',
      app.packageName,
    ]);
    if (result.exitCode != 0) return app;
    final output = result.stdout as String;
    final versionLine = RegExp(
      r'^\s*versionCode=(\d+).*$',
      multiLine: true,
    ).firstMatch(output)?.group(0);
    final versionName = RegExp(
      r'^\s*versionName=(.*?)\s*$',
      multiLine: true,
    ).firstMatch(output)?.group(1);
    return app.copyWith(
      versionCode: int.tryParse(
        RegExp(r'versionCode=(\d+)').firstMatch(versionLine ?? '')?.group(1) ??
            '',
      ),
      versionName: versionName?.isEmpty == true ? null : versionName,
      targetSdk: int.tryParse(
        RegExp(r'targetSdk=(\d+)').firstMatch(output)?.group(1) ?? '',
      ),
    );
  }

  Future<bool> _probeLegacyCommand(String command) async {
    try {
      final result = await _run([command], timeout: const Duration(seconds: 3));
      return recognizesLegacyCommand(
        command,
        '${result.stdout}\n${result.stderr}',
      );
    } on Exception {
      return false;
    }
  }

  @override
  Future<List<String>?> signingCertificateSha256(File apk) async {
    final candidates = <({String executable, List<String> prefix})>[];
    final androidHome =
        Platform.environment['ANDROID_HOME'] ??
        Platform.environment['ANDROID_SDK_ROOT'];
    if (androidHome != null) {
      final buildTools = Directory('$androidHome/build-tools');
      if (await buildTools.exists()) {
        final directories = await buildTools
            .list()
            .where((entry) => entry is Directory)
            .cast<Directory>()
            .toList();
        directories.sort((a, b) => b.path.compareTo(a.path));
        for (final directory in directories) {
          if (Platform.isWindows) {
            final jar = File(
              '${directory.path}${Platform.pathSeparator}lib${Platform.pathSeparator}apksigner.jar',
            );
            if (await jar.exists()) {
              final javaHome = Platform.environment['JAVA_HOME'];
              candidates.add((
                executable: javaHome == null
                    ? 'java'
                    : '$javaHome${Platform.pathSeparator}bin${Platform.pathSeparator}java.exe',
                prefix: ['-jar', jar.path],
              ));
            }
          } else {
            candidates.add((
              executable: '${directory.path}${Platform.pathSeparator}apksigner',
              prefix: const [],
            ));
          }
        }
      }
    }
    candidates.add((
      executable: Platform.isWindows ? 'apksigner.exe' : 'apksigner',
      prefix: const [],
    ));

    for (final candidate in candidates) {
      try {
        final result = await _run([
          ...candidate.prefix,
          'verify',
          '--print-certs',
          apk.path,
        ], executable: candidate.executable);
        if (result.exitCode != 0) continue;
        final hashes =
            RegExp(
                  r'(?:Signer #\d+|V\d+ Signer):?\s+certificate SHA-256 digest:\s*([0-9a-fA-F:]+)',
                )
                .allMatches(result.stdout as String)
                .map(
                  (match) => match.group(1)!.replaceAll(':', '').toLowerCase(),
                )
                .toList(growable: false);
        if (hashes.isNotEmpty) return hashes;
      } on Object {
        // Try the next SDK build-tools version or PATH entry.
      }
    }
    return null;
  }

  @override
  Future<ApkIdentity> inspectApk(File apk) async {
    final aapt = await _findBuildTool('aapt');
    late final ProcessResult result;
    try {
      result = await _run([
        'dump',
        'badging',
        apk.absolute.path,
      ], executable: aapt);
    } on ProcessException {
      throw const DeviceAdapterException(
        'Android SDK Build Tools (aapt) are required for safe APK restore. Set ANDROID_HOME or ANDROID_SDK_ROOT.',
      );
    }
    if (result.exitCode != 0) {
      throw DeviceAdapterException(
        _commandError(result, 'Could not inspect APK package metadata'),
      );
    }
    final parsed = parseApkBadging(result.stdout as String);
    return ApkIdentity(
      packageName: parsed.packageName,
      versionCode: parsed.versionCode,
      versionName: parsed.versionName,
      signingCertificateSha256: await signingCertificateSha256(apk),
    );
  }

  static ApkIdentity parseApkBadging(String output) {
    final packageLine = output
        .split('\n')
        .where((line) => line.startsWith('package:'))
        .firstOrNull;
    if (packageLine == null) {
      throw const DeviceAdapterException(
        'Android SDK Build Tools did not report an APK package name.',
      );
    }
    final packageName = RegExp(r"\bname='([^']+)'")
        .firstMatch(packageLine)
        ?.group(1);
    if (packageName == null || !RegExp(_packagePattern).hasMatch(packageName)) {
      throw const DeviceAdapterException(
        'The APK has an invalid package name and cannot be safely restored.',
      );
    }
    final versionCode = RegExp(r"\bversionCode='(\d+)'")
        .firstMatch(packageLine)
        ?.group(1);
    final versionName = RegExp(r"\bversionName='([^']*)'")
        .firstMatch(packageLine)
        ?.group(1);
    return ApkIdentity(
      packageName: packageName,
      versionCode: int.tryParse(versionCode ?? ''),
      versionName: versionName?.isEmpty == true ? null : versionName,
    );
  }

  @override
  Future<List<ApkFile>> exportApks(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory,
  ) async {
    _requireReady(device);
    _validatePackage(app.packageName);
    await workingDirectory.create(recursive: true);
    final result = await _shell(device.id, ['pm', 'path', app.packageName]);
    if (result.exitCode != 0) {
      throw DeviceAdapterException(
        _commandError(
          result,
          'Could not locate APK files for ${app.packageName}',
        ),
      );
    }

    final remotePaths = <String>[];
    for (final line in const LineSplitter().convert(result.stdout as String)) {
      final path = line.trim().replaceFirst(RegExp(r'^package:'), '');
      if (path.isEmpty) continue;
      if (!path.startsWith('/data/app/') ||
          path.contains('..') ||
          !RegExp(r'^/data/app/[A-Za-z0-9_./~+=\-]+\.apk$').hasMatch(path)) {
        throw const DeviceAdapterException(
          'The device returned an unexpected APK path; it was rejected for safety.',
        );
      }
      remotePaths.add(path);
    }
    if (remotePaths.isEmpty) {
      throw DeviceAdapterException(
        'Android did not report readable APK files for ${app.packageName}.',
      );
    }

    final files = <ApkFile>[];
    for (var index = 0; index < remotePaths.length; index++) {
      final remote = remotePaths[index];
      final baseName = remote.split('/').last;
      final splitName = baseName == 'base.apk'
          ? 'base'
          : baseName.replaceFirst(RegExp(r'\.apk$'), '');
      final local = File(
        '${workingDirectory.path}${Platform.pathSeparator}${app.packageName}-$index.apk',
      );
      final pull = await _run(['-s', device.id, 'pull', remote, local.path]);
      if (pull.exitCode != 0) {
        throw DeviceAdapterException(
          'Could not copy $splitName APK for ${app.packageName}: ${_commandError(pull, 'ADB pull failed')}',
        );
      }
      if (!await local.exists() || await local.length() == 0) {
        throw DeviceAdapterException(
          'ADB reported success but returned an empty $splitName APK.',
        );
      }
      files.add(ApkFile(file: local, splitName: splitName));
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
    _requireReady(device);
    _validatePackage(app.packageName);
    await workingDirectory.create(recursive: true);
    final file = File(
      '${workingDirectory.path}${Platform.pathSeparator}${app.packageName}.ab',
    );
    onProgress?.call(
      JobProgress(
        status: JobStatus.copying,
        message:
            'Waiting for Android backup confirmation for ${app.label}. Approve it on the phone.',
      ),
    );
    late final ProcessResult result;
    try {
      result = await _run([
        '-s',
        device.id,
        'backup',
        '-f',
        file.path,
        '-noapk',
        '-noshared',
        app.packageName,
      ], timeout: const Duration(minutes: 5));
    } on Object {
      if (await file.exists()) await file.delete();
      rethrow;
    }
    if (result.exitCode != 0) {
      if (await file.exists()) await file.delete();
      throw DeviceAdapterException(
        _commandError(
          result,
          'Legacy Android backup failed or is unsupported by this device/ADB version',
        ),
      );
    }
    if (!await file.exists()) {
      throw DeviceAdapterException(
        'Android returned an empty legacy backup for ${app.packageName}. The app or device may have declined or omitted its data.',
      );
    }
    try {
      await _validateAndroidBackupFile(file);
    } on Object {
      if (await file.exists()) await file.delete();
      rethrow;
    }
    return file;
  }

  @override
  Future<List<RootDataFile>> exportRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    Directory workingDirectory,
  ) async {
    _requireRoot(device);
    _validatePackage(app.packageName);
    if (artifactType != ArtifactType.privateAppData &&
        artifactType != ArtifactType.sharedExternalFiles) {
      throw const DeviceAdapterException(
        'Root file backup only supports Private and Shared app data.',
      );
    }
    await workingDirectory.create(recursive: true);
    final parts = _rootDataParts(app.packageName, artifactType, 0);
    final files = <RootDataFile>[];
    for (final part in parts) {
      final file = File(
        '${workingDirectory.path}${Platform.pathSeparator}${part.name}.tar',
      );
      final command =
          'if [ -d ${_quoteShell(part.path)} ]; then exec tar -cpf - -C ${_quoteShell(part.path)} .; else exit 44; fi';
      final exitCode = await _streamRootCommandToFile(
        device,
        command,
        file,
        allowMissingDirectory: true,
      );
      if (exitCode == 44) {
        if (await file.exists()) await file.delete();
        continue;
      }
      if (exitCode != 0 || !await file.exists() || await file.length() == 0) {
        if (await file.exists()) await file.delete();
        throw DeviceAdapterException(
          'Could not read ${part.name} with root access. Check the superuser prompt and device tar support.',
        );
      }
      await validateRootDataTar(file);
      files.add(RootDataFile(file: file, partName: part.name));
    }
    return files;
  }

  @override
  Future<void> installApks(DeviceInfo device, List<File> apks) async {
    _requireReady(device);
    if (apks.isEmpty) {
      throw const DeviceAdapterException('The archive contains no APK files.');
    }
    for (final apk in apks) {
      if (!await apk.exists() || await apk.length() == 0) {
        throw const DeviceAdapterException('An APK file is missing or empty.');
      }
    }
    final command = apks.length == 1 ? 'install' : 'install-multiple';
    final result = await _run([
      '-s',
      device.id,
      command,
      '-r',
      ...apks.map((file) => file.absolute.path),
    ]);
    if (result.exitCode != 0 ||
        !(result.stdout as String).toLowerCase().contains('success')) {
      throw DeviceAdapterException(
        _commandError(result, 'Android rejected the APK installation'),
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
    _requireReady(device);
    _validatePackage(app.packageName);
    await _validateAndroidBackupFile(backup);
    onProgress?.call(
      JobProgress(
        status: JobStatus.restoring,
        message: operationLabel == null
            ? 'Waiting for Android to confirm restoration for ${app.label}. Approve it on the phone.'
            : 'Waiting for Android to confirm restoration for $operationLabel. Approve it on the phone.',
      ),
    );
    final result = await _run([
      '-s',
      device.id,
      'restore',
      backup.absolute.path,
    ], timeout: Duration(minutes: operationLabel == null ? 5 : 30));
    if (result.exitCode != 0) {
      throw DeviceAdapterException(
        _commandError(
          result,
          'Legacy Android restore failed or is unsupported by this device/ADB version',
        ),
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
    _requireRoot(device);
    _validatePackage(app.packageName);
    if (artifactType != ArtifactType.privateAppData &&
        artifactType != ArtifactType.sharedExternalFiles) {
      throw const DeviceAdapterException(
        'Root restore only supports Private and Shared app data.',
      );
    }
    if (archives.isEmpty) return;
    final dump = await _shell(device.id, [
      'dumpsys',
      'package',
      app.packageName,
    ]);
    final uid =
        RegExp(
          r'^\s*userId=(\d+)',
          multiLine: true,
        ).firstMatch(dump.stdout as String)?.group(1) ??
        (throw const DeviceAdapterException(
          'Could not determine the installed app UID for root restore.',
        ));
    await _rootShell(device, 'am force-stop ${app.packageName}');
    final expectedParts = _rootDataParts(app.packageName, artifactType, 0);
    for (final archive in archives) {
      final part = expectedParts.where((item) => item.name == archive.partName);
      if (part.length != 1 ||
          archive.file.uri.pathSegments.last != '${archive.partName}.tar') {
        throw const DeviceAdapterException(
          'The selected root-data archive part is invalid.',
        );
      }
      await validateRootDataTar(archive.file);
      final target = _rootDataParts(
        app.packageName,
        artifactType,
        0,
      ).singleWhere((item) => item.name == archive.partName).path;
      final command =
          'set -e; am force-stop ${app.packageName}; rm -rf ${_quoteShell(target)}; mkdir -p ${_quoteShell(target)}; tar -xpf - -C ${_quoteShell(target)}; chown -R $uid:$uid ${_quoteShell(target)}; restorecon -RF ${_quoteShell(target)}';
      await _streamRootFileToCommand(device, archive.file, command);
    }
  }

  @override
  Future<DeviceInfo> checkRoot(DeviceInfo device) async {
    _requireReady(device);
    if (device.accessMode == DeviceAccessMode.adbdRoot) {
      return _withAccessMode(device, DeviceAccessMode.adbdRoot);
    }
    final result = await _shell(device.id, const [
      'su',
      '-c',
      'id',
    ], timeout: const Duration(seconds: 90));
    final isRoot =
        result.exitCode == 0 &&
        RegExp(r'uid=0(?:\(|\s)').hasMatch(result.stdout as String);
    return _withAccessMode(
      device,
      isRoot ? DeviceAccessMode.suRoot : DeviceAccessMode.adb,
    );
  }

  @override
  Future<void> requestShizukuPermission() => Future<void>.error(
    const DeviceAdapterException(
      'Shizuku permission is available only in the Android app.',
    ),
  );

  Future<Map<String, String>> _readProperties(String serial) async {
    final result = await _shell(serial, const ['getprop']);
    if (result.exitCode != 0) return const {};
    final properties = <String, String>{};
    for (final line in const LineSplitter().convert(result.stdout as String)) {
      final match = RegExp(r'^\[([^]]+)\]: \[(.*)\]$').firstMatch(line.trim());
      if (match != null) properties[match.group(1)!] = match.group(2)!;
    }
    return properties;
  }

  Future<ProcessResult> _shell(
    String serial,
    List<String> command, {
    Duration timeout = const Duration(seconds: 25),
  }) => _run(['-s', serial, 'shell', ...command], timeout: timeout);

  Future<String> _findBuildTool(String tool) async {
    final sdkRoot =
        Platform.environment['ANDROID_HOME'] ??
        Platform.environment['ANDROID_SDK_ROOT'];
    if (sdkRoot != null) {
      final buildTools = Directory('$sdkRoot/build-tools');
      if (await buildTools.exists()) {
        final directories = await buildTools
            .list()
            .where((entry) => entry is Directory)
            .cast<Directory>()
            .toList();
        directories.sort((a, b) => b.path.compareTo(a.path));
        final suffix = Platform.isWindows ? '.exe' : '';
        for (final directory in directories) {
          final executable = File(
            '${directory.path}${Platform.pathSeparator}$tool$suffix',
          );
          if (await executable.exists()) return executable.path;
        }
      }
    }
    return Platform.isWindows ? '$tool.exe' : tool;
  }

  Future<ProcessResult> _run(
    List<String> arguments, {
    String? executable,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final process = await Process.start(
      executable ?? adbExecutable,
      arguments,
      runInShell: false,
    );
    final stdout = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final stderr = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    try {
      final (
        exitCode,
        output,
        error,
      ) = await (process.exitCode, stdout, stderr).wait.timeout(
        timeout,
        onTimeout: () {
          throw TimeoutException(
            '${executable ?? adbExecutable} timed out after ${timeout.inSeconds} seconds.',
          );
        },
      );
      return ProcessResult(process.pid, exitCode, output, error);
    } on Object {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    }
  }

  static Future<void> _validateAndroidBackupFile(File file) async {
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

  static DeviceCapabilities _adbCapabilities({
    bool rootDetected = false,
    bool legacyBackup = false,
    bool legacyRestore = false,
  }) => DeviceCapabilities(
    apkBackup: true,
    apkRestore: true,
    sharedExternalFiles: rootDetected,
    androidManagedBackup: legacyBackup,
    androidManagedRestore: legacyRestore,
    androidManagedBackupNote: 'This ADB executable does not support the required legacy backup or restore command.',
    privateAppData: rootDetected,
    privateDataNote: rootDetected
        ? 'Direct root backup uses tar. App files are restored with target ownership and SELinux labels; device-bound secrets may not transfer.'
        : 'ADB shell access cannot read other apps’ private app data. Verify su root to enable direct root backup.',
  );

  static DeviceInfo _withAccessMode(DeviceInfo device, DeviceAccessMode mode) =>
      DeviceInfo(
        id: device.id,
        displayName: device.displayName,
        connectionState: device.connectionState,
        accessMode: mode,
        capabilities: _adbCapabilities(
          rootDetected: mode != DeviceAccessMode.adb,
          legacyBackup: device.capabilities.androidManagedBackup,
          legacyRestore: device.capabilities.androidManagedRestore,
        ),
        model: device.model,
        androidRelease: device.androidRelease,
        androidSdk: device.androidSdk,
        buildType: device.buildType,
      );

  static void _validatePackage(String packageName) {
    if (!RegExp(_packagePattern).hasMatch(packageName)) {
      throw const DeviceAdapterException(
        'The package name contains unsupported characters and was rejected.',
      );
    }
  }

  static void _requireReady(DeviceInfo device) {
    if (!device.isReady) {
      throw DeviceAdapterException(
        'Device ${device.displayName} is not authorized for ADB. Unlock the phone and approve its debugging prompt.',
      );
    }
  }

  static void _requireRoot(DeviceInfo device) {
    _requireReady(device);
    if (!device.hasVerifiedRoot ||
        (!device.capabilities.privateAppData &&
            !device.capabilities.sharedExternalFiles)) {
      throw const DeviceAdapterException(
        'Root access must be confirmed before reading or restoring app data.',
      );
    }
  }

  Future<void> _rootShell(DeviceInfo device, String command) async {
    final result = await _run(_rootCommandArguments(device, command));
    if (result.exitCode != 0) {
      throw DeviceAdapterException(
        _commandError(result, 'Root command failed'),
      );
    }
  }

  Future<int> _streamRootCommandToFile(
    DeviceInfo device,
    String command,
    File destination, {
    bool allowMissingDirectory = false,
  }) async {
    final process = await Process.start(
      adbExecutable,
      _rootCommandArguments(device, command),
      runInShell: false,
    );
    final stderr = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final output = destination.openWrite();
    try {
      final (
        _,
        exitCode,
        error,
      ) = await (output.addStream(process.stdout), process.exitCode, stderr)
          .wait
          .timeout(
            const Duration(minutes: 10),
            onTimeout: () =>
                throw TimeoutException('Root app-data backup timed out.'),
          );
      if (exitCode == 44 && allowMissingDirectory) return 44;
      if (exitCode != 0) {
        throw DeviceAdapterException(
          error.trim().isEmpty
              ? 'Root file copy failed (exit $exitCode).'
              : error.trim(),
        );
      }
      return exitCode;
    } on Object {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    } finally {
      await output.close();
    }
  }

  Future<void> _streamRootFileToCommand(
    DeviceInfo device,
    File source,
    String command,
  ) async {
    final process = await Process.start(
      adbExecutable,
      _rootCommandArguments(device, command),
      runInShell: false,
    );
    final stdout = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    final stderr = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    try {
      final (_, exitCode, output, error) =
          await (
            source.openRead().pipe(process.stdin),
            process.exitCode,
            stdout,
            stderr,
          ).wait.timeout(
            const Duration(minutes: 10),
            onTimeout: () =>
                throw TimeoutException('Root app-data restore timed out.'),
          );
      if (exitCode != 0) {
        final diagnostic = [output, error]
            .map((text) => text.trim())
            .where((text) => text.isNotEmpty)
            .join('\n');
        throw DeviceAdapterException(
          diagnostic.isEmpty
              ? 'Root file restore failed (exit $exitCode).'
              : diagnostic,
        );
      }
    } on Object {
      process.kill(ProcessSignal.sigkill);
      rethrow;
    }
  }

  // Disable PTY allocation for binary TAR streams while retaining the remote
  // exit status. `exec-out` cannot report a missing optional root directory.
  List<String> _rootCommandArguments(DeviceInfo device, String command) => [
    '-s',
    device.id,
    'shell',
    '-T',
    if (device.accessMode == DeviceAccessMode.suRoot)
      'su -c ${_quoteShell(command)}'
    else
      command,
  ];

  List<({String name, String path})> _rootDataParts(
    String packageName,
    ArtifactType artifactType,
    int userId,
  ) {
    final List<({String name, String path})> base = switch (artifactType) {
      ArtifactType.privateAppData => [
        (name: 'private-credential', path: '/data/user/$userId/$packageName'),
        (name: 'private-device', path: '/data/user_de/$userId/$packageName'),
      ],
      ArtifactType.sharedExternalFiles => [
        (
          name: 'shared-data',
          path: '/storage/emulated/$userId/Android/data/$packageName',
        ),
        (
          name: 'shared-obb',
          path: '/storage/emulated/$userId/Android/obb/$packageName',
        ),
        (
          name: 'shared-media',
          path: '/storage/emulated/$userId/Android/media/$packageName',
        ),
      ],
      ArtifactType.apk || ArtifactType.androidManagedBackup => const [],
    };
    return base;
  }

  static String _quoteShell(String value) =>
      "'${value.replaceAll("'", "'\\''")}'";

  static String _commandError(ProcessResult result, String fallback) {
    final stderr = (result.stderr as String).trim();
    final stdout = (result.stdout as String).trim();
    final details = stderr.isNotEmpty ? stderr : stdout;
    return details.isEmpty ? '$fallback (exit ${result.exitCode}).' : details;
  }

  static String _friendlyError(Object error) {
    if (error is ProcessException) {
      return 'executable not found or cannot be started';
    }
    return error is TimeoutException ? error.message ?? 'timed out' : '$error';
  }
}
