import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/local_flight.dart';
import '../storage/gpx_flight_codec.dart';
import '../storage/local_flight_store.dart';

const _gpxChannel = MethodChannel('cl.heavenly.flightvis/gpx_export');

/// Shares or saves a local GPX flight file.
class LocalGpxExport {
  static Future<String> shareFlight({
    required LocalFlight flight,
    required LocalFlightStore store,
    required String storageBucket,
  }) async {
    final xml =
        await store.readGpxXml(flight.id, bucket: storageBucket) ??
            GpxFlightCodec.encode(flight, accountBucket: storageBucket);
    final fileName = GpxFlightCodec.exportFileName(flight);
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}$fileName');
    await file.writeAsString(xml);
    await Share.shareXFiles([XFile(file.path)], subject: fileName);
    return fileName;
  }

  static Future<String?> saveToDownloads({
    required LocalFlight flight,
    required LocalFlightStore store,
    required String storageBucket,
  }) async {
    final xml =
        await store.readGpxXml(flight.id, bucket: storageBucket) ??
            GpxFlightCodec.encode(flight, accountBucket: storageBucket);
    final fileName = GpxFlightCodec.exportFileName(flight);
    try {
      final result = await _gpxChannel.invokeMethod<String>(
        'saveGpxToDownloads',
        {'fileName': fileName, 'gpxXml': xml},
      );
      return result ?? fileName;
    } on MissingPluginException {
      return await shareFlight(
        flight: flight,
        store: store,
        storageBucket: storageBucket,
      );
    }
  }
}