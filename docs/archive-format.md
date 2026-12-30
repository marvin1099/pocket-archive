# Pocket Archive formats

Pocket Archive creates two formats. Either can be encrypted or left unencrypted:

| Extension | Encrypted | Unencrypted |
| --- | --- | --- |
| `.pocket` | Pocket container with AES-256-GCM | Pocket payload (`POCKPAY1`) in cleartext |
| `.zip` | Standard ZIP using WinZip AES-256 (AE-2) | Standard, unencrypted ZIP |

The Pocket format is app-specific. ZIP files remain standard ZIP archives; encrypted ZIP entries use the WinZip AES extension. Creating any unencrypted archive requires the user to acknowledge the warning. Passwords are never stored. Conversion verifies the source contents and writes a separate destination; it does not modify the source archive.

Container and payload integers are unsigned big-endian. ZIP integers follow the ZIP specification (unsigned little-endian). The manifest and ZIP paths are UTF-8. A reader must reject unsupported versions, unsafe paths, oversized manifests, truncated entries, invalid authentication tags, duplicate entries, and entries that do not match the manifest.

## ZIP contents

ZIP archives contain:

| ZIP entry | Contents |
| --- | --- |
| `manifest.json` | UTF-8 JSON describing apps, captured artifacts, source device, and SHA-256 hashes |
| `apps/<package-name>/<apk-name>.apk` | APK or split APK files |
| `apps/<package-name>/android-managed-backup.ab` | Opaque Android-managed `.ab` backup, when captured |
| `apps/<package-name>/private-credential.tar`, `private-device.tar` | Experimental root backup of credential- and device-protected app directories |
| `apps/<package-name>/shared-data.tar`, `shared-obb.tar`, `shared-media.tar` | Experimental root backup of app-specific external directories |

Entries are stored without compression so APKs can be streamed without loading them entirely into memory. Unencrypted ZIP entries use CRC-32 for accidental corruption detection; Pocket Archive also checks each asset against the manifest SHA-256 before restore. In unencrypted archives, the manifest and hashes are not authenticated and do not prove that an archive or APK is trustworthy. Anyone who obtains an unencrypted ZIP can read its metadata and extract its contents.

Use common ZIP utilities to list and extract unencrypted `.zip` archives. Current 7-Zip supports encrypted ZIPs written by Pocket Archive; libarchive/bsdtar compatibility is also covered in tests. Ark's exact support depends on which extraction backend is installed. Encrypted ZIP filenames and central-directory metadata are not hidden, even though the manifest and file contents are encrypted. Pocket Archive reads stored and deflated ZIP entries, including ZIP64 archives. The writer uses ZIP64 when an entry or archive exceeds classic ZIP32 limits, so large APKs and archives are not capped at 4 GiB; practical limits depend on the platform and available storage.

WinZip AES-256 uses PBKDF2-HMAC-SHA1 with the format-mandated 1,000 iterations, per-entry random salts, AES-256 counter-mode encryption, and a 10-byte HMAC-SHA1 authentication code (AE-2). This iteration count is low by modern password-hardening standards and cannot be raised without losing compatibility. Use a long, unique passphrase (16+ characters recommended); short passwords are accepted with a warning.

## Pocket containers

Encrypted `.pocket` files retain the original authenticated AES-GCM container. Unencrypted `.pocket` files contain the same payload directly, beginning with `POCKPAY1`; they are not ZIP files and require Pocket Archive to read. Existing encrypted `POCKETA1` archives remain readable. Older unencrypted `.pocket` archives that are actually ZIP files are detected and remain readable as well.

### Encrypted Pocket container

| Offset | Size | Field |
| --- | ---: | --- |
| 0 | 8 | ASCII `POCKETA1` |
| 8 | 4 | Container version (`1`) |
| 12 | 16 | Random PBKDF2 salt |
| 28 | 4 | PBKDF2-HMAC-SHA256 iteration count (`310000` for writers) |
| 32 | 12 | Random AES-GCM nonce |
| 44 | variable | AES-256-GCM ciphertext of the payload |
| EOF - 16 | 16 | AES-GCM authentication tag |

The entire 44-byte header is AES-GCM associated authenticated data. The key is 256 bits, derived from the UTF-8 password using PBKDF2-HMAC-SHA256 and the header salt. Writers use 310,000 iterations; readers accept 100,000 through 2,000,000 to bound untrusted-input work. The tag is 128 bits. A file with an invalid tag must not expose or use its decrypted staging payload.

### Pocket payload (clear or encrypted)

| Field | Encoding |
| --- | --- |
| Payload magic | 8 bytes, ASCII `POCKPAY1` |
| Manifest length | uint32 |
| Manifest | UTF-8 JSON, at most 4 MiB |
| Asset count | uint32 |
| Asset records | repeated `uint16 pathLength`, `pathLength` UTF-8 path bytes, `uint64 byteLength`, then exactly `byteLength` file bytes |

Asset paths use the ZIP entry names above. `<package-name>` must be a valid Android package identifier; APK names allow only letters, digits, underscore, period, and hyphen. Paths are never used directly as extraction destinations: the reader validates them and constructs a destination below a newly created private work directory.

Each file record is SHA-256 checked against the manifest while it is streamed, including entries not selected for restore. The manifest also records app metadata, artifact request/capture status, source device facts, omissions/failure reasons, and `complete: false` / `result: partial`. Asset records identify APK/split files, experimental root TARs, or legacy Android `.ab` backups. The `.ab` merger checks container and TAR structure; it does not establish package scope or data completeness.

## Example manifest

```json
{
  "format": "pocket-archive",
  "formatVersion": 1,
  "createdAt": "2026-11-13T12:00:00Z",
  "result": "partial",
  "complete": false,
  "sourceDevice": {
    "model": "Pixel",
    "androidRelease": "16",
    "androidSdk": 36,
    "buildType": "user",
    "accessMode": "adb"
  },
  "omittedArtifactTypes": [
    "shared_external_files",
    "android_managed_backup",
    "private_app_data"
  ],
  "omissionReasons": {},
  "apps": [
    {
      "packageName": "org.example.notes",
      "label": "Example Notes",
      "versionName": "1.2.3",
      "versionCode": 123,
      "targetSdk": 35,
      "signingCertificateSha256": ["<64 lowercase hex characters>"],
      "requestedArtifacts": ["apk"],
      "capturedArtifacts": ["apk"],
      "assets": [
        {
          "path": "apps/org.example.notes/base.apk",
          "splitName": "base",
          "sha256": "<64 lowercase hex characters>",
          "size": 123456
        }
      ]
    }
  ]
}
```

## Compatibility and security notes

- The Pocket AES-GCM version 1 container has one whole-payload authentication tag. Future Pocket changes to the KDF, header, payload, or chunking semantics require a new container version.
- WinZip AES authenticates each ZIP entry, not the ZIP directory or the source of an APK. AE-2 does not include a traditional CRC-32 check; Pocket Archive verifies authentication and manifest SHA-256 while reading entries.
- The legacy Pocket AES-GCM scheme has a much higher PBKDF2 iteration count than WinZip AES. Choose Pocket format when its app-specific format and stronger password derivation are preferred; choose ZIP when interoperability matters.
- Authentication applies only to password-protected archives. It does not prove that an APK is safe or trusted. Desktop restore separately checks APK package/version and signer hash when available, then delegates install verification to Android Package Manager.
- Keep the password separate from an encrypted archive. Lost passwords cannot be recovered.
