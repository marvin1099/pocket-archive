import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:path_provider/path_provider.dart';

import '../domain/models.dart';
import '../platform/device_adapter.dart';

const _containerMagic = <int>[0x50, 0x4f, 0x43, 0x4b, 0x45, 0x54, 0x41, 0x31];
const _payloadMagic = <int>[0x50, 0x4f, 0x43, 0x4b, 0x50, 0x41, 0x59, 0x31];
const _containerVersion = 1;
const _headerLength = 44;
const _macLength = 16;
const _saltLength = 16;
const _nonceLength = 12;
const _kdfIterations = 310000;
const _minimumKdfIterations = 100000;
const _maximumKdfIterations = 2000000;
const _copyBufferSize = 64 * 1024;
const _maximumManifestBytes = 4 * 1024 * 1024;
const _maximumArchiveEntries = 10000;

class ArchiveApkAsset {
  const ArchiveApkAsset({
    required this.packageName,
    required this.apk,
    required this.sha256,
    required this.size,
  });

  final String packageName;
  final ApkFile apk;
  final String sha256;
  final int size;

  String get path => 'apps/$packageName/${apk.splitName}.apk';
}

class ArchiveAppInput {
  const ArchiveAppInput({
    required this.app,
    required this.requestedArtifacts,
    this.assets = const [],
    this.failure,
  });

  final InstalledApp app;
  final List<ArtifactType> requestedArtifacts;
  final List<ArchiveApkAsset> assets;
  final String? failure;
}

class ArchiveAssetMetadata {
  const ArchiveAssetMetadata({
    required this.path,
    required this.splitName,
    required this.sha256,
    required this.size,
  });

  final String path;
  final String splitName;
  final String sha256;
  final int size;

  factory ArchiveAssetMetadata.fromJson(Map<String, dynamic> json) {
    return ArchiveAssetMetadata(
      path: _requiredString(json, 'path'),
      splitName: _requiredString(json, 'splitName'),
      sha256: _requiredString(json, 'sha256'),
      size: _requiredInt(json, 'size'),
    );
  }
}

class ArchiveManifestApp {
  const ArchiveManifestApp({
    required this.packageName,
    required this.label,
    required this.requestedArtifacts,
    required this.capturedArtifacts,
    required this.assets,
    this.versionName,
    this.versionCode,
    this.targetSdk,
    this.signingCertificateSha256,
    this.failure,
  });

  final String packageName;
  final String label;
  final String? versionName;
  final int? versionCode;
  final int? targetSdk;
  final List<String>? signingCertificateSha256;
  final List<String> requestedArtifacts;
  final List<String> capturedArtifacts;
  final List<ArchiveAssetMetadata> assets;
  final String? failure;

  factory ArchiveManifestApp.fromJson(Map<String, dynamic> json) {
    final packageName = _requiredString(json, 'packageName');
    if (!RegExp(r'^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+$').hasMatch(packageName)) {
      throw const FormatException('Archive contains an invalid package name.');
    }
    final assetsJson = json['assets'];
    if (assetsJson is! List) {
      throw const FormatException('Archive app entry has no asset list.');
    }
    final signingValues = json['signingCertificateSha256'];
    return ArchiveManifestApp(
      packageName: packageName,
      label: _requiredString(json, 'label'),
      versionName: json['versionName'] as String?,
      versionCode: json['versionCode'] as int?,
      targetSdk: json['targetSdk'] as int?,
      signingCertificateSha256: signingValues is List
          ? signingValues.whereType<String>().toList(growable: false)
          : null,
      requestedArtifacts: _stringList(json, 'requestedArtifacts'),
      capturedArtifacts: _stringList(json, 'capturedArtifacts'),
      assets: assetsJson
          .map(
            (value) => ArchiveAssetMetadata.fromJson(
              Map<String, dynamic>.from(value as Map),
            ),
          )
          .toList(growable: false),
      failure: json['failure'] as String?,
    );
  }
}

class PocketArchiveManifest {
  const PocketArchiveManifest({
    required this.createdAt,
    required this.sourceDevice,
    required this.apps,
    required this.complete,
    required this.result,
  });

  final DateTime createdAt;
  final Map<String, dynamic> sourceDevice;
  final List<ArchiveManifestApp> apps;
  final bool complete;
  final String result;

