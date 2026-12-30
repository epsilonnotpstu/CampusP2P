import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app/app_core.dart';
import 'app/language.dart';
import 'app/notifier.dart';
import 'features/home_page.dart';
import 'features/pairing_dialogs.dart';
import 'platform/android_host.dart';
import 'platform/desktop_network.dart';
import 'platform/secure_secret_store.dart';

final _navigator = GlobalKey<NavigatorState>();

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const CampusApp());
}

class CampusApp extends StatelessWidget {
  const CampusApp({super.key});

  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness b) => ThemeData(
          colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff0a7a3c), brightness: b),
        );
    return ValueListenableBuilder(
      valueListenable: appLanguage,
      builder: (_, language, _) => MaterialApp(
        title: 'CampusP2P',
        debugShowCheckedModeBanner: false,
        navigatorKey: _navigator,
        locale: Locale(language.name),
        supportedLocales: [for (final l in AppLanguage.values) Locale(l.name)],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: theme(Brightness.light),
        darkTheme: theme(Brightness.dark),
        home: const _Boot(),
      ),
    );
  }
}

class _Boot extends StatefulWidget {
  const _Boot();
  @override
  State<_Boot> createState() => _BootState();
}

class _BootState extends State<_Boot> {
  AppCore? _core;
  AndroidHost? _host;
  AppLifecycleListener? _resume;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_boot());
  }

  @override
  void dispose() {
    _resume?.dispose();
    super.dispose();
  }

  Future<void> _boot() async {
    setState(() => _error = null);
    try {
      // A second profile lets one laptop run two copies while developing.
      final profile = kDebugMode ? Platform.environment['CAMPUSP2P_PROFILE'] ?? '' : '';
      final base = await getApplicationSupportDirectory();
      final host = _host ??= Platform.isAndroid ? AndroidHost() : null;
      var stopped = false;
      host?.onStopRequested = () => stopped = true; // honoured when boot is done
      final core = await AppCore.boot(
        directory: Directory(p.join(base.path, 'data$profile')),
        secrets: SecureSecretStore(prefix: profile),
        networkInfo: host != null ? host.networkInfo : linuxNetworkInfo,
        onlyWithNetworkInfo: host != null,
      );
      host?.onNetworkChanged = core.networkChanged;
      host?.onStopRequested = () => unawaited(core.shutdown().whenComplete(() => exit(0)));
      host?.onWake = core.resumed;
      if (stopped) host?.onStopRequested?.call();
      await Notifier.attach(core, _navigator);
      listenForPairingRequests(core, _navigator);
      _resume = AppLifecycleListener(onResume: core.resumed);
      if (mounted) setState(() => _core = core);
    } catch (e) {
      if (mounted) setState(() => _error = _explain(e));
    }
  }

  /// Fixed texts only: exception details could contain paths or addresses. In both
  /// languages, because the chosen one is stored in what could not be opened.
  String _explain(Object e) {
    if (e is FileSystemException) {
      return 'অ্যাপটা আগে থেকেই চালু আছে, অথবা ডেটা ফোল্ডার খোলা যাচ্ছে না।\n\n'
          'The app is already running, or its data folder cannot be opened.';
    }
    final code = '$e';
    if (code.contains('secure-storage')) {
      return 'গোপন key রাখার নিরাপদ জায়গা পাওয়া যায়নি। লিনাক্সে keyring চালু ও আনলক আছে কি না দেখো। '
          'নিরাপত্তার জন্য key অন্য কোথাও খোলা অবস্থায় রাখা হয় না।\n\n'
          'No safe place for the secret key was found. On Linux, check that a keyring is running '
          'and unlocked. The key is never stored unprotected.';
    }
    if (code.contains('secrets-') || code.contains('wrong-key')) {
      return 'জমা রাখা ডেটা এই ডিভাইসের key দিয়ে খোলা যাচ্ছে না। কিছু মোছা হয়নি।\n\n'
          'The stored data cannot be opened with this device\'s key. Nothing was deleted.';
    }
    return 'অ্যাপ চালু করা যায়নি।\n\nThe app could not start.';
  }

  @override
  Widget build(BuildContext context) {
    final core = _core;
    if (core != null) return HomePage(core: core, host: _host);
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: _error == null
              ? const CircularProgressIndicator()
              : Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.lock_outline, size: 48),
                  const SizedBox(height: 16),
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  FilledButton(onPressed: _boot, child: const Text('আবার চেষ্টা · Try again')),
                ]),
        ),
      ),
    );
  }
}
