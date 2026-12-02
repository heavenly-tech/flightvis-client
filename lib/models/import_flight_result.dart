class ImportFlightResult {
  const ImportFlightResult({required this.flightId, required this.created});

  final String flightId;
  final bool created;

  factory ImportFlightResult.fromJson(Map<String, dynamic> json) {
    return ImportFlightResult(
      flightId: (json['flightId'] as String?)?.trim() ?? '',
      created: json['created'] == true,
    );
  }
}