import 'dart:io';

import 'package:campus_p2p/core/api.dart';
import 'package:flutter/services.dart';

/// The Android side of the app: Wi-Fi binding, the foreground service and
/// system dialogs. Create one instance, on Android only.
class AndroidHost {
  AndroidHost() {
    _channel.setMethodCallHandler(_onCall);
  }

  static const _channel = MethodChannel('campusp2p/host');

  /// The Wi-Fi network, its address or its gateway changed or disappeared.
  void Function()? onNetworkChanged;

  /// The service woke the phone, which happens a few times an hour. The phone
  /// sleeps again after some seconds.
  void Function()? onWake;

  /// The user pressed stop in the notification. The service is already
  /// stopping, so Android may suspend the process within seconds.
  void Function()? onStopRequested;

  Future<void> _onCall(MethodCall call) async {
    switch (call.method) {
      case 'networkChanged':
        onNetworkChanged?.call();
      case 'wake':
        onWake?.call();
      case 'stopRequested':
        onStopRequested?.call();
      default:
        throw MissingPluginException();
    }
  }

  /// Null without a Wi-Fi network that has an IPv4 address and gateway.
  Future<NetworkInfo?> networkInfo() async {
    final raw = await _channel.invokeMethod<Object?>('networkInfo');
    if (raw is! Map) return null;
    final address = _ipv4(raw['address']);
    final gateway = _ipv4(raw['gateway']);
    if (address == null || gateway == null) return null;
    return NetworkInfo(localAddress: address, gateway: gateway);
  }

  /// Also remembers the choice for the next boot. False when Android refused
  /// to start the service now.
  Future<bool> startService() => _ask('startService');

  /// Also keeps the service off after the next boot.
  Future<void> stopService() => _channel.invokeMethod<void>('stopService');

  Future<bool> isIgnoringBattery() => _ask('isIgnoringBattery');

  /// True when the system dialog opened, not when the user agreed; read
  /// [isIgnoringBattery] when the app resumes.
  Future<bool> requestIgnoreBattery() => _ask('requestIgnoreBattery');

  /// The phone will not start the app after a reboot until the user allows it.
  Future<bool> isAutostartBlocked() => _ask('autostartBlocked');

  /// Opens the settings page with the switch.
  Future<bool> openAutostart() => _ask('openAutostart');

  /// True when notifications are allowed after the user's decision.
  Future<bool> requestNotifications() => _ask('requestNotifications');

  /// The language of the service notification, 'bn' or 'en'.
  Future<void> setLanguage(String code) => _channel.invokeMethod<void>('setLanguage', code);

  /// Copies without showing the text in the system's clipboard preview, and asks
  /// keyboards not to keep it.
  Future<void> copySensitive(String text) => _channel.invokeMethod<void>('copySensitive', text);

  /// Blocks screenshots and the preview in the recent apps list.
  Future<void> setSecureScreen(bool secure) =>
      _channel.invokeMethod<void>('setSecureScreen', secure);

  Future<bool> _ask(String method) async =>
      await _channel.invokeMethod<bool>(method) ?? false;

  static InternetAddress? _ipv4(Object? value) {
    if (value is! String) return null;
    final address = InternetAddress.tryParse(value);
    if (address == null ||
        address.type != InternetAddressType.IPv4 ||
        address.address != value ||
        address.isLoopback) {
      return null;
    }
    final first = address.rawAddress[0];
    return first == 0 || first >= 224 ? null : address;
  }
}
