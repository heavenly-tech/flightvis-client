/// Configurable emergency phone numbers shown in distress disclaimers.
class EmergencyNumber {
  const EmergencyNumber({required this.number, required this.label});

  final String number;
  final String label;

  static final _numberPattern = RegExp(r'^[0-9+ ]{2,15}$');
  static final _hasDigit = RegExp(r'[0-9]');

  static EmergencyNumber? fromJson(dynamic raw) {
    if (raw is! Map<String, dynamic>) return null;
    final number = (raw['number'] as String?)?.trim();
    final label = (raw['label'] as String?)?.trim();
    if (number == null || number.isEmpty || label == null || label.isEmpty) {
      return null;
    }
    if (!_numberPattern.hasMatch(number)) return null;
    if (!_hasDigit.hasMatch(number)) return null;
    if (label.length > 40) return null;
    return EmergencyNumber(number: number, label: label);
  }

  Map<String, dynamic> toJson() => {'number': number, 'label': label};
}

/// Emergency number list with Chile defaults; clubs may override via server.
class EmergencyNumbersConfig {
  const EmergencyNumbersConfig(this.entries);

  static const chileDefault = EmergencyNumbersConfig([
    EmergencyNumber(number: '133', label: 'Carabineros'),
    EmergencyNumber(number: '131', label: 'ambulancia'),
  ]);

  final List<EmergencyNumber> entries;

  static EmergencyNumbersConfig fromJsonList(dynamic raw) {
    if (raw is! List<dynamic>) return chileDefault;
    final parsed = <EmergencyNumber>[];
    for (final item in raw) {
      final n = EmergencyNumber.fromJson(item);
      if (n != null) parsed.add(n);
    }
    if (parsed.isEmpty) return chileDefault;
    return EmergencyNumbersConfig(parsed);
  }

  static EmergencyNumbersConfig mergeEntries(
    EmergencyNumbersConfig base,
    EmergencyNumbersConfig extra,
  ) {
  final seen = <String>{};
    final out = <EmergencyNumber>[];
    for (final e in [...base.entries, ...extra.entries]) {
      final key = '${e.number}|${e.label}';
      if (seen.add(key)) out.add(e);
    }
    return EmergencyNumbersConfig(out);
  }

  /// Parses optional `emergencyNumbers` from a server JSON object.
  static EmergencyNumbersConfig mergeFromServer(
    Map<String, dynamic>? json, {
    EmergencyNumbersConfig fallback = chileDefault,
  }) {
    if (json == null) return fallback;
    final raw = json['emergencyNumbers'];
    if (raw == null) return fallback;
    final sanitized = <EmergencyNumber>[];
    if (raw is List<dynamic>) {
      for (final item in raw) {
        final n = EmergencyNumber.fromJson(item);
        if (n != null) sanitized.add(n);
      }
    }
    if (sanitized.isEmpty) return fallback;
    return mergeEntries(chileDefault, EmergencyNumbersConfig(sanitized));
  }

  String formatEntriesClause() {
    if (entries.isEmpty) return '';
    return entries.map((e) => '${e.number} ${e.label}').join(', ');
  }

  /// es-CL disclaimer (tú; no voseo). Numbers are interpolated from [entries].
  String distressDisclaimerSentence() {
    final clause = formatEntriesClause();
    return 'Esta alerta complementa, no reemplaza, a 121.5 MHz, al ATC, al ELT '
        'y a los números de emergencia ($clause). '
        'FlightVis no llama a servicios de emergencia; solo avisa a tu club.';
  }
}