import 'api_service.dart';
import 'server_time_service.dart';

enum AttendanceMode {
  checkIn,
  apel,
  checkOut,
  outsideHours,
}

enum AttendanceScheduleMode {
  official,
  demoCheckIn,
  demoCheckOut,
  demoFlexible,
}

class AttendanceRules {
  static final ApiService _apiService = ApiService();

  static AttendanceScheduleMode currentScheduleMode =
      AttendanceScheduleMode.official;

  static DateTime? _lastScheduleSyncAt;
  static List<_ScheduleEntry> _scheduleEntries = [];
  static bool _isSyncInProgress = false;

  // FIX: simpan jadwal terakhir yang berhasil dicocokkan (per hari ini),

  static _ScheduleEntry? _lastMatchedSchedule;

  static Future<void> syncSchedulesFromApi({bool force = false}) async {
    if (_isSyncInProgress) {
      return;
    }

    final now = DateTime.now();
    if (!force &&
        _lastScheduleSyncAt != null &&
        now.difference(_lastScheduleSyncAt!) < const Duration(minutes: 5)) {
      // DEBUG: hapus print ini setelah masalah sync selesai didiagnosa
      print('DEBUG SYNC: dilewati karena masih dalam cache 5 menit');
      return;
    }

    // DEBUG: hapus print ini setelah masalah sync selesai didiagnosa
    print('DEBUG SYNC: mulai sync jadwal...');
    _isSyncInProgress = true;
    try {
      final response = await _apiService.getAttendanceSchedules();
      // DEBUG: hapus print ini setelah masalah sync selesai didiagnosa
      print('DEBUG SYNC RESPONSE: $response');

      final categories = (response['categories'] as List?) ?? const [];
      final schedules = (response['schedules'] as List?) ?? const [];
      // DEBUG: hapus print ini setelah masalah sync selesai didiagnosa
      print(
          'DEBUG SYNC: categories=${categories.length}, schedules=${schedules.length}');

      final Map<int, int> categoryPriority = {};
      final Map<int, DateTime?> categoryStart = {};
      final Map<int, DateTime?> categoryEnd = {};
      for (final raw in categories) {
        if (raw is! Map) continue;
        final id = _toInt(raw['id']);
        final priority = _toInt(raw['priority']);
        if (id != null) {
          categoryPriority[id] = priority ?? 9999;
          categoryStart[id] = _toDate(raw['start_date']);
          categoryEnd[id] = _toDate(raw['end_date']);
        }
      }

      final parsed = <_ScheduleEntry>[];
      for (final raw in schedules) {
        if (raw is! Map) continue;

        final day = _toInt(raw['day_of_week']);
        final start = _parseMinutes(raw['start_time']?.toString());
        final end = _parseMinutes(raw['end_time']?.toString());
        final isActive = _toBool(raw['is_active']);

        if (day == null || start == null || end == null || !isActive) {
          continue;
        }

        final categoryId = _toInt(raw['category_id']);
        final tolerance = _toInt(raw['tolerance_minutes']) ?? 0;
        final category = raw['category'];

        final priorityFromRelation =
            category is Map ? _toInt(category['priority']) : null;
        final priority = priorityFromRelation ??
            (categoryId != null ? categoryPriority[categoryId] : null) ??
            9999;

        final catStartFromRelation =
            category is Map ? _toDate(category['start_date']) : null;
        final catEndFromRelation =
            category is Map ? _toDate(category['end_date']) : null;
        final categoryStartDate = catStartFromRelation ??
            (categoryId != null ? categoryStart[categoryId] : null);
        final categoryEndDate = catEndFromRelation ??
            (categoryId != null ? categoryEnd[categoryId] : null);

        parsed.add(_ScheduleEntry(
          dayOfWeek: day,
          startMinutes: start,
          endMinutes: end,
          toleranceMinutes: tolerance,
          categoryPriority: priority,
          categoryStartDate: categoryStartDate,
          categoryEndDate: categoryEndDate,
        ));
      }

      parsed.sort((a, b) {
        final p = a.categoryPriority.compareTo(b.categoryPriority);
        if (p != 0) return p;
        return a.startMinutes.compareTo(b.startMinutes);
      });

      _scheduleEntries = parsed;
      // DEBUG: hapus print ini setelah masalah sync selesai didiagnosa
      print('DEBUG SYNC: total schedule entries ter-parse = ${parsed.length}');
      for (final e in parsed) {
        print(
            'DEBUG SYNC entry: day=${e.dayOfWeek} start=${e.startMinutes} end=${e.endMinutes} prio=${e.categoryPriority}');
      }
      _lastScheduleSyncAt = now;
    } catch (e, stack) {
      // DEBUG: hapus print ini setelah masalah sync selesai didiagnosa
      print('DEBUG SYNC ERROR: $e');
      print('DEBUG SYNC STACK: $stack');
      // Keep previous cache if API is temporarily unavailable.
    } finally {
      _isSyncInProgress = false;
    }
  }

  static AttendanceMode getAttendanceMode(DateTime now) {
    switch (currentScheduleMode) {
      case AttendanceScheduleMode.demoCheckIn:
        _lastMatchedSchedule = null;
        return AttendanceMode.checkIn;

      case AttendanceScheduleMode.demoCheckOut:
        _lastMatchedSchedule = null;
        return AttendanceMode.checkOut;

      case AttendanceScheduleMode.demoFlexible:
        _lastMatchedSchedule = null;
        final minutes = now.hour * 60 + now.minute;
        if (minutes < 15 * 60) {
          return AttendanceMode.checkIn;
        } else {
          return AttendanceMode.checkOut;
        }

      case AttendanceScheduleMode.official:
        return _officialMode(now);
    }
  }

