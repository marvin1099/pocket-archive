enum DeviceConnectionState { ready, unauthorized, offline, unavailable }

enum DeviceAccessMode {
  adb,
  suRoot,
  adbdRoot,
  onDevice,
  shizukuShell,
  shizukuRoot,
}

enum ArtifactType {
  apk,
  sharedExternalFiles,
  androidManagedBackup,
  privateAppData,
}

extension ArtifactTypeLabel on ArtifactType {
  String get label => switch (this) {
    ArtifactType.apk => 'APK files',
    ArtifactType.sharedExternalFiles => 'Shared files',
    ArtifactType.androidManagedBackup => 'Legacy Android backup (.ab)',
    ArtifactType.privateAppData => 'Private app data',
  };

  String get archiveName => switch (this) {
    ArtifactType.apk => 'apk',
    ArtifactType.sharedExternalFiles => 'shared_external_files',
    ArtifactType.androidManagedBackup => 'android_managed_backup',
    ArtifactType.privateAppData => 'private_app_data',
  };
}

class DeviceCapabilities {
  const DeviceCapabilities({
    required this.apkBackup,
    required this.apkRestore,
    required this.sharedExternalFiles,
    required this.androidManagedBackup,
    bool? androidManagedRestore,
    required this.privateAppData,
    this.androidManagedBackupNote,
    this.privateDataNote =
        'Private app data is unavailable until root access is verified.',
  }) : androidManagedRestore = androidManagedRestore ?? androidManagedBackup;

  final bool apkBackup;
  final bool apkRestore;
  final bool sharedExternalFiles;
  final bool androidManagedBackup;
  final bool androidManagedRestore;
  final String? androidManagedBackupNote;
  final bool privateAppData;
  final String privateDataNote;

  bool supports(ArtifactType artifact) => switch (artifact) {
    ArtifactType.apk => apkBackup,
    ArtifactType.sharedExternalFiles => sharedExternalFiles,
    ArtifactType.androidManagedBackup => androidManagedBackup,
    ArtifactType.privateAppData => privateAppData,
  };

  String reasonUnavailable(ArtifactType artifact) => switch (artifact) {
    ArtifactType.apk => 'APK backup is unavailable for this connection.',
    ArtifactType.sharedExternalFiles =>
      'App-specific external files require verified root access.',
    ArtifactType.androidManagedBackup => androidManagedBackupNote ?? 'Grant Shizuku permission on Android or connect a desktop ADB device. Android and each app decide what data is included.',
    ArtifactType.privateAppData => privateDataNote,
  };
}

class DeviceInfo {
  const DeviceInfo({
    required this.id,
    required this.displayName,
    required this.connectionState,
    required this.accessMode,
    required this.capabilities,
    this.model,
    this.androidRelease,
    this.androidSdk,
    this.buildType,
    this.shizukuAvailable = false,
    this.shizukuPermissionGranted = false,
  });

  /// ADB serial on desktop, or a stable local identifier in on-device mode.
  final String id;
  final String displayName;
  final DeviceConnectionState connectionState;
  final DeviceAccessMode accessMode;
  final DeviceCapabilities capabilities;
  final String? model;
  final String? androidRelease;
  final int? androidSdk;
  final String? buildType;
  final bool shizukuAvailable;
  final bool shizukuPermissionGranted;

  bool get isReady => connectionState == DeviceConnectionState.ready;

  bool get hasVerifiedRoot => switch (accessMode) {
    DeviceAccessMode.suRoot ||
    DeviceAccessMode.adbdRoot ||
    DeviceAccessMode.shizukuRoot => true,
    DeviceAccessMode.adb ||
    DeviceAccessMode.onDevice ||
    DeviceAccessMode.shizukuShell => false,
  };

  String get accessModeLabel => switch (accessMode) {
    DeviceAccessMode.adb => 'ADB-only',
    DeviceAccessMode.suRoot => 'ADB + su root',
    DeviceAccessMode.adbdRoot => 'adbd root',
    DeviceAccessMode.onDevice => 'On this device',
    DeviceAccessMode.shizukuShell => 'Shizuku shell',
    DeviceAccessMode.shizukuRoot => 'Shizuku root',
  };