  factory PocketArchiveManifest.fromJson(Map<String, dynamic> json) {
    if (json['format'] != 'pocket-archive' ||
        json['formatVersion'] != _containerVersion) {
      throw const FormatException(
        'Unsupported Pocket Archive manifest version.',
      );
    }
    final appsJson = json['apps'];
    final sourceDevice = json['sourceDevice'];
    if (appsJson is! List || sourceDevice is! Map) {
      throw const FormatException('Archive manifest is incomplete.');
    }
    final apps = appsJson
        .map(
          (value) => ArchiveManifestApp.fromJson(
            Map<String, dynamic>.from(value as Map),
          ),
        )
        .toList(growable: false);
    final packages = apps.map((app) => app.packageName).toSet();
    if (packages.length != apps.length) {
      throw const FormatException('Archive contains duplicate app entries.');
    }
    return PocketArchiveManifest(
      createdAt: DateTime.parse(_requiredString(json, 'createdAt')),
      sourceDevice: Map<String, dynamic>.from(sourceDevice),
      apps: apps,
      complete: json['complete'] == true,
      result: _requiredString(json, 'result'),
    );
  }
}

class LoadedArchive {
  LoadedArchive._({
    required this.file,
    required this.manifest,
    required this._workingDirectory,
    required this._payloadFile,
  });

  final File file;
  final PocketArchiveManifest manifest;
  final Directory _workingDirectory;
  final File _payloadFile;
  bool _closed = false;

  Future<Map<String, List<File>>> extractApps(
    Set<String> selectedPackages, {
    void Function(String message)? onProgress,
  }) async {
    if (_closed) throw StateError('This opened archive has been closed.');
    final expected = <String, ArchiveAssetMetadata>{};
    for (final app in manifest.apps) {
      for (final asset in app.assets) {
        expected[asset.path] = asset;
      }
    }

    final extracted = <String, List<File>>{};
    final raf = await _payloadFile.open(mode: FileMode.read);
    try {
      await _readPayloadPreamble(raf);
      final entryCount = await _readUint32(raf);
      if (entryCount > _maximumArchiveEntries ||
          entryCount != expected.length) {
        throw const FormatException(
          'Archive asset list does not match its manifest.',
        );
      }
      final seen = <String>{};
      var completed = 0;
      for (var index = 0; index < entryCount; index++) {
        final nameLength = await _readUint16(raf);
        if (nameLength == 0 || nameLength > 2048) {
          throw const FormatException('Archive contains an invalid file name.');
        }
        final name = utf8.decode(await _readExact(raf, nameLength));
        final size = await _readUint64(raf);
        final metadata = expected[name];
        if (metadata == null ||
            !seen.add(name) ||
            metadata.size != size ||
            !_isSafeAssetPath(name)) {
          throw const FormatException(
            'Archive file does not match its manifest.',
          );
        }
        final packageName = name.split('/')[1];
        final shouldExtract = selectedPackages.contains(packageName);
        final outputPath = shouldExtract
            ? '${_workingDirectory.path}${Platform.pathSeparator}restore${Platform.pathSeparator}$packageName${Platform.pathSeparator}${name.split('/').last}'
            : null;
        File? outputFile;
        IOSink? output;
        if (outputPath != null) {
          final parent = Directory(File(outputPath).parent.path);
          await parent.create(recursive: true);
          outputFile = File(outputPath);
          output = outputFile.openWrite();
        }

        final digestSink = _DigestAccumulator();
        final digestInput = sha256.startChunkedConversion(digestSink);
        var remaining = size;
        try {
          while (remaining > 0) {
            final length = min(remaining, _copyBufferSize);
            final chunk = await _readExact(raf, length);
            digestInput.add(chunk);
            output?.add(chunk);
            remaining -= chunk.length;
          }
        } finally {
          digestInput.close();
          await output?.close();
        }
        if (digestSink.value.toString() != metadata.sha256) {
          if (outputFile != null && await outputFile.exists()) {
            await outputFile.delete();
          }
          throw FormatException('Checksum mismatch for ${metadata.path}.');
        }
        if (outputFile != null) {
          extracted.putIfAbsent(packageName, () => []).add(outputFile);
        }
        completed++;
        onProgress?.call('Verified $completed of $entryCount APK files');
      }
      if (await raf.position() != await raf.length()) {
        throw const FormatException(
          'Archive contains unexpected trailing data.',
        );
      }
      return extracted;
    } catch (_) {
      for (final files in extracted.values) {
        for (final file in files) {
          if (await file.exists()) await file.delete();
        }
      }
      rethrow;
    } finally {
      await raf.close();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (await _workingDirectory.exists()) {
      await _workingDirectory.delete(recursive: true);
    }
  }
}

class ArchiveCreateResult {
  const ArchiveCreateResult({required this.file, required this.manifest});

