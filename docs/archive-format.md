# Pocket Archive format (version 1)

The `.pocket` file is a small, documented binary container. It is not a ZIP file; the payload is streamed so APKs do not need to be loaded entirely into memory. All manifest and APK bytes are encrypted and authenticated.

All integers are unsigned big-endian. File paths are UTF-8. A reader must reject unsupported versions, unsafe paths, oversized manifests, truncated entries, invalid authentication tags, duplicate entries, and entries that do not match the manifest.

## Encrypted container

| Offset | Size | Field |
| --- | ---: | --- |
| 0 | 8 | ASCII `POCKETA1` |
| 8 | 4 | Container version (`1`) |
| 12 | 16 | Random PBKDF2 salt |
| 28 | 4 | PBKDF2-HMAC-SHA256 iteration count (`310000` for writers) |
| 32 | 12 | Random AES-GCM nonce |
| 44 | variable | AES-256-GCM ciphertext of the payload |
| EOF - 16 | 16 | AES-GCM authentication tag |

The entire 44-byte header is AES-GCM associated authenticated data. The key is 256 bits, derived from the UTF-8 password using PBKDF2-HMAC-SHA256 and the header salt. Readers accept iteration counts from 100,000 through 2,000,000 to bound untrusted-input work. The tag is 128 bits. A file with an invalid tag must not expose or use its decrypted staging payload.

## Decrypted payload

| Field | Encoding |
| --- | --- |
| Payload magic | 8 bytes, ASCII `POCKPAY1` |
| Manifest length | uint32 |
| Manifest | UTF-8 JSON, at most 4 MiB |
| Asset count | uint32 |
| Asset records | repeated `uint16 pathLength`, `pathLength` UTF-8 path bytes, `uint64 byteLength`, then exactly `byteLength` file bytes |

Asset paths are restricted to `apps/<package-name>/<apk-name>.apk`. `<package-name>` must be a valid Android package identifier; APK names allow only letters, digits, underscore, period, and hyphen. Paths are never used directly as extraction destinations: the reader validates them and constructs a destination below a newly created private work directory.

Each file record is SHA-256 checked against the manifest while it is streamed, including entries not selected for restore. The manifest also records app metadata, artifact request/capture status, source device facts, omissions/failure reasons, and `complete: false` / `result: partial` for the current APK-only implementation.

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

- Version 1 has one whole-payload AES-GCM authentication tag. Future formats must use a new container version if changing KDF, header, payload, or chunking semantics.
- A valid archive authenticates its own bytes; it does not prove an APK is safe or trusted. Desktop restore separately checks APK package/version and signer hash when available, then delegates install verification to Android Package Manager.
- Keep the password separate from the archive. Lost passwords cannot be recovered.
