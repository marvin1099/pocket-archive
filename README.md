# Pocket Archive

Pocket Archive is a local-first Flutter app for selectively saving and restoring Android app installers on Android, Linux, macOS, and Windows. It is an early foundation release: it backs up **APK and split APK files only**. It does not back up app data.

## Current capabilities

- Lists attached ADB devices, including unauthorized/offline states, and Android user apps.
- Selects apps individually or in bulk; artifact selection is modeled independently per app.
- Reads installed app inventory and copies installed APK splits on Android through a small Kotlin/PackageManager adapter.
- On desktop, uses the local `adb` executable for device discovery, app inventory, APK pulls, and Package Manager installs. Root can be checked with an explicit `adb shell su -c id` request; `adb root` is not used as a retail-device root path.
- Creates portable `.pocket` archives encrypted by default with AES-256-GCM and PBKDF2-HMAC-SHA256. The manifest records app/version/target SDK, signing-certificate SHA-256 when available, source device metadata, selected/captured artifacts, per-file sizes and SHA-256 checksums, omissions, and failures.
- Verifies archive authentication, manifest paths, package identity, version metadata, APK checksums, and signer hashes when available before desktop installation. Android Package Manager remains the final authority on APK signatures and install compatibility.
- Reports partial backups and per-app failures; it never labels an APK-only archive complete.

The archive format is documented in [docs/archive-format.md](docs/archive-format.md). Permissions and security limits are documented in [docs/capabilities-and-safety.md](docs/capabilities-and-safety.md).

## Explicit limitations

- **Private app data is not implemented**, including on rooted devices. General access to another app's private `/data/user/0` data requires root; restore also needs correct ownership, permissions, and SELinux labels. ADB shell, retail-device ADB, and Shizuku started with ADB do not provide that access.
- Shizuku is integrated for Android-side availability/permission/UID reporting. Shizuku shell mode is not treated as root. Shizuku root mode is reported distinctly, but no private-data operations are enabled.
- Shared external files and Android-managed/cloud backup are not included. Android-managed backup is app/system-controlled and partial.
- On-device APK restore is not implemented yet. Restore APK archives from a desktop ADB connection. The desktop adapter uses Android SDK Build Tools (`aapt`) to verify the package/version before installation.
- APKs may be unreadable on some device/build combinations; a failed copy is reported and omitted from the archive.
- APK restore installs/replaces apps only. It does not restore tokens, device-bound keys, settings, or app files. Android can reject signer mismatches, incompatible versions, or downgrades; Pocket Archive does not bypass those checks.
- The app inventory permission is broad on Android (`QUERY_ALL_PACKAGES`). The app asks before reading the inventory; package names remain local and are not written into archives unless selected.

## Build and test

Use Flutter stable with Dart 3.14 or newer. Android builds use the Android SDK, Java 17+, and NDK `29.0.13113456` (the configured version). Set `ANDROID_HOME` or `ANDROID_SDK_ROOT` for SDK Build Tools discovery.

The macOS runner is intentionally not App-Sandboxed so it can launch the user-installed ADB executable and use the local ADB server. Plan for direct distribution rather than Mac App Store sandbox requirements.

```sh
flutter pub get
dart format --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build apk --release
```

Desktop builds are native to their host OS:

```sh
# Linux: clang, cmake, ninja, pkg-config, GTK 3 development headers, liblzma
flutter build linux --release

# macOS: Xcode and the macOS desktop toolchain
flutter build macos --release

# Windows: Visual Studio with Desktop development with C++
flutter build windows --release
```

Linux dependencies on Debian/Ubuntu can be installed with:

```sh
sudo apt install clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev
```

CI runs format/analyze/tests and builds Android, Linux, macOS, and Windows on their native GitHub Actions runners. A release signing configuration is intentionally not included; configure Android signing and desktop packaging for distribution.

## Connect Android

### Desktop (USB first)

1. Install official Android platform-tools (Android SDK Manager or Google's platform-tools package) and make `adb` available on `PATH`. Alternatively, use **Setup → Choose ADB** or set `ADB_PATH` to the executable.
2. On the phone, enable Developer options → USB debugging, connect it, unlock it, and approve the computer's RSA fingerprint.
3. Confirm it appears with `adb devices -l`, then refresh in Pocket Archive.
4. Android 11+ wireless debugging can be paired with `adb pair HOST:PORT` and connected with `adb connect HOST:PORT`; ADB-discovered wireless devices use the same desktop flow.

Windows may need the device manufacturer's USB driver. Linux may need the distribution's Android udev rules and user-group setup. macOS normally uses platform-tools without an additional USB driver.

### On Android

Pocket Archive uses Android Package Manager and app-scoped storage for APK export. It does not run an ADB server on the phone. Shizuku is optional; install/start it separately if you want to inspect whether its backend is shell (UID 2000) or root (UID 0). ADB-started Shizuku does not grant private app-data access.

## Local data and passwords

Archives are encrypted by default; there is no plaintext archive option. Use a strong password (at least 12 characters). Pocket Archive does not save or recover it. Temporary plaintext APK copies are staged in a private app workspace and removed after jobs; deletion cannot guarantee secure erasure on SSDs or copy-on-write filesystems. Full-disk encryption is recommended for stronger at-rest protection.

The Android app saves archives to its app documents area and offers the system share sheet so the user can export a copy to Files or another local destination. Export important archives before uninstalling the app.