  String get connectionLabel => switch (connectionState) {
    DeviceConnectionState.ready => 'Connected',
    DeviceConnectionState.unauthorized => 'Waiting for approval',
    DeviceConnectionState.offline => 'Offline',
    DeviceConnectionState.unavailable => 'Unavailable',
  };
}

class InstalledApp {
  const InstalledApp({
    required this.packageName,
    required this.label,
    this.versionName,
    this.versionCode,
    this.targetSdk,
    this.signingCertificateSha256,
    this.systemApp = false,
  });

  final String packageName;
  final String label;
  final String? versionName;
  final int? versionCode;
  final int? targetSdk;
  final List<String>? signingCertificateSha256;
  final bool systemApp;

  InstalledApp copyWith({
    String? label,
    String? versionName,
    int? versionCode,
    int? targetSdk,
    List<String>? signingCertificateSha256,
  }) => InstalledApp(
    packageName: packageName,
    label: label ?? this.label,
    versionName: versionName ?? this.versionName,
    versionCode: versionCode ?? this.versionCode,
    targetSdk: targetSdk ?? this.targetSdk,
    signingCertificateSha256:
        signingCertificateSha256 ?? this.signingCertificateSha256,
    systemApp: systemApp,
  );
}

class AppSelection {
  AppSelection({
    required this.app,
    Set<ArtifactType>? backupArtifacts,
    Set<ArtifactType>? availableBackupArtifacts,
    this.selectedForRestore = false,
  }) : availableBackupArtifacts = Set.unmodifiable(
         availableBackupArtifacts ?? const {ArtifactType.apk},
       ),
       backupArtifacts = Set.unmodifiable(
         (backupArtifacts ?? const {}).where(
           (artifact) => (availableBackupArtifacts ?? const {ArtifactType.apk})
               .contains(artifact),
         ),
       );

  final InstalledApp app;
  final Set<ArtifactType> availableBackupArtifacts;
  final Set<ArtifactType> backupArtifacts;
  final bool selectedForRestore;

  bool get selectedForBackup => backupArtifacts.isNotEmpty;

  AppSelection withBackupArtifact(ArtifactType artifact, bool enabled) {
    if (enabled && !availableBackupArtifacts.contains(artifact)) return this;
    final next = {...backupArtifacts};
    if (enabled) {
      next.add(artifact);
    } else {
      next.remove(artifact);
    }
    return AppSelection(
      app: app,
      backupArtifacts: next,
      availableBackupArtifacts: availableBackupArtifacts,
      selectedForRestore: selectedForRestore,
    );
  }

  AppSelection withRestoreSelected(bool selected) => AppSelection(
    app: app,
    backupArtifacts: backupArtifacts,
    availableBackupArtifacts: availableBackupArtifacts,
    selectedForRestore: selected,
  );

  AppSelection withAvailableBackupArtifacts(Set<ArtifactType> available) =>
      AppSelection(
        app: app,
        backupArtifacts: backupArtifacts,
        availableBackupArtifacts: available,
        selectedForRestore: selectedForRestore,
      );

  AppSelection withApp(InstalledApp updated) => AppSelection(
    app: updated,
    backupArtifacts: backupArtifacts,
    availableBackupArtifacts: availableBackupArtifacts,
    selectedForRestore: selectedForRestore,
  );
}

enum JobStatus {
  idle,
  discovering,
  listing,
  copying,
  encrypting,
  restoring,
  verifying,
  completed,
  partial,
  failed,
}

class JobProgress {
  const JobProgress({
    required this.status,
    required this.message,
    this.completed = 0,
    this.total = 0,
  });

  final JobStatus status;
  final String message;
  final int completed;
  final int total;

  double? get fraction => total <= 0 ? null : completed / total;
}
