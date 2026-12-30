# Capabilities and safety model

## Access modes are not interchangeable

- **ADB-only desktop:** ADB can discover devices, query the installed-app inventory, pull readable installed APKs/splits, request installs, and (where the legacy command remains available) ask Android's backup service for per-app `.ab` backups. The latter does not grant ADB shell arbitrary `/data/user/0` access.
- **Retail rooted device (`su`):** Pocket Archive offers an explicit root check. Verified root can enable experimental direct backup of app-private and app-specific external folders.
- **`adbd root`:** ADB already runs as UID 0 on some userdebug/engineering builds. Pocket Archive detects it but does not issue `adb root` on retail builds.
- **Shizuku shell:** Shizuku started through ADB/wireless debugging is shell-level (usually UID 2000). Pocket Archive can ask Android's legacy backup utility for `.ab` backups/restores, but this does not grant access to other apps' private files.
- **Shizuku root:** Shizuku/Sui may provide UID 0. This can enable both the Android-managed `.ab` route and experimental direct root backup.

## Artifact support in this release

| Artifact | Status | Notes |
| --- | --- | --- |
| APK and split APK files | Implemented | Pulled through ADB on desktop or copied using Android Package Manager on-device; per-app failures remain visible. |
| App-specific external files | Experimental root backup | Captures app-specific `data`, `obb`, and `media` folders when available. Root restore is disabled in standard builds. |
| Android-managed backup (`.ab`) | Best-effort on desktop ADB and on-device Shizuku shell/root | Uses deprecated Android backup utilities per selected app. Desktop ADB invokes `adb backup`/`adb restore`; on-device Shizuku streams `/system/bin/bu` through file descriptors. Android and the app control inclusion; files may be unavailable, empty, or partial. Restore requires Android confirmation. |
| Private app data | Experimental root backup | Live copies may be inconsistent, especially databases. Device-bound keys may not transfer. Root restore is disabled in standard builds pending rollback-safe recovery validation. |

Legacy `.ab` backup is not arbitrary private-data access: the OS Backup Manager mediates the request, and app backup policy, device policy, OS version, and OEM behavior may omit content. Android 12+ excludes app data for apps targeting API 31+ except debuggable apps. Debuggable apps are a development exception, not a general user capability. The on-device Shizuku path calls Android's deprecated `bu` utility and remains subject to the same OS/app restrictions; it does not expose direct `/data/user/0` access.

## Restore safeguards

Restore selection is independent of backup selection. **Verify archive** runs archive checks without restoring anything. Desktop APKs are inspected using Android SDK Build Tools and installed with `adb install` / `adb install-multiple`. On Android, Pocket Archive checks the base APK’s identity and submits each app’s APKs together. Authorized Shizuku can install multiple selected apps without per-app prompts where supported; otherwise Android’s PackageInstaller requests approval and may ask you to allow Pocket Archive as an install source. Android enforces signature, split, and update rules on both routes. If a selected APK fails installation, data restore for that package is skipped.

Selected `.ab` backups go through legacy `adb restore` when supported by desktop ADB, or `bu restore` through Shizuku. They require Android confirmation and installed target apps. Compatible unencrypted backups can be merged into one operation. Only restore trusted archives: package scope is not enforced inside `.ab` files. Android may return the same command status after approval or denial, so the app reports requests separately from verified actions.

## Local data handling

- Archives are encrypted by default. `.pocket` uses AES-256-GCM; encrypted `.zip` uses WinZip AES-256 AE-2, whose fixed 1,000-iteration PBKDF2 count makes long, unique passphrases especially important. ZIP filenames and central-directory metadata remain visible. Users may choose either format without encryption after acknowledging that the contents are exposed; unencrypted Pocket archives are app-specific cleartext payloads, while unencrypted ZIPs are readable by ordinary archive tools.
- Desktop staging directories are created below app support storage with owner-only POSIX permissions on Linux/macOS; Android uses app-private cache. Windows uses the current user's app-data ACL.
- The macOS desktop target is not App-Sandboxed because it launches the user's installed ADB tool and communicates with the local ADB server; distribute it directly, not through a sandbox-required store.
- Staging directories are removed after a successful or failed job. A crash can leave staged plaintext behind; delete stale Pocket Archive work directories and use full-disk encryption. Filesystem deletion is not guaranteed secure erasure.
- Pocket Archive opts out of Android's cloud backup. Export archives to a location you control so they survive uninstalling Pocket Archive.
- Android app inventory requires `QUERY_ALL_PACKAGES`. The app asks before listing installed user apps, and package inventory is never uploaded or archived.
