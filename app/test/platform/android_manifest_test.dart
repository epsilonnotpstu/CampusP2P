import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

const _main = 'android/app/src/main';

XmlElement _load(String path) =>
    XmlDocument.parse(File('$_main/$path').readAsStringSync()).rootElement;

String? _attr(XmlElement e, String name) => e.getAttribute('android:$name');

/// Taken out of what the plugins' own manifests add.
bool _isRemoved(XmlElement e) => e.getAttribute('tools:node') == 'remove';

/// Every backup domain, including device-protected storage.
const _domains = {
  'root',
  'file',
  'database',
  'sharedpref',
  'external',
  'device_root',
  'device_file',
  'device_database',
  'device_sharedpref',
};

void _expectExcludesEverything(XmlElement section) {
  expect(section.findElements('include'), isEmpty);
  final excluded = {
    for (final e in section.findElements('exclude'))
      if (e.getAttribute('path') == '.') e.getAttribute('domain'),
  };
  expect(excluded, _domains);
}

void main() {
  late XmlElement manifest;
  late XmlElement application;

  setUp(() {
    manifest = _load('AndroidManifest.xml');
    application = manifest.findElements('application').single;
  });

  group('SEC-26', () {
    test('SEC-25 a Keystore error does not delete the keys', () {
    // The plugin's default is to delete everything.
    final source = File('lib/platform/secure_secret_store.dart').readAsStringSync();
    expect(source, contains('AndroidOptions(resetOnError: false)'));
  });

  test('the scanner library cannot report to Google', () {
    final removed = {
      for (final e in application.childElements)
        if (_isRemoved(e)) _attr(e, 'name')!.split('.').last,
    };
    expect(removed, {
      'TransportBackendDiscovery',
      'JobInfoSchedulerService',
      'AlarmManagerSchedulerBroadcastReceiver',
    });
  });

  test('backup is off and both rule files are referenced', () {
      expect(_attr(application, 'allowBackup'), 'false');
      expect(_attr(application, 'fullBackupContent'), '@xml/backup_rules');
      expect(
        _attr(application, 'dataExtractionRules'),
        '@xml/data_extraction_rules',
      );
    });

    test('Android 12+ rules exclude every domain from cloud and transfer', () {
      final rules = _load('res/xml/data_extraction_rules.xml');
      expect(rules.name.local, 'data-extraction-rules');
      _expectExcludesEverything(rules.findElements('cloud-backup').single);
      _expectExcludesEverything(rules.findElements('device-transfer').single);
    });

    test('older rules exclude every domain', () {
      final rules = _load('res/xml/backup_rules.xml');
      expect(rules.name.local, 'full-backup-content');
      _expectExcludesEverything(rules);
    });

    test('only the launcher activity is exported', () {
      final components = application.childElements.where(
        (e) => const {
          'activity',
          'activity-alias',
          'service',
          'receiver',
          'provider',
        }.contains(e.name.local) && !_isRemoved(e),
      );
      for (final c in components) {
        expect(_attr(c, 'exported'), isNotNull, reason: _attr(c, 'name'));
      }
      expect(
        components
            .where((c) => _attr(c, 'exported') != 'false')
            .map((c) => _attr(c, 'name')),
        ['.MainActivity'],
      );
    });

    test('there are no deep links', () {
      final activity = application.findElements('activity').single;
      final filter = activity.findElements('intent-filter').single;
      expect(filter.findElements('data'), isEmpty);
      final deepLinking = activity
          .findElements('meta-data')
          .where((e) => _attr(e, 'name') == 'flutter_deeplinking_enabled');
      expect(_attr(deepLinking.single, 'value'), 'false');
    });
  });

  test('only the needed permissions are requested', () {
    expect(
      manifest
          .findElements('uses-permission')
          .map((e) => _attr(e, 'name')!.replaceFirst('android.permission.', ''))
          .toSet(),
      {
        'INTERNET',
        'ACCESS_NETWORK_STATE',
        'CHANGE_NETWORK_STATE',
        'FOREGROUND_SERVICE',
        'FOREGROUND_SERVICE_SPECIAL_USE',
        'POST_NOTIFICATIONS',
        'RECEIVE_BOOT_COMPLETED',
        'REQUEST_IGNORE_BATTERY_OPTIMIZATIONS',
        'WAKE_LOCK',
        'CAMERA',
      },
    );
  });

  test('the service declares its special use', () {
    final service = application.findElements('service').singleWhere((e) => !_isRemoved(e));
    expect(_attr(service, 'foregroundServiceType'), 'specialUse');
    expect(
      _attr(service.findElements('property').single, 'name'),
      'android.app.PROPERTY_SPECIAL_USE_FGS_SUBTYPE',
    );
  });

  test('every PendingIntent is immutable and nothing logs', () {
    final sources = Directory('$_main/kotlin')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.kt'))
        .map((f) => f.readAsStringSync())
        .join('\n');
    final created = RegExp(
      r'PendingIntent\.get\w+\(',
    ).allMatches(sources).length;
    final immutable = RegExp(
      r'PendingIntent\.FLAG_IMMUTABLE',
    ).allMatches(sources).length;
    expect(created, 2);
    expect(immutable, created);
    expect(sources, isNot(contains('FLAG_MUTABLE')));
    expect(sources, isNot(matches(RegExp(r'\bLog\.|println\('))));
  });

  test('without Wi-Fi the process never falls back to mobile data', () {
    final source = File('$_main/kotlin/app/campusp2p/campus_p2p/WifiBinder.kt').readAsStringSync();
    final arguments = RegExp(r'bindProcessToNetwork\((\w+)\)').allMatches(source);
    expect([for (final m in arguments) m[1]], ['network']);
  });
}
