import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show Aes;
import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';

import '../domain/models.dart';
import '../platform/device_adapter.dart';

const _containerMagic = <int>[0x50, 0x4f, 0x43, 0x4b, 0x45, 0x54, 0x41, 0x31];
const _payloadMagic = <int>[0x50, 0x4f, 0x43, 0x4b, 0x50, 0x41, 0x59, 0x31];
const _containerVersion = 1;
const _zipManifestPath = 'manifest.json';
const _zipLocalFileSignature = 0x04034b50;
const _zipCentralDirectorySignature = 0x02014b50;
const _zipEndOfCentralDirectorySignature = 0x06054b50;
const _zip64EndOfCentralDirectorySignature = 0x06064b50;
const _zip64EndOfCentralDirectoryLocatorSignature = 0x07064b50;
const _zip64ExtraFieldId = 0x0001;
const _zipAesExtraFieldId = 0x9901;
const _zipUtf8Flag = 0x0800;
const _zipMaximumValue = 0xffffffff;
const _zipAesSaltLength = 16;
const _zipAesVerifierLength = 2;
const _zipAesAuthenticationLength = 10;
const _zipAesCryptoOverhead =
    _zipAesSaltLength + _zipAesVerifierLength + _zipAesAuthenticationLength;
const _zipAesPbkdf2Iterations = 1000;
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

enum ArchiveFormat { pocket, zip }

extension ArchiveFormatExtension on ArchiveFormat {
  String get extension => switch (this) {
    ArchiveFormat.pocket => 'pocket',
    ArchiveFormat.zip => 'zip',
  };

  String get label => switch (this) {
    ArchiveFormat.pocket => 'Pocket',
    ArchiveFormat.zip => 'ZIP',
  };
}

final _crc32Table = List<int>.generate(256, (index) {
  var value = index;
  for (var bit = 0; bit < 8; bit++) {
    value = value.isOdd ? (value >> 1) ^ 0xedb88320 : value >> 1;
  }
  return value;
}, growable: false);

class _ZipDirectoryEntry {
  const _ZipDirectoryEntry({
    required this.name,
    required this.compressionMethod,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
    required this.dataOffset,
    required this.encrypted,
    this.aesVendorVersion,
  });

  final String name;
  final int compressionMethod;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;
  final int dataOffset;
  final bool encrypted;
  final int? aesVendorVersion;

  Future<Stream<List<int>>> openData(
    File archive, {
    required String? password,
  }) async {
    var source = encrypted
        ? await _openWinZipAesData(archive, this, password: password)
        : archive.openRead(dataOffset, dataOffset + compressedSize);
    return switch (compressionMethod) {
      0 => source,
      8 => ZLibDecoder(raw: true).bind(source),
      _ => throw FormatException(
        'ZIP entry "$name" uses an unsupported compression method.',
      ),
    };
  }
}

class _OpenedZipArchive {
  const _OpenedZipArchive({
    required this.manifest,
    required this.entries,
    required this.encrypted,
  });

  final PocketArchiveManifest? manifest;
  final Map<String, _ZipDirectoryEntry> entries;
  final bool encrypted;
}

class _ZipOutputEntry {
  const _ZipOutputEntry({
    required this.name,
    required this.crc32,
    required this.compressedSize,
    required this.uncompressedSize,
    required this.localHeaderOffset,
  });

  final String name;
  final int crc32;
  final int compressedSize;
  final int uncompressedSize;
  final int localHeaderOffset;
}

class _Zip64ExtraValues {
  const _Zip64ExtraValues({
    this.uncompressedSize,
    this.compressedSize,
    this.localHeaderOffset,
    this.diskNumber,
  });

  final int? uncompressedSize;
  final int? compressedSize;
  final int? localHeaderOffset;
  final int? diskNumber;
}

class _ZipAesExtraValues {
  const _ZipAesExtraValues({
    required this.vendorVersion,
    required this.compressionMethod,
  });

  final int vendorVersion;
  final int compressionMethod;

  bool sameAs(_ZipAesExtraValues other) =>
      vendorVersion == other.vendorVersion &&
      compressionMethod == other.compressionMethod;
}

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

class ArchiveAndroidBackupAsset {
  const ArchiveAndroidBackupAsset({
    required this.packageName,
    required this.file,
    required this.sha256,
    required this.size,
  });

  final String packageName;
  final File file;
  final String sha256;
  final int size;

  String get path => 'apps/$packageName/android-managed-backup.ab';
}

class ArchiveRootDataAsset {
  const ArchiveRootDataAsset({
    required this.packageName,
    required this.artifactType,
    required this.partName,
    required this.file,
    required this.sha256,
    required this.size,
  });

  final String packageName;
  final ArtifactType artifactType;
  final String partName;
  final File file;
  final String sha256;
  final int size;

  String get path => 'apps/$packageName/$partName.tar';
}

class ArchiveAssetSource {
  const ArchiveAssetSource({
    required this.path,
    required this.splitName,
    required this.artifactType,
    required this.file,
    required this.sha256,
    required this.size,
  });

  final String path;
  final String splitName;
  final ArtifactType artifactType;
  final File file;
  final String sha256;
  final int size;
}

class ArchiveAppInput {
  const ArchiveAppInput({
    required this.app,
    required this.requestedArtifacts,
    this.assets = const [],
    this.androidBackupAsset,
    this.rootDataAssets = const [],
    this.failure,
  });

  final InstalledApp app;
  final List<ArtifactType> requestedArtifacts;
  final List<ArchiveApkAsset> assets;
  final ArchiveAndroidBackupAsset? androidBackupAsset;
  final List<ArchiveRootDataAsset> rootDataAssets;
  final String? failure;

  List<ArchiveAssetSource> get payloadAssets => [
    ...assets.map(
      (asset) => ArchiveAssetSource(
        path: asset.path,
        splitName: asset.apk.splitName,
        artifactType: ArtifactType.apk,
        file: asset.apk.file,
        sha256: asset.sha256,
        size: asset.size,
      ),
    ),
    if (androidBackupAsset case final asset?)
      ArchiveAssetSource(
        path: asset.path,
        splitName: 'android-managed-backup',
        artifactType: ArtifactType.androidManagedBackup,
        file: asset.file,
        sha256: asset.sha256,
        size: asset.size,
      ),
    ...rootDataAssets.map(
      (asset) => ArchiveAssetSource(
        path: asset.path,
        splitName: asset.partName,
        artifactType: asset.artifactType,
        file: asset.file,
        sha256: asset.sha256,
        size: asset.size,
      ),
    ),
  ];
}

class ArchiveAssetMetadata {
  const ArchiveAssetMetadata({
    required this.path,
    required this.splitName,
    this.artifactType = ArtifactType.apk,
    required this.sha256,
    required this.size,
  });

  final String path;
  final String splitName;
  final ArtifactType artifactType;
  final String sha256;
  final int size;

  factory ArchiveAssetMetadata.fromJson(Map<String, dynamic> json) {
    return ArchiveAssetMetadata(
      path: _requiredString(json, 'path'),
      splitName: _requiredString(json, 'splitName'),
      artifactType: _artifactTypeFromJson(json['artifactType']),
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
    this.sourceJson,
  });

  final DateTime createdAt;
  final Map<String, dynamic> sourceDevice;
  final List<ArchiveManifestApp> apps;
  final bool complete;
  final String result;
  final Map<String, dynamic>? sourceJson;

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
      sourceJson: Map<String, dynamic>.unmodifiable(json),
    );
  }
}

class LoadedArchive {
  LoadedArchive._({
    required this.file,
    required this.manifest,
    required this._workingDirectory,
    required this._payloadFile,
    required this._zipEntries,
    required this.encrypted,
    required this.format,
    required this._zipPassword,
  });

  final File file;
  final PocketArchiveManifest manifest;
  final Directory _workingDirectory;
  final File? _payloadFile;
  final Map<String, _ZipDirectoryEntry>? _zipEntries;
  final bool encrypted;
  final ArchiveFormat format;
  final String? _zipPassword;
  bool _closed = false;

