import 'dart:async';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:flutter/services.dart';

import '../archive/pocket_archive.dart';
import '../domain/backup_coordinator.dart';
import '../domain/models.dart';
import '../platform/device_adapter.dart';

const _ink = Color(0xFF172B2A);
const _mutedInk = Color(0xFF64766D);
const _leaf = Color(0xFF177B62);
const _softGreen = Color(0xFFE8F4EC);
const _warmYellow = Color(0xFFF1F5CF);
const _line = Color(0xFFE2EAE5);

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.adapter});

  final DeviceAdapter? adapter;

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
  final Set<String> _restoreSelection = {};
  JobProgress? _jobProgress;
  String? _discoveryMessage;
  String? _adbExecutable;
  String? _searchQuery;
  bool _busy = false;
  bool _loadingApps = false;
  bool _androidInventoryConsent = false;

  int get _selectedAppCount =>
      _apps.where((item) => item.selectedForBackup).length;
  int get _selectedRestoreCount => _restoreSelection.length;

  @override
  void initState() {
    super.initState();
    _adapter = widget.adapter ?? createDeviceAdapter();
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
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 920;
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1280),
            child: Column(
              children: [
                _buildHeader(compact),
                Expanded(
                  child: SingleChildScrollView(
                    padding: EdgeInsets.fromLTRB(
                      compact ? 16 : 32,
                      8,
                      compact ? 16 : 32,
                      32,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildIntro(compact),
                        const SizedBox(height: 22),
                        _buildDeviceCard(compact),
                        const SizedBox(height: 20),
                        _buildInventoryCard(compact),
                        if (_loadedArchive case final archive?) ...[
                          const SizedBox(height: 20),
                          _buildRestoreCard(archive, compact),
                        ],
                        const SizedBox(height: 20),
                        _buildSafetyNote(compact),
                        const SizedBox(height: 22),
                        _buildFooter(),
                      ],
                    ),
                  ),
                ),
                if (_selectedAppCount > 0 || _loadedArchive != null)
                  _buildActionBar(compact),
              ],
            ),
          ),
        ),
      ),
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
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: _ink,
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Icon(
              Icons.inventory_2_rounded,
              color: Color(0xFFDDF08B),
              size: 22,
            ),
          ),
          const SizedBox(width: 12),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Pocket Archive',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.4,
                ),
              ),
              if (!compact)
                const Text(
                  'Your apps. Your device. Your archive.',
                  style: TextStyle(fontSize: 12, color: _mutedInk),
                ),
            ],
          ),
          const Spacer(),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            decoration: BoxDecoration(
              color: _softGreen,
              borderRadius: BorderRadius.circular(30),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.lock_outline_rounded, size: 15, color: _leaf),
                if (!compact) ...[
                  const SizedBox(width: 6),
                  const Text(
                    'LOCAL · ENCRYPTED',
                    style: TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w800,
                      color: _leaf,
                      letterSpacing: .4,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Connection setup and capabilities',
            onPressed: _showSetup,
            icon: const Icon(Icons.tune_rounded),
          ),
        ],
      ),
    );
  }

  Widget _buildIntro(bool compact) {
    return Container(
      padding: EdgeInsets.all(compact ? 20 : 26),
      decoration: BoxDecoration(
        color: _ink,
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
                    'SELECTIVE AND TRANSPARENT',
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
                      ? 'A safer home for\nyour Android apps.'
                      : 'Keep a safe copy of the apps you care about.',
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
                  'Choose apps individually. Back up installable APKs into a password-encrypted local archive.',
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
                const _SectionIcon(
                  icon: Icons.usb_rounded,
                  color: _softGreen,
                  foreground: _leaf,
                ),
                const SizedBox(width: 12),
                const Expanded(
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
                        'USB first · wireless debugging also works with ADB',
                        style: TextStyle(fontSize: 12, color: _mutedInk),
                      ),
                    ],
                  ),
                ),
                if (!compact)
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _showSetup,
                    icon: const Icon(Icons.help_outline_rounded, size: 17),
                    label: const Text('Setup'),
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
              _InlineNotice(message: _discoveryMessage!, isError: false),
            ],
            if (_jobProgress case final progress?
                when progress.status == JobStatus.discovering ||
                    progress.status == JobStatus.listing) ...[
              const SizedBox(height: 12),
              LinearProgressIndicator(value: progress.fraction),
              const SizedBox(height: 6),
              Text(
                progress.message,
                style: const TextStyle(fontSize: 12, color: _mutedInk),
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
        color: const Color(0xFFF5F8F5),
        border: Border.all(color: _line),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 40,
            height: 40,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(13),
            ),
            child: const Icon(Icons.phone_android_rounded, color: _mutedInk),
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'No Android device connected',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                SizedBox(height: 3),
                Text(
                  'Connect by USB and approve the debugging prompt on your phone.',
                  style: TextStyle(fontSize: 12, color: _mutedInk),
                ),
              ],
            ),
          ),
          if (!compact)
            TextButton.icon(
              onPressed: _showSetup,
              icon: const Icon(Icons.arrow_forward_rounded, size: 17),
              label: const Text('Connect'),
            ),
        ],
      ),
    );
  }

  Widget _buildDeviceDetails(DeviceInfo device, bool compact) {
    final stateColor = switch (device.connectionState) {
      DeviceConnectionState.ready => _leaf,
      DeviceConnectionState.unauthorized => const Color(0xFFB7791F),
      DeviceConnectionState.offline => const Color(0xFF9A6A63),
      DeviceConnectionState.unavailable => _mutedInk,
    };
    final modelLine = [
      if (device.androidRelease != null) 'Android ${device.androidRelease}',
      if (device.androidSdk != null) 'API ${device.androidSdk}',
      device.accessModeLabel,
    ].join('  ·  ');
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 13, 12, 13),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F8F5),
        border: Border.all(color: _line),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: _softGreen,
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Icon(Icons.phone_iphone_rounded, color: _leaf),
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
                  style: const TextStyle(fontSize: 11, color: _mutedInk),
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
          if (!Platform.isAndroid && device.isReady && !compact)
            TextButton(
              onPressed: _busy ? null : () => _checkRoot(device),
              child: const Text('Check su root'),
            ),
          if (Platform.isAndroid &&
              device.shizukuAvailable &&
              !device.shizukuPermissionGranted)
            TextButton(
              onPressed: _busy ? null : _requestShizuku,
              child: const Text('Grant Shizuku'),
            ),
        ],
      ),
    );
  }

  Widget _buildInventoryCard(bool compact) {
    final device = _selectedDevice;
    final ready = device?.isReady == true;
    final filteredApps = _apps
        .where((selection) {
          final query = _searchQuery?.trim().toLowerCase() ?? '';
          return query.isEmpty ||
              selection.app.label.toLowerCase().contains(query) ||
              selection.app.packageName.toLowerCase().contains(query);
        })
        .toList(growable: false);
    final allSelected = _apps.isNotEmpty && _selectedAppCount == _apps.length;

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
                  icon: Icons.apps_rounded,
                  color: _warmYellow,
                  foreground: Color(0xFF687421),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Choose apps',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        ready
                            ? '${_apps.length} installed apps · APKs only in this release'
                            : 'Connect a device to view its app inventory',
                        style: const TextStyle(fontSize: 12, color: _mutedInk),
                      ),
                    ],
                  ),
                ),
                if (_apps.isNotEmpty)
                  TextButton(
                    onPressed: _busy ? null : () => _selectAll(!allSelected),
                    child: Text(allSelected ? 'Clear all' : 'Select all'),
                  ),
              ],
            ),
            if (ready && _apps.isNotEmpty) ...[
              const SizedBox(height: 16),
              TextField(
                onChanged: (value) => setState(() => _searchQuery = value),
                decoration: const InputDecoration(
                  hintText: 'Search apps or package names',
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
                  color: const Color(0xFFF6F8F3),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.info_outline_rounded,
                      size: 16,
                      color: _mutedInk,
                    ),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        'APK files include base and split APKs. App data and shared files are not selected or implied.',
                        style: TextStyle(fontSize: 11, color: _mutedInk),
                      ),
                    ),
                    Text(
                      '$_selectedAppCount selected',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: _leaf,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              if (filteredApps.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(28),
                  child: Center(
                    child: Text(
                      'No apps match that search.',
                      style: TextStyle(color: _mutedInk),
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
                        style: const TextStyle(color: _mutedInk),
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
    final canRestore = target?.capabilities.apkRestore == true;
    final appEntries = manifest.apps;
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
                        '${archive.file.uri.pathSegments.last} · ${appEntries.length} app entries · partial APK archive',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 11, color: _mutedInk),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: 'Close archive',
                  onPressed: _closeArchive,
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            const SizedBox(height: 13),
            _InlineNotice(
              message: canRestore
                  ? 'This archive contains installable APK files only. Restore installs or replaces apps; it does not restore app data, tokens, or device-bound keys.'
                  : Platform.isAndroid
                  ? 'Archive is open and verified. On-device APK installation is not implemented yet; use a desktop ADB connection to restore.'
                  : 'Connect and authorize a desktop ADB device to install APKs from this archive.',
              isError: false,
            ),
            const SizedBox(height: 8),
            if (appEntries.isEmpty)
              const Padding(
                padding: EdgeInsets.all(20),
                child: Text(
                  'This archive contains no app entries.',
                  style: TextStyle(color: _mutedInk),
                ),
              )
            else
              ...appEntries.map((entry) {
                final hasApks = entry.assets.isNotEmpty;
                final selected = _restoreSelection.contains(entry.packageName);
                final version =
                    entry.versionName ??
                    (entry.versionCode == null
                        ? 'Version unknown'
                        : 'Version ${entry.versionCode}');
                return Container(
                  margin: const EdgeInsets.only(top: 5),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF7F9F7),
                    borderRadius: BorderRadius.circular(13),
                  ),
                  child: CheckboxListTile(
                    dense: true,
                    value: selected,
                    onChanged: hasApks
                        ? (value) =>
                              _toggleRestore(entry.packageName, value == true)
                        : null,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(
                      entry.label,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                    subtitle: Text(
                      '${entry.packageName} · $version · ${entry.assets.length} APK${entry.assets.length == 1 ? '' : 's'}${entry.failure == null ? '' : ' · Backup issue: ${entry.failure}'}',
                      style: const TextStyle(fontSize: 10, color: _mutedInk),
                    ),
                  ),
                );
              }),
            if (manifest.sourceDevice['model'] != null) ...[
              const SizedBox(height: 12),
              Text(
                'Created ${_formatDate(manifest.createdAt)} from ${manifest.sourceDevice['model']} · archive format v1 · encrypted and authenticated',
                style: const TextStyle(fontSize: 10, color: _mutedInk),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSafetyNote(bool compact) {
    return Container(
      padding: EdgeInsets.all(compact ? 15 : 18),
      decoration: BoxDecoration(
        color: const Color(0xFFFFFCF1),
        border: Border.all(color: const Color(0xFFEAE7D5)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            Icons.lightbulb_outline_rounded,
            color: Color(0xFF8B7825),
            size: 20,
          ),
          const SizedBox(width: 10),
          const Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'A clear, intentionally partial backup',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                ),
                SizedBox(height: 4),
                Text(
                  'Pocket Archive currently saves APKs and split APKs only. Android app data, scoped external files, and Android-managed cloud backup are not included. Shizuku started with ADB does not grant access to other apps’ private data. Root private-data backup and safe restore are a separate, not-yet-implemented feature.\n\nThe final archive is encrypted. Temporary APK copies stay in a private app workspace and are removed after the job; deletion is not guaranteed secure erasure on SSDs, so use full-disk encryption for stronger at-rest protection.',
                  style: TextStyle(
                    fontSize: 11,
                    color: _mutedInk,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFooter() => const Padding(
    padding: EdgeInsets.only(bottom: 8),
    child: Center(
      child: Text(
        'No account · No cloud upload · You keep the archive and its password',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 10, color: _mutedInk),
      ),
    ),
  );

  Widget _buildActionBar(bool compact) {
    final hasBackup = _selectedAppCount > 0;
    final hasRestore = _loadedArchive != null && _selectedRestoreCount > 0;
    final deviceCanRestore = _selectedDevice?.capabilities.apkRestore == true;
    return Container(
      padding: EdgeInsets.fromLTRB(
        compact ? 16 : 32,
        12,
        compact ? 16 : 32,
        14,
      ),
      decoration: const BoxDecoration(
        color: Color(0xFFF9FBF9),
        border: Border(top: BorderSide(color: _line)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              hasBackup
                  ? '$_selectedAppCount app${_selectedAppCount == 1 ? '' : 's'} selected · APKs only'
                  : hasRestore
                  ? '$_selectedRestoreCount app${_selectedRestoreCount == 1 ? '' : 's'} selected to install'
                  : 'Select apps to create a backup',
              style: const TextStyle(
                fontSize: 12,
                color: _mutedInk,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (hasBackup)
            FilledButton.icon(
              onPressed: _busy ? null : _createBackup,
              icon: const Icon(Icons.lock_rounded, size: 18),
              label: Text(compact ? 'Back up' : 'Create encrypted backup'),
            )
          else if (hasRestore)
            FilledButton.icon(
              onPressed: _busy || !deviceCanRestore ? null : _restoreApps,
              icon: const Icon(Icons.install_mobile_rounded, size: 18),
              label: Text(compact ? 'Install' : 'Restore selected APKs'),
            )
          else if (_loadedArchive == null)
            OutlinedButton.icon(
              onPressed: _busy ? null : _openArchive,
              icon: const Icon(Icons.folder_open_rounded, size: 18),
              label: Text(compact ? 'Open' : 'Open archive'),
            ),
        ],
      ),
    );
  }

  Future<void> _refreshDevices() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _jobProgress = const JobProgress(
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
        if (chosen == null || !chosen.isReady) _apps = const [];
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
            'Android requires broad package visibility to show installed user apps. Pocket Archive reads labels and version details on this phone only; the inventory is not uploaded or included in an archive. Only APKs you select will be copied.',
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
            .map((app) => AppSelection(app: app))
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
      });
      _showMessage(
        updated.accessMode == DeviceAccessMode.suRoot
            ? 'su root was authorized. Private app-data backup and restore are still not implemented.'
            : 'No su root authorization was detected. ADB-only APK operations remain available.',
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
    try {
      await _adapter.requestShizukuPermission();
      await _refreshDevices();
      _showMessage(
        'If the Shizuku prompt was approved, refresh the device status. Shell-level Shizuku is not private-data access.',
      );
    } on Object catch (error) {
      if (mounted) _showMessage(_conciseError(error), isError: true);
    }
  }

  void _selectAll(bool selected) {
    setState(() {
      _apps = _apps
          .map((item) => item.withBackupArtifact(ArtifactType.apk, selected))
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

  void _toggleRestore(String packageName, bool selected) {
    setState(() {
      if (selected) {
        _restoreSelection.add(packageName);
      } else {
        _restoreSelection.remove(packageName);
      }
    });
  }

  Future<void> _createBackup() async {
    final device = _selectedDevice;
    if (device == null) {
      _showMessage('Connect an Android device first.', isError: true);
      return;
    }
    final password = await showDialog<String>(
      context: context,
      builder: (context) => const _PasswordDialog(confirmPassword: true),
    );
    if (password == null || !mounted) return;
    final destination = await _chooseBackupDestination();
    if (destination == null || !mounted) return;
    if (await destination.exists()) {
      final replace = await _confirmReplace(destination);
      if (replace != true) return;
      await destination.delete();
    }
    setState(() {
      _busy = true;
      _jobProgress = const JobProgress(
        status: JobStatus.copying,
        message: 'Starting secure APK backup…',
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
        password: password,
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

  Future<File?> _chooseBackupDestination() async {
    if (Platform.isAndroid) {
      final directory = await getApplicationDocumentsDirectory();
      final timestamp = DateTime.now().toUtc().toIso8601String().replaceAll(
        ':',
        '-',
      );
      return File(
        '${directory.path}${Platform.pathSeparator}pocket-archive-$timestamp.pocket',
      );
    }
    final location = await getSaveLocation(
      suggestedName:
          'pocket-archive-${DateTime.now().toIso8601String().substring(0, 10)}.pocket',
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Pocket Archive', extensions: ['pocket']),
      ],
    );
    if (location == null) return null;
    final path = location.path.endsWith('.pocket')
        ? location.path
        : '${location.path}.pocket';
    return File(path);
  }

  Future<bool?> _confirmReplace(File file) => showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Replace existing archive?'),
      content: Text(
        '${file.uri.pathSegments.last} already exists. Replacing it cannot be undone.',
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
    final shareArchive = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: Icon(
          summary.failedApps == 0
              ? Icons.verified_user_outlined
              : Icons.warning_amber_rounded,
          color: summary.failedApps == 0 ? _leaf : const Color(0xFFAA7617),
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
                  '${summary.capturedApps} app${summary.capturedApps == 1 ? '' : 's'} · ${summary.apkCount} APK file${summary.apkCount == 1 ? '' : 's'}',
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Encrypted with AES-256-GCM. This is explicitly a partial backup: APKs only; no app data, shared files, or Android-managed backup.',
                  style: TextStyle(fontSize: 13, height: 1.4),
                ),
                const SizedBox(height: 10),
                SelectableText(
                  summary.archive.file.path,
                  style: const TextStyle(fontSize: 11, color: _mutedInk),
                ),
                if (summary.failures.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Apps not captured',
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
                  const Text(
                    'The encrypted archive is temporarily saved in app storage. Share it to Files or another local destination before uninstalling Pocket Archive.',
                    style: TextStyle(fontSize: 11, color: _mutedInk),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Done'),
          ),
          if (Platform.isAndroid)
            FilledButton.icon(
              onPressed: () => Navigator.pop(context, true),
              icon: const Icon(Icons.ios_share_rounded),
              label: const Text('Export archive'),
            ),
        ],
      ),
    );
    if (shareArchive == true && mounted) {
      try {
        await SharePlus.instance.share(
          ShareParams(
            files: [XFile(summary.archive.file.path)],
            text: 'Encrypted Pocket Archive backup. Keep the password separately.',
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
  }

  Future<void> _openArchive() async {
    final selected = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'Pocket Archive', extensions: ['pocket']),
      ],
    );
    if (selected == null || !mounted) return;
    final password = await showDialog<String>(
      context: context,
      builder: (context) => const _PasswordDialog(confirmPassword: false),
    );
    if (password == null || !mounted) return;
    setState(() {
      _busy = true;
      _jobProgress = const JobProgress(
        status: JobStatus.verifying,
        message: 'Opening encrypted archive…',
      );
    });
    try {
      final opened = await _archiveService.openArchive(
        file: File(selected.path),
        password: password,
        onProgress: _updateProgress,
      );
      final previous = _loadedArchive;
      setState(() {
        _loadedArchive = opened;
        _restoreSelection.clear();
      });
      if (previous != null) await previous.close();
      if (opened.manifest.apps.every((app) => app.assets.isEmpty)) {
        _showMessage(
          'Archive authenticated, but it contains no restorable APK files.',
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
    final proceed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Install selected APKs?'),
        content: const Text(
          'Android will install or replace the selected apps. Pocket Archive will not restore app data, device-bound keys, tokens, or private files. Android may reject an APK with a mismatched signature or downgrade; no downgrade bypass is used.',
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
        message: 'Preparing selected APKs…',
      );
    });
    try {
      final summary = await BackupCoordinator(adapter: _adapter).restoreApps(
        device: device,
        archive: archive,
        selectedPackages: Set.of(_restoreSelection),
        onProgress: _updateProgress,
      );
      await archive.close();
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
        color: summary.partial ? const Color(0xFFAA7617) : _leaf,
      ),
      title: Text(
        summary.partial
            ? 'Restore finished with omissions'
            : 'APK installation completed',
      ),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${summary.restoredApps} installed · ${summary.failedApps} failed',
            ),
            const SizedBox(height: 8),
            const Text(
              'Only APKs were installed. App data was not restored.',
              style: TextStyle(fontSize: 12, color: _mutedInk),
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

  Future<void> _showSetup() async {
    final android = Platform.isAndroid;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Connection and capabilities'),
        content: SizedBox(
          width: 520,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (android) ...[
                  const _SetupStep(
                    number: '1',
                    title: 'This app runs on your phone',
                    detail: 'Android Package Manager is used to list user apps and copy their installed APK and split APK files into the app’s private cache.',
                  ),
                  const _SetupStep(
                    number: '2',
                    title: 'Optional Shizuku status',
                    detail: 'Install and start Shizuku separately if you want to inspect its shell/root mode. ADB-started Shizuku is shell-level, not root, and cannot read other apps’ private /data/user/0 data.',
                  ),
                  if (_selectedDevice?.shizukuAvailable == true &&
                      _selectedDevice?.shizukuPermissionGranted != true)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: FilledButton.icon(
                        onPressed: _requestShizuku,
                        icon: const Icon(Icons.admin_panel_settings_outlined),
                        label: const Text('Request Shizuku permission'),
                      ),
                    ),
                  const SizedBox(height: 8),
                  const _InlineNotice(
                    message: 'On-device APK restore is not implemented yet. Export an archive and restore it from a desktop connected over ADB.',
                    isError: false,
                  ),
                ] else ...[
                  const _SetupStep(
                    number: '1',
                    title: 'Install Android platform-tools',
                    detail: 'Use the official Android SDK Manager or platform-tools package. Pocket Archive runs the local adb executable with argument lists (not a shell command string).',
                  ),
                  const _SetupStep(
                    number: '2',
                    title: 'Enable USB debugging',
                    detail: 'On the phone, enable Developer options → USB debugging, connect it by USB, unlock it, and approve the computer’s RSA fingerprint.',
                  ),
                  const _SetupStep(
                    number: '3',
                    title: 'Wireless debugging (optional)',
                    detail: 'On Android 11+, pair with wireless debugging using adb pair, then connect with adb connect. The device will appear in the same ADB list.',
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'ADB executable: ${_adbExecutable ?? Platform.environment['ADB_PATH'] ?? 'adb (from PATH)'}',
                    style: const TextStyle(fontSize: 11, color: _mutedInk),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: _chooseAdbExecutable,
                        icon: const Icon(Icons.folder_open_rounded),
                        label: const Text('Choose ADB'),
                      ),
                      if (_selectedDevice?.isReady == true)
                        OutlinedButton.icon(
                          onPressed: () => _checkRoot(_selectedDevice!),
                          icon: const Icon(Icons.admin_panel_settings_outlined),
                          label: const Text('Check su root'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const _InlineNotice(
                    message: 'ADB-only and Shizuku shell access cannot read other apps’ private data. Retail rooted devices use adb shell su -c after on-phone approval; adbd root is normally limited to userdebug/engineering builds. Root data restore is not part of this release.',
                    isError: false,
                  ),
                ],
                const SizedBox(height: 14),
                const Text(
                  'Other artifact capabilities',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
                ),
                const SizedBox(height: 6),
                const Text(
                  '• APK and split APK backup: supported where readable.\n• App-shared files: unavailable in this release.\n• Android-managed backup: controlled by Android and each app.\n• Private app data: unavailable; root does not change the current implementation boundary.',
                  style: TextStyle(fontSize: 12, color: _mutedInk, height: 1.5),
                ),
                if (!android) ...[
                  const SizedBox(height: 12),
                  const Text(
                    'Windows: install the device manufacturer’s USB driver if needed. Linux: install platform-tools and configure the distribution’s Android udev rules.',
                    style: TextStyle(
                      fontSize: 11,
                      color: _mutedInk,
                      height: 1.4,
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
            child: const Text('Close'),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(context);
              unawaited(_refreshDevices());
            },
            child: const Text('Refresh devices'),
          ),
        ],
      ),
    );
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
          backgroundColor: isError ? const Color(0xFF8A5148) : _ink,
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
    final selected = selection.backupArtifacts.contains(ArtifactType.apk);
    final version =
        app.versionName ??
        (app.versionCode == null
            ? 'Version not reported'
            : 'Version ${app.versionCode}');
    return Card(
      color: selected ? const Color(0xFFF5FAF6) : Colors.white,
      child: ExpansionTile(
        leading: CircleAvatar(
          radius: 17,
          backgroundColor: _softGreen,
          child: Text(
            _initials(app.label),
            style: const TextStyle(
              color: _leaf,
              fontWeight: FontWeight.w800,
              fontSize: 11,
            ),
          ),
        ),
        title: Text(
          app.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
        ),
        subtitle: Text(
          '${app.packageName} · $version',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 10, color: _mutedInk),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'APK',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w700,
                color: _mutedInk,
              ),
            ),
            Checkbox(
              value: selected,
              onChanged: (value) =>
                  onBackupChanged(ArtifactType.apk, value == true),
            ),
          ],
        ),
        tilePadding: const EdgeInsets.symmetric(horizontal: 11),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
        children: [
          const Divider(height: 1),
          const SizedBox(height: 8),
          _ArtifactRow(
            artifact: ArtifactType.apk,
            enabled: capabilities.apkBackup,
            selected: selected,
            reason: capabilities.reasonUnavailable(ArtifactType.apk),
            onChanged: capabilities.apkBackup
                ? (value) => onBackupChanged(ArtifactType.apk, value)
                : null,
          ),
          for (final artifact in [
            ArtifactType.sharedExternalFiles,
            ArtifactType.androidManagedBackup,
            ArtifactType.privateAppData,
          ])
            _ArtifactRow(
              artifact: artifact,
              enabled: capabilities.supports(artifact),
              selected: false,
              reason: capabilities.reasonUnavailable(artifact),
              onChanged: null,
            ),
          const SizedBox(height: 5),
          const Align(
            alignment: Alignment.centerLeft,
            child: Text(
              'This app will be marked partial in the archive manifest.',
              style: TextStyle(fontSize: 10, color: _mutedInk),
            ),
          ),
        ],
      ),
    );
  }
}

class _ArtifactRow extends StatelessWidget {
  const _ArtifactRow({
    required this.artifact,
    required this.enabled,
    required this.selected,
    required this.reason,
    required this.onChanged,
  });

  final ArtifactType artifact;
  final bool enabled;
  final bool selected;
  final String reason;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final supports = enabled;
    return Tooltip(
      message: supports ? artifact.label : reason,
      child: InkWell(
        onTap: onChanged == null ? null : () => onChanged!(!selected),
        borderRadius: BorderRadius.circular(9),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(
            children: [
              SizedBox(
                width: 30,
                height: 34,
                child: Checkbox(
                  value: selected,
                  onChanged: onChanged == null
                      ? null
                      : (value) => onChanged!(value == true),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      artifact.label,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: supports ? _ink : _mutedInk,
                      ),
                    ),
                    if (!supports)
                      Text(
                        reason,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 9, color: _mutedInk),
                      ),
                  ],
                ),
              ),
              if (!supports)
                const Icon(
                  Icons.lock_outline_rounded,
                  size: 13,
                  color: Color(0xFF9AA99F),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.confirmPassword});

  final bool confirmPassword;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _passwordController = TextEditingController();
  final _confirmController = TextEditingController();
  bool _obscure = true;
  String? _error;

  @override
  void dispose() {
    _passwordController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      icon: const Icon(Icons.key_rounded, color: _leaf),
      title: Text(
        widget.confirmPassword ? 'Encrypt this backup' : 'Unlock archive',
      ),
      content: SizedBox(
        width: 390,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.confirmPassword
                  ? 'Choose a strong password (at least 12 characters). It is not saved by Pocket Archive and cannot be reset.'
                  : 'Enter the password used when this archive was created. It is never uploaded or stored.',
              style: const TextStyle(
                fontSize: 12,
                height: 1.4,
                color: _mutedInk,
              ),
            ),
            const SizedBox(height: 15),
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
              onSubmitted: (_) => _submit(),
            ),
            if (widget.confirmPassword) ...[
              const SizedBox(height: 10),
              TextField(
                controller: _confirmController,
                obscureText: _obscure,
                autocorrect: false,
                enableSuggestions: false,
                decoration: const InputDecoration(
                  labelText: 'Confirm password',
                ),
                onSubmitted: (_) => _submit(),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: const TextStyle(color: Color(0xFF9A5148), fontSize: 11),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.confirmPassword ? 'Encrypt' : 'Unlock'),
        ),
      ],
    );
  }

  void _submit() {
    final password = _passwordController.text;
    if (password.isEmpty) {
      setState(() => _error = 'Enter a password.');
      return;
    }
    if (widget.confirmPassword && password.length < 12) {
      setState(
        () => _error = 'Use at least 12 characters for a new archive password.',
      );
      return;
    }
    if (widget.confirmPassword && password != _confirmController.text) {
      setState(() => _error = 'The passwords do not match.');
      return;
    }
    Navigator.pop(context, password);
  }
}

class _SetupStep extends StatelessWidget {
  const _SetupStep({
    required this.number,
    required this.title,
    required this.detail,
  });

  final String number;
  final String title;
  final String detail;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CircleAvatar(
            radius: 12,
            backgroundColor: _softGreen,
            child: Text(
              number,
              style: const TextStyle(
                color: _leaf,
                fontSize: 11,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  detail,
                  style: const TextStyle(
                    fontSize: 11,
                    color: _mutedInk,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Card(child: child);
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

class _InlineNotice extends StatelessWidget {
  const _InlineNotice({required this.message, required this.isError});

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final color = isError ? const Color(0xFF8A5148) : _mutedInk;
    final background = isError
        ? const Color(0xFFFFF1EE)
        : const Color(0xFFF5F8F5);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(12),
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
