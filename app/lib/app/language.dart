import 'package:flutter/foundation.dart';

/// Languages of the screens. Messages may use any language.
enum AppLanguage {
  bn('বাংলা'),
  en('English');

  const AppLanguage(this.label);

  /// In the language itself, so that everybody finds their own.
  final String label;
}

final appLanguage = ValueNotifier(AppLanguage.bn);

/// Both texts stand together so that neither can be forgotten.
String tr(String bn, String en) => switch (appLanguage.value) {
      AppLanguage.bn => bn,
      AppLanguage.en => en,
    };