  final File file;
  final PocketArchiveManifest manifest;
}

class PocketArchiveService {
  PocketArchiveService({
    Future<Directory> Function()? temporaryDirectoryProvider,
  }) : _temporaryDirectoryProvider =
           temporaryDirectoryProvider ??
           (Platform.isAndroid
               ? getTemporaryDirectory
               : getApplicationSupportDirectory);

  final AesGcm _cipher = AesGcm.with256bits();
  final Future<Directory> Function() _temporaryDirectoryProvider;

  Future<ArchiveCreateResult> createArchive({
    required File destination,
    required DeviceInfo device,
    required List<ArchiveAppInput> apps,
    required String password,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (password.length < 12) {
      throw const FormatException(
        'Use a password with at least 12 characters.',
      );
    }
    if (apps.isEmpty || apps.every((app) => app.assets.isEmpty)) {
      throw const FormatException(
        'No APK files were captured; no archive was created.',
      );
    }
    if (await destination.exists()) {
      throw const FileSystemException(
        'The selected archive file already exists.',
      );
    }
    await destination.parent.create(recursive: true);
    final workingDirectory = await _createWorkingDirectory('pocket-backup');
    final payload = File(
      '${workingDirectory.path}${Platform.pathSeparator}payload.tmp',
    );
    final temporaryArchive = File('${destination.path}.part');
    try {
      final manifestJson = _manifestJson(device, apps);
      final manifest = PocketArchiveManifest.fromJson(manifestJson);
      await _writePayload(payload, manifestJson, apps);
      onProgress?.call(
        const JobProgress(
          status: JobStatus.encrypting,
          message: 'Encrypting archive with AES-256-GCM…',
        ),
      );
      await _encryptPayload(
        payload: payload,
        destination: temporaryArchive,
        password: password,
      );
      await temporaryArchive.rename(destination.path);
      onProgress?.call(
        const JobProgress(
          status: JobStatus.completed,
          message: 'Encrypted, partial APK backup created.',
        ),
      );
      return ArchiveCreateResult(file: destination, manifest: manifest);
    } catch (_) {
      if (await temporaryArchive.exists()) await temporaryArchive.delete();
      rethrow;
    } finally {
      if (await workingDirectory.exists()) {
        await workingDirectory.delete(recursive: true);
      }
    }
  }

  Future<LoadedArchive> openArchive({
    required File file,
    required String password,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (!await file.exists()) {
      throw const FileSystemException(
        'The selected archive file does not exist.',
      );
    }
    final workingDirectory = await _createWorkingDirectory('pocket-restore');
    final payload = File(
      '${workingDirectory.path}${Platform.pathSeparator}payload.tmp',
    );
    try {
      onProgress?.call(
        const JobProgress(
          status: JobStatus.verifying,
          message: 'Decrypting and authenticating archive…',
        ),
      );
      await _decryptPayload(
        file: file,
        destination: payload,
        password: password,
      );
      final manifest = await _readManifest(payload);
      onProgress?.call(
        const JobProgress(
          status: JobStatus.completed,
          message: 'Archive authenticated.',
        ),
      );
      return LoadedArchive._(
        file: file,
        manifest: manifest,
        workingDirectory: workingDirectory,
        payloadFile: payload,
      );
    } catch (_) {
      if (await workingDirectory.exists()) {
        await workingDirectory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<void> _writePayload(
    File destination,
    Map<String, dynamic> manifest,
    List<ArchiveAppInput> apps,
  ) async {
    final manifestBytes = utf8.encode(jsonEncode(manifest));
    if (manifestBytes.length > _maximumManifestBytes) {
      throw const FormatException('The manifest is too large to archive.');
    }
    final assets = apps.expand((app) => app.assets).toList(growable: false);
    if (assets.length > _maximumArchiveEntries) {
      throw const FormatException('The archive contains too many APK files.');
    }
    final output = destination.openWrite();
    try {
      output.add(_payloadMagic);
      output.add(_encodeUint32(manifestBytes.length));
      output.add(manifestBytes);
      output.add(_encodeUint32(assets.length));
      for (final asset in assets) {
        final pathBytes = utf8.encode(asset.path);
        if (pathBytes.length > 2048 || !_isSafeAssetPath(asset.path)) {
          throw const FormatException(
            'An APK filename is not safe to archive.',
          );
        }
        final actualSize = await asset.apk.file.length();
        if (actualSize != asset.size) {
          throw FormatException('APK changed while archiving: ${asset.path}');
        }
        output.add(_encodeUint16(pathBytes.length));
        output.add(pathBytes);
        output.add(_encodeUint64(actualSize));
        await output.addStream(asset.apk.file.openRead());
      }
      await output.flush();
    } finally {
      await output.close();
    }
  }

  Future<void> _encryptPayload({
    required File payload,
    required File destination,
    required String password,
  }) async {
    final salt = _randomBytes(_saltLength);
    final nonce = _randomBytes(_nonceLength);
    final header = <int>[
      ..._containerMagic,
      ..._encodeUint32(_containerVersion),
      ...salt,
      ..._encodeUint32(_kdfIterations),
      ...nonce,
    ];
    final key = await _deriveKey(password, salt, _kdfIterations);
    Mac? mac;
    final output = destination.openWrite();
    try {
      output.add(header);
      await output.addStream(
        _cipher.encryptStream(
          payload.openRead(),
          secretKey: key,
          nonce: nonce,
          aad: header,
          onMac: (value) => mac = value,
        ),
      );
      final tag = mac;
      if (tag == null || tag.bytes.length != _macLength) {
        throw const FileSystemException(
          'Could not finalize archive encryption.',
        );
      }
      output.add(tag.bytes);
      await output.flush();
    } finally {
      await output.close();
    }
  }

  Future<void> _decryptPayload({
    required File file,
    required File destination,
    required String password,
  }) async {
    final input = await file.open(mode: FileMode.read);
    try {
      final length = await input.length();
      if (length <= _headerLength + _macLength) {
        throw const FormatException('This is not a valid Pocket Archive file.');
      }
      final header = await _readExact(input, _headerLength);
      if (!_startsWithBytes(header, _containerMagic)) {
        throw const FormatException('This is not a Pocket Archive file.');
      }
      final version = _decodeUint32(header, 8);
      if (version != _containerVersion) {
        throw FormatException('Unsupported Pocket Archive version: $version.');
      }
      final salt = header.sublist(12, 12 + _saltLength);
      final iterations = _decodeUint32(header, 28);
      if (iterations < _minimumKdfIterations ||
          iterations > _maximumKdfIterations) {
        throw const FormatException(
          'Archive uses unsafe key-derivation settings.',
        );
      }
      final nonce = header.sublist(32, 32 + _nonceLength);
      final macStart = length - _macLength;
      await input.setPosition(macStart);
      final mac = Mac(await _readExact(input, _macLength));
      final cipherEnd = macStart;
      final key = await _deriveKey(password, salt, iterations);
      final output = destination.openWrite();
      try {
        await output.addStream(
          _cipher.decryptStream(
            file.openRead(_headerLength, cipherEnd),
            secretKey: key,
            nonce: nonce,
            aad: header,
            mac: Future.value(mac),
          ),
        );
        await output.flush();
      } on Object catch (error, stackTrace) {
        try {
          await output.close();
        } on Object {
          // A failed stream may already have closed the sink.
        }
        Error.throwWithStackTrace(error, stackTrace);
      }
      await output.close();
    } finally {
      await input.close();
    }
  }

  Future<PocketArchiveManifest> _readManifest(File payload) async {
    final input = await payload.open(mode: FileMode.read);
    try {
      await _readExact(input, _payloadMagic.length);
      final manifestLength = await _readUint32(input);
      if (manifestLength == 0 || manifestLength > _maximumManifestBytes) {
        throw const FormatException('Archive manifest has an invalid size.');
      }
      final manifestBytes = await _readExact(input, manifestLength);
      final decoded = jsonDecode(utf8.decode(manifestBytes));
      if (decoded is! Map) {
        throw const FormatException('Archive manifest is not a JSON object.');
      }
      final manifest = PocketArchiveManifest.fromJson(
        Map<String, dynamic>.from(decoded),
      );
      final expected = <String, ArchiveAssetMetadata>{};
      for (final app in manifest.apps) {
        for (final asset in app.assets) {
          if (!_isSafeAssetPath(asset.path) ||
              asset.path.split('/')[1] != app.packageName ||
              asset.size < 1 ||
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(asset.sha256) ||
              expected.containsKey(asset.path)) {
            throw const FormatException(
              'Archive manifest contains an invalid APK entry.',
            );
          }
          expected[asset.path] = asset;
        }
      }
      final entryCount = await _readUint32(input);
      if (entryCount != expected.length ||
          entryCount > _maximumArchiveEntries) {
        throw const FormatException(
          'Archive entries do not match the manifest.',
        );
      }
      final seen = <String>{};
      for (var index = 0; index < entryCount; index++) {
        final nameLength = await _readUint16(input);
        if (nameLength == 0 || nameLength > 2048) {
          throw const FormatException('Archive contains an invalid file name.');
        }
        final name = utf8.decode(await _readExact(input, nameLength));
        final size = await _readUint64(input);
        final metadata = expected[name];
        if (metadata == null || !seen.add(name) || metadata.size != size) {
          throw const FormatException(
            'Archive entry does not match its manifest.',
          );
        }
        final nextPosition = await input.position() + size;
        if (nextPosition > await input.length()) {
          throw const FormatException('Archive entry is truncated.');
        }
        await input.setPosition(nextPosition);
      }
      if (await input.position() != await input.length()) {
        throw const FormatException(
          'Archive contains unexpected trailing data.',
        );
      }
      return manifest;
    } on FormatException {
      rethrow;
    } catch (error) {
      throw FormatException('Could not read archive manifest: $error');
    } finally {
      await input.close();
    }
  }

  Map<String, dynamic> _manifestJson(
    DeviceInfo device,
    List<ArchiveAppInput> apps,
  ) {
    final appValues = apps
        .map((entry) {
          final app = entry.app;
          return <String, dynamic>{
            'packageName': app.packageName,
            'label': app.label,
            'versionName': app.versionName,
            'versionCode': app.versionCode,
            'targetSdk': app.targetSdk,
            'signingCertificateSha256': app.signingCertificateSha256,
            'signingCertificateStatus':
                app.signingCertificateSha256?.isNotEmpty == true
                ? 'recorded'
                : 'unavailable',
            'requestedArtifacts': entry.requestedArtifacts
                .map((artifact) => artifact.archiveName)
                .toList(),
            'capturedArtifacts': entry.assets.isEmpty
                ? <String>[]
                : <String>['apk'],
            'assets': entry.assets
                .map(
                  (asset) => <String, dynamic>{
                    'path': asset.path,
                    'splitName': asset.apk.splitName,
                    'sha256': asset.sha256,
                    'size': asset.size,
                  },
                )
                .toList(),
            if (entry.failure != null) 'failure': entry.failure,
          };
        })
        .toList(growable: false);
    return <String, dynamic>{
      'format': 'pocket-archive',
      'formatVersion': _containerVersion,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'result': 'partial',
      'complete': false,
      'sourceDevice': <String, dynamic>{
        'model': device.model ?? device.displayName,
        'androidRelease': device.androidRelease,
        'androidSdk': device.androidSdk,
        'buildType': device.buildType,
        'accessMode': device.accessMode.name,
      },
      'omittedArtifactTypes': <String>[
        ArtifactType.sharedExternalFiles.archiveName,
        ArtifactType.androidManagedBackup.archiveName,
        ArtifactType.privateAppData.archiveName,
      ],
      'omissionReasons': <String, String>{
        ArtifactType.sharedExternalFiles.archiveName: device.capabilities
            .reasonUnavailable(ArtifactType.sharedExternalFiles),
        ArtifactType.androidManagedBackup.archiveName: device.capabilities
            .reasonUnavailable(ArtifactType.androidManagedBackup),
        ArtifactType.privateAppData.archiveName: device.capabilities
            .reasonUnavailable(ArtifactType.privateAppData),
      },
      'apps': appValues,
    };
  }

  Future<SecretKey> _deriveKey(
    String password,
    List<int> salt,
    int iterations,
  ) {
    return Pbkdf2.hmacSha256(
      iterations: iterations,
      bits: 256,
    ).deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);
  }

  Future<Directory> _createWorkingDirectory(String prefix) async {
    return createPrivateWorkingDirectory(
      prefix,
      baseDirectoryProvider: _temporaryDirectoryProvider,
    );
  }
}

Future<Directory> createPrivateWorkingDirectory(
  String prefix, {
  required Future<Directory> Function() baseDirectoryProvider,
}) async {
  final base = await baseDirectoryProvider();
  await base.create(recursive: true);
  if (!Platform.isWindows && !Platform.isAndroid) {
    final basePermissions = await Process.run('/bin/chmod', [
      '700',
      base.path,
    ], runInShell: false);
    if (basePermissions.exitCode != 0) {
      throw FileSystemException(
        'Could not secure the private backup workspace.',
        base.path,
      );
    }
  }
  final random = Random.secure();
  final directory = Directory(
    '${base.path}${Platform.pathSeparator}$prefix-${DateTime.now().microsecondsSinceEpoch}-${random.nextInt(1 << 32)}',
  );
  await directory.create(recursive: true);
  if (!Platform.isWindows && !Platform.isAndroid) {
    final result = await Process.run('/bin/chmod', [
      '700',
      directory.path,
    ], runInShell: false);
    if (result.exitCode != 0) {
      await directory.delete(recursive: true);
      throw FileSystemException(
        'Could not secure the temporary backup workspace.',
        directory.path,
      );
    }
  }
  return directory;
}

Future<String> sha256File(File file) async {
  final digestSink = _DigestAccumulator();
  final digestInput = sha256.startChunkedConversion(digestSink);
  await for (final chunk in file.openRead()) {
    digestInput.add(chunk);
  }
  digestInput.close();
  return digestSink.digest.toString();
}

class _DigestAccumulator implements Sink<Digest> {
  Digest? digest;

  Digest get value =>
      digest ?? (throw StateError('The digest is not available before close.'));

  @override
  void add(Digest value) {
    if (digest != null) {
      throw StateError('The digest can only be assigned once.');
    }
    digest = value;
  }

  @override
  void close() {}
}

bool _isSafeAssetPath(String path) {
  final parts = path.split('/');
  return parts.length == 3 &&
      parts[0] == 'apps' &&
      RegExp(r'^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+$').hasMatch(parts[1]) &&
      RegExp(r'^[A-Za-z0-9_.-]+\.apk$').hasMatch(parts[2]) &&
      !parts.any((part) => part == '.' || part == '..');
}

String _requiredString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String || value.isEmpty) {
    throw FormatException('Archive manifest has no valid "$key" field.');
  }
  return value;
}

int _requiredInt(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! int || value < 0) {
    throw FormatException('Archive manifest has no valid "$key" field.');
  }
  return value;
}

List<String> _stringList(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! List || value.any((item) => item is! String)) {
    throw FormatException('Archive manifest has no valid "$key" list.');
  }
  return value.cast<String>().toList(growable: false);
}

List<int> _encodeUint16(int value) {
  final data = ByteData(2)..setUint16(0, value, Endian.big);
  return data.buffer.asUint8List();
}

List<int> _encodeUint32(int value) {
  final data = ByteData(4)..setUint32(0, value, Endian.big);
  return data.buffer.asUint8List();
}

List<int> _encodeUint64(int value) {
  final data = ByteData(8)..setUint64(0, value, Endian.big);
  return data.buffer.asUint8List();
}

Future<int> _readUint16(RandomAccessFile file) async =>
    ByteData.sublistView(Uint8List.fromList(await _readExact(file, 2)))
        .getUint16(0, Endian.big);

Future<int> _readUint32(RandomAccessFile file) async =>
    ByteData.sublistView(Uint8List.fromList(await _readExact(file, 4)))
        .getUint32(0, Endian.big);

Future<int> _readUint64(RandomAccessFile file) async =>
    ByteData.sublistView(Uint8List.fromList(await _readExact(file, 8)))
        .getUint64(0, Endian.big);

Future<List<int>> _readExact(RandomAccessFile file, int length) async {
  final bytes = await file.read(length);
  if (bytes.length != length) {
    throw const FormatException('Archive is truncated.');
  }
  return bytes;
}

Future<void> _readPayloadPreamble(RandomAccessFile file) async {
  final magic = await _readExact(file, _payloadMagic.length);
  if (!_startsWithBytes(magic, _payloadMagic)) {
    throw const FormatException('Decrypted archive payload is invalid.');
  }
  final manifestLength = await _readUint32(file);
  if (manifestLength == 0 || manifestLength > _maximumManifestBytes) {
    throw const FormatException('Archive manifest has an invalid size.');
  }
  await _readExact(file, manifestLength);
}

bool _startsWithBytes(List<int> value, List<int> prefix) {
  if (value.length < prefix.length) return false;
  for (var index = 0; index < prefix.length; index++) {
    if (value[index] != prefix[index]) return false;
  }
  return true;
}

List<int> _randomBytes(int length) {
  final random = Random.secure();
  return List<int>.generate(
    length,
    (_) => random.nextInt(256),
    growable: false,
  );
}

int _decodeUint32(List<int> bytes, int offset) =>
    ByteData.sublistView(Uint8List.fromList(bytes))
        .getUint32(offset, Endian.big);
