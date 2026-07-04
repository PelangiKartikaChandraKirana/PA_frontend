import 'dart:math';
import 'package:geolocator/geolocator.dart';
import 'package:flutter/foundation.dart';


class GeofenceCheckResult {
  final bool isWithinArea;
  final double distanceMeters;
  final Position position;

  GeofenceCheckResult({
    required this.isWithinArea,
    required this.distanceMeters,
    required this.position,
  });
}


class GeofenceService {
  /// Hitung jarak dua koordinat dengan rumus Haversine, hasil dalam meter.
  static double calculateDistanceMeters(
    double lat1,
    double lon1,
    double lat2,
    double lon2,
  ) {
    const earthRadius = 6371000.0; // meter
    final dLat = _toRadians(lat2 - lat1);
    final dLon = _toRadians(lon2 - lon1);

    final a = sin(dLat / 2) * sin(dLat / 2) +
        cos(_toRadians(lat1)) *
            cos(_toRadians(lat2)) *
            sin(dLon / 2) *
            sin(dLon / 2);
    final c = 2 * atan2(sqrt(a), sqrt(1 - a));
    return earthRadius * c;
  }

  static double _toRadians(double degree) => degree * (pi / 180);

  /// Pastikan permission lokasi sudah didapat, lalu ambil posisi user.
  static Future<Position> getCurrentPosition() async {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      throw Exception(
        'Layanan lokasi (GPS) tidak aktif. Mohon aktifkan terlebih dahulu.',
      );
    }

    LocationPermission permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied) {
      throw Exception('Izin lokasi ditolak');
    }
    if (permission == LocationPermission.deniedForever) {
      throw Exception(
        'Izin lokasi ditolak permanen. Aktifkan via Settings aplikasi.',
      );
    }

    // AndroidSettings dg forceLocationManager = true agar
    // mock location dari Extended Controls emulator terbaca langsung
    // tanpa cache dari Fused Location Provider.
    final position = await Geolocator.getCurrentPosition(
      locationSettings: defaultTargetPlatform == TargetPlatform.android
          ? AndroidSettings(
              accuracy: LocationAccuracy.high,
              forceLocationManager: true,
            )
          : const LocationSettings(accuracy: LocationAccuracy.high),
    );

    debugPrint(
      '[GeofenceService] Posisi: lat=${position.latitude}, '
      'lng=${position.longitude}, isMocked=${position.isMocked}',
    );

    // Anti-spoofing: blokir fake GPS hanya pada build release.
    // Pada debug/emulator dibiarkan lolos agar pengujian mock bisa berjalan yaaaaa.
    if (position.isMocked && kReleaseMode) {
      throw Exception(
        'Terdeteksi lokasi palsu (fake GPS). Presensi tidak dapat dilakukan.',
      );
    }

    return position;
  }

  /// Cek posisi user saat ini berada dalam radius OPD.
  static Future<GeofenceCheckResult> checkWithinArea({
    required double opdLatitude,
    required double opdLongitude,
    required double radiusMeters,
  }) async {
    final position = await getCurrentPosition();
    final distance = calculateDistanceMeters(
      position.latitude,
      position.longitude,
      opdLatitude,
      opdLongitude,
    );

    debugPrint(
      '[GeofenceService] Jarak ke OPD: ${distance.toStringAsFixed(1)}m '
      '(radius: ${radiusMeters.toStringAsFixed(0)}m, '
      'dalam area: ${distance <= radiusMeters})',
    );

    return GeofenceCheckResult(
      isWithinArea: distance <= radiusMeters,
      distanceMeters: distance,
      position: position,
    );
  }
}