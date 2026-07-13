import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'camera_presensi_page.dart';
import 'package:google_fonts/google_fonts.dart';
import '../services/api_service.dart';
import '../services/attendance_rules.dart';
import 'login_page.dart';
import 'riwayat_kehadiran_page.dart';
import 'prosentase_page.dart';
import 'status_kehadiran_page.dart';
import 'laporan_bulanan_page.dart';
import 'dokumen_ketidakhadiran_page.dart';
import 'laporan_kendala_page.dart';
import 'package:provider/provider.dart';
import '../services/theme_manager.dart';

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  Timer? _timer;
  DateTime now = DateTime.now();

  String userName = 'Pengguna';
  String userNip = '-';

  // Ringkasan "Hari Kerja / Hadir / Izin-Alpha" dari endpoint /dashboard.
  int _hariKerja = 0;
  int _hadir = 0;
  int _izinAlpha = 0;
  bool _isLoadingStats = true;

  @override
  void initState() {
    super.initState();
    _loadUser();
    _loadDashboardStats();

    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      setState(() {
        now = DateTime.now();
      });
    });
  }

  Future<void> _loadUser() async {
    final prefs = await SharedPreferences.getInstance();

    if (!mounted) return;
    setState(() {
      userName =
          prefs.getString('name') ?? prefs.getString('user_name') ?? 'Pengguna';
      userNip = prefs.getString('nip') ?? prefs.getString('user_nip') ?? '-';
    });
  }

  Future<void> _loadDashboardStats() async {
    try {
      final result = await ApiService().getDashboard();

      // Payload bisa dibungkus di 'data', atau flat langsung di root.
      final Map<dynamic, dynamic> data =
          (result['data'] is Map) ? result['data'] as Map : result;

      // NOTE: nama field di bawah ini masih tebakan (belum ada contoh
      // response asli dari endpoint /dashboard). Kalau field BE-nya beda,
      // tinggal sesuaikan key yang dicari di masing-masing baris ini.
      final hariKerja = data['hari_kerja'] ??
          data['working_days'] ??
          data['total_hari_kerja'];
      final hadir = data['hadir'] ?? data['present'] ?? data['total_hadir'];
      final izinAlpha = data['izin_alpha'] ??
          data['izin'] ??
          data['alpha'] ??
          data['total_izin_alpha'];

      if (!mounted) return;
      setState(() {
        _hariKerja = ApiService.parseIntValue(hariKerja);
        _hadir = ApiService.parseIntValue(hadir);
        _izinAlpha = ApiService.parseIntValue(izinAlpha);
        _isLoadingStats = false;
      });
    } catch (e) {
      debugPrint('Gagal memuat ringkasan dashboard: $e');
      if (mounted) {
        setState(() {
          _isLoadingStats = false;
        });
      }
    }
  }

  Future<void> _logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.clear();

    if (!mounted) return;

    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (route) => false,
    );
  }

  String twoDigits(int n) => n.toString().padLeft(2, '0');

  String get formattedDate {
    const hari = [
      'Senin',
      'Selasa',
      'Rabu',
      'Kamis',
      'Jumat',
      'Sabtu',
      'Minggu',
    ];

    const bulan = [
      'Januari',
      'Februari',
      'Maret',
      'April',
      'Mei',
      'Juni',
      'Juli',
      'Agustus',
      'September',
      'Oktober',
      'November',
      'Desember',
    ];

    return '${hari[now.weekday - 1]}, ${twoDigits(now.day)} ${bulan[now.month - 1]} ${now.year}';
  }

  String get greeting {
    final hour = now.hour;
    if (hour >= 0 && hour < 11) return 'Selamat Pagi,';
    if (hour >= 11 && hour < 15) return 'Selamat Siang,';
    if (hour >= 15 && hour < 19) return 'Selamat Sore,';
    return 'Selamat Malam,';
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    
    final menus = [
      DashboardMenuItem(
        title: 'Lapor\nKehadiran',
        subtitle: 'Absen hari ini',
        icon: Icons.qr_code_scanner_rounded,
        color: const Color(0xFF0EA5E9),
        onTap: () async {
          final nav = Navigator.of(context);
          final api = ApiService();

          showDialog(
            context: context,
            barrierDismissible: false,
            builder: (_) => Center(child: CircularProgressIndicator(color: isDark ? Colors.cyanAccent : theme.primaryColor)),
          );

          try {
            final now = DateTime.now();
            
            // Check Weekend (Dilewati jika sedang dalam mode Dev/Debug)
            if (!kDebugMode && (now.weekday == DateTime.saturday || now.weekday == DateTime.sunday)) {
              nav.pop();
              if (!mounted) return;
              _showWarning(context, 'Hari Libur', 'Absensi tidak tersedia pada hari Sabtu dan Minggu.');
              return;
            }

            final statusRes = await api.getTodayAttendance();
            nav.pop();

            final data = statusRes['data'];
            
            // Check Leave Status (assuming the API returns is_on_leave or similar)
            if (data?['is_on_leave'] == true || data?['status'] == 'CUTI' || data?['status'] == 'IZIN') {
              if (!mounted) return;
              _showWarning(
                context, 
                'Status Cuti/Izin', 
                'Anda sedang dalam status ${data?['status'] ?? 'Cuti/Izin'}. Absensi tidak diperlukan.'
              );
              return;
            }

            final checkInAt = data?['check_in_at'];
            final apelAt = data?['apel_at'];
            final checkOutAt = data?['check_out_at'];
            final mode = AttendanceRules.getAttendanceMode(now);

            if (mode == AttendanceMode.checkOut && checkInAt == null) {
              if (!mounted) return;
              _showWarning(context, 'Peringatan Absensi', 'Anda belum melakukan absensi MASUK hari ini.');
              return;
            }

            if (mode == AttendanceMode.checkIn && checkInAt != null) {
              if (!mounted) return;
              _showWarning(context, 'Sudah Absen', 'Anda sudah melakukan absensi MASUK pada pukul $checkInAt.');
              return;
            }

            if (mode == AttendanceMode.apel && apelAt != null) {
              if (!mounted) return;
              _showWarning(context, 'Sudah Absen Apel', 'Anda sudah melakukan absensi APEL pada pukul $apelAt.');
              return;
            }

            if (mode == AttendanceMode.checkOut && checkOutAt != null) {
              if (!mounted) return;
              _showWarning(context, 'Sudah Absen', 'Anda sudah melakukan absensi PULANG pada pukul $checkOutAt.');
              return;
            }

            final result = await nav.push(
              MaterialPageRoute(builder: (_) => const CameraPresensiPage()),
            );

            if (!mounted) return;

            if (result != null && result is Map && result['success'] == true) {
              nav.push(
                MaterialPageRoute(
                  builder: (_) => RiwayatKehadiranPage(
                    fromAbsensi: true,
                    lastAbsensiMessage: result['message']?.toString(),
                  ),
                ),
              );
            }
          } catch (e) {
            nav.pop();
            if (!mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Gagal mengecek status: $e')),
            );
          }
        },
        onLongPress: () {
          if (kReleaseMode) return;
          Navigator.push(context, MaterialPageRoute(builder: (_) => const CameraPresensiPage(isBypass: true)));
        },
      ),
      DashboardMenuItem(
        title: 'Riwayat\nAbsensi',
        subtitle: 'Lihat histori',
        icon: Icons.history_toggle_off_rounded,
        color: const Color(0xFF8B5CF6),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const RiwayatKehadiranPage())),
      ),
      DashboardMenuItem(
        title: 'Status\nKerja',
        subtitle: 'Aktif / Nonaktif',
        icon: Icons.assignment_turned_in_rounded,
        color: const Color(0xFF10B981),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const StatusKehadiranPage())),
      ),
      DashboardMenuItem(
        title: 'Laporan\nBulanan',
        subtitle: 'Rekap per bulan',
        icon: Icons.analytics_outlined,
        color: const Color(0xFFF59E0B),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const LaporanBulananPage())),
      ),
      DashboardMenuItem(
        title: 'Dokumen\nKetidakhadiran',
        subtitle: 'Upload / unduh',
        icon: Icons.description_outlined,
        color: const Color(0xFF3B82F6),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const DokumenKetidakhadiranPage())),
      ),
      DashboardMenuItem(
        title: 'Laporan\nKendala',
        subtitle: 'Laporkan masalah',
        icon: Icons.report_problem_outlined,
        color: const Color(0xFFEF4444),
        onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const LaporanKendalaPage())),
      ),
    ];

    final tppMenu = DashboardMenuItem(
      title: 'Analisis TPP',
      subtitle: 'Evaluasi kinerja & tunjangan',
      icon: Icons.insights_rounded,
      color: const Color(0xFF10B981),
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ProsentasePage())),
    );

    return Scaffold(
      backgroundColor: isDark ? const Color(0xFF0F172A) : const Color(0xFFF8FAFC),
      body: Stack(
        children: [
          // Dynamic Background
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: isDark 
                    ? [const Color(0xFF1E293B), const Color(0xFF0F172A), const Color(0xFF1E1B4B)]
                    : [const Color(0xFFF1F5F9), const Color(0xFFE2E8F0), const Color(0xFFCBD5E1)],
                ),
              ),
            ),
          ),
          // Subtle decorative glow — no watermark/pattern
          Positioned(
            top: -100,
            right: -50,
            child: Container(
              width: 300,
              height: 300,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: (isDark ? Colors.blue[900] : Colors.blue[100])?.withOpacity(0.3),
              ),
            ),
          ),
          
          CustomScrollView(
            physics: const BouncingScrollPhysics(),
            slivers: [
              // Header — gradient card, matches reference design
              SliverToBoxAdapter(
                child: _buildHeaderSection(isDark),
              ),

              // Main Content
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                sliver: SliverMainAxisGroup(
                  slivers: [
                    SliverToBoxAdapter(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const SizedBox(height: 20),
                          _buildPremiumClockCard(isDark),
                          const SizedBox(height: 32),
                          _buildSectionTitle('Layanan Utama', isDark),
                          const SizedBox(height: 20),
                        ],
                      ),
                    ),
                    SliverGrid(
                      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 2,
                        crossAxisSpacing: 16,
                        mainAxisSpacing: 16,
                        childAspectRatio: 1.02,
                      ),
                      delegate: SliverChildBuilderDelegate(
                        (context, index) => _buildModernMenuCard(menus[index], isDark),
                        childCount: menus.length,
                      ),
                    ),
                    SliverToBoxAdapter(
                      child: Column(
                        children: [
                          const SizedBox(height: 16),
                          _buildWideMenuCard(tppMenu, isDark),
                          const SizedBox(height: 24),
                          _buildFooterRow(isDark),
                          const SizedBox(height: 80),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildHeaderSection(bool isDark) {
    final headerColors = isDark
        ? [const Color(0xFF1E1B4B), const Color(0xFF312E81)]
        : [const Color(0xFF2563EB), const Color(0xFF1D4ED8)];

    const hariShort = ['SENIN', 'SELASA', 'RABU', 'KAMIS', 'JUMAT', 'SABTU', 'MINGGU'];
    const bulanShort = [
      'JAN', 'FEB', 'MAR', 'APR', 'MEI', 'JUN',
      'JUL', 'AGU', 'SEP', 'OKT', 'NOV', 'DES',
    ];

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 26),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: headerColors,
        ),
        borderRadius: const BorderRadius.only(
          bottomLeft: Radius.circular(32),
          bottomRight: Radius.circular(32),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(isDark ? 0.3 : 0.15),
            blurRadius: 20,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Greeting, name, NIP + theme/logout icons
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          greeting,
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.75),
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Consumer<ThemeManager>(
                          builder: (context, themeManager, _) {
                            IconData icon;
                            if (themeManager.themeMode == ThemeMode.light) {
                              icon = Icons.wb_sunny_rounded;
                            } else if (themeManager.themeMode == ThemeMode.dark) {
                              icon = Icons.nightlight_round;
                            } else {
                              icon = Icons.brightness_auto_rounded;
                            }
                            return _headerIconButton(
                              icon: icon,
                              tooltip: 'Ganti tampilan',
                              onTap: () => _showThemePicker(context, themeManager, isDark),
                            );
                          },
                        ),
                        const SizedBox(width: 4),
                        _headerIconButton(
                          icon: Icons.logout_rounded,
                          tooltip: 'Keluar',
                          onTap: () => _confirmLogout(context, isDark),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      userName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: GoogleFonts.outfit(
                        color: Colors.white,
                        fontSize: 23,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.3,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Icon(Icons.badge_outlined, size: 14, color: Colors.white.withOpacity(0.75)),
                        const SizedBox(width: 5),
                        Text(
                          'NIP. $userNip',
                          style: TextStyle(
                            color: Colors.white.withOpacity(0.85),
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              // Day / date / time
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Text(
                    hariShort[now.weekday - 1],
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.75),
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        twoDigits(now.day),
                        style: GoogleFonts.outfit(
                          color: Colors.white,
                          fontSize: 26,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        bulanShort[now.month - 1],
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.85),
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.15),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.access_time_rounded, size: 12, color: Colors.white),
                        const SizedBox(width: 4),
                        Text(
                          '${twoDigits(now.hour)}:${twoDigits(now.minute)} · ${now.year}',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
              ),
              const SizedBox(height: 24),
              _buildHeaderStatsRow(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeaderStatsRow() {
    Widget statCard(String value, String label) {
      return Expanded(
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 16),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.12),
                blurRadius: 12,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            children: [
              _isLoadingStats
                  ? const SizedBox(
                      height: 24,
                      width: 24,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        color: Color(0xFF2563EB),
                      ),
                    )
                  : Text(
                      value,
                      style: GoogleFonts.outfit(
                        color: const Color(0xFF0F172A),
                        fontSize: 26,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
              const SizedBox(height: 6),
              Text(
                label,
                textAlign: TextAlign.center,
                style: GoogleFonts.outfit(
                  color: Colors.black45,
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 0.5,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Row(
      children: [
        statCard('$_hariKerja', 'HARI KERJA'),
        const SizedBox(width: 12),
        statCard('$_hadir', 'HADIR'),
        const SizedBox(width: 12),
        statCard('$_izinAlpha', 'IZIN/ALPHA'),
      ],
    );
  }

  Widget _headerIconButton({
    required IconData icon,
    required VoidCallback onTap,
    String? tooltip,
  }) {
    return Material(
      color: Colors.white.withOpacity(0.15),
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: onTap,
        child: Tooltip(
          message: tooltip ?? '',
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Icon(icon, size: 15, color: Colors.white),
          ),
        ),
      ),
    );
  }

  void _confirmLogout(BuildContext context, bool isDark) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: isDark ? const Color(0xFF1E293B) : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        title: Row(
          children: [
            const Icon(Icons.logout_rounded, color: Color(0xFFF43F5E)),
            const SizedBox(width: 12),
            Text(
              'Keluar',
              style: TextStyle(color: isDark ? Colors.white : Colors.black87, fontSize: 18, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Text(
          'Apakah kamu yakin ingin keluar dari akun ini?',
          style: TextStyle(color: isDark ? Colors.white70 : Colors.black54, fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(
              'BATAL',
              style: TextStyle(color: isDark ? Colors.white60 : Colors.black45, fontWeight: FontWeight.w700),
            ),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              _logout();
            },
            child: const Text(
              'KELUAR',
              style: TextStyle(color: Color(0xFFF43F5E), fontWeight: FontWeight.w900),
            ),
          ),
        ],
      ),
    );
  }

  void _showThemePicker(BuildContext context, ThemeManager themeManager, bool isDark) {
    Widget option({
      required IconData icon,
      required String label,
      required ThemeMode mode,
    }) {
      final selected = themeManager.themeMode == mode;
      return InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () {
          themeManager.setThemeMode(mode);
          Navigator.pop(context);
        },
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
          margin: const EdgeInsets.only(bottom: 10),
          decoration: BoxDecoration(
            color: selected
                ? (isDark ? Colors.cyanAccent.withOpacity(0.12) : const Color(0xFF2563EB).withOpacity(0.08))
                : (isDark ? Colors.white.withOpacity(0.04) : Colors.black.withOpacity(0.03)),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: selected
                  ? (isDark ? Colors.cyanAccent.withOpacity(0.4) : const Color(0xFF2563EB).withOpacity(0.4))
                  : Colors.transparent,
            ),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 20,
                color: selected
                    ? (isDark ? Colors.cyanAccent : const Color(0xFF2563EB))
                    : (isDark ? Colors.white.withOpacity(0.7) : Colors.black54),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  label,
                  style: GoogleFonts.outfit(
                    color: isDark ? Colors.white : Colors.black87,
                    fontSize: 14,
                    fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                  ),
                ),
              ),
              if (selected)
                Icon(
                  Icons.check_circle_rounded,
                  size: 18,
                  color: isDark ? Colors.cyanAccent : const Color(0xFF2563EB),
                ),
            ],
          ),
        ),
      );
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: isDark ? const Color(0xFF1E293B) : Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (ctx) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 20),
                  decoration: BoxDecoration(
                    color: isDark ? Colors.white.withOpacity(0.2) : Colors.black.withOpacity(0.15),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              Text(
                'Tampilan',
                style: GoogleFonts.outfit(
                  color: isDark ? Colors.white : Colors.black87,
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 16),
              option(icon: Icons.wb_sunny_rounded, label: 'Terang', mode: ThemeMode.light),
              option(icon: Icons.nightlight_round, label: 'Gelap', mode: ThemeMode.dark),
              option(icon: Icons.brightness_auto_rounded, label: 'Ikuti Sistem', mode: ThemeMode.system),
            ],
          ),
        );
      },
    );
  }

  Widget _buildPremiumClockCard(bool isDark) {
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(32),
        boxShadow: [
          BoxShadow(
            color: (isDark ? Colors.black : Colors.blue.withOpacity(0.1)),
            blurRadius: 20,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(32),
        child: Container(
          padding: const EdgeInsets.all(28),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isDark 
                ? [const Color(0xFF312E81), const Color(0xFF1E1B4B)]
                : [const Color(0xFF2563EB), const Color(0xFF1D4ED8)],
            ),
          ),
          child: Stack(
            children: [
              Positioned(
                right: -20,
                bottom: -20,
                child: Icon(
                  Icons.access_time_rounded,
                  size: 100,
                  color: Colors.white.withOpacity(0.05),
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.white.withOpacity(0.15),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      formattedDate.toUpperCase(),
                      style: const TextStyle(
                        color: Colors.white, 
                        fontSize: 10, 
                        fontWeight: FontWeight.w800, 
                        letterSpacing: 1.2
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        '${twoDigits(now.hour)}:${twoDigits(now.minute)}',
                        style: GoogleFonts.outfit(
                          color: Colors.white, 
                          fontSize: 52, 
                          fontWeight: FontWeight.w900, 
                          letterSpacing: -1
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        twoDigits(now.second),
                        style: GoogleFonts.outfit(
                          color: Colors.white.withOpacity(0.4), 
                          fontSize: 22, 
                          fontWeight: FontWeight.w700
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSectionTitle(String title, bool isDark) {
    return Row(
      children: [
        Container(
          width: 4, 
          height: 16, 
          decoration: BoxDecoration(
            color: isDark ? Colors.cyanAccent : const Color(0xFF2563EB), 
            borderRadius: BorderRadius.circular(2)
          )
        ),
        const SizedBox(width: 12),
        Text(
          title,
          style: TextStyle(
            color: isDark ? Colors.white : Colors.black87, 
            fontSize: 16, 
            fontWeight: FontWeight.w800, 
            letterSpacing: 0.5
          ),
        ),
      ],
    );
  }

  Widget _buildModernMenuCard(DashboardMenuItem item, bool isDark) {
    final titleText = item.title.replaceAll('\n', ' ');
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: item.onTap,
        onLongPress: item.onLongPress,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF1E293B) : Colors.white,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: isDark ? Colors.white.withOpacity(0.06) : Colors.black.withOpacity(0.03),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(isDark ? 0.15 : 0.04),
                blurRadius: 14,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: item.color.withOpacity(isDark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(item.icon, color: item.color, size: 22),
              ),
              const SizedBox(height: 10),
              Text(
                titleText,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: GoogleFonts.outfit(
                  color: isDark ? Colors.white : Colors.black87,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w800,
                  height: 1.15,
                ),
              ),
              if (item.subtitle.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  item.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.outfit(
                    color: isDark ? Colors.white.withOpacity(0.55) : Colors.black45,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWideMenuCard(DashboardMenuItem item, bool isDark) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: item.onTap,
        borderRadius: BorderRadius.circular(24),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            color: isDark ? const Color(0xFF1E293B) : Colors.white,
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: isDark ? Colors.white.withOpacity(0.06) : Colors.black.withOpacity(0.03),
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(isDark ? 0.15 : 0.04),
                blurRadius: 14,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: item.color.withOpacity(isDark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Icon(item.icon, color: item.color, size: 24),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      style: GoogleFonts.outfit(
                        color: isDark ? Colors.white : Colors.black87,
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    if (item.subtitle.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        item.subtitle,
                        style: GoogleFonts.outfit(
                          color: isDark ? Colors.white.withOpacity(0.5) : Colors.black45,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                color: isDark ? Colors.white.withOpacity(0.3) : Colors.black26,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFooterRow(bool isDark) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(
          'v2.4.1',
          style: GoogleFonts.outfit(
            color: isDark ? Colors.white.withOpacity(0.45) : Colors.black26,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: const BoxDecoration(color: Color(0xFF22C55E), shape: BoxShape.circle),
            ),
            const SizedBox(width: 6),
            Text(
              'Sistem Online',
              style: GoogleFonts.outfit(
                color: isDark ? Colors.white.withOpacity(0.55) : Colors.black45,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ],
    );
  }

  void _showWarning(BuildContext context, String title, String message) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: isDark ? const Color(0xFF1E293B) : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        title: Row(
          children: [
            const Icon(Icons.warning_amber_rounded, color: Colors.amberAccent),
            const SizedBox(width: 12),
            Text(
              title, 
              style: TextStyle(color: isDark ? Colors.white : Colors.black87, fontSize: 18, fontWeight: FontWeight.w800)
            ),
          ],
        ),
        content: Text(
          message, 
          style: TextStyle(color: isDark ? Colors.white70 : Colors.black54, fontSize: 14)
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(
              'MENGERTI', 
              style: TextStyle(color: isDark ? Colors.cyanAccent : const Color(0xFF2563EB), fontWeight: FontWeight.w900)
            ),
          ),
        ],
      ),
    );
  }
}

class DashboardMenuItem {
  final String title;
  final String subtitle;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;
  final VoidCallback? onLongPress; // Tambahkan field ini

  DashboardMenuItem({
    required this.title,
    this.subtitle = '',
    required this.icon,
    required this.color,
    required this.onTap,
    this.onLongPress,
  });
}