import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/services.dart';

import '../archive/pocket_archive.dart';
import '../domain/backup_coordinator.dart';
import '../domain/models.dart';
import '../platform/device_adapter.dart';

extension _PocketPalette on BuildContext {
  Color get _ink => Theme.of(this).colorScheme.onSurface;
  Color get _brand => Theme.of(this).colorScheme.inverseSurface;
  Color get _mutedInk => Theme.of(this).colorScheme.onSurfaceVariant;
  Color get _leaf => Theme.of(this).colorScheme.primary;
  Color get _softGreen => Theme.of(this).colorScheme.primaryContainer;
  Color get _warmYellow => Theme.of(this).colorScheme.tertiaryContainer;
  Color get _line => Theme.of(this).colorScheme.outlineVariant;
  Color get _softSurface => Theme.of(this).colorScheme.surfaceContainerLow;
  Color get _raisedSurface =>
      Theme.of(this).colorScheme.surfaceContainerHighest;
  Color get _surface => Theme.of(this).colorScheme.surface;
}

enum _ConnectionChoice { onDevice, shizuku, desktopAdb, checkRoot }

enum _BackupResultAction { done, save, share }

const _archiveExportChannel = MethodChannel('dev.pocketarchive/archive');

String _archivePathWithExtension(String path, ArchiveFormat format) {
  final lower = path.toLowerCase();
  final existingSuffix = lower.endsWith('.pocket')
      ? '.pocket'
      : lower.endsWith('.zip')
      ? '.zip'
      : null;
  final stem = existingSuffix == null
      ? path
      : path.substring(0, path.length - existingSuffix.length);
  return '$stem.${format.extension}';
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    this.adapter,
    this.themeMode = ThemeMode.system,
    this.onThemeModeChanged,
  });

  final DeviceAdapter? adapter;
  final ThemeMode themeMode;
  final ValueChanged<ThemeMode>? onThemeModeChanged;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late DeviceAdapter _adapter;
  final PocketArchiveService _archiveService = PocketArchiveService();
  List<DeviceInfo> _devices = const [];
  DeviceInfo? _selectedDevice;
  List<AppSelection> _apps = const [];
  LoadedArchive? _loadedArchive;
  final Map<String, Set<ArtifactType>> _restoreSelection = {};
  JobProgress? _jobProgress;
  String? _discoveryMessage;
  String? _adbExecutable;
  String? _searchQuery;
  bool _busy = false;
  bool _loadingApps = false;
  bool _androidInventoryConsent = false;
  bool _rootBackupEnabled = false;
  bool _rootBackupPreference = false;
  bool _rootPreferenceLoaded = false;
  int _selectedTabIndex = 0;

  int get _selectedAppCount =>
      _apps.where((item) => item.selectedForBackup).length;
  int get _selectedRestoreCount => _restoreSelection.values
      .where((artifacts) => artifacts.isNotEmpty)
      .length;
  int get _selectedRestoreArtifactCount => _restoreSelection.values.fold(
    0,
    (count, artifacts) => count + artifacts.length,
  );

  bool get _rootModeActive =>
      _rootBackupEnabled && _selectedDevice?.hasVerifiedRoot == true;

  @override
  void initState() {
    super.initState();
    _adapter = widget.adapter ?? createDeviceAdapter();
    unawaited(_loadRootBackupPreference());
    unawaited(_refreshDevices());
  }

  @override
  void dispose() {
    final archive = _loadedArchive;
    if (archive != null) unawaited(archive.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final width = media.size.width;
    final compact = width < 920;
    final useNavigationRail =
        width >= 900 ||
        (media.orientation == Orientation.landscape && width >= 700);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1280),
            child: Row(
              children: [
                if (useNavigationRail)
                  NavigationRail(
                    backgroundColor: context._surface,
                    selectedIndex: _selectedTabIndex,
                    labelType: NavigationRailLabelType.all,
                    groupAlignment: -0.65,
                    onDestinationSelected: (index) =>
                        setState(() => _selectedTabIndex = index),
                    destinations: const [
                      NavigationRailDestination(
                        icon: Icon(Icons.home_outlined),
                        selectedIcon: Icon(Icons.home_rounded),
                        label: Text('Overview'),
                      ),
                      NavigationRailDestination(
                        icon: Icon(Icons.backup_outlined),
                        selectedIcon: Icon(Icons.backup_rounded),
                        label: Text('Backup'),
                      ),
                      NavigationRailDestination(
                        icon: Icon(Icons.restore_outlined),
                        selectedIcon: Icon(Icons.restore_rounded),
                        label: Text('Restore'),
                      ),
                      NavigationRailDestination(
                        icon: Icon(Icons.folder_outlined),
                        selectedIcon: Icon(Icons.folder_rounded),
                        label: Text('Data'),
                      ),
                      NavigationRailDestination(
                        icon: Icon(Icons.settings_outlined),
                        selectedIcon: Icon(Icons.settings_rounded),
                        label: Text('Settings'),
                      ),
                    ],
                  ),
                Expanded(
                  child: Column(
                    children: [
                      _buildHeader(compact),
                      Expanded(
                        child: SingleChildScrollView(
                          padding: EdgeInsets.fromLTRB(
                            compact ? 16 : 32,
                            8,
                            compact ? 16 : 32,
                            24,
                          ),
                          child: _buildTabContent(compact),
                        ),
                      ),
                      if (_showActionBar) _buildActionBar(compact),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      bottomNavigationBar: useNavigationRail
          ? null
          : NavigationBar(
              selectedIndex: _selectedTabIndex,
              onDestinationSelected: (index) =>
                  setState(() => _selectedTabIndex = index),
              destinations: const [
                NavigationDestination(
                  icon: Icon(Icons.home_outlined),
                  selectedIcon: Icon(Icons.home_rounded),
                  label: 'Overview',
                ),
                NavigationDestination(
                  icon: Icon(Icons.backup_outlined),
                  selectedIcon: Icon(Icons.backup_rounded),
                  label: 'Backup',
                ),
                NavigationDestination(
                  icon: Icon(Icons.restore_outlined),
                  selectedIcon: Icon(Icons.restore_rounded),
                  label: 'Restore',
                ),
                NavigationDestination(
                  icon: Icon(Icons.folder_outlined),
                  selectedIcon: Icon(Icons.folder_rounded),
                  label: 'Data',
                ),
                NavigationDestination(
                  icon: Icon(Icons.settings_outlined),
                  selectedIcon: Icon(Icons.settings_rounded),
                  label: 'Settings',
                ),
              ],
            ),
    );
  }

  bool get _showActionBar => switch (_selectedTabIndex) {
    1 => _selectedAppCount > 0,
    2 => _loadedArchive != null && _selectedRestoreCount > 0,
    _ => false,
  };

  Widget _buildTabContent(bool compact) {
    switch (_selectedTabIndex) {
      case 0:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildIntro(compact),
            const SizedBox(height: 18),
            _buildDeviceCard(compact),
            const SizedBox(height: 16),
            _buildOverviewStatus(),
            const SizedBox(height: 16),
            _buildSafetyNote(compact),
            const SizedBox(height: 14),
            _buildFooter(context),
          ],
        );
      case 1:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildInventoryCard(compact),
            const SizedBox(height: 12),
            _buildBackupScopeNote(),
          ],
        );
      case 2:
        final archive = _loadedArchive;
        return archive == null
            ? _buildRestoreEmptyCard()
            : _buildRestoreCard(archive, compact);
      case 3:
        return _buildDataManagementTab(compact);
      case 4:
        return _buildSettingsTab(compact);
      default:
        return const SizedBox.shrink();
    }
  }

  Widget _buildOverviewStatus() {
    final device = _selectedDevice;
    final ready = device?.isReady == true;
    return _SectionCard(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Row(
          children: [
            _SectionIcon(
              icon: ready
                  ? Icons.check_circle_outline_rounded
                  : Icons.usb_rounded,
              color: context._softGreen,
              foreground: context._leaf,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    ready ? 'Ready to back up' : 'Connect a device to begin',
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  Text(
                    ready
                        ? 'APK files${device!.capabilities.androidManagedBackup ? ' · legacy .ab available' : ''}'
                        : 'USB or wireless ADB',
                    style: TextStyle(fontSize: 12, color: context._mutedInk),
                  ),
                ],
              ),
            ),
            if (ready)
              TextButton(
                onPressed: () => setState(() => _selectedTabIndex = 1),
                child: const Text('Back up'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildBackupScopeNote() {
    final supportsManagedBackup =
        _selectedDevice?.capabilities.androidManagedBackup == true;
    return InlineNotice(
      message: _rootModeActive
          ? 'Root mode adds direct Private and app-specific Shared data choices. .ab remains an independent Android-managed fallback and may be incomplete.'
          : supportsManagedBackup
          ? '${Platform.isAndroid ? 'Shizuku' : 'Desktop ADB'} can request a legacy .ab backup. Android and each app decide what is included; results may be empty or partial, especially on Android 12+.'
          : Platform.isAndroid
          ? 'APK and split APK files are supported here. Grant Shizuku permission to request Android-managed .ab backups on-device. Verify root and enable it in Settings for direct app-data backup.'
          : 'APK and split APK files are supported here. Desktop ADB can also request legacy .ab backups. Verify su root and enable it in Settings for direct app-data backup.',
      isError: false,
    );
  }

  Widget _buildRestoreEmptyCard() {
    return _SectionCard(
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionIcon(
              icon: Icons.restore_rounded,
              color: Color(0xFFE9ECF7),
              foreground: Color(0xFF56659B),
            ),
            const SizedBox(height: 14),
            const Text(
              'Restore an archive',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 4),
            Text(
              Platform.isAndroid
                  ? 'Open a .pocket or .zip file, then choose which APKs or legacy .ab backups to restore.'
                  : 'Open a .pocket or .zip file, then choose which APKs to install.',
              style: TextStyle(fontSize: 12, color: context._mutedInk),
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: _busy ? null : () => _openArchive(),
                  icon: const Icon(Icons.folder_open_rounded),
                  label: const Text('Open archive'),
                ),
                OutlinedButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _openArchive(verifyOnly: true),
                  icon: const Icon(Icons.fact_check_outlined),
                  label: const Text('Verify archive'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDataManagementTab(bool compact) {
    final device = _selectedDevice;
    final capabilities = device?.capabilities;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionCard(
          child: Padding(
            padding: EdgeInsets.all(compact ? 16 : 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Data management',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 4),
                Text(
                  'What Pocket Archive can save',
                  style: TextStyle(fontSize: 12, color: context._mutedInk),
                ),
                const SizedBox(height: 12),
                _DataTypeStatus(
                  title: 'APK files and splits',
                  detail: 'Included when selected',
                  available: capabilities?.apkBackup == true,
                ),
                _DataTypeStatus(
                  title: 'Shared files',
                  detail: _rootModeActive
                      ? 'App-specific Android/data, obb, and media folders; all shared storage is not included.'
                      : 'Enable verified root mode in Settings to show this option.',
                  available:
                      _rootModeActive &&
                      capabilities?.sharedExternalFiles == true,
                ),
                _DataTypeStatus(
                  title: 'Android-managed backup (.ab)',
                  detail: capabilities?.androidManagedBackup == true
                      ? 'Available via ${Platform.isAndroid ? 'Shizuku' : 'desktop ADB'}; Android and each app control the contents.'
                      : Platform.isAndroid
                      ? 'Supported .ab format; requires a running Shizuku service and permission on this device.'
                      : 'Supported .ab format; requires a connected Android device via desktop ADB.',
                  available: capabilities?.androidManagedBackup == true,
                ),
                _DataTypeStatus(
                  title: 'Private app data',
                  detail: _rootModeActive
                      ? 'Credential- and device-protected app data copied directly with root.'
                      : 'Enable verified root mode in Settings to show this option.',
                  available:
                      _rootModeActive && capabilities?.privateAppData == true,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        _SectionCard(
          child: Padding(
            padding: EdgeInsets.all(compact ? 16 : 22),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _SectionIcon(
                  icon: Icons.lock_outline_rounded,
                  color: context._softGreen,
                  foreground: context._leaf,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Archive security',
                        style: TextStyle(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Choose .pocket or ZIP format, each encrypted or unencrypted.',
                        style: TextStyle(
                          fontSize: 12,
                          color: context._mutedInk,
                        ),
                      ),
                      if (_loadedArchive != null) ...[
                        const SizedBox(height: 8),
                        Text(
                          'Open: ${_loadedArchive!.file.uri.pathSegments.last}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: context._mutedInk,
                          ),
                        ),
                        TextButton(
                          onPressed: () =>
                              setState(() => _selectedTabIndex = 2),
                          child: const Text('Manage restore selection'),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        _SectionCard(
          child: Padding(
            padding: EdgeInsets.all(compact ? 16 : 22),
            child: Row(
              children: [
                _SectionIcon(
                  icon: Icons.transform_rounded,
                  color: context._warmYellow,
                  foreground: const Color(0xFF687421),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Convert archive',
                        style: TextStyle(fontWeight: FontWeight.w800),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Convert between .pocket and ZIP, with a new encryption choice. The source file stays unchanged.',
                        style: TextStyle(
                          fontSize: 12,
                          color: context._mutedInk,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: _busy ? null : _convertArchive,
                  icon: const Icon(Icons.swap_horiz_rounded),
                  label: const Text('Convert'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildHeader(bool compact) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        compact ? 16 : 32,
        18,
        compact ? 16 : 32,
        16,
      ),
      child: Row(
        children: [
          Container(
            key: const ValueKey('header-logo-container'),
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: const Color(0xFF183331),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Icon(
              Icons.inventory_2_rounded,
              color: Color(0xFFDDF08B),
              size: 22,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              'Pocket Archive',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                letterSpacing: -0.4,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            decoration: BoxDecoration(
              color: context._softGreen,
              borderRadius: BorderRadius.circular(30),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.folder_open_rounded, size: 15, color: context._leaf),
                if (!compact) ...[
                  const SizedBox(width: 6),
                  Text(
                    'LOCAL',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: context._leaf,
                      letterSpacing: .4,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildIntro(bool compact) {
    return Container(
      padding: EdgeInsets.all(compact ? 20 : 26),
      decoration: BoxDecoration(
        color: context._brand,
        borderRadius: BorderRadius.circular(24),
        gradient: const LinearGradient(
          colors: [Color(0xFF183331), Color(0xFF24463D)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0x24DDF08B),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: const Text(
                    'SELECTIVE APK BACKUPS',
                    style: TextStyle(
                      color: Color(0xFFDDF08B),
                      fontSize: 9,
                      fontWeight: FontWeight.w800,
                      letterSpacing: .6,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  compact
                      ? 'Back up your apps.'
                      : 'Back up the apps you care about.',
                  style: TextStyle(
                    fontSize: compact ? 22 : 27,
                    height: 1.12,
                    fontWeight: FontWeight.w800,
                    color: Colors.white,
                    letterSpacing: -.6,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Encrypted Pocket or interoperable ZIP archives, stored locally.',
                  style: TextStyle(
                    color: Color(0xFFC6D6CF),
                    fontSize: 13,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
          if (!compact) ...[
            const SizedBox(width: 24),
            Container(
              width: 88,
              height: 88,
              decoration: BoxDecoration(
                color: const Color(0x1FFFFFFF),
                borderRadius: BorderRadius.circular(26),
                border: Border.all(color: const Color(0x36FFFFFF)),
              ),
              child: const Icon(
                Icons.shield_moon_rounded,
                color: Color(0xFFDDF08B),
                size: 44,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDeviceCard(bool compact) {
    final device = _selectedDevice;
    return _SectionCard(
      child: Padding(
        padding: EdgeInsets.all(compact ? 17 : 22),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _SectionIcon(
                  icon: Icons.usb_rounded,
                  color: context._softGreen,
                  foreground: context._leaf,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'Device connection',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      SizedBox(height: 2),
                      Text(
                        Platform.isAndroid
                            ? _androidConnectionSummary(device)
                            : 'USB or wireless ADB',
                        style: TextStyle(
                          fontSize: 12,
                          color: context._mutedInk,
                        ),
                      ),
                    ],
                  ),
                ),
                _buildConnectionMenu(device),
                if (!compact)
                  OutlinedButton.icon(
                    onPressed: () => setState(() => _selectedTabIndex = 4),
                    icon: const Icon(Icons.settings_outlined, size: 17),
                    label: const Text('Settings'),
                  ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  onPressed: _busy ? null : _refreshDevices,
                  tooltip: 'Refresh devices',
                  icon: _busy && _jobProgress?.status == JobStatus.discovering
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
            const SizedBox(height: 18),
            if (device == null)
              _buildNoDevice(compact)
            else
              _buildDeviceDetails(device, compact),
            if (_discoveryMessage != null && _devices.isEmpty) ...[
              const SizedBox(height: 12),
              InlineNotice(message: _discoveryMessage!, isError: false),
            ],
            if (_jobProgress case final progress?
                when progress.status == JobStatus.discovering ||
                    progress.status == JobStatus.listing) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: progress.fraction),
              const SizedBox(height: 6),
              Text(
                progress.message,
                style: TextStyle(fontSize: 12, color: context._mutedInk),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildNoDevice(bool compact) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: context._softSurface,
        border: Border.all(color: context._line),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: context._surface,
              borderRadius: BorderRadius.circular(13),
            ),
            child: Icon(Icons.phone_android_rounded, color: context._mutedInk),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'No Android device connected',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                SizedBox(height: 3),
                Text(
                  'Connect by USB and approve on your phone.',
                  style: TextStyle(fontSize: 12, color: context._mutedInk),
                ),
              ],
            ),
          ),
          if (!compact)
            TextButton.icon(
              onPressed: () => setState(() => _selectedTabIndex = 4),
              icon: const Icon(Icons.arrow_forward_rounded, size: 17),
              label: const Text('Settings'),
            ),
        ],
      ),
    );
  }

  Widget _buildDeviceDetails(DeviceInfo device, bool compact) {
    final stateColor = switch (device.connectionState) {
      DeviceConnectionState.ready => context._leaf,
      DeviceConnectionState.unauthorized => const Color(0xFFB7791F),
      DeviceConnectionState.offline => const Color(0xFF9A6A63),
      DeviceConnectionState.unavailable => context._mutedInk,
    };
    final modelLine = [
      if (device.androidRelease != null) 'Android ${device.androidRelease}',
      if (device.androidSdk != null) 'API ${device.androidSdk}',
      device.accessModeLabel,
    ].join('  ·  ');
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 13, 12, 13),
      decoration: BoxDecoration(
        color: context._softSurface,
        border: Border.all(color: context._line),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: context._softGreen,
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(Icons.phone_iphone_rounded, color: context._leaf),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        device.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _StatusDot(
                      label: device.connectionLabel,
                      color: stateColor,
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  modelLine.isEmpty ? 'Android device' : modelLine,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: context._mutedInk),
                ),
                if (device.connectionState ==
                    DeviceConnectionState.unauthorized)
                  const Padding(
                    padding: EdgeInsets.only(top: 5),
                    child: Text(
                      'Unlock the phone and approve “Allow USB debugging”.',
                      style: TextStyle(fontSize: 11, color: Color(0xFF99660D)),
                    ),
                  ),
              ],
            ),
          ),
          if (_devices.length > 1)
            DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: device.id,
                icon: const Icon(Icons.expand_more_rounded),
                items: _devices
                    .map(
                      (item) => DropdownMenuItem(
                        value: item.id,
                        child: Text(
                          item.displayName,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    )
                    .toList(),
                onChanged: _busy
                    ? null
                    : (id) {
                        if (id != null) unawaited(_selectDevice(id));
                      },
              ),
            ),
        ],
      ),
    );
  }

  String _androidConnectionSummary(DeviceInfo? device) {
    if (device == null) return 'On-device · Shizuku optional';
    return switch (device.accessMode) {
      DeviceAccessMode.shizukuShell => 'Shizuku shell',
      DeviceAccessMode.shizukuRoot => 'Shizuku root',
      _ => 'On-device · Shizuku optional',
    };
  }

  Widget _buildConnectionMenu(DeviceInfo? device) =>
      PopupMenuButton<_ConnectionChoice>(
        tooltip: 'Connection options',
        icon: const Icon(Icons.expand_more_rounded),
        onSelected: _selectConnection,
        itemBuilder: (context) {
          final items = <PopupMenuEntry<_ConnectionChoice>>[];
          if (Platform.isAndroid) {
            items.add(
              PopupMenuItem(
                value: _ConnectionChoice.onDevice,
                height: 64,
                child: _ConnectionChoiceItem(
                  icon: Icons.phone_android_outlined,
                  title: 'On this device',
                  subtitle: 'Android package manager',
                  selected: device?.accessMode == DeviceAccessMode.onDevice,
                ),
              ),
            );
          }
          items.add(
            PopupMenuItem(
              value: _ConnectionChoice.shizuku,
              enabled: Platform.isAndroid || device?.shizukuAvailable == true,
              height: 68,
              child: _ConnectionChoiceItem(
                icon: Icons.admin_panel_settings_outlined,
                title: 'Shizuku',
                subtitle: !Platform.isAndroid
                    ? device?.shizukuAvailable == true
                          ? 'Available · permission required'
                          : 'Use the Android app on the phone'
                    : device?.shizukuPermissionGranted == true
                    ? 'Connected · shell-level access'
                    : device?.shizukuAvailable == true
                    ? 'Available · permission required'
                    : 'Start Shizuku to connect',
                selected:
                    device?.accessMode == DeviceAccessMode.shizukuShell ||
                    device?.accessMode == DeviceAccessMode.shizukuRoot,
              ),
            ),
          );
          items.add(
            PopupMenuItem(
              value: _ConnectionChoice.desktopAdb,
              height: 64,
              child: _ConnectionChoiceItem(
                icon: Icons.usb_rounded,
                title: 'USB / wireless ADB',
                subtitle: Platform.isAndroid
                    ? 'Connect from the desktop app'
                    : 'Connect from this computer',
                selected: !Platform.isAndroid,
              ),
            ),
          );
          if (!Platform.isAndroid && device?.isReady == true) {
            items.add(
              const PopupMenuItem(
                value: _ConnectionChoice.checkRoot,
                height: 64,
                child: _ConnectionChoiceItem(
                  icon: Icons.admin_panel_settings_outlined,
                  title: 'Check su root',
                  subtitle: 'Test elevated ADB access',
                  selected: false,
                ),
              ),
            );
          }
          return items;
        },
      );

  Future<void> _selectConnection(_ConnectionChoice choice) async {
    final device = _selectedDevice;
    switch (choice) {
      case _ConnectionChoice.onDevice:
        _showMessage(
          'On-device inventory uses Android’s package manager. Shizuku is optional.',
        );
        return;
      case _ConnectionChoice.shizuku:
        if (!Platform.isAndroid && device?.shizukuAvailable != true) {
          _showMessage(
            'Shizuku is used by Pocket Archive on Android, not as a desktop ADB connection.',
          );
          return;
        }
        if (device?.shizukuPermissionGranted == true) {
          _showMessage(
            device?.capabilities.androidManagedBackup == true
                ? 'Shizuku is connected. Best-effort Android-managed .ab backup and restore are enabled; arbitrary private app data is not.'
                : 'Shizuku is connected, but its backend UID is not supported for .ab operations. APK backups remain available.',
          );
        } else {
          await _requestShizuku();
        }
        return;
      case _ConnectionChoice.desktopAdb:
        _showMessage(
          Platform.isAndroid
              ? 'USB and wireless ADB connect from the desktop app; this Android app manages the phone it runs on.'
              : 'ADB is active on this computer. Connect by USB or pair wireless debugging, then refresh devices.',
        );
        return;
      case _ConnectionChoice.checkRoot:
        if (device != null) await _checkRoot(device);
        return;
    }
  }

  Widget _buildInventoryCard(bool compact) {
    final device = _selectedDevice;
    final ready = device?.isReady == true;
    final availableArtifacts = device == null
        ? const <ArtifactType>{}
        : _availableBackupArtifacts(device);
    final filteredApps = _apps
        .where((selection) {
          final query = _searchQuery?.trim().toLowerCase() ?? '';
          return query.isEmpty ||
              selection.app.label.toLowerCase().contains(query) ||
              selection.app.packageName.toLowerCase().contains(query);
        })
        .toList(growable: false);
    final visibleSelectedCount = filteredApps
        .where((selection) => selection.selectedForBackup)
        .length;
    final artifactBulkSelectors = ArtifactType.values
        .where(availableArtifacts.contains)
        .map((artifact) {
          final eligibleApps = filteredApps
              .where(
                (selection) =>
                    selection.availableBackupArtifacts.contains(artifact),
              )
              .toList(growable: false);
          final selectedCount = eligibleApps
              .where(
                (selection) => selection.backupArtifacts.contains(artifact),
              )
              .length;
          final bool? value = eligibleApps.isEmpty || selectedCount == 0
              ? false
              : selectedCount == eligibleApps.length
              ? true
              : null;
          return Expanded(
            child: _ArtifactBulkCheckbox(
              artifact: artifact,
              value: value,
              enabled: !_busy && eligibleApps.isNotEmpty,
              onChanged: (selected) =>
                  _setArtifactForApps(eligibleApps, artifact, selected),
            ),
          );
        })
        .toList(growable: false);

    return _SectionCard(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          compact ? 15 : 22,
          compact ? 17 : 22,
          compact ? 15 : 22,
          18,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _SectionIcon(
                  icon: Icons.apps_rounded,
                  color: context._warmYellow,
                  foreground: Color(0xFF687421),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Apps & data',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        ready
                            ? '${_apps.length} apps'
                            : 'Connect a device to browse apps',
                        style: TextStyle(
                          fontSize: 12,
                          color: context._mutedInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (ready && _apps.isNotEmpty) ...[
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Select types for visible apps',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: context._mutedInk,
                  ),
                ),
              ),
              const SizedBox(height: 3),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: context._raisedSurface,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(children: artifactBulkSelectors),
              ),
              const SizedBox(height: 10),
              TextField(
                onChanged: (value) => setState(() => _searchQuery = value),
                decoration: const InputDecoration(
                  hintText: 'Search apps',
                  prefixIcon: Icon(Icons.search_rounded),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 7),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: context._raisedSurface,
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 16,
                      color: context._mutedInk,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Unavailable data types are disabled.',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: context._mutedInk,
                        ),
                      ),
                    ),
                    Text(
                      '$visibleSelectedCount/${filteredApps.length} selected',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: context._leaf,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              if (filteredApps.isEmpty)
                Padding(
                  padding: EdgeInsets.all(28),
                  child: Center(
                    child: Text(
                      'No apps match that search.',
                      style: TextStyle(color: context._mutedInk),
                    ),
                  ),
                )
              else
                ListView.separated(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: filteredApps.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 3),
                  itemBuilder: (context, index) {
                    final selection = filteredApps[index];
                    return _AppSelectionTile(
                      selection: selection,
                      capabilities: device!.capabilities,
                      onBackupChanged: (artifact, selected) =>
                          _setBackupArtifact(
                            selection.app.packageName,
                            artifact,
                            selected,
                          ),
                    );
                  },
                ),
            ] else if (_loadingApps)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 34),
                child: Center(child: CircularProgressIndicator()),
              )
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: Center(
                  child: Column(
                    children: [
                      Icon(
                        ready
                            ? Icons.inbox_outlined
                            : Icons.phone_android_rounded,
                        size: 34,
                        color: const Color(0xFF9AA99F),
                      ),
                      const SizedBox(height: 9),
                      Text(
                        ready
                            ? Platform.isAndroid && !_androidInventoryConsent
                                  ? 'Review local inventory access before listing apps.'
                                  : 'No third-party apps found.'
                            : 'Your app inventory will appear here after connecting.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: context._mutedInk),
                      ),
                      if (ready)
                        TextButton(
                          onPressed: _loadApps,
                          child: Text(
                            Platform.isAndroid && !_androidInventoryConsent
                                ? 'Review and load apps'
                                : 'Refresh app list',
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildRestoreCard(LoadedArchive archive, bool compact) {
    final manifest = archive.manifest;
    final target = _selectedDevice;
    final appEntries = manifest.apps;
    final archiveArtifacts = ArtifactType.values
        .where(
          (artifact) => appEntries.any(
            (entry) =>
                entry.assets.any((asset) => asset.artifactType == artifact),
          ),
        )
        .toList(growable: false);
    final eligibleByArtifact = <ArtifactType, List<ArchiveManifestApp>>{
      for (final artifact in archiveArtifacts)
        artifact: appEntries
            .where(
              (entry) =>
                  entry.assets.any((asset) => asset.artifactType == artifact) &&
                  _canRestoreArtifact(artifact),
            )
            .toList(growable: false),
    };
    final canRestore = eligibleByArtifact.values.any(
      (entries) => entries.isNotEmpty,
    );
    final archiveHasAndroidBackups = archiveArtifacts.contains(
      ArtifactType.androidManagedBackup,
    );
    final archiveHasRootData = archiveArtifacts.any(
      (artifact) =>
          artifact == ArtifactType.privateAppData ||
          artifact == ArtifactType.sharedExternalFiles,
    );
    return _SectionCard(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          compact ? 15 : 22,
          compact ? 17 : 22,
          compact ? 15 : 22,
          18,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const _SectionIcon(
                  icon: Icons.unarchive_rounded,
                  color: Color(0xFFE9ECF7),
                  foreground: Color(0xFF56659B),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Restore from archive',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        '${archive.file.uri.pathSegments.last} · ${appEntries.length} app entries · partial archive',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: context._mutedInk,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Close archive',
                  onPressed: _busy ? null : _closeArchive,
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 13),
            InlineNotice(
              message: archiveHasRootData
                  ? 'Choose artifacts per app below. Direct root-data restore needs verified root enabled in Settings, replaces selected data folders, and may not restore device-bound keys. APK and .ab artifacts can be selected independently.'
                  : archiveHasAndroidBackups
                  ? 'Choose APK and .ab artifacts independently per app. Legacy .ab restore is Android-managed, best-effort, may replace app data, requires the app to be installed, and asks for confirmation.'
                  : 'Choose APKs per app. APK installation does not restore app data, tokens, or device-bound keys.',
              isError: false,
            ),
            const SizedBox(height: 8),
            if (archiveArtifacts.isNotEmpty) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  'Select artifact types for apps',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: context._mutedInk,
                  ),
                ),
              ),
              const SizedBox(height: 3),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                decoration: BoxDecoration(
                  color: context._raisedSurface,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    for (final artifact in archiveArtifacts)
                      Expanded(
                        child: _ArtifactBulkCheckbox(
                          artifact: artifact,
                          keyPrefix: 'restore-bulk-artifact',
                          value: _restoreBulkValue(
                            eligibleByArtifact[artifact] ?? const [],
                            artifact,
                          ),
                          enabled:
                              !_busy &&
                              (eligibleByArtifact[artifact]?.isNotEmpty ==
                                  true),
                          onChanged: (selected) => _setRestoreArtifactForApps(
                            eligibleByArtifact[artifact] ?? const [],
                            artifact,
                            selected,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                canRestore
                    ? 'Unavailable artifact types stay visible but disabled for this device.'
                    : target == null
                    ? 'Connect a device to see which archived items it can restore.'
                    : 'No archived artifact type is currently restorable on this device.',
                style: TextStyle(fontSize: 10, color: context._mutedInk),
              ),
            ],
            const SizedBox(height: 5),
            if (appEntries.isEmpty)
              Padding(
                padding: EdgeInsets.all(20),
                child: Text(
                  'This archive contains no app entries.',
                  style: TextStyle(color: context._mutedInk),
                ),
              )
            else
              ...appEntries.map(
                (entry) => _RestoreSelectionTile(
                  entry: entry,
                  selectedArtifacts:
                      _restoreSelection[entry.packageName] ?? const {},
                  enabledArtifacts: ArtifactType.values
                      .where(
                        (artifact) =>
                            entry.assets.any(
                              (asset) => asset.artifactType == artifact,
                            ) &&
                            _canRestoreArtifact(artifact),
                      )
                      .toSet(),
                  unavailableReason: _restoreArtifactUnavailableReason,
                  onChanged: (artifact, selected) => _toggleRestoreArtifact(
                    entry.packageName,
                    artifact,
                    selected,
                  ),
                ),
              ),
            if (manifest.sourceDevice['model'] != null) ...[
              const SizedBox(height: 12),
              Text(
                'Created ${_formatDate(manifest.createdAt)} from ${manifest.sourceDevice['model']} · ${archive.format.label} · ${archive.encrypted
                    ? archive.format == ArchiveFormat.zip
                          ? 'WinZip AES-256 encrypted'
                          : 'AES-256-GCM encrypted'
                    : 'unencrypted'}',
                style: TextStyle(fontSize: 10, color: context._mutedInk),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSafetyNote(bool compact) => const InlineNotice(
    message: 'Desktop ADB and authorized on-device Shizuku can request best-effort Android-managed .ab backups. Android and each app may omit data. This is not arbitrary private app-data access; Shizuku shell is not root.',
    isError: false,
  );

  Widget _buildFooter(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Center(
      child: Text(
        'Local · You control encryption · No account',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 10, color: context._mutedInk),
      ),
    ),
  );

  Widget _buildActionBar(bool compact) {
    final hasBackup = _selectedTabIndex == 1 && _selectedAppCount > 0;
    final hasRestore =
        _selectedTabIndex == 2 &&
        _loadedArchive != null &&
        _selectedRestoreCount > 0;
    final deviceCanRestore = _restoreSelection.values
        .expand((artifacts) => artifacts)
        .any(_canRestoreArtifact);
    final selectedRestoreHasNonApk = _restoreSelection.values
        .expand((artifacts) => artifacts)
        .any((artifact) => artifact != ArtifactType.apk);
    return Container(
      padding: EdgeInsets.fromLTRB(
        compact ? 16 : 32,
        12,
        compact ? 16 : 32,
        14,
      ),
      decoration: BoxDecoration(
        color: context._surface,
        border: Border(top: BorderSide(color: context._line)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              hasBackup
                  ? '$_selectedAppCount selected'
                  : hasRestore
                  ? '$_selectedRestoreCount app${_selectedRestoreCount == 1 ? '' : 's'} · '
                        '$_selectedRestoreArtifactCount artifact${_selectedRestoreArtifactCount == 1 ? '' : 's'} selected'
                  : '',
              style: TextStyle(
                fontSize: 12,
                color: context._mutedInk,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (hasBackup)
            FilledButton.icon(
              onPressed: _busy ? null : _createBackup,
              icon: const Icon(Icons.lock_rounded, size: 18),
              label: Text(compact ? 'Back up' : 'Create backup'),
            )
          else if (hasRestore)
            FilledButton.icon(
              onPressed: _busy || !deviceCanRestore ? null : _restoreApps,
              icon: const Icon(Icons.install_mobile_rounded, size: 18),
              label: Text(
                compact
                    ? 'Restore'
                    : selectedRestoreHasNonApk
                    ? 'Restore selected'
                    : 'Install selected APKs',
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _refreshDevices() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _jobProgress = JobProgress(
        status: JobStatus.discovering,
        message: 'Looking for Android devices…',
      );
      _discoveryMessage = null;
    });
    try {
      final discovery = await _adapter.discover();
      final previousId = _selectedDevice?.id;
      final chosen =
          discovery.devices
              .where((device) => device.id == previousId)
              .firstOrNull ??
          discovery.devices.where((device) => device.isReady).firstOrNull ??
          discovery.devices.firstOrNull;
      setState(() {
        _devices = discovery.devices;
        _discoveryMessage = discovery.message;
        _adbExecutable = discovery.adbExecutable ?? _adbExecutable;
        _selectedDevice = chosen;
        if (_rootPreferenceLoaded) {
          _rootBackupEnabled =
              _rootBackupPreference && chosen?.hasVerifiedRoot == true;
          if (!_rootBackupEnabled) _removeRootRestoreSelections();
        }
        if (chosen == null || !chosen.isReady) {
          _apps = const [];
        } else {
          final availableArtifacts = _availableBackupArtifacts(chosen);
          _apps = _apps
              .map(
                (selection) =>
                    selection.withAvailableBackupArtifacts(availableArtifacts),
              )
              .toList(growable: false);
        }
      });
      if (chosen?.isReady == true &&
          (_apps.isEmpty || chosen!.id != previousId)) {
        await _loadApps();
      }
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _selectDevice(String id) async {
    final device = _devices.where((item) => item.id == id).firstOrNull;
    if (device == null) return;
    setState(() {
      _selectedDevice = device;
      _apps = const [];
      _searchQuery = null;
      _rootBackupEnabled =
          _rootPreferenceLoaded &&
          _rootBackupPreference &&
          device.hasVerifiedRoot;
      if (!_rootBackupEnabled) _removeRootRestoreSelections();
    });
    if (device.isReady) await _loadApps();
  }

  Future<void> _loadApps() async {
    final device = _selectedDevice;
    if (device == null || !device.isReady || _loadingApps) return;
    if (Platform.isAndroid && !_androidInventoryConsent) {
      final consent = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Read the local app inventory?'),
          content: const Text(
            'Android requires broad package visibility to show installed user apps. Pocket Archive reads labels and version details on this phone only; the inventory is not uploaded or included in an archive. Only the backup artifacts you select are requested.',
            style: TextStyle(fontSize: 13, height: 1.4),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Not now'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Continue'),
            ),
          ],
        ),
      );
      if (consent != true || !mounted) return;
      _androidInventoryConsent = true;
    }
    setState(() {
      _loadingApps = true;
      _jobProgress = const JobProgress(
        status: JobStatus.listing,
        message: 'Reading installed apps…',
      );
    });
    try {
      final apps = await _adapter.listApps(device);
      setState(() {
        _apps = apps
            .map(
              (app) => AppSelection(
                app: app,
                availableBackupArtifacts: _availableBackupArtifacts(device),
              ),
            )
            .toList(growable: false);
      });
      if (Platform.isAndroid) {
        _showMessage(
          'Only apps visible to Android’s package manager are listed. Your inventory stays on this device.',
        );
      }
    } on Object catch (error) {
      setState(() => _apps = const []);
      if (mounted) _showMessage(_conciseError(error), isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _loadingApps = false;
          _jobProgress = null;
        });
      }
    }
  }

  Set<ArtifactType> _availableBackupArtifacts(DeviceInfo device) => {
    for (final artifact in ArtifactType.values)
      if (artifact == ArtifactType.apk && device.capabilities.apkBackup ||
          artifact == ArtifactType.androidManagedBackup &&
              device.capabilities.androidManagedBackup ||
          _rootModeActive &&
              (artifact == ArtifactType.sharedExternalFiles ||
                  artifact == ArtifactType.privateAppData) &&
              device.capabilities.supports(artifact))
        artifact,
  };

  Future<void> _checkRoot(DeviceInfo device) async {
    setState(() {
      _busy = true;
      _jobProgress = const JobProgress(
        status: JobStatus.discovering,
        message: 'Checking root authorization. Approve any superuser prompt on the phone (wait up to 90 seconds)…',
      );
    });
    try {
      final updated = await _adapter.checkRoot(device);
      setState(() {
        _devices = _devices
            .map((item) => item.id == updated.id ? updated : item)
            .toList(growable: false);
        _selectedDevice = updated;
        _rootBackupEnabled =
            _rootPreferenceLoaded &&
            _rootBackupPreference &&
            updated.hasVerifiedRoot;
        if (!updated.hasVerifiedRoot || !_rootBackupEnabled) {
          _removeRootRestoreSelections();
        }
        _refreshBackupArtifactOptions();
      });
      _showMessage(
        updated.hasVerifiedRoot
            ? 'Root access was confirmed (${updated.accessModeLabel}). Enable “Use root for app data” in Settings to show direct Private and Shared choices; .ab remains separate.'
            : 'Root access was not authorized. APK and any supported .ab operations remain available.',
      );
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _requestShizuku() async {
    final device = _selectedDevice;
    if (device?.shizukuAvailable != true) {
      _showMessage(
        'Shizuku is not running on this phone. Start its service, then try again.',
        isError: true,
      );
      return;
    }
    if (device?.shizukuPermissionGranted == true) {
      await _refreshDevices();
      final updated = _selectedDevice;
      _showMessage(
        updated?.capabilities.androidManagedBackup == true
            ? 'Shizuku is connected. Android-managed .ab backup and restore are best-effort; arbitrary private app data is not accessible.'
            : updated?.shizukuPermissionGranted == true
            ? 'Shizuku permission is granted, but its backend UID is not supported for .ab operations. APK backups remain available.'
            : 'Shizuku is not currently connected. APK backups remain available; grant Shizuku permission to request .ab backups.',
      );
      return;
    }
    try {
      await _adapter.requestShizukuPermission();
      await _refreshDevices();
      final updated = _selectedDevice;
      if (updated?.capabilities.androidManagedBackup == true) {
        _showMessage(
          'Connected through ${updated!.accessModeLabel}. Best-effort Android-managed .ab backup and restore are enabled; arbitrary private app data is not accessible.',
        );
      } else if (updated?.shizukuPermissionGranted == true) {
        _showMessage(
          'Shizuku permission is granted, but its backend UID is not supported for .ab operations. APK backups remain available.',
          isError: true,
        );
      } else {
        _showMessage(
          'Shizuku permission was not granted. APK backups remain available; grant Shizuku permission to request .ab backups.',
        );
      }
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
    }
  }

  void _setArtifactForApps(
    List<AppSelection> visibleApps,
    ArtifactType artifact,
    bool selected,
  ) {
    final visiblePackages = visibleApps
        .map((selection) => selection.app.packageName)
        .toSet();
    setState(() {
      _apps = _apps
          .map(
            (item) => visiblePackages.contains(item.app.packageName)
                ? item.withBackupArtifact(artifact, selected)
                : item,
          )
          .toList(growable: false);
    });
  }

  void _setBackupArtifact(
    String packageName,
    ArtifactType artifact,
    bool selected,
  ) {
    setState(() {
      _apps = _apps
          .map(
            (item) => item.app.packageName == packageName
                ? item.withBackupArtifact(artifact, selected)
                : item,
          )
          .toList(growable: false);
    });
  }

  bool _canRestoreArtifact(ArtifactType artifact) {
    final capabilities = _selectedDevice?.capabilities;
    if (capabilities == null) return false;
    return switch (artifact) {
      ArtifactType.apk => capabilities.apkRestore,
      ArtifactType.androidManagedBackup => capabilities.androidManagedRestore,
      ArtifactType.sharedExternalFiles || ArtifactType.privateAppData =>
        BackupCoordinator.rootRestoreEnabled &&
            _rootModeActive &&
            capabilities.supports(artifact),
    };
  }

  String _restoreArtifactUnavailableReason(ArtifactType artifact) {
    final device = _selectedDevice;
    final capabilities = device?.capabilities;
    if (capabilities == null) return 'Connect an Android device to restore.';
    if (artifact == ArtifactType.sharedExternalFiles ||
        artifact == ArtifactType.privateAppData) {
      if (!BackupCoordinator.rootRestoreEnabled) {
        return 'Root-data restore is disabled in this build.';
      }
      if (device?.hasVerifiedRoot != true) {
        return 'Verify root access before restoring root-backed app data.';
      }
      if (!_rootBackupEnabled) {
        return 'Enable “Use root for app data” in Settings to restore this item.';
      }
    }
    return capabilities.reasonUnavailable(artifact);
  }

  bool? _restoreBulkValue(
    List<ArchiveManifestApp> eligibleApps,
    ArtifactType artifact,
  ) {
    if (eligibleApps.isEmpty) return false;
    final selectedCount = eligibleApps
        .where(
          (entry) =>
              _restoreSelection[entry.packageName]?.contains(artifact) == true,
        )
        .length;
    if (selectedCount == 0) return false;
    return selectedCount == eligibleApps.length ? true : null;
  }

  void _setRestoreArtifactForApps(
    List<ArchiveManifestApp> eligibleApps,
    ArtifactType artifact,
    bool selected,
  ) {
    for (final app in eligibleApps) {
      _toggleRestoreArtifact(app.packageName, artifact, selected);
    }
  }

  void _toggleRestoreArtifact(
    String packageName,
    ArtifactType artifact,
    bool selected,
  ) {
    setState(() {
      final artifacts = {...?_restoreSelection[packageName]};
      if (selected) {
        if (_canRestoreArtifact(artifact)) artifacts.add(artifact);
      } else {
        artifacts.remove(artifact);
      }
      if (artifacts.isEmpty) {
        _restoreSelection.remove(packageName);
      } else {
        _restoreSelection[packageName] = artifacts;
      }
    });
  }

  Future<void> _createBackup() async {
    final device = _selectedDevice;
    if (device == null) {
      _showMessage('Connect an Android device first.', isError: true);
      return;
    }
    final protection = await showDialog<_PasswordDialogResult>(
      context: context,
      builder: (context) => const _PasswordDialog(
        confirmPassword: true,
        initialFormat: ArchiveFormat.zip,
      ),
    );
    if (protection == null || !mounted) return;
    final destination = await _chooseBackupDestination(protection.format);
    if (destination == null || !mounted) return;
    final replaceExisting = await destination.exists();
    if (replaceExisting) {
      final replace = await _confirmReplace(destination);
      if (replace != true || !mounted) return;
    }
    setState(() {
      _busy = true;
      _jobProgress = const JobProgress(
        status: JobStatus.copying,
        message: 'Starting secure backup…',
      );
    });
    try {
      final coordinator = BackupCoordinator(
        adapter: _adapter,
        archiveService: _archiveService,
      );
      final summary = await coordinator.createBackup(
        device: device,
        selections: _apps,
        destination: destination,
        password: protection.password,
        format: protection.format,
        replaceExisting: replaceExisting,
        onProgress: _updateProgress,
      );
      if (mounted) await _showBackupResult(summary);
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _jobProgress = null;
        });
      }
    }
  }

  Future<File?> _chooseBackupDestination(ArchiveFormat format) async {
    if (Platform.isAndroid) {
      final directory = await getApplicationDocumentsDirectory();
      final timestamp = DateTime.now().toUtc().toIso8601String().replaceAll(
        ':',
        '-',
      );
      return File(
        '${directory.path}${Platform.pathSeparator}pocket-archive-$timestamp.${format.extension}',
      );
    }
    final location = await getSaveLocation(
      suggestedName:
          'pocket-archive-${DateTime.now().toIso8601String().substring(0, 10)}.${format.extension}',
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Archive', extensions: ['pocket', 'zip']),
      ],
    );
    if (location == null) return null;
    return File(_archivePathWithExtension(location.path, format));
  }

  Future<bool?> _confirmReplace(File file) => showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Replace existing archive?'),
      content: Text(
        '${file.uri.pathSegments.last} already exists. It will be kept until the new archive has been written and verified.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: const Text('Replace'),
        ),
      ],
    ),
  );

  Future<void> _showBackupResult(BackupSummary summary) async {
    final resultAction = await showDialog<_BackupResultAction>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(
          summary.failedApps == 0
              ? Icons.verified_user_outlined
              : Icons.warning_amber_rounded,
          color: summary.failedApps == 0
              ? context._leaf
              : const Color(0xFFAA7617),
        ),
        title: Text(
          summary.failedApps == 0
              ? 'Partial backup created'
              : 'Backup created with omissions',
        ),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${summary.capturedApps} app${summary.capturedApps == 1 ? '' : 's'} · ${summary.apkCount} APK file${summary.apkCount == 1 ? '' : 's'} · ${summary.androidBackupCount} .ab backup${summary.androidBackupCount == 1 ? '' : 's'} · ${summary.rootDataCount} root-data selection${summary.rootDataCount == 1 ? '' : 's'}',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Text(
                  '${summary.archive.encrypted
                      ? summary.archive.format == ArchiveFormat.zip
                            ? 'WinZip AES-256 encrypted ZIP'
                            : 'AES-256-GCM encrypted Pocket archive'
                      : summary.archive.format == ArchiveFormat.zip
                      ? 'Unencrypted standard ZIP'
                      : 'Unencrypted Pocket archive'}. ${summary.rootDataCount > 0 ? 'Direct root data includes app-private and app-specific external files; Android Keystore secrets and device-bound credentials may not transfer, and app files can change during capture. ' : ''}${summary.androidBackupCount > 0 ? 'The .ab files are separate legacy Android-managed backups: Android and each app control their contents, so they may be empty or partial. Android 12+ excludes data for apps targeting API 31+ unless debuggable. ' : ''}${summary.rootDataCount == 0 && summary.androidBackupCount == 0 ? 'This archive contains APKs only; no app data was captured. ' : ''}${summary.archive.encrypted && summary.archive.format == ArchiveFormat.zip ? 'WinZip AES uses a fixed 1,000-iteration PBKDF2 count, so use a long, unique passphrase.' : ''}',
                  style: const TextStyle(fontSize: 13, height: 1.4),
                ),
                const SizedBox(height: 10),
                SelectableText(
                  summary.archive.file.path,
                  style: TextStyle(fontSize: 11, color: context._mutedInk),
                ),
                if (summary.failures.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    'Items with omissions',
                    style: TextStyle(fontWeight: FontWeight.w700),
                  ),
                  ...summary.failures.map(
                    (failure) => Padding(
                      padding: const EdgeInsets.only(top: 5),
                      child: Text(
                        '• $failure',
                        style: const TextStyle(
                          fontSize: 11,
                          color: Color(0xFF8A5148),
                        ),
                      ),
                    ),
                  ),
                ],
                if (Platform.isAndroid) ...[
                  const SizedBox(height: 10),
                  Text(
                    'The ${summary.archive.encrypted ? 'encrypted' : 'unencrypted'} ${summary.archive.format.label} archive is temporarily saved in app storage. Save a copy to Files, Downloads, or an available cloud drive, or share it before uninstalling Pocket Archive.',
                    style: TextStyle(fontSize: 11, color: context._mutedInk),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, _BackupResultAction.done),
            child: const Text('Done'),
          ),
          if (Platform.isAndroid)
            OutlinedButton.icon(
              onPressed: () => Navigator.pop(context, _BackupResultAction.save),
              icon: const Icon(Icons.save_alt_rounded),
              label: const Text('Save to device'),
            ),
          if (Platform.isAndroid)
            FilledButton.icon(
              onPressed: () =>
                  Navigator.pop(context, _BackupResultAction.share),
              icon: const Icon(Icons.ios_share_rounded),
              label: const Text('Share / Export'),
            ),
        ],
      ),
    );
    if (resultAction == _BackupResultAction.share && mounted) {
      try {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(summary.archive.file.path)],
            text: summary.archive.encrypted
                ? 'Encrypted ${summary.archive.format.label} backup. Keep the password separately.'
                : 'Unencrypted ${summary.archive.format.label} backup created with Pocket Archive.',
          ),
        );
      } on Object catch (error) {
        if (mounted) {
          _showMessage(
            'Archive saved, but sharing failed: ${_conciseError(error)}',
            isError: true,
          );
        }
      }
    }
    if (resultAction == _BackupResultAction.save && mounted) {
      try {
        final savedUri = await _archiveExportChannel.invokeMethod<String>(
          'saveArchive',
          {
            'archivePath': summary.archive.file.path,
            'suggestedName': summary.archive.file.uri.pathSegments.last,
          },
        );
        if (savedUri != null && mounted) {
          _showMessage('Archive saved to the selected location.');
        }
      } on Object catch (error) {
        if (mounted) {
          _showMessage(
            'Could not save archive: ${_conciseError(error)}',
            isError: true,
          );
        }
      }
    }
  }

  Future<File?> _chooseConversionDestination(
    File source,
    ArchiveFormat format,
  ) async {
    final sourceName = source.uri.pathSegments.last;
    final lastDot = sourceName.lastIndexOf('.');
    final sourceStem = lastDot > 0
        ? sourceName.substring(0, lastDot)
        : sourceName;
    final suggestedName = '$sourceStem-converted.${format.extension}';
    if (Platform.isAndroid) {
      final directory = await getApplicationDocumentsDirectory();
      return File('${directory.path}${Platform.pathSeparator}$suggestedName');
    }
    final location = await getSaveLocation(
      suggestedName: suggestedName,
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Archive', extensions: ['pocket', 'zip']),
      ],
    );
    if (location == null) return null;
    return File(_archivePathWithExtension(location.path, format));
  }

  Future<void> _convertArchive() async {
    final selected = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Archive', extensions: ['pocket', 'zip']),
      ],
    );
    if (selected == null || !mounted) return;
    final sourceFile = File(selected.path);
    late final bool requiresPassword;
    try {
      requiresPassword = await _archiveService.requiresPassword(sourceFile);
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
      return;
    }
    if (!mounted) return;
    final unlock = requiresPassword
        ? await showDialog<_PasswordDialogResult>(
            context: context,
            builder: (context) => const _PasswordDialog(confirmPassword: false),
          )
        : const _PasswordDialogResult(password: null);
    if (unlock == null || !mounted) return;

    LoadedArchive? sourceArchive;
    setState(() {
      _busy = true;
      _jobProgress = JobProgress(
        status: JobStatus.verifying,
        message: requiresPassword
            ? 'Opening encrypted source archive…'
            : 'Opening source archive…',
      );
    });
    try {
      sourceArchive = await _archiveService.openArchive(
        file: sourceFile,
        password: unlock.password,
        onProgress: _updateProgress,
      );
    } on Object catch (error) {
      if (mounted) {
        final message = error is SecretBoxAuthenticationError
            ? 'Password is incorrect or the archive was damaged.'
            : _conciseError(error);
        _showMessage(message, isError: true);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _jobProgress = null;
        });
      }
    }
    final opened = sourceArchive;
    if (opened == null || !mounted) {
      await opened?.close();
      return;
    }

    try {
      final options = await showDialog<_PasswordDialogResult>(
        context: context,
        builder: (context) => _PasswordDialog(
          confirmPassword: true,
          createTitle: 'Convert archive',
          initialFormat: opened.format == ArchiveFormat.zip
              ? ArchiveFormat.pocket
              : ArchiveFormat.zip,
        ),
      );
      if (options == null || !mounted) return;
      final destination = await _chooseConversionDestination(
        sourceFile,
        options.format,
      );
      if (destination == null || !mounted) return;
      final replaceExisting = await destination.exists();
      if (replaceExisting) {
        final replace = await _confirmReplace(destination);
        if (replace != true || !mounted) return;
      }
      setState(() {
        _busy = true;
        _jobProgress = const JobProgress(
          status: JobStatus.copying,
          message: 'Converting archive…',
        );
      });
      final converted = await _archiveService.convertArchive(
        source: opened,
        destination: destination,
        format: options.format,
        password: options.password,
        replaceExisting: replaceExisting,
        onProgress: _updateProgress,
      );
      if (mounted) await _showConvertedArchiveResult(converted);
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
    } finally {
      await opened.close();
      if (mounted) {
        setState(() {
          _busy = false;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _showConvertedArchiveResult(ArchiveCreateResult archive) async {
    final action = await showDialog<_BackupResultAction>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(Icons.check_circle_outline_rounded, color: context._leaf),
        title: const Text('Archive converted'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${archive.format.label} · ${archive.encrypted ? 'encrypted' : 'not encrypted'}',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                Text(
                  archive.encrypted && archive.format == ArchiveFormat.zip
                      ? 'WinZip AES-256 (AE-2). Use a long, unique passphrase; keep it separate from the archive.'
                      : archive.encrypted
                      ? 'Authenticated AES-256-GCM. Keep the password separate from the archive.'
                      : 'The converted file is unencrypted. Anyone with it can access its contents.',
                  style: const TextStyle(fontSize: 12, height: 1.4),
                ),
                const SizedBox(height: 10),
                SelectableText(
                  archive.file.path,
                  style: TextStyle(fontSize: 11, color: context._mutedInk),
                ),
                if (Platform.isAndroid) ...[
                  const SizedBox(height: 10),
                  Text(
                    'The converted archive is in app storage. Save or share a copy before uninstalling Pocket Archive.',
                    style: TextStyle(fontSize: 11, color: context._mutedInk),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, _BackupResultAction.done),
            child: const Text('Done'),
          ),
          if (Platform.isAndroid)
            OutlinedButton.icon(
              onPressed: () => Navigator.pop(context, _BackupResultAction.save),
              icon: const Icon(Icons.save_alt_rounded),
              label: const Text('Save to device'),
            ),
          if (Platform.isAndroid)
            FilledButton.icon(
              onPressed: () =>
                  Navigator.pop(context, _BackupResultAction.share),
              icon: const Icon(Icons.ios_share_rounded),
              label: const Text('Share / Export'),
            ),
        ],
      ),
    );
    if (action == _BackupResultAction.share && mounted) {
      try {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(archive.file.path)],
            text:
                'Converted ${archive.format.label} archive${archive.encrypted ? ' (encrypted)' : ''}.',
          ),
        );
      } on Object catch (error) {
        if (mounted) {
          _showMessage(
            'Archive converted, but sharing failed: ${_conciseError(error)}',
            isError: true,
          );
        }
      }
    } else if (action == _BackupResultAction.save && mounted) {
      try {
        final savedUri = await _archiveExportChannel.invokeMethod<String>(
          'saveArchive',
          {
            'archivePath': archive.file.path,
            'suggestedName': archive.file.uri.pathSegments.last,
          },
        );
        if (savedUri != null && mounted) {
          _showMessage('Archive saved to the selected location.');
        }
      } on Object catch (error) {
        if (mounted) {
          _showMessage(
            'Could not save archive: ${_conciseError(error)}',
            isError: true,
          );
        }
      }
    }
  }

  Future<void> _openArchive({bool verifyOnly = false}) async {
    final selected = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Archive', extensions: ['pocket', 'zip']),
      ],
    );
    if (selected == null || !mounted) return;
    final archiveFile = File(selected.path);
    late final bool requiresPassword;
    try {
      requiresPassword = await _archiveService.requiresPassword(archiveFile);
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
      return;
    }
    if (!mounted) return;
    final unlock = requiresPassword
        ? await showDialog<_PasswordDialogResult>(
            context: context,
            builder: (context) => const _PasswordDialog(confirmPassword: false),
          )
        : const _PasswordDialogResult(password: null);
    if (unlock == null || !mounted) return;
    setState(() {
      _busy = true;
      _jobProgress = JobProgress(
        status: JobStatus.verifying,
        message: requiresPassword
            ? 'Opening encrypted archive…'
            : 'Opening archive…',
      );
    });
    try {
      final opened = await _archiveService.openArchive(
        file: archiveFile,
        password: unlock.password,
        onProgress: _updateProgress,
      );
      if (verifyOnly || !mounted) {
        try {
          if (verifyOnly) {
            await opened.extractApps(
              const {},
              onProgress: (message) {
                _updateProgress(
                  JobProgress(status: JobStatus.verifying, message: message),
                );
              },
            );
            if (mounted) {
              _showMessage('Archive verified. No device changes were made.');
            }
          }
        } finally {
          await opened.close();
        }
        return;
      }
      final previous = _loadedArchive;
      setState(() {
        _loadedArchive = opened;
        _restoreSelection.clear();
      });
      if (previous != null) await previous.close();
      if (opened.manifest.apps.every((app) => app.assets.isEmpty)) {
        _showMessage(
          'Archive opened, but it contains no restorable app artifacts.',
          isError: true,
        );
      }
    } on Object catch (error) {
      if (mounted) {
        final message = error is SecretBoxAuthenticationError
            ? 'Password is incorrect or the archive was damaged. No files were restored.'
            : _conciseError(error);
        _showMessage(message, isError: true);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _restoreApps() async {
    final device = _selectedDevice;
    final archive = _loadedArchive;
    if (device == null || archive == null || _restoreSelection.isEmpty) return;
    final selectedTypes = _restoreSelection.values
        .expand((types) => types)
        .toSet();
    final includesAndroidBackups = selectedTypes.contains(
      ArtifactType.androidManagedBackup,
    );
    final includesApks = selectedTypes.contains(ArtifactType.apk);
    final includesRootData =
        selectedTypes.contains(ArtifactType.privateAppData) ||
        selectedTypes.contains(ArtifactType.sharedExternalFiles);
    final apkRestoreAvailable = device.capabilities.apkRestore;
    final proceed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          includesRootData || includesAndroidBackups
              ? 'Restore selected archive items?'
              : 'Install selected APKs?',
        ),
        content: Text(
          '${includesApks
              ? apkRestoreAvailable
                    ? 'Selected APKs will be installed first. Android may ask you to confirm each app and may reject mismatched signatures or downgrades. '
                    : 'APK installation is unavailable on this connection, so selected apps must already be installed. '
              : ''}${includesAndroidBackups ? 'Selected .ab files are opaque Android-managed backups; Android may omit or reject data and will ask for confirmation. Restore only trusted archives. ' : ''}${includesRootData ? 'Selected root data will replace matching app data folders and restore their files with the target app’s ownership and current SELinux labels. This can overwrite existing data, and device-bound secrets may not transfer. ' : ''}Only the artifact types checked in the list will be restored.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    );
    if (proceed != true || !mounted) return;
    setState(() {
      _busy = true;
      _jobProgress = const JobProgress(
        status: JobStatus.restoring,
        message: 'Preparing selected archive items…',
      );
    });
    try {
      final summary = await BackupCoordinator(adapter: _adapter).restoreApps(
        device: device,
        archive: archive,
        selectedArtifacts: {
          for (final entry in _restoreSelection.entries)
            entry.key: Set.of(entry.value),
        },
        onProgress: _updateProgress,
      );
      await archive.close();
      if (!mounted) return;
      setState(() {
        _loadedArchive = null;
        _restoreSelection.clear();
      });
      await _showRestoreResult(summary);
    } on Object catch (error) {
      await archive.close();
      if (mounted) {
        setState(() {
          _loadedArchive = null;
          _restoreSelection.clear();
        });
        _showMessage(_conciseError(error), isError: true);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _jobProgress = null;
        });
      }
    }
  }

  Future<void> _showRestoreResult(RestoreSummary summary) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      icon: Icon(
        summary.partial
            ? Icons.warning_amber_rounded
            : Icons.check_circle_outline_rounded,
        color: summary.partial ? const Color(0xFFAA7617) : context._leaf,
      ),
      title: Text(
        summary.failedApps > 0
            ? 'Restore finished with omissions'
            : summary.restoredAndroidBackups > 0
            ? 'Android-managed restore requested'
            : summary.restoredPrivateData > 0 || summary.restoredSharedData > 0
            ? 'Root app data restored'
            : 'APK installation completed',
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${summary.restoredApps} apps with confirmed actions · ${summary.restoredAndroidBackups} .ab requested · ${summary.restoredPrivateData} Private · ${summary.restoredSharedData} Shared · ${summary.failedApps} failed',
            ),
            const SizedBox(height: 8),
            Text(
              summary.restoredPrivateData > 0 || summary.restoredSharedData > 0
                  ? 'Root copies app files directly; device-bound keys may not transfer. Android controls legacy .ab confirmation and recovery.'
                  : summary.restoredAndroidBackups == 0
                  ? 'Only APKs were installed. App data was not restored.'
                  : 'Android does not tell Pocket Archive whether you accepted the prompt or which data was recovered. Open the affected apps to check.',
              style: TextStyle(fontSize: 12, color: context._mutedInk),
            ),
            ...summary.failures.map(
              (failure) => Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Text(
                  '• $failure',
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFF8A5148),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    ),
  );

  Future<void> _closeArchive() async {
    final archive = _loadedArchive;
    setState(() {
      _loadedArchive = null;
      _restoreSelection.clear();
    });
    await archive?.close();
  }

  void _updateProgress(JobProgress progress) {
    if (mounted) setState(() => _jobProgress = progress);
  }

  Widget _buildSettingsTab(bool compact) {
    final device = _selectedDevice;
    final android = Platform.isAndroid;
    final rootVerified = device?.hasVerifiedRoot == true;
    final capabilities = device?.capabilities;
    final cardPadding = EdgeInsets.all(compact ? 16 : 22);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionCard(
          child: Padding(
            padding: cardPadding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Settings',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 14),
                const Text(
                  'Appearance',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<ThemeMode>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                        value: ThemeMode.system,
                        label: Text('System'),
                      ),
                      ButtonSegment(
                        value: ThemeMode.light,
                        label: Text('Light'),
                      ),
                      ButtonSegment(value: ThemeMode.dark, label: Text('Dark')),
                    ],
                    selected: {widget.themeMode},
                    onSelectionChanged: (selection) =>
                        widget.onThemeModeChanged?.call(selection.first),
                  ),
                ),
                const Divider(height: 28),
                const Text(
                  'Connection and access',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 7),
                Text(
                  android
                      ? 'Shizuku can install APKs without per-app prompts where supported and request best-effort .ab backups. Shell mode is not root.'
                      : 'Enable USB debugging and approve the prompt on your phone. Wireless ADB is also supported.',
                  style: TextStyle(
                    fontSize: 12,
                    color: context._mutedInk,
                    height: 1.4,
                  ),
                ),
                if (android) ...[
                  const SizedBox(height: 5),
                  Text(
                    device?.shizukuPermissionGranted == true
                        ? 'Shizuku status: connected (${device!.accessModeLabel})'
                        : device?.shizukuAvailable == true
                        ? 'Shizuku status: running; permission needed'
                        : 'Shizuku status: not running',
                    style: TextStyle(fontSize: 11, color: context._mutedInk),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _requestShizuku,
                        icon: const Icon(Icons.admin_panel_settings_outlined),
                        label: Text(
                          device?.shizukuPermissionGranted == true
                              ? 'Refresh Shizuku'
                              : 'Connect Shizuku',
                        ),
                      ),
                      if (device?.isReady == true)
                        OutlinedButton.icon(
                          onPressed: _busy ? null : () => _checkRoot(device!),
                          icon: const Icon(Icons.verified_user_outlined),
                          label: const Text('Check root access'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Desktop ADB connections are made from the desktop app.',
                    style: TextStyle(fontSize: 11),
                  ),
                ] else ...[
                  const SizedBox(height: 5),
                  Text(
                    'ADB executable: ${_adbExecutable ?? Platform.environment['ADB_PATH'] ?? 'adb (from PATH)'}',
                    style: TextStyle(fontSize: 11, color: context._mutedInk),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _busy ? null : _chooseAdbExecutable,
                        icon: const Icon(Icons.folder_open_rounded),
                        label: const Text('Choose ADB'),
                      ),
                      if (device?.isReady == true)
                        OutlinedButton.icon(
                          onPressed: _busy ? null : () => _checkRoot(device!),
                          icon: const Icon(Icons.verified_user_outlined),
                          label: const Text('Check su root'),
                        ),
                    ],
                  ),
                ],
                const Divider(height: 26),
                SwitchListTile.adaptive(
                  key: const ValueKey('root-backup-toggle'),
                  contentPadding: EdgeInsets.zero,
                  value: _rootBackupEnabled && rootVerified,
                  onChanged: !_busy && rootVerified
                      ? _setRootBackupEnabled
                      : null,
                  title: const Text(
                    'Use root for app data',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(
                    rootVerified
                        ? 'Adds direct private and app-specific external-data backup and restore. Root restore replaces selected app data.'
                        : 'Check and authorize root access first. The switch stays off until root is confirmed.',
                    style: const TextStyle(fontSize: 11, height: 1.35),
                  ),
                ),
                InlineNotice(
                  message: _rootModeActive
                      ? 'Root data is copied directly. Android Keystore keys and device-bound secrets may not transfer; live apps can change during capture. Keep .ab selected separately if you want that best-effort fallback too.'
                      : 'APK files are always available. Legacy .ab appears when Android-managed backup is supported. Direct Private and Shared app-data options appear only after root is verified and this setting is enabled.',
                  isError: false,
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.tonalIcon(
                    onPressed: _busy ? null : _refreshDevices,
                    icon: const Icon(Icons.refresh_rounded),
                    label: const Text('Refresh devices'),
                  ),
                ),
                if (!android) ...[
                  const SizedBox(height: 10),
                  Text(
                    'Windows may need a device USB driver; Linux may need Android udev rules.',
                    style: TextStyle(fontSize: 11, color: context._mutedInk),
                  ),
                ],
              ],
            ),
          ),
        ),
        const SizedBox(height: 12),
        _SectionCard(
          child: Padding(
            padding: cardPadding,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Backup artifacts',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 8),
                _DataTypeStatus(
                  title: 'APK files and splits',
                  detail: 'Available whenever the app inventory can be read.',
                  available: capabilities?.apkBackup == true,
                ),
                _DataTypeStatus(
                  title: 'Legacy Android backup (.ab)',
                  detail: capabilities?.androidManagedBackup == true
                      ? 'Available separately via ${android ? 'Shizuku' : 'desktop ADB'}; Android and each app control its contents.'
                      : 'Requires desktop ADB or authorized Shizuku shell/root.',
                  available: capabilities?.androidManagedBackup == true,
                ),
                _DataTypeStatus(
                  title: 'Private app data',
                  detail: _rootModeActive
                      ? 'Root copies credential- and device-protected app data; not every secret is portable.'
                      : 'Enable verified root mode to show this option.',
                  available:
                      _rootModeActive && capabilities?.privateAppData == true,
                ),
                _DataTypeStatus(
                  title: 'Shared app files',
                  detail: _rootModeActive
                      ? 'Root copies app-specific Android/data, obb, and media folders; not all shared storage.'
                      : 'Enable verified root mode to show this option.',
                  available:
                      _rootModeActive &&
                      capabilities?.sharedExternalFiles == true,
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _loadRootBackupPreference() async {
    try {
      final preferences = await SharedPreferences.getInstance();
      final saved = preferences.getBool('useRootForAppData') ?? false;
      if (!mounted) return;
      setState(() {
        _rootBackupPreference = saved;
        _rootPreferenceLoaded = true;
        _rootBackupEnabled = saved && _selectedDevice?.hasVerifiedRoot == true;
        _refreshBackupArtifactOptions();
      });
    } on Object {
      if (mounted) setState(() => _rootPreferenceLoaded = true);
    }
  }

  Future<void> _setRootBackupEnabled(bool enabled) async {
    final device = _selectedDevice;
    if (enabled && device?.hasVerifiedRoot != true) {
      _showMessage('Verify root access before enabling root app-data backup.');
      return;
    }
    setState(() {
      _rootBackupEnabled = enabled;
      _rootBackupPreference = enabled;
      if (!enabled) _removeRootRestoreSelections();
      _refreshBackupArtifactOptions();
    });
    try {
      final preferences = await SharedPreferences.getInstance();
      await preferences.setBool('useRootForAppData', enabled);
    } on Object catch (error) {
      if (mounted) {
        _showMessage('Could not save this setting: $error', isError: true);
      }
    }
  }

  void _refreshBackupArtifactOptions() {
    final device = _selectedDevice;
    if (device == null) return;
    final available = _availableBackupArtifacts(device);
    _apps = _apps
        .map((selection) => selection.withAvailableBackupArtifacts(available))
        .toList(growable: false);
  }

  void _removeRootRestoreSelections() {
    for (final packageName in _restoreSelection.keys.toList()) {
      final remaining = {...?_restoreSelection[packageName]}
        ..remove(ArtifactType.privateAppData)
        ..remove(ArtifactType.sharedExternalFiles);
      if (remaining.isEmpty) {
        _restoreSelection.remove(packageName);
      } else {
        _restoreSelection[packageName] = remaining;
      }
    }
  }

  Future<void> _chooseAdbExecutable() async {
    final chosen = await openFile();
    if (chosen == null || !mounted) return;
    setState(() {
      _adbExecutable = chosen.path;
      _adapter = createDeviceAdapter(adbExecutable: chosen.path);
      _devices = const [];
      _selectedDevice = null;
      _apps = const [];
      _discoveryMessage = null;
    });
    await _refreshDevices();
  }

  void _showMessage(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          backgroundColor: isError ? const Color(0xFF8A5148) : context._ink,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }
}

class _AppSelectionTile extends StatelessWidget {
  const _AppSelectionTile({
    required this.selection,
    required this.capabilities,
    required this.onBackupChanged,
  });

  final AppSelection selection;
  final DeviceCapabilities capabilities;
  final void Function(ArtifactType type, bool selected) onBackupChanged;

  @override
  Widget build(BuildContext context) {
    final app = selection.app;
    final selected = selection.selectedForBackup;
    final version =
        app.versionName ??
        (app.versionCode == null ? 'version unknown' : 'v${app.versionCode}');
    return Card(
      color: selected ? context._softGreen.withValues(alpha: 0.26) : null,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 17,
                  backgroundColor: context._softGreen,
                  child: Text(
                    _initials(app.label),
                    style: TextStyle(
                      color: context._leaf,
                      fontWeight: FontWeight.w800,
                      fontSize: 11,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        app.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '${app.packageName} · $version',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          color: context._mutedInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: selection.availableBackupArtifacts
                  .toList(growable: false)
                  .map((artifact) {
                    return Expanded(
                      child: _ArtifactCheckbox(
                        artifact: artifact,
                        enabled: true,
                        selected: selection.backupArtifacts.contains(artifact),
                        reason: capabilities.reasonUnavailable(artifact),
                        packageName: app.packageName,
                        onChanged: (value) => onBackupChanged(artifact, value),
                      ),
                    );
                  })
                  .toList(growable: false),
            ),
          ],
        ),
      ),
    );
  }
}

