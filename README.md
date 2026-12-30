# Pocket Archive

Pocket Archive is a local-first Android backup tool in the spirit of Helium. Select apps individually or in bulk to save their APKs, split APKs, and eligible app data. **For app-data backup and restore, use on-device Shizuku or a compatible desktop ADB connection.** Without either, the Android app backs up and restores APKs only.

Android and Linux are the first release targets; macOS and Windows have build targets.

**AI disclosure:** Pocket Archive was developed with substantial AI assistance. This is prerelease software; keep your original data and verify that a backup restores what you need before relying on it.

[Codeberg](https://codeberg.org/marvin1099/pocket-archive) is the main repository. [GitHub](https://github.com/marvin1099/pocket-archive) mirrors the source and releases.

## Get started

- **On Android — Shizuku:** Install and start [Shizuku](https://shizuku.rikka.app/), then grant Pocket Archive access. This enables Android-managed `.ab` backup and restore and allows bulk APK installs without per-app prompts where the device permits it. Otherwise, APK restore uses Android’s installer and asks for approval.
- **On desktop — ADB:** Install Android platform-tools, enable USB debugging, and approve the computer on your phone. Put `adb` on `PATH`, choose it in Setup, or set `ADB_PATH`. Android 11+ wireless debugging works via `adb pair` and `adb connect`. For APK restore, install Android SDK Build Tools (`aapt`) for package and version checks.

## What gets backed up

| What | Support |
| --- | --- |
| APKs and split APKs | Back up and restore on Android or over desktop ADB. |
| Android-managed app data (`.ab`) | Best-effort through Shizuku or desktop ADB with legacy command support. Android and each app decide what’s included. |
| Private and app-specific external files | Experimental, opt-in backup with verified root. Direct root restore is disabled in standard builds. Shizuku shell is not root. |

Legacy `.ab` restore requires the target apps to be installed and Android confirmation. Compatible unencrypted backups can share one confirmation. Android may omit data, especially for [non-debuggable apps targeting Android 12 or later](https://developer.android.com/about/versions/12/behavior-changes-12#adb-backup-restrictions). Restore only trusted archives and check the affected apps afterward: a completed request doesn’t confirm data recovery.

Archives are encrypted by default. Choose `.pocket` (AES-256-GCM) or `.zip` (WinZip AES for tools such as 7-Zip; filenames remain visible). You can also create an unencrypted archive, convert formats, or **Verify archive** without restoring anything. On Android, use **Save to device** or **Share / Export** to keep a copy outside app storage before uninstalling.

See the [archive format](docs/archive-format.md) and [capabilities and safety](docs/capabilities-and-safety.md) for details.

## Build and test

CI pins Flutter 3.50.0 (Dart 3.14). For Android, use Java 17+, the Android SDK, and NDK `29.0.13113456`. Set `ANDROID_HOME` or `ANDROID_SDK_ROOT` for Build Tools discovery.

```sh
flutter pub get
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build apk --release
```

For desktop, run `flutter build linux --release`, `flutter build macos --release`, or `flutter build windows --release` on the corresponding host. Linux requires Clang, CMake, Ninja, pkg-config, GTK 3 headers, and liblzma. The macOS runner is unsandboxed so it can invoke ADB.

CI uploads unsigned Android APKs and Linux smoke builds. To sign an Android release, set `POCKET_ARCHIVE_KEYSTORE` (absolute path), `POCKET_ARCHIVE_STORE_PASSWORD`, `POCKET_ARCHIVE_KEY_ALIAS`, and `POCKET_ARCHIVE_KEY_PASSWORD` in the build environment. Keep the key and credentials outside the repository and reuse the key for upgrades.

## License

[GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`).
