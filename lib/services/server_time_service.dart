import 'dart:convert';
import 'package:http/http.dart' as http;

import 'api_service.dart';

/// Service untuk sinkronisasi waktu dengan server, sehingga keputusan
/// mode presensi (masuk/apel/pulang) tidak bisa dimanipulasi dengan
/// mengubah jam pada device pengguna (device time tampering).
class ServerTimeService {
  static Duration? _cachedOffset;
  static DateTime? _lastSyncAt;

  /// Ambil waktu server saat ini lewat endpoint Laravel `/server-time`.
  /// Endpoint ini harus mengembalikan JSON: {"server_time": "<ISO8601>"}
  static Future<DateTime> _fetchServerTime() async {
    final response = await http
        .get(Uri.parse('${ApiService.baseUrl}/server-time'))
        .timeout(const Duration(seconds: 8));

    if (response.statusCode != 200) {
      throw Exception('Gagal mengambil waktu server (HTTP ${response.statusCode})');
    }

    final data = jsonDecode(response.body);
    final raw = data['server_time']?.toString();
    if (raw == null) {
      throw Exception('Response server-time tidak valid');
    }
    return DateTime.parse(raw);
  }

  /// Hitung & cache offset (selisih) antara waktu server dan waktu device.
  /// Dipanggil sekali di awal sesi presensi, lalu dipakai untuk
  /// mengoreksi semua pemanggilan now() berikutnya tanpa harus
  /// request berulang kali ke server.
  static Future<Duration> syncOffset({bool force = false}) async {
    if (!force &&
        _cachedOffset != null &&
        _lastSyncAt != null &&
        DateTime.now().difference(_lastSyncAt!) < const Duration(minutes: 10)) {
      return _cachedOffset!;
    }

    final beforeRequest = DateTime.now();
    final serverTime = await _fetchServerTime();
    final afterRequest = DateTime.now();

    // Kompensasi latency jaringan dengan mengambil titik tengah
    // antara waktu device sebelum & sesudah request.
    final roundTrip = afterRequest.difference(beforeRequest);
    final estimatedDeviceTimeAtServerResponse =
        beforeRequest.add(roundTrip ~/ 2);

    _cachedOffset = serverTime.difference(estimatedDeviceTimeAtServerResponse);
    _lastSyncAt = DateTime.now();

    return _cachedOffset!;
  }

  /// Waktu "now" yang sudah dikoreksi terhadap server.

  /// yang menentukan keabsahan presensi (mode, jam kerja, dsb).
  

  /// tetap divalidasi ulang di server (Laravel pakai now()
  
  /// miliknya sendiri) sebagai sumber kebenaran akhir.
  static DateTime now() {
    final offset = _cachedOffset ?? Duration.zero;
    return DateTime.now().add(offset);
  }

  /// True jika offset belum pernah berhasil disinkronkan sama sekali.
  static bool get isSynced => _cachedOffset != null;
}