  static AttendanceMode _officialMode(DateTime now) {
    final int weekday = now.weekday; // 1 = Senin ... 7 = Minggu
    final int minutes = now.hour * 60 + now.minute;

    final schedule = _scheduleForWeekday(weekday, now);
    _lastMatchedSchedule = schedule;

    if (schedule == null) {
      return AttendanceMode.outsideHours;
    }

    const earlyBufferMinutes = 60; // boleh presensi masuk max 1 jam lebih awal
    // FIX: beri toleransi checkout yang telat, supaya tidak jatuh ke outsideHours
    const lateBufferMinutes = 180; // boleh presensi pulang sampai 3 jam setelah jam pulang resmi

    final windowStart =
        (schedule.startMinutes - earlyBufferMinutes).clamp(0, 24 * 60);
    final windowEnd =
        (schedule.endMinutes + lateBufferMinutes).clamp(0, 24 * 60); // FIX
    final midPoint = (schedule.startMinutes + schedule.endMinutes) ~/ 2;

    if (minutes < windowStart || minutes > windowEnd) {
      return AttendanceMode.outsideHours;
    }

    if (minutes < midPoint) {
      return AttendanceMode.checkIn;
    }

    return AttendanceMode.checkOut;
  }

  static String getInstructionText(DateTime now) {
    final mode = getAttendanceMode(now);

    switch (mode) {
      case AttendanceMode.checkIn:
        return 'Arahkan wajah ke lingkaran untuk absensi masuk';
      case AttendanceMode.apel:
        return 'Arahkan wajah ke lingkaran untuk absensi apel pagi';
      case AttendanceMode.checkOut:
        return 'Arahkan wajah ke lingkaran untuk absensi pulang';
      case AttendanceMode.outsideHours:
        return 'Saat ini di luar jam absensi';
    }
  }

  static String getModeValue(AttendanceMode mode) {
    if (mode == AttendanceMode.checkIn) return 'masuk';
    if (mode == AttendanceMode.apel) return 'apel';
    if (mode == AttendanceMode.checkOut) return 'pulang';

    // mode == outsideHours
    final schedule = _lastMatchedSchedule;
    final serverNow =
        ServerTimeService.isSynced ? ServerTimeService.now() : DateTime.now();

    if (schedule != null) {
      final minutes = serverNow.hour * 60 + serverNow.minute;
      final midPoint = (schedule.startMinutes + schedule.endMinutes) ~/ 2;
      return minutes < midPoint ? 'masuk' : 'pulang';
    }

    // FIX: sebelumnya kode ini selalu `return 'masuk';` apapun jam berapa
    // sekarang, ini adalah bug utama yang membuat checkout tidak pernah
    // tercatat ketika _lastMatchedSchedule null (misalnya jadwal belum
    // ter-sync dari API). Sekarang fallback tetap menghitung berdasarkan
    // jam saat ini, dengan tengah hari (12:00) sebagai pembatas darurat.
    final fallbackMidPoint = 12 * 60;
    final minutes = serverNow.hour * 60 + serverNow.minute;
    return minutes < fallbackMidPoint ? 'masuk' : 'pulang';
  }

  static _ScheduleEntry? _scheduleForWeekday(int weekday, DateTime now) {
    for (final item in _scheduleEntries) {
      if (item.dayOfWeek != weekday) continue;

      final startOk =
          item.categoryStartDate == null || !now.isBefore(item.categoryStartDate!);
      final endOk =
          item.categoryEndDate == null || !now.isAfter(item.categoryEndDate!);

      if (startOk && endOk) {
        return item;
      }
    }
    return null;
  }

  static int? _toInt(dynamic value) {
    if (value == null) return null;
    if (value is int) return value;
    return int.tryParse(value.toString());
  }

  static bool _toBool(dynamic value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    final parsed = value?.toString().toLowerCase();
    return parsed == '1' || parsed == 'true';
  }

  static DateTime? _toDate(dynamic value) {
    if (value == null) return null;
    return DateTime.tryParse(value.toString());
  }

  static int? _parseMinutes(String? timeValue) {
    if (timeValue == null || timeValue.isEmpty) {
      return null;
    }

    final parts = timeValue.split(':');
    if (parts.length < 2) {
      return null;
    }

    final hour = int.tryParse(parts[0]);
    final minute = int.tryParse(parts[1]);
    if (hour == null || minute == null) {
      return null;
    }

    return hour * 60 + minute;
  }
}

class _ScheduleEntry {
  final int dayOfWeek;
  final int startMinutes;
  final int endMinutes;
  final int toleranceMinutes;
  final int categoryPriority;
  // FIX: field baru untuk filter kategori aktif berdasarkan tanggal.
  final DateTime? categoryStartDate;
  final DateTime? categoryEndDate;

  const _ScheduleEntry({
    required this.dayOfWeek,
    required this.startMinutes,
    required this.endMinutes,
    required this.toleranceMinutes,
    required this.categoryPriority,
    this.categoryStartDate,
    this.categoryEndDate,
  });
}