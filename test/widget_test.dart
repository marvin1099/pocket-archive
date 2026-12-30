import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pocket_archive/app.dart';
import 'package:pocket_archive/archive/pocket_archive.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/device_adapter.dart';
import 'package:pocket_archive/ui/home_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('shows the connected device and app inventory', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 900);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(adapter: _FakeAdapter())),
    );
    await tester.pumpAndSettle();

    expect(find.text('Pocket Archive'), findsOneWidget);
    expect(find.text('Pixel Test'), findsOneWidget);
    await tester.tap(find.text('Backup'));
    await tester.pumpAndSettle();
    expect(find.text('Example Notes'), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    expect(find.text('APK'), findsNWidgets(3));
    expect(find.text('Shared'), findsNothing);
    expect(find.text('.ab'), findsNothing);
    expect(find.text('Private'), findsNothing);
    expect(find.byType(Checkbox), findsNWidgets(3));
  });

  testWidgets('data tab exposes archive conversion', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 900);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(adapter: _FakeAdapter())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Data'));
    await tester.pumpAndSettle();

    expect(find.text('Convert archive'), findsOneWidget);
    expect(find.text('Convert'), findsOneWidget);
  });

  testWidgets('data tab reflects Android-managed .ab capability', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 900);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(adapter: _FakeAdapter(supportsAllArtifacts: true)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Data'));
    await tester.pumpAndSettle();

    final backupRow = find
        .ancestor(
          of: find.text('Android-managed backup (.ab)'),
          matching: find.byType(Row),
        )
        .first;
    expect(
      find.descendant(of: backupRow, matching: find.text('Available')),
      findsOneWidget,
    );
  });

  testWidgets('bulk selection only changes apps visible in search', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          adapter: _FakeAdapter(supportsAllArtifacts: true, rootVerified: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _enableRootAndOpenBackup(tester);

    await tester.enterText(find.byType(TextField), 'Example Notes');
    await tester.pumpAndSettle();
    expect(find.text('Example Notes'), findsNWidgets(2));
    expect(find.text('Example Calendar'), findsNothing);

    Checkbox checkbox(String key) =>
        tester.widget<Checkbox>(find.byKey(ValueKey(key)));
    String appKey(String packageName, ArtifactType artifact) =>
        'app-artifact-$packageName-${artifact.name}';
    String bulkKey(ArtifactType artifact) => 'bulk-artifact-${artifact.name}';

    for (final artifact in ArtifactType.values) {
      await tester.tap(find.byKey(ValueKey(bulkKey(artifact))));
      await tester.pumpAndSettle();
      expect(checkbox(appKey('org.example.notes', artifact)).value, isTrue);
    }

    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    for (final artifact in ArtifactType.values) {
      expect(checkbox(bulkKey(artifact)).value, isNull);
      expect(checkbox(appKey('org.example.calendar', artifact)).value, isFalse);
    }

    await tester.tap(
      find.byKey(ValueKey(bulkKey(ArtifactType.sharedExternalFiles))),
    );
    await tester.pumpAndSettle();
    expect(
      checkbox(appKey('org.example.calendar', ArtifactType.sharedExternalFiles))
          .value,
      isTrue,
    );
    await tester.tap(
      find.byKey(ValueKey(bulkKey(ArtifactType.androidManagedBackup))),
    );
    await tester.pumpAndSettle();
    expect(
      checkbox(
        appKey('org.example.calendar', ArtifactType.androidManagedBackup),
      ).value,
      isTrue,
    );

    await tester.enterText(find.byType(TextField), 'Example Notes');
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey(bulkKey(ArtifactType.androidManagedBackup))),
    );
    await tester.pumpAndSettle();
    expect(
      checkbox(appKey('org.example.notes', ArtifactType.androidManagedBackup))
          .value,
      isFalse,
    );
    await tester.enterText(find.byType(TextField), '');
    await tester.pumpAndSettle();
    expect(checkbox(bulkKey(ArtifactType.androidManagedBackup)).value, isNull);
    expect(
      checkbox(
        appKey('org.example.calendar', ArtifactType.androidManagedBackup),
      ).value,
      isTrue,
    );
  });

  testWidgets('artifact selectors stay on one line on narrow phones', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 760);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          adapter: _FakeAdapter(supportsAllArtifacts: true, rootVerified: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _enableRootAndOpenBackup(tester);

    expect(tester.takeException(), isNull);
    for (final label in ['APK', 'Shared', '.ab', 'Private']) {
      final labels = tester.widgetList<Text>(find.text(label));
      expect(labels, isNotEmpty);
      expect(labels.every((text) => text.maxLines == 1), isTrue);
    }
  });

  testWidgets('uses bottom navigation in portrait and a rail in landscape', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(adapter: _FakeAdapter())),
    );
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(NavigationRail), findsNothing);

    tester.view.physicalSize = const Size(900, 500);
    await tester.pumpAndSettle();
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets('format choice and encryption acknowledgement are enforced', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 800);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(adapter: _FakeAdapter())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Backup'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('app-artifact-org.example.notes-apk')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create backup'));
    await tester.pumpAndSettle();

    expect(
      tester
          .widget<SegmentedButton<ArchiveFormat>>(
            find.byType(SegmentedButton<ArchiveFormat>),
          )
          .selected,
      {ArchiveFormat.zip},
    );
    await tester.tap(find.text('Pocket'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Pocket uses authenticated AES-256-GCM'),
      findsOneWidget,
    );
    await tester.tap(find.text('ZIP'));
    await tester.pumpAndSettle();

    final encryptionToggle = find.byKey(
      const ValueKey('encrypt-backup-toggle'),
    );
    await tester.tap(encryptionToggle);
    await tester.pumpAndSettle();
    expect(find.textContaining('Anyone with the file'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.ancestor(
              of: find.text('Create ZIP'),
              matching: find.byType(FilledButton),
            ),
          )
          .onPressed,
      isNull,
    );

    await tester.tap(
      find.byKey(const ValueKey('plaintext-archive-acknowledgement')),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(
            find.ancestor(
              of: find.text('Create ZIP'),
              matching: find.byType(FilledButton),
            ),
          )
          .onPressed,
      isNotNull,
    );

    await tester.tap(encryptionToggle);
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, 'short');
    await tester.enterText(fields.last, 'short');
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        'WinZip AES ZIP has a fixed, low PBKDF2 iteration count.',
      ),
      findsOneWidget,
    );
    expect(find.text('Encrypt archive'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets('settings exposes system, light, and dark appearance choices', (
    tester,
  ) async {
    ThemeMode? changedMode;
    await tester.pumpWidget(
      MaterialApp(
        home: HomeScreen(
          adapter: _FakeAdapter(),
          onThemeModeChanged: (mode) => changedMode = mode,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    expect(find.text('System'), findsOneWidget);
    expect(find.text('Light'), findsOneWidget);
    expect(find.text('Dark'), findsOneWidget);
    await tester.tap(find.text('Dark'));
    expect(changedMode, ThemeMode.dark);
  });

  testWidgets('root app-data setting requires confirmed root access', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: HomeScreen(adapter: _FakeAdapter())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('root-backup-toggle'));
    final tile = tester.widget<SwitchListTile>(toggle);
    expect(tile.value, isFalse);
    expect(tile.onChanged, isNull);
    expect(
      find.text(
        'Check and authorize root access first. The switch stays off until root is confirmed.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('connection arrow offers Shizuku and desktop ADB options', (
    tester,
  ) async {
    final adapter = _FakeAdapter(shizukuAvailable: true);
    await tester.pumpWidget(MaterialApp(home: HomeScreen(adapter: adapter)));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Connection options'));
    await tester.pumpAndSettle();
    expect(find.text('Shizuku'), findsOneWidget);
    expect(find.text('Available · permission required'), findsOneWidget);
    expect(find.text('USB / wireless ADB'), findsOneWidget);
    expect(find.text('Connect from this computer'), findsOneWidget);

    await tester.tap(find.text('Shizuku'));
    await tester.pumpAndSettle();
    expect(adapter.shizukuPermissionRequests, 1);
  });

  testWidgets('overview and settings notices follow dark theme colors', (
    tester,
  ) async {
    final darkTheme = buildPocketArchiveTheme(Brightness.dark);
    await tester.pumpWidget(
      MaterialApp(
        theme: darkTheme,
        home: HomeScreen(adapter: _FakeAdapter()),
      ),
    );
    await tester.pumpAndSettle();

    Color noticeBackground(String message) {
      final container = find
          .ancestor(of: find.text(message), matching: find.byType(Container))
          .first;
      return (tester.widget<Container>(container).decoration! as BoxDecoration)
          .color!;
    }

    Color noticeTextColor(String message) =>
        tester.widget<Text>(find.text(message)).style!.color!;

    final logo = tester.widget<Container>(
      find.byKey(const ValueKey('header-logo-container')),
    );
    expect((logo.decoration! as BoxDecoration).color, const Color(0xFF183331));
    expect(
      tester
          .widget<Icon>(
            find.descendant(
              of: find.byKey(const ValueKey('header-logo-container')),
              matching: find.byType(Icon),
            ),
          )
          .color,
      const Color(0xFFDDF08B),
    );

    const overviewNotice =
        'Desktop ADB and authorized on-device Shizuku can request best-effort Android-managed .ab backups. Android and each app may omit data. This is not arbitrary private app-data access; Shizuku shell is not root.';
    expect(noticeBackground(overviewNotice), const Color(0xFF111916));
    expect(noticeTextColor(overviewNotice), const Color(0xFFD6E1DA));

    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    const settingsNotice =
        'APK files are always available. Legacy .ab appears when Android-managed backup is supported. Direct Private and Shared app-data options appear only after root is verified and this setting is enabled.';
    expect(noticeBackground(settingsNotice), const Color(0xFF111916));
    expect(noticeTextColor(settingsNotice), const Color(0xFFD6E1DA));

    const restoreNotice =
        'To restore, open the archive on a desktop connected by ADB.';
    await tester.pumpWidget(
      MaterialApp(
        theme: darkTheme,
        home: Scaffold(
          body: InlineNotice(message: restoreNotice, isError: false),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(noticeBackground(restoreNotice), const Color(0xFF111916));
    expect(noticeTextColor(restoreNotice), const Color(0xFFD6E1DA));
  });
}

class _FakeAdapter implements DeviceAdapter {
  _FakeAdapter({
    bool shizukuAvailable = false,
    bool shizukuPermissionGranted = false,
    bool supportsAllArtifacts = false,
    bool rootVerified = false,
  }) : device = DeviceInfo(
         id: 'test-device',
         displayName: 'Pixel Test',
         model: 'Pixel Test',
         androidRelease: '15',
         androidSdk: 35,
         connectionState: DeviceConnectionState.ready,
         accessMode: rootVerified
             ? DeviceAccessMode.suRoot
             : shizukuPermissionGranted
             ? DeviceAccessMode.shizukuShell
             : DeviceAccessMode.onDevice,
         shizukuAvailable: shizukuAvailable,
         shizukuPermissionGranted: shizukuPermissionGranted,
         capabilities: DeviceCapabilities(
           apkBackup: true,
           apkRestore: true,
           sharedExternalFiles: supportsAllArtifacts && rootVerified,
           androidManagedBackup: supportsAllArtifacts,
           privateAppData: supportsAllArtifacts && rootVerified,
         ),
       );

  final DeviceInfo device;
  int shizukuPermissionRequests = 0;

  @override
  Future<DeviceDiscovery> discover() async =>
      DeviceDiscovery(devices: [device]);

  @override
  Future<List<InstalledApp>> listApps(DeviceInfo device) async => const [
    InstalledApp(
      packageName: 'org.example.notes',
      label: 'Example Notes',
      versionName: '1.2',
      versionCode: 12,
    ),
    InstalledApp(
      packageName: 'org.example.calendar',
      label: 'Example Calendar',
      versionName: '2.0',
      versionCode: 20,
    ),
  ];

  @override
  Future<InstalledApp> inspectApp(DeviceInfo device, InstalledApp app) async =>
      app;

  @override
  Future<List<String>?> signingCertificateSha256(File apk) async => null;

  @override
  Future<ApkIdentity> inspectApk(File apk) async =>
      const ApkIdentity(packageName: 'org.example.notes');

  @override
  Future<List<ApkFile>> exportApks(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory,
  ) async => const [];

  @override
  Future<File> exportAndroidManagedBackup(
    DeviceInfo device,
    InstalledApp app,
    Directory workingDirectory, {
    void Function(JobProgress progress)? onProgress,
  }) =>
      Future<File>.error(const DeviceAdapterException('Unsupported in test.'));

  @override
  Future<List<RootDataFile>> exportRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    Directory workingDirectory,
  ) => Future<List<RootDataFile>>.error(
    const DeviceAdapterException('Unsupported in test.'),
  );

  @override
  Future<void> installApks(DeviceInfo device, List<File> apks) async {}

  @override
  Future<void> restoreAndroidManagedBackup(
    DeviceInfo device,
    InstalledApp app,
    File backup, {
    void Function(JobProgress progress)? onProgress,
    String? operationLabel,
  }) async {}

  @override
  Future<void> restoreRootData(
    DeviceInfo device,
    InstalledApp app,
    ArtifactType artifactType,
    List<RootDataFile> archives,
  ) async {}

  @override
  Future<DeviceInfo> checkRoot(DeviceInfo device) async => device;

  @override
  Future<void> requestShizukuPermission() async {
    shizukuPermissionRequests++;
  }
}

Future<void> _enableRootAndOpenBackup(WidgetTester tester) async {
  await tester.tap(find.text('Settings'));
  await tester.pumpAndSettle();
  final toggle = find.byKey(const ValueKey('root-backup-toggle'));
  expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
  await tester.tap(toggle);
  await tester.pumpAndSettle();
  expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
  await tester.tap(find.text('Backup'));
  await tester.pumpAndSettle();
}