  Future<Map<String, List<File>>> extractApps(
    Set<String> selectedPackages, {
    ArtifactType? artifactType = ArtifactType.apk,
    Map<String, Set<ArtifactType>>? selectedArtifacts,
    void Function(String message)? onProgress,
  }) async {
    if (_closed) throw StateError('This opened archive has been closed.');
    final expected = <String, ArchiveAssetMetadata>{};
    for (final app in manifest.apps) {
      for (final asset in app.assets) {
        expected[asset.path] = asset;
      }
    }

    final zipEntries = _zipEntries;
    if (zipEntries != null) {
      return _extractZipApps(
        expected,
        zipEntries,
        password: _zipPassword,
        selectedPackages: selectedPackages,
        artifactType: artifactType,
        selectedArtifacts: selectedArtifacts,
        onProgress: onProgress,
      );
    }

    final extracted = <String, List<File>>{};
    final payloadFile = _payloadFile;
    if (payloadFile == null) {
      throw StateError('The opened archive has no readable payload.');
    }
    final raf = await payloadFile.open(mode: FileMode.read);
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
            !_isSafeAssetPath(name, metadata.artifactType)) {
          throw const FormatException(
            'Archive file does not match its manifest.',
          );
        }
        final packageName = name.split('/')[1];
        final shouldExtract =
            selectedPackages.contains(packageName) &&
            (artifactType == null || metadata.artifactType == artifactType) &&
            (selectedArtifacts == null ||
                selectedArtifacts[packageName]?.contains(
                      metadata.artifactType,
                    ) ==
                    true);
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
        final digestInput = crypto.sha256.startChunkedConversion(digestSink);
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
        onProgress?.call('Verified $completed of $entryCount archive files');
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