class _ArtifactBulkCheckbox extends StatelessWidget {
  const _ArtifactBulkCheckbox({
    required this.artifact,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.keyPrefix = 'bulk-artifact',
  });

  final ArtifactType artifact;
  final bool? value;
  final bool enabled;
  final ValueChanged<bool> onChanged;
  final String keyPrefix;

  @override
  Widget build(BuildContext context) {
    final label = switch (artifact) {
      ArtifactType.apk => 'APK',
      ArtifactType.sharedExternalFiles => 'Shared',
      ArtifactType.androidManagedBackup => '.ab',
      ArtifactType.privateAppData => 'Private',
    };
    void select(bool selected) => onChanged(selected);

    return Tooltip(
      message: 'Select ${artifact.label} for apps',
      child: Semantics(
        label: 'Select ${artifact.label} for visible apps',
        child: InkWell(
          onTap: enabled ? () => select(value != true) : null,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
            child: Row(
              children: [
                SizedBox(
                  width: 24,
                  height: 32,
                  child: Checkbox(
                    key: ValueKey('$keyPrefix-${artifact.name}'),
                    tristate: true,
                    value: value,
                    visualDensity: const VisualDensity(
                      horizontal: -4,
                      vertical: -4,
                    ),
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onChanged: enabled ? (_) => select(value != true) : null,
                  ),
                ),
                const SizedBox(width: 2),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w600,
                      color: enabled ? context._ink : context._mutedInk,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RestoreSelectionTile extends StatelessWidget {
  const _RestoreSelectionTile({
    required this.entry,
    required this.selectedArtifacts,
    required this.enabledArtifacts,
    required this.unavailableReason,
    required this.onChanged,
  });

  final ArchiveManifestApp entry;
  final Set<ArtifactType> selectedArtifacts;
  final Set<ArtifactType> enabledArtifacts;
  final String Function(ArtifactType artifact) unavailableReason;
  final void Function(ArtifactType artifact, bool selected) onChanged;

  @override
  Widget build(BuildContext context) {
    final available = ArtifactType.values
        .where(
          (artifact) =>
              entry.assets.any((asset) => asset.artifactType == artifact),
        )
        .toList(growable: false);
    final version =
        entry.versionName ??
        (entry.versionCode == null
            ? 'Version unknown'
            : 'Version ${entry.versionCode}');
    return Card(
      color: selectedArtifacts.isNotEmpty
          ? context._softGreen.withValues(alpha: 0.26)
          : null,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  radius: 17,
                  backgroundColor: context._softGreen,
                  child: Text(
                    _initials(entry.label),
                    style: TextStyle(
                      color: context._leaf,
                      fontWeight: FontWeight.w800,
                      fontSize: 11,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        entry.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      Text(
                        '${entry.packageName} · $version · ${available.map((artifact) => _artifactShortLabel(artifact)).join(', ')}${entry.failure == null ? '' : ' · Backup issue: ${entry.failure}'}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          color: context._mutedInk,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (available.isNotEmpty) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  for (final artifact in available)
                    Expanded(
                      child: _ArtifactCheckbox(
                        artifact: artifact,
                        enabled: enabledArtifacts.contains(artifact),
                        selected: selectedArtifacts.contains(artifact),
                        reason: unavailableReason(artifact),
                        packageName: entry.packageName,
                        keyPrefix: 'restore-artifact',
                        onChanged: (selected) => onChanged(artifact, selected),
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _artifactShortLabel(ArtifactType artifact) => switch (artifact) {
  ArtifactType.apk => 'APK',
  ArtifactType.androidManagedBackup => '.ab',
  ArtifactType.privateAppData => 'Private',
  ArtifactType.sharedExternalFiles => 'Shared',
};

class _ArtifactCheckbox extends StatelessWidget {
  const _ArtifactCheckbox({
    required this.artifact,
    required this.enabled,
    required this.selected,
    required this.reason,
    required this.packageName,
    required this.onChanged,
    this.keyPrefix = 'app-artifact',
  });

  final ArtifactType artifact;
  final bool enabled;
  final bool selected;
  final String reason;
  final String packageName;
  final ValueChanged<bool>? onChanged;
  final String keyPrefix;

  @override
  Widget build(BuildContext context) {
    final label = switch (artifact) {
      ArtifactType.apk => 'APK',
      ArtifactType.sharedExternalFiles => 'Shared',
      ArtifactType.androidManagedBackup => '.ab',
      ArtifactType.privateAppData => 'Private',
    };
    return Tooltip(
      message: enabled && artifact == ArtifactType.androidManagedBackup
          ? 'Android-managed legacy .ab backup or restore. Android and the app decide what is included; it may be empty or partial.'
          : enabled
          ? artifact.label
          : reason,
      child: InkWell(
        onTap: enabled && onChanged != null
            ? () => onChanged!(!selected)
            : null,
        borderRadius: BorderRadius.circular(9),
        child: Padding(
          padding: const EdgeInsets.only(right: 3),
          child: Row(
            children: [
              SizedBox(
                width: 22,
                height: 32,
                child: Checkbox(
                  key: ValueKey('$keyPrefix-$packageName-${artifact.name}'),
                  value: selected,
                  visualDensity: const VisualDensity(
                    horizontal: -4,
                    vertical: -4,
                  ),
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  onChanged: !enabled || onChanged == null
                      ? null
                      : (value) => onChanged!(value == true),
                ),
              ),
              const SizedBox(width: 2),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 9,
                    fontWeight: FontWeight.w600,
                    color: enabled ? context._ink : context._mutedInk,
                  ),
                ),
              ),
              if (!enabled) ...[
                const SizedBox(width: 2),
                Icon(
                  Icons.lock_outline_rounded,
                  size: 10,
                  color: context._mutedInk,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PasswordDialogResult {
  const _PasswordDialogResult({
    required this.password,
    this.format = ArchiveFormat.pocket,
  });

  final String? password;
  final ArchiveFormat format;
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({
    required this.confirmPassword,
    this.initialFormat = ArchiveFormat.zip,
    this.createTitle = 'Create backup archive',
  });

  final bool confirmPassword;
  final ArchiveFormat initialFormat;
  final String createTitle;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  bool _obscure = true;
  bool _encrypt = true;
  bool _plaintextAccepted = false;
  String? _error;
  late ArchiveFormat _format;

  @override
  void initState() {
    super.initState();
    _format = widget.initialFormat;
  }

  @override
  void dispose() {
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final creating = widget.confirmPassword;
    final showPasswordFields = !creating || _encrypt;
    final shortPassword =
        creating &&
        _encrypt &&
        _passwordController.text.isNotEmpty &&
        _passwordController.text.length <
            (_format == ArchiveFormat.zip ? 16 : 12);
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: Icon(
        creating && !_encrypt ? Icons.archive_outlined : Icons.key_rounded,
        color: context._leaf,
      ),
      title: Text(creating ? widget.createTitle : 'Open archive'),
      content: SizedBox(
        width: 390,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                creating
                    ? 'Choose whether to encrypt this archive. Passwords are never saved and cannot be recovered.'
                    : 'Enter the password used for this encrypted archive. It is never uploaded or stored.',
                style: TextStyle(
                  fontSize: 12,
                  height: 1.4,
                  color: context._mutedInk,
                ),
              ),
              if (creating) ...[
                const SizedBox(height: 10),
                const Text(
                  'Archive format',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 5),
                SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<ArchiveFormat>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                        value: ArchiveFormat.zip,
                        label: Text('ZIP'),
                        icon: Icon(Icons.folder_zip_outlined),
                      ),
                      ButtonSegment(
                        value: ArchiveFormat.pocket,
                        label: Text('Pocket'),
                        icon: Icon(Icons.inventory_2_outlined),
                      ),
                    ],
                    selected: {_format},
                    onSelectionChanged: (selection) => setState(() {
                      _format = selection.first;
                      _plaintextAccepted = false;
                      _error = null;
                    }),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _format == ArchiveFormat.zip
                      ? 'ZIP is interoperable. Encrypted files use WinZip AES-256 (AE-2) and need a compatible tool such as 7-Zip.'
                      : 'Pocket uses authenticated AES-256-GCM when encrypted and remains app-specific.',
                  style: TextStyle(fontSize: 10, color: context._mutedInk),
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  key: const ValueKey('encrypt-backup-toggle'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _encrypt,
                  onChanged: (value) => setState(() {
                    _encrypt = value ?? true;
                    _plaintextAccepted = false;
                    _error = null;
                  }),
                  title: const Text(
                    'Encrypt with a password',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
                  ),
                  subtitle: Text(
                    'Recommended · ${_format == ArchiveFormat.zip ? 'WinZip AES-256' : 'AES-256-GCM'} protection',
                    style: TextStyle(fontSize: 11),
                  ),
                ),
              ],
              if (showPasswordFields) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: _passwordController,
                  obscureText: _obscure,
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: 'Password',
                    suffixIcon: IconButton(
                      tooltip: _obscure ? 'Show password' : 'Hide password',
                      onPressed: () => setState(() => _obscure = !_obscure),
                      icon: Icon(
                        _obscure
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                    ),
                  ),
                  onChanged: (_) => setState(() => _error = null),
                  onSubmitted: (_) => _submit(),
                ),
                if (shortPassword) ...[
                  const SizedBox(height: 6),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(
                        Icons.warning_amber_rounded,
                        size: 16,
                        color: Color(0xFFAA7617),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          _format == ArchiveFormat.zip
                              ? 'WinZip AES ZIP has a fixed, low PBKDF2 iteration count. Use a long, unique passphrase (at least 16 characters); short passwords remain allowed.'
                              : 'Short passwords are easier to guess. 12 or more characters is recommended; you can continue with your choice.',
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.35,
                            color: context._mutedInk,
                          ),
                        ),
                      ),
                    ],
                  ),
                ] else if (creating && _encrypt) ...[
                  const SizedBox(height: 5),
                  Text(
                    'Use a long, unique passphrase if possible. There is no minimum length.',
                    style: TextStyle(fontSize: 10, color: context._mutedInk),
                  ),
                ],
                if (creating) ...[
                  const SizedBox(height: 10),
                  TextField(
                    controller: _confirmController,
                    obscureText: _obscure,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(
                      labelText: 'Confirm password',
                    ),
                    onChanged: (_) => setState(() => _error = null),
                    onSubmitted: (_) => _submit(),
                  ),
                ],
              ],
              if (creating && !_encrypt) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: colors.tertiaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.warning_amber_rounded,
                        size: 17,
                        color: colors.onTertiaryContainer,
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          _format == ArchiveFormat.zip
                              ? 'This will be a normal, unencrypted ZIP. Anyone with the file can inspect its manifest and extract the APK and backup files.'
                              : 'This Pocket archive will not be encrypted. Anyone with the file can read its contents using Pocket Archive.',
                          style: TextStyle(
                            fontSize: 11,
                            height: 1.4,
                            color: colors.onTertiaryContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                CheckboxListTile(
                  key: const ValueKey('plaintext-archive-acknowledgement'),
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: _plaintextAccepted,
                  onChanged: (value) => setState(() {
                    _plaintextAccepted = value ?? false;
                    _error = null;
                  }),
                  title: const Text(
                    'I understand this archive is not encrypted.',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: const TextStyle(
                    color: Color(0xFF9A5148),
                    fontSize: 11,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: creating && !_encrypt && !_plaintextAccepted
              ? null
              : _submit,
          child: Text(
            !creating
                ? 'Unlock'
                : _encrypt
                ? 'Encrypt archive'
                : 'Create ${_format.label}',
          ),
        ),
      ],
    );
  }

  void _submit() {
    if (widget.confirmPassword && !_encrypt) {
      if (!_plaintextAccepted) {
        setState(
          () => _error = 'Accept the warning to create an unencrypted archive.',
        );
        return;
      }
      Navigator.pop(
        context,
        _PasswordDialogResult(password: null, format: _format),
      );
      return;
    }
    final password = _passwordController.text;
    if (password.isEmpty) {
      setState(() => _error = 'Enter a password.');
      return;
    }
    if (widget.confirmPassword && password != _confirmController.text) {
      setState(() => _error = 'The passwords do not match.');
      return;
    }
    Navigator.pop(
      context,
      _PasswordDialogResult(password: password, format: _format),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Card(child: child);
}

class _DataTypeStatus extends StatelessWidget {
  const _DataTypeStatus({
    required this.title,
    required this.detail,
    required this.available,
  });

  final String title;
  final String detail;
  final bool available;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(
      children: [
        Icon(
          available
              ? Icons.check_circle_outline_rounded
              : Icons.lock_outline_rounded,
          size: 18,
          color: available ? context._leaf : context._mutedInk,
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
              Text(
                detail,
                style: TextStyle(fontSize: 11, color: context._mutedInk),
              ),
            ],
          ),
        ),
        Text(
          available ? 'Available' : 'Unavailable',
          style: TextStyle(
            fontSize: 10,
            fontWeight: FontWeight.w700,
            color: available ? context._leaf : context._mutedInk,
          ),
        ),
      ],
    ),
  );
}

class _ConnectionChoiceItem extends StatelessWidget {
  const _ConnectionChoiceItem({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 260,
    child: Row(
      children: [
        Icon(icon, size: 20),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 13),
              ),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 10, color: context._mutedInk),
              ),
            ],
          ),
        ),
        if (selected) ...[
          const SizedBox(width: 8),
          Icon(Icons.check_rounded, size: 17, color: context._leaf),
        ],
      ],
    ),
  );
}

class _SectionIcon extends StatelessWidget {
  const _SectionIcon({
    required this.icon,
    required this.color,
    required this.foreground,
  });

  final IconData icon;
  final Color color;
  final Color foreground;

  @override
  Widget build(BuildContext context) => Container(
    width: 39,
    height: 39,
    decoration: BoxDecoration(
      color: color,
      borderRadius: BorderRadius.circular(13),
    ),
    child: Icon(icon, color: foreground, size: 20),
  );
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .1),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 9,
            fontWeight: FontWeight.w700,
            color: color,
          ),
        ),
      ],
    ),
  );
}

class InlineNotice extends StatelessWidget {
  const InlineNotice({super.key, required this.message, required this.isError});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isDark =
        colors.brightness == Brightness.dark ||
        Theme.of(context).brightness == Brightness.dark;
    final color = isError
        ? colors.onErrorContainer
        : isDark
        ? const Color(0xFFD6E1DA)
        : context._mutedInk;
    final background = isError
        ? colors.errorContainer
        : isDark
        ? const Color(0xFF111916)
        : colors.surfaceContainerLow;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isError
              ? colors.error.withValues(alpha: 0.25)
              : isDark
              ? const Color(0xFF34443C)
              : colors.outlineVariant,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isError ? Icons.error_outline_rounded : Icons.info_outline_rounded,
            size: 16,
            color: color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(color: color, fontSize: 11, height: 1.35),
            ),
          ),
        ],
      ),
    );
  }
}

String _initials(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return 'A';
  return trimmed.substring(0, 1).toUpperCase();
}

String _formatDate(DateTime value) {
  final local = value.toLocal();
  final month = local.month.toString().padLeft(2, '0');
  final day = local.day.toString().padLeft(2, '0');
  return '${local.year}-$month-$day';
}

String _conciseError(Object error) {
  if (error is DeviceAdapterException) return error.message;
  if (error is FileSystemException) return error.message;
  if (error is FormatException) return error.message;
  if (error is PlatformException) return error.message ?? error.code;
  return '$error';
}
