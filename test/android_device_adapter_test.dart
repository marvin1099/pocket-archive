import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pocket_archive/domain/models.dart';
import 'package:pocket_archive/platform/android_device_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('dev.pocketarchive/device');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test(
    'inspects the base and passes the entire split set to Android',
    () async {
      final adapter = AndroidDeviceAdapter();
      final base = File('/restore/base.apk');
      final split = File('/restore/config.en.apk');
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'deviceInfo':
            return {'model': 'Pixel Test'};
          case 'inspectApk':
            expect(call.arguments, {'path': base.absolute.path});
            return {'packageName': 'org.example.notes', 'versionCode': 1};
          case 'installApks':
            expect(call.arguments, {
              'paths': [split.absolute.path, base.absolute.path],
            });
            return true;
          default:
            fail('Unexpected Android call: ${call.method}');
        }
      });

      final device = (await adapter.discover()).devices.single;
      expect(device.capabilities.apkRestore, isTrue);
      final apks = [split, base];
      expect(
        (await adapter.inspectApkSet(apks)).packageName,
        'org.example.notes',
      );
      await adapter.installApks(device, apks);
    },
  );

  test(
    'Shizuku shell enables managed .ab without private-data access',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'deviceInfo');
        return {
          'model': 'Pixel Test',
          'androidRelease': '17',
          'androidSdk': 37,
          'buildType': 'user',
          'shizukuAvailable': true,
          'shizukuPermissionGranted': true,
          'shizukuUid': 2000,
        };
      });

      final discovery = await AndroidDeviceAdapter().discover();
      final device = discovery.devices.single;

      expect(device.accessMode, DeviceAccessMode.shizukuShell);
      expect(device.capabilities.androidManagedBackup, isTrue);
      expect(device.capabilities.apkRestore, isTrue);
      expect(device.capabilities.privateAppData, isFalse);
    },
  );

  test(
    'authorized Shizuku root enables .ab and direct root-data capabilities',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'deviceInfo');
        return {
          'model': 'Pixel Test',
          'shizukuAvailable': true,
          'shizukuPermissionGranted': true,
          'shizukuUid': 0,
        };
      });

      final discovery = await AndroidDeviceAdapter().discover();
      final device = discovery.devices.single;

      expect(device.accessMode, DeviceAccessMode.shizukuRoot);
      expect(device.capabilities.androidManagedBackup, isTrue);
      expect(device.capabilities.privateAppData, isTrue);
      expect(device.capabilities.sharedExternalFiles, isTrue);
    },
  );

  test('Shizuku permission is required before enabling .ab', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'deviceInfo');
      return {
        'model': 'Pixel Test',
        'shizukuAvailable': true,
        'shizukuPermissionGranted': false,
        'shizukuUid': null,
      };
    });

    final discovery = await AndroidDeviceAdapter().discover();
    final device = discovery.devices.single;

    expect(device.accessMode, DeviceAccessMode.onDevice);
    expect(device.capabilities.androidManagedBackup, isFalse);
    expect(device.capabilities.apkRestore, isTrue);
    expect(device.capabilities.privateAppData, isFalse);
  });

  test('other Shizuku UIDs do not enable managed .ab', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'deviceInfo');
      return {
        'model': 'Pixel Test',
        'shizukuAvailable': true,
        'shizukuPermissionGranted': true,
        'shizukuUid': 1001,
      };
    });

    final discovery = await AndroidDeviceAdapter().discover();
    final device = discovery.devices.single;

    expect(device.accessMode, DeviceAccessMode.onDevice);
    expect(device.capabilities.androidManagedBackup, isFalse);
    expect(device.capabilities.privateAppData, isFalse);
  });
}