  Future<Map<String, List<File>>> _extractZipApps(
    Map<String, ArchiveAssetMetadata> expected,
    Map<String, _ZipDirectoryEntry> zipEntries, {
    required String? password,
    required Set<String> selectedPackages,
    required ArtifactType? artifactType,
    required Map<String, Set<ArtifactType>>? selectedArtifacts,
    void Function(String message)? onProgress,
  }) async {
    final extracted = <String, List<File>>{};
    final createdOutputFiles = <File>[];
    var completed = 0;
    try {
      for (final metadata in expected.values) {
        final entry = zipEntries[metadata.path];
        if (entry == null) {
          throw const FormatException(
            'Archive asset list does not match its manifest.',
          );
        }
        final parts = metadata.path.split('/');
        final packageName = parts[1];
        final shouldExtract =
            selectedPackages.contains(packageName) &&
            (artifactType == null || metadata.artifactType == artifactType) &&
            (selectedArtifacts == null ||
                selectedArtifacts[packageName]?.contains(
                      metadata.artifactType,
                    ) ==
                    true);
        final outputPath = shouldExtract
            ? '${_workingDirectory.path}${Platform.pathSeparator}restore${Platform.pathSeparator}$packageName${Platform.pathSeparator}${parts.last}'
            : null;
        File? outputFile;
        IOSink? output;
        if (outputPath != null) {
          final parent = Directory(File(outputPath).parent.path);
          await parent.create(recursive: true);
          outputFile = File(outputPath);
          createdOutputFiles.add(outputFile);
          output = outputFile.openWrite();
        }

        final digestSink = _DigestAccumulator();
        final digestInput = crypto.sha256.startChunkedConversion(digestSink);
        var crc = 0xffffffff;
        var size = 0;
        try {
          await for (final chunk in await entry.openData(
            file,
            password: password,
          )) {
            size += chunk.length;
            if (size > metadata.size) {
              throw FormatException(
                'Archive entry is too large: ${metadata.path}.',
              );
            }
            digestInput.add(chunk);
            crc = _updateCrc32(crc, chunk);
            output?.add(chunk);
          }
        } finally {
          digestInput.close();
          await output?.close();
        }
        if (size != metadata.size ||
            ((!entry.encrypted || entry.aesVendorVersion == 1) &&
                (crc ^ 0xffffffff) != entry.crc32) ||
            digestSink.value.toString() != metadata.sha256) {
          if (outputFile != null && await outputFile.exists()) {
            await outputFile.delete();
          }
          throw FormatException('Checksum mismatch for ${metadata.path}.');
        }
        if (outputFile != null) {
          extracted.putIfAbsent(packageName, () => []).add(outputFile);
        }
        completed++;
        onProgress?.call(
          'Verified $completed of ${expected.length} archive files',
        );
      }
      return extracted;
    } catch (_) {
      for (final file in createdOutputFiles) {
        if (await file.exists()) await file.delete();
      }
      rethrow;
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
  const ArchiveCreateResult({
    required this.file,
    required this.manifest,
    required this.encrypted,
    required this.format,
  });

  final File file;
  final PocketArchiveManifest manifest;
  final bool encrypted;
  final ArchiveFormat format;
}

class PocketArchiveService {
  PocketArchiveService({this.temporaryDirectoryProvider}) : _forceZip64 = false;

  @visibleForTesting
  PocketArchiveService.forceZip64ForTesting({
    required this.temporaryDirectoryProvider,
  }) : _forceZip64 = true;

  final AesGcm _cipher = AesGcm.with256bits();
  final Future<Directory> Function()? temporaryDirectoryProvider;
  final bool _forceZip64;

  Future<Directory> Function() get _temporaryDirectoryProvider =>
      temporaryDirectoryProvider ??
      (Platform.isAndroid
          ? getTemporaryDirectory
          : getApplicationSupportDirectory);

  Future<bool> requiresPassword(File file) async {
    if (!await file.exists()) {
      throw const FileSystemException(
        'The selected archive file does not exist.',
      );
    }
    final input = await file.open(mode: FileMode.read);
    try {
      final prefix = await input.read(8);
      if (_startsWithBytes(prefix, _containerMagic)) return true;
      if (_isZipSignature(prefix)) {
        return (await _readZipArchive(file, password: null)).encrypted;
      }
      if (_startsWithBytes(prefix, _payloadMagic)) return false;
      throw const FormatException(
        'This is not a supported Pocket Archive file.',
      );
    } finally {
      await input.close();
    }
  }

  Future<void> _writeZipArchive({
    required File destination,
    required Map<String, dynamic> manifestJson,
    required List<ArchiveAppInput> apps,
    required String? password,
  }) async {
    final assets = apps.expand((app) => app.payloadAssets).toList();
    if (assets.isEmpty || assets.length > _maximumArchiveEntries) {
      throw const FormatException(
        'The archive contains an invalid number of files.',
      );
    }
    final manifestBytes = utf8.encode(jsonEncode(manifestJson));
    if (manifestBytes.isEmpty || manifestBytes.length > _maximumManifestBytes) {
      throw const FormatException('The manifest has an invalid size.');
    }

    final output = destination.openWrite();
    var position = 0;
    final records = <_ZipOutputEntry>[];
    final names = <String>{_zipManifestPath};
    const dosTime = 0;
    const dosDate = 33; // 1980-01-01, the earliest ZIP timestamp.

    void write(List<int> bytes) {
      output.add(bytes);
      position += bytes.length;
    }

    Future<void> writeFile({
      required String name,
      required int size,
      required int crc,
      required Stream<List<int>> contents,
    }) async {
      final nameBytes = utf8.encode(name);
      if (nameBytes.isEmpty ||
          nameBytes.length > 2048 ||
          size < 0 ||
          position < 0) {
        throw const FormatException('The ZIP entry has invalid metadata.');
      }
      final encrypted = password != null;
      final wireCompressedSize = size + (encrypted ? _zipAesCryptoOverhead : 0);
      final aesExtra = encrypted ? _zipAesExtraField() : const <int>[];
      final usesZip64Size =
          _forceZip64 ||
          size >= _zipMaximumValue ||
          wireCompressedSize >= _zipMaximumValue;
      final salt = encrypted ? _randomBytes(_zipAesSaltLength) : const <int>[];
      final derivedKeys = encrypted
          ? await _deriveZipAesKeys(password, salt)
          : null;
      final passwordVerifier = derivedKeys?.sublist(64, 66) ?? const <int>[];
      final aesCipher = derivedKeys == null
          ? null
          : Aes(
              Uint8List.fromList(derivedKeys.sublist(0, 32)),
              Uint8List.fromList(derivedKeys.sublist(32, 64)),
              32,
              encrypt: true,
            );
      final macSink = derivedKeys == null
          ? null
          : await Hmac.sha1().newMacSink(
              secretKey: SecretKey(derivedKeys.sublist(32, 64)),
            );
      final effectiveCrc = encrypted ? 0 : crc;
      final extraWithoutZip64 = <int>[...aesExtra];
      final localExtra = <int>[
        if (usesZip64Size) ...[
          ..._zipUint16(_zip64ExtraFieldId),
          ..._zipUint16(16),
          ..._zipUint64(size), // uncompressed size
          ..._zipUint64(wireCompressedSize), // encrypted stored size
        ],
        ...extraWithoutZip64,
      ];
      final localOffset = position;
      write(<int>[
        ..._zipUint32(_zipLocalFileSignature),
        ..._zipUint16(encrypted ? 51 : (usesZip64Size ? 45 : 20)),
        ..._zipUint16(_zipUtf8Flag | (encrypted ? 0x0001 : 0)),
        ..._zipUint16(encrypted ? 99 : 0), // WinZip AES or stored
        ..._zipUint16(dosTime),
        ..._zipUint16(dosDate),
        ..._zipUint32(effectiveCrc),
        ..._zipUint32(usesZip64Size ? _zipMaximumValue : wireCompressedSize),
        ..._zipUint32(usesZip64Size ? _zipMaximumValue : size),
        ..._zipUint16(nameBytes.length),
        ..._zipUint16(localExtra.length),
        ...nameBytes,
        ...localExtra,
      ]);
      if (encrypted) {
        write(salt);
        write(passwordVerifier);
      }
      var copied = 0;
      var copiedCrc = 0xffffffff;
      Stream<List<int>> checkedContents() async* {
        await for (final chunk in contents) {
          copied += chunk.length;
          if (copied > size) {
            throw FormatException('File changed while archiving: $name');
          }
          copiedCrc = _updateCrc32(copiedCrc, chunk);
          yield chunk;
        }
      }

      final checked = checkedContents();
      final inputContents = encrypted
          ? _transformWinZipAesStream(checked, aesCipher!)
          : checked;
      await for (final chunk in inputContents) {
        if (encrypted) {
          macSink!.add(chunk);
          write(chunk);
        } else {
          write(chunk);
        }
      }
      if (copied != size || (copiedCrc ^ 0xffffffff) != crc) {
        throw FormatException('File changed while archiving: $name');
      }
      if (encrypted) {
        macSink!.close();
        final authenticationCode = (await macSink.mac()).bytes;
        write(authenticationCode.sublist(0, _zipAesAuthenticationLength));
      }
      records.add(
        _ZipOutputEntry(
          name: name,
          crc32: effectiveCrc,
          compressedSize: wireCompressedSize,
          uncompressedSize: size,
          localHeaderOffset: localOffset,
        ),
      );
    }

    try {
      await writeFile(
        name: _zipManifestPath,
        size: manifestBytes.length,
        crc: _crc32(manifestBytes),
        contents: Stream<List<int>>.value(manifestBytes),
      );
      for (final asset in assets) {
        if (!_isSafeAssetPath(asset.path, asset.artifactType) ||
            !names.add(asset.path) ||
            asset.size < 1 ||
            await asset.file.length() != asset.size) {
          throw FormatException(
            'Invalid or changed archive file: ${asset.path}',
          );
        }
        final crc = await _crc32File(asset.file);
        await writeFile(
          name: asset.path,
          size: asset.size,
          crc: crc,
          contents: asset.file.openRead(),
        );
      }

      final centralDirectoryOffset = position;
      for (final record in records) {
        final nameBytes = utf8.encode(record.name);
        final encrypted = password != null;
        final usesZip64Size =
            _forceZip64 ||
            record.uncompressedSize >= _zipMaximumValue ||
            record.compressedSize >= _zipMaximumValue;
        final usesZip64Offset =
            _forceZip64 || record.localHeaderOffset >= _zipMaximumValue;
        final centralExtra = <int>[
          if (usesZip64Size || usesZip64Offset) ...[
            ..._zipUint16(_zip64ExtraFieldId),
            ..._zipUint16((usesZip64Size ? 16 : 0) + (usesZip64Offset ? 8 : 0)),
            if (usesZip64Size) ...[
              ..._zipUint64(record.uncompressedSize),
              ..._zipUint64(record.compressedSize),
            ],
            if (usesZip64Offset) ..._zipUint64(record.localHeaderOffset),
          ],
          if (encrypted) ..._zipAesExtraField(),
        ];
        final usesZip64 = usesZip64Size || usesZip64Offset;
        final neededVersion = encrypted ? 51 : (usesZip64 ? 45 : 20);
        write(<int>[
          ..._zipUint32(_zipCentralDirectorySignature),
          ..._zipUint16(neededVersion), // version made by
          ..._zipUint16(neededVersion), // version needed
          ..._zipUint16(_zipUtf8Flag | (encrypted ? 0x0001 : 0)),
          ..._zipUint16(encrypted ? 99 : 0),
          ..._zipUint16(dosTime),
          ..._zipUint16(dosDate),
          ..._zipUint32(record.crc32),
          ..._zipUint32(
            usesZip64Size ? _zipMaximumValue : record.compressedSize,
          ),
          ..._zipUint32(
            usesZip64Size ? _zipMaximumValue : record.uncompressedSize,
          ),
          ..._zipUint16(nameBytes.length),
          ..._zipUint16(centralExtra.length),
          ..._zipUint16(0), // no comment
          ..._zipUint16(0), // disk number
          ..._zipUint16(0), // internal attributes
          ..._zipUint32(0), // external attributes
          ..._zipUint32(
            usesZip64Offset ? _zipMaximumValue : record.localHeaderOffset,
          ),
          ...nameBytes,
          ...centralExtra,
        ]);
      }
      final centralDirectorySize = position - centralDirectoryOffset;
      final usesZip64Directory =
          _forceZip64 ||
          centralDirectoryOffset >= _zipMaximumValue ||
          centralDirectorySize >= _zipMaximumValue ||
          records.length >= 0xffff;
      if (usesZip64Directory) {
        final zip64EndOffset = position;
        write(<int>[
          ..._zipUint32(_zip64EndOfCentralDirectorySignature),
          ..._zipUint64(44), // size of remaining ZIP64 end record
          ..._zipUint16(45), // version made by
          ..._zipUint16(45), // version needed
          ..._zipUint32(0), // disk number
          ..._zipUint32(0), // disk with central directory
          ..._zipUint64(records.length),
          ..._zipUint64(records.length),
          ..._zipUint64(centralDirectorySize),
          ..._zipUint64(centralDirectoryOffset),
        ]);
        write(<int>[
          ..._zipUint32(_zip64EndOfCentralDirectoryLocatorSignature),
          ..._zipUint32(0), // disk with ZIP64 end record
          ..._zipUint64(zip64EndOffset),
          ..._zipUint32(1), // total disks
        ]);
      }
      write(<int>[
        ..._zipUint32(_zipEndOfCentralDirectorySignature),
        ..._zipUint16(0),
        ..._zipUint16(0),
        ..._zipUint16(usesZip64Directory ? 0xffff : records.length),
        ..._zipUint16(usesZip64Directory ? 0xffff : records.length),
        ..._zipUint32(
          usesZip64Directory ? _zipMaximumValue : centralDirectorySize,
        ),
        ..._zipUint32(
          usesZip64Directory ? _zipMaximumValue : centralDirectoryOffset,
        ),
        ..._zipUint16(0), // no archive comment
      ]);
      await output.flush();
    } finally {
      await output.close();
    }
  }

  Future<int> _crc32File(File file) async {
    var crc = 0xffffffff;
    await for (final chunk in file.openRead()) {
      crc = _updateCrc32(crc, chunk);
    }
    return crc ^ 0xffffffff;
  }

  Future<_OpenedZipArchive> _readZipArchive(
    File file, {
    required String? password,
  }) async {
    final input = await file.open(mode: FileMode.read);
    try {
      final fileLength = await input.length();
      if (fileLength < 22) {
        throw const FormatException('The ZIP archive is truncated.');
      }
      Future<List<int>> readAt(int offset, int size) async {
        if (offset < 0 || size < 0 || offset > fileLength - size) {
          throw const FormatException(
            'The ZIP archive contains invalid offsets.',
          );
        }
        await input.setPosition(offset);
        return _readExact(input, size);
      }

      final tailLength = min(fileLength, 22 + 0xffff);
      final tailOffset = fileLength - tailLength;
      final tail = await readAt(tailOffset, tailLength);
      var endRecordOffset = -1;
      for (var index = tail.length - 22; index >= 0; index--) {
        if (_zipReadUint32(tail, index) != _zipEndOfCentralDirectorySignature) {
          continue;
        }
        final commentLength = _zipReadUint16(tail, index + 20);
        if (index + 22 + commentLength == tail.length) {
          endRecordOffset = tailOffset + index;
          break;
        }
      }
      if (endRecordOffset < 0) {
        throw const FormatException('The ZIP archive has no end directory.');
      }
      final endRecord = await readAt(endRecordOffset, 22);
      final classicDiskNumber = _zipReadUint16(endRecord, 4);
      final classicDirectoryDisk = _zipReadUint16(endRecord, 6);
      final classicDiskEntryCount = _zipReadUint16(endRecord, 8);
      final classicEntryCount = _zipReadUint16(endRecord, 10);
      final classicDirectorySize = _zipReadUint32(endRecord, 12);
      final classicDirectoryOffset = _zipReadUint32(endRecord, 16);
      var entryCount = classicEntryCount;
      var directorySize = classicDirectorySize;
      var directoryOffset = classicDirectoryOffset;
      var directoryEndRecordOffset = endRecordOffset;
      final hasZip64Locator =
          endRecordOffset >= 20 &&
          _zipReadUint32(await readAt(endRecordOffset - 20, 4), 0) ==
              _zip64EndOfCentralDirectoryLocatorSignature;
      final needsZip64 =
          classicEntryCount == 0xffff ||
          classicDiskEntryCount == 0xffff ||
          classicDirectorySize == _zipMaximumValue ||
          classicDirectoryOffset == _zipMaximumValue;
      if (needsZip64 && !hasZip64Locator) {
        throw const FormatException('ZIP64 end directory is missing.');
      }
      if (hasZip64Locator) {
        final locatorOffset = endRecordOffset - 20;
        final locator = await readAt(locatorOffset, 20);
        final zip64Disk = _zipReadUint32(locator, 4);
        final zip64EndOffset = _zipReadUint64(locator, 8);
        final totalDisks = _zipReadUint32(locator, 16);
        if (zip64Disk != 0 || totalDisks != 1) {
          throw const FormatException(
            'Multi-disk ZIP archives are not supported.',
          );
        }
        final zip64EndRecord = await readAt(zip64EndOffset, 56);
        if (_zipReadUint32(zip64EndRecord, 0) !=
            _zip64EndOfCentralDirectorySignature) {
          throw const FormatException('The ZIP64 end directory is invalid.');
        }
        final zip64RecordSize = _zipReadUint64(zip64EndRecord, 4);
        if (zip64RecordSize < 44 ||
            zip64EndOffset > locatorOffset ||
            locatorOffset - zip64EndOffset < 12 ||
            zip64RecordSize != locatorOffset - zip64EndOffset - 12) {
          throw const FormatException(
            'The ZIP64 end directory has invalid bounds.',
          );
        }
        final zip64DiskNumber = _zipReadUint32(zip64EndRecord, 16);
        final zip64DirectoryDisk = _zipReadUint32(zip64EndRecord, 20);
        final zip64DiskEntryCount = _zipReadUint64(zip64EndRecord, 24);
        entryCount = _zipReadUint64(zip64EndRecord, 32);
        directorySize = _zipReadUint64(zip64EndRecord, 40);
        directoryOffset = _zipReadUint64(zip64EndRecord, 48);
        if (zip64DiskNumber != 0 ||
            zip64DirectoryDisk != 0 ||
            zip64DiskEntryCount != entryCount ||
            (classicDiskNumber != 0 && classicDiskNumber != 0xffff) ||
            (classicDirectoryDisk != 0 && classicDirectoryDisk != 0xffff) ||
            (classicDiskEntryCount != 0xffff &&
                classicDiskEntryCount != zip64DiskEntryCount) ||
            (classicEntryCount != 0xffff && classicEntryCount != entryCount) ||
            (classicDirectorySize != _zipMaximumValue &&
                classicDirectorySize != directorySize) ||
            (classicDirectoryOffset != _zipMaximumValue &&
                classicDirectoryOffset != directoryOffset)) {
          throw const FormatException(
            'ZIP64 directory values are inconsistent.',
          );
        }
        directoryEndRecordOffset = zip64EndOffset;
      } else if (classicDiskNumber != 0 ||
          classicDirectoryDisk != 0 ||
          classicDiskEntryCount != classicEntryCount) {
        throw const FormatException(
          'Multi-disk ZIP archives are not supported.',
        );
      }
      if (entryCount == 0 ||
          entryCount > _maximumArchiveEntries + 1 ||
          directoryOffset > directoryEndRecordOffset ||
          directorySize != directoryEndRecordOffset - directoryOffset) {
        throw const FormatException('The ZIP directory is invalid.');
      }
      final directoryEnd = directoryOffset + directorySize;
      final entriesByName = <String, _ZipDirectoryEntry>{};
      final recordEnds = <int, int>{};
      var directoryPosition = directoryOffset;
      for (var index = 0; index < entryCount; index++) {
        final fixed = await readAt(directoryPosition, 46);
        if (_zipReadUint32(fixed, 0) != _zipCentralDirectorySignature) {
          throw const FormatException('The ZIP directory entry is invalid.');
        }
        final flags = _zipReadUint16(fixed, 8);
        final method = _zipReadUint16(fixed, 10);
        final crc = _zipReadUint32(fixed, 16);
        final compressedSize32 = _zipReadUint32(fixed, 20);
        final uncompressedSize32 = _zipReadUint32(fixed, 24);
        final nameLength = _zipReadUint16(fixed, 28);
        final extraLength = _zipReadUint16(fixed, 30);
        final commentLength = _zipReadUint16(fixed, 32);
        final diskStart16 = _zipReadUint16(fixed, 34);
        final localHeaderOffset32 = _zipReadUint32(fixed, 42);
        final recordLength = 46 + nameLength + extraLength + commentLength;
        if (nameLength == 0 ||
            nameLength > 2048 ||
            directoryPosition > directoryEnd - recordLength ||
            flags & 0x0040 != 0 ||
            flags & ~(_zipUtf8Flag | 0x0006 | 0x0008 | 0x0001) != 0 ||
            (method != 0 && method != 8 && method != 99)) {
          throw const FormatException(
            'The ZIP archive uses unsupported or invalid entry settings.',
          );
        }
        final encodedName = await readAt(directoryPosition + 46, nameLength);
        final name = _decodeZipName(encodedName, flags);
        final extra = await readAt(
          directoryPosition + 46 + nameLength,
          extraLength,
        );
        final aesValues = _parseZipAesExtra(extra);
        final encrypted = flags & 0x0001 != 0;
        if (encrypted != (method == 99) ||
            (method == 99 && aesValues == null) ||
            (method != 99 && aesValues != null) ||
            (!encrypted && method == 0 && flags & 0x0006 != 0)) {
          throw const FormatException(
            'The ZIP archive uses unsupported or invalid encryption settings.',
          );
        }
        final actualMethod = aesValues?.compressionMethod ?? method;
        if ((actualMethod != 0 && actualMethod != 8) ||
            (actualMethod == 0 && flags & 0x0006 != 0)) {
          throw const FormatException(
            'The ZIP archive uses an unsupported compression method.',
          );
        }
        final zip64Values = _parseZip64Extra(
          extra,
          needsUncompressedSize: uncompressedSize32 == _zipMaximumValue,
          needsCompressedSize: compressedSize32 == _zipMaximumValue,
          needsLocalHeaderOffset: localHeaderOffset32 == _zipMaximumValue,
          needsDiskNumber: diskStart16 == 0xffff,
        );
        final compressedSize = compressedSize32 == _zipMaximumValue
            ? zip64Values.compressedSize!
            : compressedSize32;
        final uncompressedSize = uncompressedSize32 == _zipMaximumValue
            ? zip64Values.uncompressedSize!
            : uncompressedSize32;
        final localHeaderOffset = localHeaderOffset32 == _zipMaximumValue
            ? zip64Values.localHeaderOffset!
            : localHeaderOffset32;
        final diskStart = diskStart16 == 0xffff
            ? zip64Values.diskNumber!
            : diskStart16;
        final usesZip64Sizes =
            compressedSize32 == _zipMaximumValue ||
            uncompressedSize32 == _zipMaximumValue;
        if (diskStart != 0 ||
            (actualMethod == 0 &&
                compressedSize - (encrypted ? _zipAesCryptoOverhead : 0) !=
                    uncompressedSize) ||
            (encrypted &&
                (compressedSize < _zipAesCryptoOverhead ||
                    (aesValues!.vendorVersion == 2 && crc != 0)))) {
          throw const FormatException(
            'Multi-disk or invalid ZIP entries are not supported.',
          );
        }
        if (entriesByName.containsKey(name)) {
          throw const FormatException(
            'The ZIP archive contains duplicate entries.',
          );
        }

        final localFixed = await readAt(localHeaderOffset, 30);
        if (_zipReadUint32(localFixed, 0) != _zipLocalFileSignature) {
          throw const FormatException('The ZIP local file header is invalid.');
        }
        final localVersionNeeded = _zipReadUint16(localFixed, 4);
        final localFlags = _zipReadUint16(localFixed, 6);
        final localMethod = _zipReadUint16(localFixed, 8);
        final localCrc = _zipReadUint32(localFixed, 14);
        final localCompressedSize32 = _zipReadUint32(localFixed, 18);
        final localUncompressedSize32 = _zipReadUint32(localFixed, 22);
        final localNameLength = _zipReadUint16(localFixed, 26);
        final localExtraLength = _zipReadUint16(localFixed, 28);
        if (localFlags != flags ||
            localMethod != method ||
            localNameLength != nameLength ||
            localHeaderOffset > directoryOffset ||
            directoryOffset - localHeaderOffset <
                30 + localNameLength + localExtraLength) {
          throw const FormatException(
            'The ZIP local header does not match its directory.',
          );
        }
        final localExtra = await readAt(
          localHeaderOffset + 30 + localNameLength,
          localExtraLength,
        );
        final localAesValues = _parseZipAesExtra(localExtra);
        final localName = _decodeZipName(
          await readAt(localHeaderOffset + 30, localNameLength),
          localFlags,
        );
        final localZip64Values = _parseZip64Extra(
          localExtra,
          needsUncompressedSize:
              flags & 0x0008 == 0 &&
              localUncompressedSize32 == _zipMaximumValue,
          needsCompressedSize:
              flags & 0x0008 == 0 && localCompressedSize32 == _zipMaximumValue,
        );
        final localCompressedSize =
            flags & 0x0008 == 0 && localCompressedSize32 == _zipMaximumValue
            ? localZip64Values.compressedSize!
            : localCompressedSize32;
        final localUncompressedSize =
            flags & 0x0008 == 0 && localUncompressedSize32 == _zipMaximumValue
            ? localZip64Values.uncompressedSize!
            : localUncompressedSize32;
        if (localName != name ||
            (aesValues == null) != (localAesValues == null) ||
            (aesValues != null && !aesValues.sameAs(localAesValues!)) ||
            (flags & 0x0008 == 0 &&
                (localCrc != crc ||
                    localCompressedSize != compressedSize ||
                    localUncompressedSize != uncompressedSize))) {
          throw const FormatException(
            'The ZIP local header does not match its directory.',
          );
        }
        final dataOffset =
            localHeaderOffset + 30 + localNameLength + localExtraLength;
        if (dataOffset > directoryOffset ||
            compressedSize > directoryOffset - dataOffset) {
          throw const FormatException(
            'A ZIP entry extends into its directory.',
          );
        }
        final dataEnd = dataOffset + compressedSize;
        var recordEnd = dataEnd;
        if (flags & 0x0008 != 0) {
          final usesZip64Descriptor =
              usesZip64Sizes || localVersionNeeded >= 45;
          final descriptorLength = usesZip64Descriptor ? 24 : 16;
          final possibleDescriptor = await readAt(dataEnd, descriptorLength);
          final descriptorHasSignature =
              _zipReadUint32(possibleDescriptor, 0) == 0x08074b50;
          final descriptorOffset = descriptorHasSignature ? 4 : 0;
          final descriptorCompressedSize = usesZip64Descriptor
              ? _zipReadUint64(possibleDescriptor, descriptorOffset + 4)
              : _zipReadUint32(possibleDescriptor, descriptorOffset + 4);
          final descriptorUncompressedSize = usesZip64Descriptor
              ? _zipReadUint64(possibleDescriptor, descriptorOffset + 12)
              : _zipReadUint32(possibleDescriptor, descriptorOffset + 8);
          if (_zipReadUint32(possibleDescriptor, descriptorOffset) != crc ||
              descriptorCompressedSize != compressedSize ||
              descriptorUncompressedSize != uncompressedSize) {
            throw const FormatException('The ZIP data descriptor is invalid.');
          }
          recordEnd += descriptorHasSignature
              ? descriptorLength
              : descriptorLength - 4;
        }
        if (recordEnd > directoryOffset) {
          throw const FormatException(
            'A ZIP data descriptor overlaps its directory.',
          );
        }
        entriesByName[name] = _ZipDirectoryEntry(
          name: name,
          compressionMethod: actualMethod,
          crc32: crc,
          compressedSize: compressedSize,
          uncompressedSize: uncompressedSize,
          localHeaderOffset: localHeaderOffset,
          dataOffset: dataOffset,
          encrypted: encrypted,
          aesVendorVersion: aesValues?.vendorVersion,
        );
        directoryPosition += recordLength;
        recordEnds[localHeaderOffset] = recordEnd;
      }
      if (directoryPosition != directoryEnd) {
        throw const FormatException(
          'The ZIP central directory has trailing data.',
        );
      }
      final localOffsets =
          entriesByName.values.map((entry) => entry.localHeaderOffset).toList()
            ..sort();
      var previousEnd = 0;
      for (final localOffset in localOffsets) {
        final recordEnd = recordEnds[localOffset];
        if (recordEnd == null || localOffset < previousEnd) {
          throw const FormatException('ZIP local entries overlap.');
        }
        previousEnd = recordEnd;
      }

      final anyEncrypted = entriesByName.values.any((entry) => entry.encrypted);
      if (anyEncrypted && password == null) {
        return _OpenedZipArchive(
          manifest: null,
          entries: Map.unmodifiable(entriesByName),
          encrypted: true,
        );
      }

      final manifestEntry = entriesByName[_zipManifestPath];
      if (manifestEntry == null || manifestEntry.uncompressedSize == 0) {
        throw const FormatException('The ZIP archive has no manifest.json.');
      }
      final manifestBytes = await _readZipEntryBytes(
        file,
        manifestEntry,
        maximumSize: _maximumManifestBytes,
        password: password,
      );
      final manifest = _parseManifestBytes(manifestBytes);
      final expected = _expectedAssets(manifest);
      if (expected.length > _maximumArchiveEntries) {
        throw const FormatException('The manifest lists too many files.');
      }
      final assetEntries = <String, _ZipDirectoryEntry>{};
      for (final metadata in expected.values) {
        final entry = entriesByName[metadata.path];
        if (!_isSafeAssetPath(metadata.path, metadata.artifactType) ||
            entry == null ||
            entry.uncompressedSize != metadata.size ||
            metadata.size < 1 ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(metadata.sha256)) {
          throw const FormatException(
            'ZIP assets do not match the archive manifest.',
          );
        }
        assetEntries[metadata.path] = entry;
      }
      if (entriesByName.length != expected.length + 1) {
        throw const FormatException(
          'ZIP entries do not match the archive manifest.',
        );
      }
      return _OpenedZipArchive(
        manifest: manifest,
        entries: Map.unmodifiable(assetEntries),
        encrypted: anyEncrypted,
      );
    } on FormatException {
      rethrow;
    } catch (error) {
      throw FormatException('Could not read ZIP archive: $error');
    } finally {
      await input.close();
    }
  }

  Future<List<int>> _readZipEntryBytes(
    File file,
    _ZipDirectoryEntry entry, {
    required int maximumSize,
    required String? password,
  }) async {
    if (entry.uncompressedSize > maximumSize) {
      throw const FormatException('The ZIP entry exceeds its size limit.');
    }
    final bytes = <int>[];
    var crc = 0xffffffff;
    await for (final chunk in await entry.openData(file, password: password)) {
      if (bytes.length + chunk.length > maximumSize) {
        throw const FormatException('The ZIP entry exceeds its size limit.');
      }
      bytes.addAll(chunk);
      crc = _updateCrc32(crc, chunk);
    }
    if (bytes.length != entry.uncompressedSize ||
        (!entry.encrypted || entry.aesVendorVersion == 1) &&
            (crc ^ 0xffffffff) != entry.crc32) {
      throw const FormatException('The ZIP manifest is damaged.');
    }
    return bytes;
  }

  Future<ArchiveCreateResult> createArchive({
    required File destination,
    required DeviceInfo device,
    required List<ArchiveAppInput> apps,
    required String? password,
    ArchiveFormat format = ArchiveFormat.pocket,
    Map<String, dynamic>? manifestOverride,
    bool replaceExisting = false,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (password != null && password.isEmpty) {
      throw const FormatException(
        'Choose a non-empty password or explicitly create an unencrypted archive.',
      );
    }
    if (apps.isEmpty || apps.every((app) => app.payloadAssets.isEmpty)) {
      throw const FormatException(
        'No selected backup artifacts were captured; no archive was created.',
      );
    }
    if (!replaceExisting && await destination.exists()) {
      throw const FileSystemException(
        'The selected archive file already exists.',
      );
    }
    await destination.parent.create(recursive: true);
    final staging = await destination.parent.createTemp('.pocket-write-');
    final temporaryArchive = File(
      '${staging.path}${Platform.pathSeparator}archive.part',
    );
    try {
      final manifestJson = manifestOverride ?? _manifestJson(device, apps);
      final manifest = PocketArchiveManifest.fromJson(manifestJson);
      _validateManifestAssets(manifest, apps);
      if (format == ArchiveFormat.zip) {
        onProgress?.call(
          JobProgress(
            status: JobStatus.encrypting,
            message: password == null
                ? 'Creating an unencrypted ZIP archive…'
                : 'Encrypting ZIP entries with WinZip AES-256…',
          ),
        );
        await _writeZipArchive(
          destination: temporaryArchive,
          manifestJson: manifestJson,
          apps: apps,
          password: password,
        );
      } else if (password == null) {
        onProgress?.call(
          const JobProgress(
            status: JobStatus.encrypting,
            message: 'Creating an unencrypted Pocket archive…',
          ),
        );
        await _writePayload(temporaryArchive, manifestJson, apps);
      } else {
        onProgress?.call(
          const JobProgress(
            status: JobStatus.encrypting,
            message: 'Encrypting archive with AES-256-GCM…',
          ),
        );
        await _encryptPayload(
          payload: _payloadStream(manifestJson, apps),
          destination: temporaryArchive,
          password: password,
        );
      }
      if (replaceExisting) {
        final written = await openArchive(
          file: temporaryArchive,
          password: password,
        );
        try {
          await written.extractApps(const {});
        } finally {
          await written.close();
        }
      } else if (await destination.exists()) {
        throw const FileSystemException(
          'The selected archive file already exists.',
        );
      }
      await temporaryArchive.rename(destination.path);
      onProgress?.call(
        const JobProgress(
          status: JobStatus.completed,
          message: 'Partial backup archive created.',
        ),
      );
      return ArchiveCreateResult(
        file: destination,
        manifest: manifest,
        encrypted: password != null,
        format: format,
      );
    } finally {
      try {
        await staging.delete(recursive: true);
      } on FileSystemException {
        // A cleanup error must not mask a failed write or a published archive.
      }
    }
  }

  Future<LoadedArchive> openArchive({
    required File file,
    required String? password,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (!await file.exists()) {
      throw const FileSystemException(
        'The selected archive file does not exist.',
      );
    }
    final encrypted = await requiresPassword(file);
    if (encrypted && (password == null || password.isEmpty)) {
      throw const FormatException('Enter the password for this archive.');
    }
    final workingDirectory = await _createWorkingDirectory('pocket-restore');
    final payload = File(
      '${workingDirectory.path}${Platform.pathSeparator}payload.tmp',
    );
    try {
      late final PocketArchiveManifest manifest;
      Map<String, _ZipDirectoryEntry>? zipEntries;
      late final bool archiveEncrypted;
      late final ArchiveFormat format;
      File? payloadFile;
      final source = await file.open(mode: FileMode.read);
      late final List<int> prefix;
      try {
        prefix = await source.read(8);
      } finally {
        await source.close();
      }
      if (_isZipSignature(prefix)) {
        onProgress?.call(
          JobProgress(
            status: JobStatus.verifying,
            message: encrypted
                ? 'Authenticating encrypted ZIP entries…'
                : 'Reading standard ZIP archive…',
          ),
        );
        final openedZip = await _readZipArchive(file, password: password);
        manifest =
            openedZip.manifest ??
            (throw const FormatException(
              'ZIP archive has no readable manifest.',
            ));
        zipEntries = openedZip.entries;
        archiveEncrypted = openedZip.encrypted;
        format = ArchiveFormat.zip;
      } else if (_startsWithBytes(prefix, _containerMagic)) {
        onProgress?.call(
          const JobProgress(
            status: JobStatus.verifying,
            message: 'Decrypting and authenticating Pocket archive…',
          ),
        );
        await _decryptPayload(
          file: file,
          destination: payload,
          password: password!,
        );
        manifest = await _readManifest(payload);
        payloadFile = payload;
        archiveEncrypted = true;
        format = ArchiveFormat.pocket;
      } else if (_startsWithBytes(prefix, _payloadMagic)) {
        onProgress?.call(
          const JobProgress(
            status: JobStatus.verifying,
            message: 'Reading unencrypted Pocket archive…',
          ),
        );
        manifest = await _readManifest(file);
        payloadFile = file;
        archiveEncrypted = false;
        format = ArchiveFormat.pocket;
      } else {
        throw const FormatException('This is not a supported archive file.');
      }
      onProgress?.call(
        const JobProgress(
          status: JobStatus.completed,
          message: 'Archive opened and verified.',
        ),
      );
      return LoadedArchive._(
        file: file,
        manifest: manifest,
        workingDirectory: workingDirectory,
        payloadFile: payloadFile,
        zipEntries: zipEntries,
        encrypted: archiveEncrypted,
        format: format,
        zipPassword: format == ArchiveFormat.zip && archiveEncrypted
            ? password
            : null,
      );
    } catch (_) {
      if (await workingDirectory.exists()) {
        await workingDirectory.delete(recursive: true);
      }
      rethrow;
    }
  }

  Future<ArchiveCreateResult> convertArchive({
    required LoadedArchive source,
    required File destination,
    required ArchiveFormat format,
    required String? password,
    bool replaceExisting = false,
    void Function(JobProgress progress)? onProgress,
  }) async {
    if (await destination.exists() &&
        await FileSystemEntity.identical(source.file.path, destination.path)) {
      throw const FileSystemException(
        'Choose a different file for the converted archive.',
      );
    }
    final packages = source.manifest.apps.map((app) => app.packageName).toSet();
    onProgress?.call(
      const JobProgress(
        status: JobStatus.verifying,
        message: 'Verifying source archive contents for conversion…',
      ),
    );
    final extracted = await source.extractApps(
      packages,
      artifactType: null,
      onProgress: (message) => onProgress?.call(
        JobProgress(status: JobStatus.verifying, message: message),
      ),
    );
    final inputs = <ArchiveAppInput>[];
    for (final manifestApp in source.manifest.apps) {
      final files = extracted[manifestApp.packageName] ?? const <File>[];
      final assetsByName = <String, File>{
        for (final file in files) file.uri.pathSegments.last: file,
      };
      final apkAssets = <ArchiveApkAsset>[];
      final rootDataAssets = <ArchiveRootDataAsset>[];
      ArchiveAndroidBackupAsset? androidBackupAsset;
      for (final metadata in manifestApp.assets) {
        final file = assetsByName[metadata.path.split('/').last];
        if (file == null) {
          throw FormatException(
            'Converted archive is missing ${metadata.path}.',
          );
        }
        switch (metadata.artifactType) {
          case ArtifactType.apk:
            apkAssets.add(
              ArchiveApkAsset(
                packageName: manifestApp.packageName,
                apk: ApkFile(file: file, splitName: metadata.splitName),
                sha256: metadata.sha256,
                size: metadata.size,
              ),
            );
          case ArtifactType.androidManagedBackup:
            androidBackupAsset = ArchiveAndroidBackupAsset(
              packageName: manifestApp.packageName,
              file: file,
              sha256: metadata.sha256,
              size: metadata.size,
            );
          case ArtifactType.sharedExternalFiles || ArtifactType.privateAppData:
            rootDataAssets.add(
              ArchiveRootDataAsset(
                packageName: manifestApp.packageName,
                artifactType: metadata.artifactType,
                partName: file.uri.pathSegments.last.replaceFirst(
                  RegExp(r'\.tar$'),
                  '',
                ),
                file: file,
                sha256: metadata.sha256,
                size: metadata.size,
              ),
            );
        }
      }
      inputs.add(
        ArchiveAppInput(
          app: InstalledApp(
            packageName: manifestApp.packageName,
            label: manifestApp.label,
            versionName: manifestApp.versionName,
            versionCode: manifestApp.versionCode,
            targetSdk: manifestApp.targetSdk,
            signingCertificateSha256: manifestApp.signingCertificateSha256,
          ),
          requestedArtifacts: const [],
          assets: apkAssets,
          androidBackupAsset: androidBackupAsset,
          rootDataAssets: rootDataAssets,
          failure: manifestApp.failure,
        ),
      );
    }
    final sourceDevice = source.manifest.sourceDevice;
    final accessModeName = sourceDevice['accessMode'];
    final device = DeviceInfo(
      id: 'archive-conversion',
      displayName: sourceDevice['model'] is String
          ? sourceDevice['model'] as String
          : 'Converted archive',
      model: sourceDevice['model'] as String?,
      androidRelease: sourceDevice['androidRelease'] as String?,
      androidSdk: sourceDevice['androidSdk'] as int?,
      buildType: sourceDevice['buildType'] as String?,
      connectionState: DeviceConnectionState.ready,
      accessMode: DeviceAccessMode.values.firstWhere(
        (mode) => mode.name == accessModeName,
        orElse: () => DeviceAccessMode.adb,
      ),
      capabilities: const DeviceCapabilities(
        apkBackup: false,
        apkRestore: false,
        sharedExternalFiles: false,
        androidManagedBackup: false,
        privateAppData: false,
      ),
    );
    return createArchive(
      destination: destination,
      device: device,
      apps: inputs,
      password: password,
      format: format,
      manifestOverride: source.manifest.sourceJson,
      replaceExisting: replaceExisting,
      onProgress: onProgress,
    );
  }

  Future<void> _writePayload(
    File destination,
    Map<String, dynamic> manifest,
    List<ArchiveAppInput> apps,
  ) async {
    final output = destination.openWrite();
    try {
      await output.addStream(_payloadStream(manifest, apps));
      await output.flush();
    } finally {
      await output.close();
    }
  }

  Stream<List<int>> _payloadStream(
    Map<String, dynamic> manifest,
    List<ArchiveAppInput> apps,
  ) async* {
    final manifestBytes = utf8.encode(jsonEncode(manifest));
    if (manifestBytes.length > _maximumManifestBytes) {
      throw const FormatException('The manifest is too large to archive.');
    }
    final assets = apps
        .expand((app) => app.payloadAssets)
        .toList(growable: false);
    if (assets.length > _maximumArchiveEntries) {
      throw const FormatException('The archive contains too many files.');
    }
    yield _payloadMagic;
    yield _encodeUint32(manifestBytes.length);
    yield manifestBytes;
    yield _encodeUint32(assets.length);
    for (final asset in assets) {
      final pathBytes = utf8.encode(asset.path);
      if (pathBytes.length > 2048 ||
          !_isSafeAssetPath(asset.path, asset.artifactType)) {
        throw const FormatException(
          'An archive filename is not safe to include.',
        );
      }
      final actualSize = await asset.file.length();
      if (actualSize != asset.size) {
        throw FormatException('File changed while archiving: ${asset.path}');
      }
      yield _encodeUint16(pathBytes.length);
      yield pathBytes;
      yield _encodeUint64(actualSize);
      yield* asset.file.openRead();
    }
  }

  Future<void> _encryptPayload({
    required Stream<List<int>> payload,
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
          payload,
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
      final manifest = _parseManifestBytes(manifestBytes);
      final expected = _expectedAssets(manifest);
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

  PocketArchiveManifest _parseManifestBytes(List<int> manifestBytes) {
    final decoded = jsonDecode(utf8.decode(manifestBytes));
    if (decoded is! Map) {
      throw const FormatException('Archive manifest is not a JSON object.');
    }
    return PocketArchiveManifest.fromJson(Map<String, dynamic>.from(decoded));
  }

  Map<String, ArchiveAssetMetadata> _expectedAssets(
    PocketArchiveManifest manifest,
  ) {
    final expected = <String, ArchiveAssetMetadata>{};
    for (final app in manifest.apps) {
      for (final asset in app.assets) {
        if (!_isSafeAssetPath(asset.path, asset.artifactType) ||
            asset.path.split('/')[1] != app.packageName ||
            asset.size < 1 ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(asset.sha256) ||
            expected.containsKey(asset.path)) {
          throw const FormatException(
            'Archive manifest contains an invalid file entry.',
          );
        }
        expected[asset.path] = asset;
      }
    }
    return expected;
  }

  void _validateManifestAssets(
    PocketArchiveManifest manifest,
    List<ArchiveAppInput> apps,
  ) {
    final expected = _expectedAssets(manifest);
    final sources = apps.expand((app) => app.payloadAssets).toList();
    if (expected.length != sources.length) {
      throw const FormatException(
        'Archive manifest does not match the files being packaged.',
      );
    }
    for (final source in sources) {
      final metadata = expected[source.path];
      if (metadata == null ||
          metadata.size != source.size ||
          metadata.sha256 != source.sha256 ||
          metadata.artifactType != source.artifactType) {
        throw FormatException(
          'Archive manifest does not match ${source.path}.',
        );
      }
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
            'capturedArtifacts': <String>{
              for (final asset in entry.payloadAssets)
                asset.artifactType.archiveName,
            }.toList(),
            'assets': entry.payloadAssets
                .map(
                  (asset) => <String, dynamic>{
                    'path': asset.path,
                    'splitName': asset.splitName,
                    'artifactType': asset.artifactType.archiveName,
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
        if (!device.capabilities.sharedExternalFiles)
          ArtifactType.sharedExternalFiles.archiveName,
        if (!device.capabilities.androidManagedBackup)
          ArtifactType.androidManagedBackup.archiveName,
        if (!device.capabilities.privateAppData)
          ArtifactType.privateAppData.archiveName,
      ],
      'omissionReasons': <String, String>{
        if (!device.capabilities.sharedExternalFiles)
          ArtifactType.sharedExternalFiles.archiveName: device.capabilities
              .reasonUnavailable(ArtifactType.sharedExternalFiles),
        if (!device.capabilities.androidManagedBackup)
          ArtifactType.androidManagedBackup.archiveName: device.capabilities
              .reasonUnavailable(ArtifactType.androidManagedBackup),
        if (!device.capabilities.privateAppData)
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
  final digestInput = crypto.sha256.startChunkedConversion(digestSink);
  await for (final chunk in file.openRead()) {
    digestInput.add(chunk);
  }
  digestInput.close();
  return digestSink.digest.toString();
}

class _DigestAccumulator implements Sink<crypto.Digest> {
  crypto.Digest? digest;

  crypto.Digest get value =>
      digest ?? (throw StateError('The digest is not available before close.'));

  @override
  void add(crypto.Digest value) {
    if (digest != null) {
      throw StateError('The digest can only be assigned once.');
    }
    digest = value;
  }

  @override
  void close() {}
}

ArtifactType _artifactTypeFromJson(Object? value) {
  if (value == null || value == ArtifactType.apk.archiveName) {
    return ArtifactType.apk;
  }
  if (value == ArtifactType.androidManagedBackup.archiveName) {
    return ArtifactType.androidManagedBackup;
  }
  if (value == ArtifactType.sharedExternalFiles.archiveName) {
    return ArtifactType.sharedExternalFiles;
  }
  if (value == ArtifactType.privateAppData.archiveName) {
    return ArtifactType.privateAppData;
  }
  throw const FormatException('Archive contains an unsupported artifact type.');
}

bool _isSafeAssetPath(String path, ArtifactType artifactType) {
  final parts = path.split('/');
  return parts.length == 3 &&
      parts[0] == 'apps' &&
      RegExp(r'^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+$').hasMatch(parts[1]) &&
      switch (artifactType) {
        ArtifactType.apk => RegExp(
          r'^[A-Za-z0-9_.-]+\.apk$',
        ).hasMatch(parts[2]),
        ArtifactType.androidManagedBackup =>
          parts[2] == 'android-managed-backup.ab',
        ArtifactType.sharedExternalFiles => const {
          'shared-data.tar',
          'shared-obb.tar',
          'shared-media.tar',
        }.contains(parts[2]),
        ArtifactType.privateAppData => const {
          'private-credential.tar',
          'private-device.tar',
        }.contains(parts[2]),
      } &&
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

bool _isZipSignature(List<int> value) =>
    value.length >= 4 &&
    value[0] == 0x50 &&
    value[1] == 0x4b &&
    ((value[2] == 0x03 && value[3] == 0x04) ||
        (value[2] == 0x05 && value[3] == 0x06) ||
        (value[2] == 0x07 && value[3] == 0x08));

String _decodeZipName(List<int> bytes, int flags) {
  if (flags & _zipUtf8Flag != 0) return utf8.decode(bytes);
  if (bytes.any((byte) => byte > 0x7f)) {
    throw const FormatException(
      'ZIP filenames must be ASCII or marked as UTF-8.',
    );
  }
  return ascii.decode(bytes);
}

List<int> _zipUint16(int value) {
  final bytes = ByteData(2)..setUint16(0, value, Endian.little);
  return bytes.buffer.asUint8List();
}

List<int> _zipUint32(int value) {
  final bytes = ByteData(4)..setUint32(0, value, Endian.little);
  return bytes.buffer.asUint8List();
}

List<int> _zipUint64(int value) {
  if (value < 0) {
    throw const FormatException('ZIP64 values cannot be negative.');
  }
  final bytes = ByteData(8)..setUint64(0, value, Endian.little);
  return bytes.buffer.asUint8List();
}

int _zipReadUint16(List<int> bytes, int offset) => ByteData.sublistView(
  Uint8List.fromList(bytes),
  offset,
  offset + 2,
).getUint16(0, Endian.little);

int _zipReadUint32(List<int> bytes, int offset) => ByteData.sublistView(
  Uint8List.fromList(bytes),
  offset,
  offset + 4,
).getUint32(0, Endian.little);

int _zipReadUint64(List<int> bytes, int offset) {
  final value = ByteData.sublistView(
    Uint8List.fromList(bytes),
    offset,
    offset + 8,
  ).getUint64(0, Endian.little);
  if (value < 0) {
    throw const FormatException('ZIP64 values exceed the supported file size.');
  }
  return value;
}

_ZipAesExtraValues? _parseZipAesExtra(List<int> extra) {
  _ZipAesExtraValues? values;
  var offset = 0;
  while (offset < extra.length) {
    if (offset > extra.length - 4) {
      throw const FormatException('A ZIP extra field is truncated.');
    }
    final id = _zipReadUint16(extra, offset);
    final length = _zipReadUint16(extra, offset + 2);
    offset += 4;
    if (length > extra.length - offset) {
      throw const FormatException('A ZIP extra field has an invalid size.');
    }
    if (id == _zipAesExtraFieldId) {
      if (values != null || length != 7) {
        throw const FormatException('A ZIP AES extra field is invalid.');
      }
      final vendorVersion = _zipReadUint16(extra, offset);
      final vendor = String.fromCharCodes(
        extra.sublist(offset + 2, offset + 4),
      );
      final strength = extra[offset + 4];
      final compressionMethod = _zipReadUint16(extra, offset + 5);
      if ((vendorVersion != 1 && vendorVersion != 2) ||
          vendor != 'AE' ||
          strength != 3 ||
          (compressionMethod != 0 && compressionMethod != 8)) {
        throw const FormatException(
          'The ZIP archive uses an unsupported WinZip AES profile.',
        );
      }
      values = _ZipAesExtraValues(
        vendorVersion: vendorVersion,
        compressionMethod: compressionMethod,
      );
    }
    offset += length;
  }
  return values;
}

List<int> _zipAesExtraField() => <int>[
  ..._zipUint16(_zipAesExtraFieldId),
  ..._zipUint16(7),
  ..._zipUint16(2), // AE-2: CRC-32 is not used for integrity.
  0x41,
  0x45, // Vendor ID "AE".
  3, // AES-256.
  ..._zipUint16(0), // Stored compression method.
];

Future<List<int>> _deriveZipAesKeys(String password, List<int> salt) async {
  final secret = await Pbkdf2(
    macAlgorithm: Hmac.sha1(),
    iterations: _zipAesPbkdf2Iterations,
    bits: 528,
  ).deriveKey(secretKey: SecretKey(utf8.encode(password)), nonce: salt);
  return secret.extractBytes();
}

Stream<List<int>> _transformWinZipAesStream(
  Stream<List<int>> source,
  Aes cipher,
) async* {
  // WinZip AES uses a little-endian 128-bit counter. Keep intermediate
  // chunks block-aligned because this AES-CTR implementation advances a
  // complete counter block for every processed block.
  var pending = Uint8List(0);
  await for (final chunk in source) {
    final combined = Uint8List(pending.length + chunk.length)
      ..setRange(0, pending.length, pending)
      ..setRange(pending.length, pending.length + chunk.length, chunk);
    final alignedLength = combined.length - combined.length % 16;
    if (alignedLength > 0) {
      final encrypted = Uint8List.fromList(combined.sublist(0, alignedLength));
      cipher.processData(encrypted, 0, encrypted.length);
      yield encrypted;
    }
    pending = Uint8List.fromList(combined.sublist(alignedLength));
  }
  if (pending.isNotEmpty) {
    cipher.processData(pending, 0, pending.length);
    yield pending;
  }
}

Future<Stream<List<int>>> _openWinZipAesData(
  File archive,
  _ZipDirectoryEntry entry, {
  required String? password,
}) async {
  if (password == null || password.isEmpty) {
    throw const FormatException('Enter the password for this ZIP archive.');
  }
  if (entry.compressedSize < _zipAesCryptoOverhead) {
    throw const FormatException('Encrypted ZIP entry is truncated.');
  }
  final input = await archive.open(mode: FileMode.read);
  late final List<int> salt;
  late final List<int> verifier;
  late final List<int> authenticationCode;
  try {
    await input.setPosition(entry.dataOffset);
    salt = await _readExact(input, _zipAesSaltLength);
    verifier = await _readExact(input, _zipAesVerifierLength);
    await input.setPosition(
      entry.dataOffset + entry.compressedSize - _zipAesAuthenticationLength,
    );
    authenticationCode = await _readExact(input, _zipAesAuthenticationLength);
  } finally {
    await input.close();
  }
  final keys = await _deriveZipAesKeys(password, salt);
  if (!_constantTimeBytesEqual(verifier, keys.sublist(64, 66))) {
    throw const FormatException(
      'The ZIP password is incorrect or the archive is damaged.',
    );
  }
  final ciphertextStart =
      entry.dataOffset + _zipAesSaltLength + _zipAesVerifierLength;
  final ciphertextLength = entry.compressedSize - _zipAesCryptoOverhead;
  final macSink = await Hmac.sha1().newMacSink(
    secretKey: SecretKey(keys.sublist(32, 64)),
  );
  final cipher = Aes(
    Uint8List.fromList(keys.sublist(0, 32)),
    Uint8List.fromList(keys.sublist(32, 64)),
    32,
  );
  final encrypted = archive.openRead(
    ciphertextStart,
    ciphertextStart + ciphertextLength,
  );
  return _decryptWinZipAesStream(
    encrypted,
    cipher,
    macSink,
    authenticationCode,
  );
}

Stream<List<int>> _decryptWinZipAesStream(
  Stream<List<int>> ciphertext,
  Aes cipher,
  MacSink macSink,
  List<int> expectedAuthenticationCode,
) async* {
  Stream<List<int>> authenticatedCiphertext() async* {
    await for (final chunk in ciphertext) {
      macSink.add(chunk);
      yield chunk;
    }
  }

  await for (final chunk in _transformWinZipAesStream(
    authenticatedCiphertext(),
    cipher,
  )) {
    yield chunk;
  }
  macSink.close();
  final actual = (await macSink.mac()).bytes.sublist(
    0,
    _zipAesAuthenticationLength,
  );
  if (!_constantTimeBytesEqual(actual, expectedAuthenticationCode)) {
    throw const FormatException(
      'Encrypted ZIP entry failed authentication; check the password and archive.',
    );
  }
}

bool _constantTimeBytesEqual(List<int> first, List<int> second) {
  if (first.length != second.length) return false;
  var difference = 0;
  for (var index = 0; index < first.length; index++) {
    difference |= first[index] ^ second[index];
  }
  return difference == 0;
}

_Zip64ExtraValues _parseZip64Extra(
  List<int> extra, {
  bool needsUncompressedSize = false,
  bool needsCompressedSize = false,
  bool needsLocalHeaderOffset = false,
  bool needsDiskNumber = false,
}) {
  List<int>? zip64Data;
  var offset = 0;
  while (offset < extra.length) {
    if (offset > extra.length - 4) {
      throw const FormatException('A ZIP extra field is truncated.');
    }
    final id = _zipReadUint16(extra, offset);
    final length = _zipReadUint16(extra, offset + 2);
    offset += 4;
    if (length > extra.length - offset) {
      throw const FormatException('A ZIP extra field has an invalid size.');
    }
    if (id == _zip64ExtraFieldId) {
      if (zip64Data != null) {
        throw const FormatException('A ZIP entry has duplicate ZIP64 fields.');
      }
      zip64Data = extra.sublist(offset, offset + length);
    }
    offset += length;
  }

  final requiredLength =
      (needsUncompressedSize ? 8 : 0) +
      (needsCompressedSize ? 8 : 0) +
      (needsLocalHeaderOffset ? 8 : 0) +
      (needsDiskNumber ? 4 : 0);
  if (requiredLength == 0) return const _Zip64ExtraValues();
  final data = zip64Data;
  if (data == null || data.length < requiredLength) {
    throw const FormatException('A required ZIP64 extra field is missing.');
  }

  var valueOffset = 0;
  int? uncompressedSize;
  int? compressedSize;
  int? localHeaderOffset;
  int? diskNumber;
  if (needsUncompressedSize) {
    uncompressedSize = _zipReadUint64(data, valueOffset);
    valueOffset += 8;
  }
  if (needsCompressedSize) {
    compressedSize = _zipReadUint64(data, valueOffset);
    valueOffset += 8;
  }
  if (needsLocalHeaderOffset) {
    localHeaderOffset = _zipReadUint64(data, valueOffset);
    valueOffset += 8;
  }
  if (needsDiskNumber) diskNumber = _zipReadUint32(data, valueOffset);
  return _Zip64ExtraValues(
    uncompressedSize: uncompressedSize,
    compressedSize: compressedSize,
    localHeaderOffset: localHeaderOffset,
    diskNumber: diskNumber,
  );
}

int _crc32(List<int> bytes) => _updateCrc32(0xffffffff, bytes) ^ 0xffffffff;

int _updateCrc32(int crc, List<int> bytes) {
  var value = crc;
  for (final byte in bytes) {
    value = _crc32Table[(value ^ byte) & 0xff] ^ (value >> 8);
  }
  return value;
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
