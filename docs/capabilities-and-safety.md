# Capabilities and safety model

## Access modes are not interchangeable

- **ADB-only desktop:** ADB can discover devices, query the installed-app inventory, pull readable installed APKs/splits, and request installs. It cannot generally read other apps' private `/data/user/0` data.
- **Retail rooted device (`su`):** desktop ADB may run `adb shell su -c id` after the root manager's on-phone approval. Pocket Archive offers an explicit root check; it does not automatically invoke `su`. The private-data backup/restore implementation is not in this release.
- **`adbd root`:** ADB already runs as UID 0 on some userdebug/engineering builds. Pocket Archive detects it but does not issue `adb root` on retail builds.
- **Shizuku shell:** Shizuku started through ADB/wireless debugging is shell-level (usually UID 2000). It does not generally grant access to other apps' private data.
- **Shizuku root:** Shizuku/Sui can report a root UID, but Pocket Archive currently uses it only for capability reporting. Root alone does not imply that backup/restore semantics have been safely implemented.

## Artifact support in this release

| Artifact | Status | Notes |
| --- | --- | --- |
| APK and split APK files | Implemented | Pulled through ADB on desktop or copied using Android Package Manager on-device; per-app failures remain visible. |
| Shared/external app files | Unsupported | Scoped storage and Android-version/app policy make broad access unreliable. |
| Android-managed backup | Unsupported | Android and each app decide what is backed up; it is partial and system-controlled. Legacy `adb backup` is not used. |
| Private app data | Not implemented | General access requires root; restoring also requires safe stop/install/ownership/permission/SELinux-label handling and verification. |

Android 12+ `adb backup` excludes app data for apps targeting API 31+ except debuggable apps. Debuggable apps are a development exception, not a general user capability. Neither that exception nor Shizuku shell access is presented as arbitrary private-data backup.

## Restore safeguards

Restore selection is independent of backup selection. Desktop restore decrypts and authenticates the archive, validates every recorded checksum, inspects the package/version in the APKs, checks signer hashes when SDK tools provide them, then invokes `adb install` / `adb install-multiple` without downgrade flags. Android Package Manager enforces signature and install rules. Restore installs APKs only; device-bound credentials, tokens, app data, and keys may not transfer.

## Local data handling

- Final `.pocket` archives are encrypted with AES-256-GCM by default.
- Desktop staging directories are created below app support storage with owner-only POSIX permissions on Linux/macOS; Android uses app-private cache. Windows uses the current user's app-data ACL.
- The macOS desktop target is not App-Sandboxed because it launches the user's installed ADB tool and communicates with the local ADB server; distribute it directly, not through a sandbox-required store.
- Staging directories are removed after a successful or failed job. A crash can leave staged plaintext behind; delete stale Pocket Archive work directories and use full-disk encryption. Filesystem deletion is not guaranteed secure erasure.
- Android app inventory requires `QUERY_ALL_PACKAGES`. The app asks before listing installed user apps, and package inventory is never uploaded or archived.
