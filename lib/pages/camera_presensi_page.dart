import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;
import 'package:google_fonts/google_fonts.dart';
import 'package:geolocator/geolocator.dart';

import '../services/api_service.dart';
import '../services/attendance_rules.dart';
import '../services/attendance_service.dart';
import '../services/liveness_detector.dart';
import '../services/server_time_service.dart';
import '../services/geofence_service.dart';

class CameraPresensiPage extends StatefulWidget {
  final bool isBypass;

  const CameraPresensiPage({super.key, this.isBypass = false});

  @override
  State<CameraPresensiPage> createState() => _CameraPresensiPageState();
}

class _CameraPresensiPageState extends State<CameraPresensiPage>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  CameraController? _cameraController;

  bool _isInitialized = false;
  bool _isProcessingAttendance = false;
  bool _isPreparingCamera = false;
  bool _attendanceSent = false;
  bool _isPageClosing = false;

  AttendanceMode _attendanceMode = AttendanceMode.outsideHours;
  String _statusText = 'Menunggu instruksi...';
  bool _showInstructions = true;

  // Liveness dideteksi on-device (ML Kit): wajah -> kedip -> geleng.
  final LivenessDetector _livenessDetector = LivenessDetector();
  bool _isStreaming = false;
  DateTime _lastFrameAt = DateTime.fromMillisecondsSinceEpoch(0);
  String? _activeSessionId;
  bool _livenessValid = false;
  int _currentStep = 0;
  bool _torchOn = false;

  late final AnimationController _pulseController;

  bool get _effectiveBypass => widget.isBypass && !kReleaseMode;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);

    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 2),
    )..repeat(reverse: true);

    unawaited(AttendanceRules.syncSchedulesFromApi(force: true));
    unawaited(ServerTimeService.syncOffset(force: true).then((_) {
      if (mounted && !_isPageClosing) {
        setState(_refreshAttendanceMode);
      }
    }));
    _refreshAttendanceMode();
  }

  Future<void> _initCamera() async {
    if (_cameraController?.value.isInitialized == true) {
      return;
    }

    setState(() {
      _isPreparingCamera = true;
    });

    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) {
        throw Exception('Kamera tidak ditemukan');
      }

      final frontCamera = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );

      // nv21 (Android) / bgra8888 (iOS) adalah format satu-plane yang
      // dibutuhkan ML Kit untuk deteksi wajah dari image stream.
      final controller = CameraController(
        frontCamera,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: Platform.isAndroid
            ? ImageFormatGroup.nv21
            : ImageFormatGroup.bgra8888,
      );

      _cameraController = controller;

      await controller.initialize();

      if (!mounted || _isPageClosing) {
        unawaited(controller.dispose());
        return;
      }

      await controller.setFlashMode(FlashMode.off);

      setState(() {
        _isInitialized = true;
      });
    } catch (e) {
      debugPrint('Kamera error: $e');
      if (mounted && !_isPageClosing) {
        setState(() {
          _statusText = 'Kamera bermasalah: $e';
        });
      }
    } finally {
      if (mounted && !_isPageClosing) {
        setState(() {
          _isPreparingCamera = false;
        });
      }
    }
  }

  Future<void> _startVerification() async {
    setState(() {
      _showInstructions = false;
      _statusText = 'Memeriksa lokasi presensi...';
      _livenessValid = false;
      _currentStep = 0;
    });

    try {
      // Pre-check geofencing di sisi client. Validasi final tetap
      // dilakukan di server saat submit, karena koordinat dari device
      // bisa dimanipulasi (fake GPS).
      try {
        final geofenceConfig = await ApiService().getGeofenceConfig();
        final opdLat = double.tryParse(geofenceConfig['latitude'].toString());
        final opdLng = double.tryParse(geofenceConfig['longitude'].toString());
        final radius = double.tryParse(
              geofenceConfig['radius_meters']?.toString() ?? '',
            ) ??
            100.0;

        if (opdLat != null && opdLng != null) {
          final geofenceResult = await GeofenceService.checkWithinArea(
            opdLatitude: opdLat,
            opdLongitude: opdLng,
            radiusMeters: radius,
          );

          if (!geofenceResult.isWithinArea) {
            final distanceText =
                geofenceResult.distanceMeters.toStringAsFixed(0);
            throw Exception(
              'Anda berada di luar area presensi (jarak ${distanceText}m, maksimal ${radius.toStringAsFixed(0)}m). '
              'Mohon mendekat ke lokasi kerja Anda.',
            );
          }
        }
      } on Exception catch (e) {
        // Kalau memang error-nya soal di luar area, hentikan proses.
        if (e.toString().contains('luar area')) {
          rethrow;
        }
        // Kalau error lain (misal endpoint geofence belum tersedia,
        // GPS device error sementara, dsb), jangan blokir presensi —
        // biarkan validasi final tetap ditangani server.
        debugPrint('Geofence pre-check dilewati: $e');
      }

      if (!mounted || _isPageClosing) return;

      setState(() {
        _statusText = 'Menyiapkan kamera HP...';
      });

      await _initCamera();

      if (!mounted || _isPageClosing) return;

      // Session id server bersifat opsional untuk liveness lokal.
      // Kalau endpoint tidak tersedia, verifikasi tetap berjalan dan
      // validasi final dilakukan server saat submit absensi.
      try {
        final resetResponse = await ApiService().resetFaceLiveness();
        _activeSessionId = resetResponse['session_id']?.toString();
      } catch (e) {
        debugPrint('Reset sesi liveness dilewati: $e');
        _activeSessionId = null;
      }

      if (!mounted || _isPageClosing) return;

      await _startLivenessStream();
    } catch (e) {
      if (!mounted || _isPageClosing) return;

      final isOutsideArea = e.toString().contains('luar area');

      setState(() {
        _showInstructions = true;
        _statusText = isOutsideArea
            ? 'Di luar area presensi'
            : 'Gagal memulai liveness: $e';
      });

      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: Text(isOutsideArea ? 'Di Luar Area Presensi' : 'Gagal Memulai'),
          content: Text(e.toString().replaceAll('Exception: ', '')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Tutup'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> _startLivenessStream() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) {
      throw Exception('Kamera belum siap untuk verifikasi wajah.');
    }
    if (_isStreaming || controller.value.isStreamingImages) return;

    _livenessDetector.reset();
    _isStreaming = true;

    if (mounted && !_isPageClosing) {
      setState(() {
        _statusText = 'Posisikan wajah di dalam lingkaran';
      });
    }

    await controller.startImageStream(_onCameraFrame);
  }

  Future<void> _toggleTorch() async {
    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;
    try {
      final next = !_torchOn;
      await controller.setFlashMode(next ? FlashMode.torch : FlashMode.off);
      if (mounted) {
        setState(() {
          _torchOn = next;
        });
      }
    } catch (e) {
      debugPrint('Gagal mengubah mode senter: $e');
    }
  }

  Future<void> _stopLivenessStream() async {
    _isStreaming = false;
    final controller = _cameraController;
    if (controller != null &&
        controller.value.isInitialized &&
        controller.value.isStreamingImages) {
      try {
        await controller.stopImageStream();
      } catch (e) {
        debugPrint('Gagal menghentikan stream kamera: $e');
      }
    }
  }

  Future<void> _onCameraFrame(CameraImage image) async {
    if (!_isStreaming ||
        _isPageClosing ||
        _livenessValid ||
        _attendanceSent ||
        _isProcessingAttendance) {
      return;
    }

    // Batasi ~4 frame/detik supaya deteksi tetap ringan.
    final now = DateTime.now();
    if (now.difference(_lastFrameAt).inMilliseconds < 250) return;
    _lastFrameAt = now;

    final controller = _cameraController;
    if (controller == null || !controller.value.isInitialized) return;

    try {
      final result = await _livenessDetector.processFrame(
        image,
        controller.description,
        controller.value.deviceOrientation,
      );

      if (result == null || !mounted || _isPageClosing || _livenessValid) {
        return;
      }

      setState(() {
        _currentStep = LivenessStep.values.indexOf(result.step);
        _statusText = result.warning ?? result.instruction;
        if (result.isDone) {
          _livenessValid = true;
        }
      });

      if (result.isDone) {
        await _stopLivenessStream();
        unawaited(_captureAndSubmit());
      }
    } catch (e) {
      debugPrint('Liveness frame error: $e');
    }
  }

  void _refreshAttendanceMode() {
    // Pakai waktu server (bukan jam device) untuk mencegah manipulasi
    // waktu (device time tampering) saat menentukan mode presensi.
    final now = ServerTimeService.isSynced
        ? ServerTimeService.now()
        : DateTime.now();
    _attendanceMode = AttendanceRules.getAttendanceMode(now);

    if (_effectiveBypass && _attendanceMode == AttendanceMode.outsideHours) {
      final hour = now.hour;
      _attendanceMode = (hour < 15)
          ? AttendanceMode.checkIn
          : AttendanceMode.checkOut;
    }

    if (_attendanceMode == AttendanceMode.outsideHours) {
      _statusText = _effectiveBypass
          ? 'Mode dev aktif. Arahkan wajah ke kamera.'
          : 'Saat ini di luar jam absensi';
    } else {
      _statusText = _effectiveBypass
          ? 'Mode dev aktif. Lanjutkan verifikasi.'
          : 'Arahkan wajah ke kamera untuk memulai absensi otomatis';
    }
  }

  Future<void> _captureAndSubmit() async {
    if (_isProcessingAttendance || _attendanceSent || _isPageClosing) {
      return;
    }

    _isProcessingAttendance = true;
    File? captureFile;
    File? compressedFile;
    try {
      if (mounted) {
        setState(() {
          _statusText = 'Mengambil lokasi Anda...';
        });
      }

      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        throw Exception('GPS tidak aktif. Mohon aktifkan layanan lokasi.');
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        throw Exception(
          'Izin lokasi ditolak. Mohon izinkan akses lokasi di pengaturan.',
        );
      }

      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 15),
        ),
      );

      if (mounted) {
        setState(() {
          _statusText = 'Mengambil foto absensi...';
        });
      }

      final controller = _cameraController;
      if (controller == null || !controller.value.isInitialized) {
        throw Exception('Kamera belum siap untuk mengambil foto absensi.');
      }
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }

      final capture = await controller.takePicture();
      captureFile = File(capture.path);

      if (mounted) {
        setState(() {
          _statusText = 'Memampatkan ukuran foto...';
        });
      }

      final bytes = await captureFile.readAsBytes();
      final decodedImage = img.decodeImage(bytes);
      File uploadFile = captureFile;
      if (decodedImage != null) {
        final isLandscape = decodedImage.width > decodedImage.height;
        final resizedImage = img.copyResize(
          decodedImage,
          width: isLandscape ? 600 : null,
          height: isLandscape ? null : 600,
        );
        final compressedBytes = img.encodeJpg(resizedImage, quality: 70);
        compressedFile = File(
          capture.path.replaceAll('.jpg', '_compressed.jpg'),
        )..writeAsBytesSync(compressedBytes);
        uploadFile = compressedFile;
      }

      if (mounted) {
        setState(() {
          _statusText = 'Mengirim data absensi ke server...';
        });
      }

      final response = await AttendanceService.submitAttendance(
        mode: AttendanceRules.getModeValue(_attendanceMode),
        imageFile: uploadFile,
        latitude: position.latitude,
        longitude: position.longitude,
        sessionId: _activeSessionId ?? '',
        livenessToken: '',
        debugMode: _effectiveBypass,
        localLiveness: true,
      );

      if (!mounted || _isPageClosing) {
        return;
      }

      if (response.success) {
        setState(() {
          _attendanceSent = true;
          _statusText = response.message;
        });

        await Future.delayed(const Duration(milliseconds: 500));

        if (!mounted || _isPageClosing) {
          return;
        }

        _isPageClosing = true;
        _isInitialized = false;

        if (Navigator.canPop(context)) {
          Navigator.pop(context, true);
        }
      } else {
        throw Exception(response.message);
      }
    } catch (e) {
      if (!mounted || _isPageClosing) return;

      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: const Text(
            'Informasi',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          content: Text(e.toString().replaceAll('Exception: ', '')),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                if (!_isPageClosing) {
                  setState(() {
                    _livenessValid = false;
                    _currentStep = 0;
                  });
                  // Ulangi seluruh tantangan liveness dari awal.
                  unawaited(_startLivenessStream().catchError((_) {}));
                }
              },
              child: const Text(
                'Tutup',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Colors.blue,
                ),
              ),
            ),
          ],
        ),
      );

      setState(() {
        _statusText = 'Tertunda: $e';
      });
    } finally {
      _isProcessingAttendance = false;
      for (final file in [captureFile, compressedFile]) {
        if (file != null && file.existsSync()) {
          try {
            file.deleteSync();
          } catch (_) {}
        }
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isPageClosing) {
      return;
    }

    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      _isStreaming = false;
      final controller = _cameraController;
      _cameraController = null;
      _isInitialized = false;
      if (controller != null) {
        unawaited(controller.dispose());
      }
    } else if (state == AppLifecycleState.resumed &&
        !_showInstructions &&
        !_attendanceSent &&
        !_isProcessingAttendance) {
      unawaited(
        _initCamera().then((_) {
          if (mounted && !_isPageClosing && !_livenessValid) {
            setState(() {
              _currentStep = 0;
            });
            return _startLivenessStream();
          }
          return null;
        }).catchError((_) {}),
      );
    }
  }

  @override
  void dispose() {
    _isPageClosing = true;
    _isStreaming = false;
    WidgetsBinding.instance.removeObserver(this);
    _pulseController.dispose();
    final controller = _cameraController;
    _cameraController = null;
    if (controller != null) {
      unawaited(controller.dispose());
    }
    unawaited(_livenessDetector.dispose());
    super.dispose();
  }

  double _progressValue() {
    if (_attendanceSent || _livenessValid) {
      return 1.0;
    }
    if (_isProcessingAttendance) {
      return 0.92;
    }
    if (_attendanceMode == AttendanceMode.outsideHours) {
      return 0.15;
    }
    if (_currentStep > 0) {
      return 0.2 + (_currentStep * 0.18);
    }
    return 0.18;
  }

  Color _guideColor() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (_attendanceSent || _livenessValid) {
      return const Color(0xFF22C55E);
    }
    if (_isProcessingAttendance) {
      return isDark ? const Color(0xFFA78BFA) : const Color(0xFF7C3AED);
    }
    if (_attendanceMode == AttendanceMode.outsideHours) {
      return Colors.grey.shade400;
    }
    return isDark ? const Color(0xFFA78BFA) : const Color(0xFF7C3AED);
  }

  // Label & warna tantangan untuk tiap tahap liveness: wajah -> kedip -> geleng.
  static const List<String> _stepLabels = [
    'STABILISASI',
    'TANTANGAN: KEDIPKAN MATA',
    'TANTANGAN: GELENGKAN KEPALA',
  ];

  static const List<Color> _stepColorsLight = [
    Color(0xFF2563EB),
    Color(0xFFF59E0B),
    Color(0xFF7C3AED),
  ];

  static const List<Color> _stepColorsDark = [
    Color(0xFF60A5FA),
    Color(0xFFFBBF24),
    Color(0xFFA78BFA),
  ];

  String _stepTitle() {
    if (_attendanceSent || _livenessValid) return 'VERIFIKASI SELESAI';
    final index = _currentStep.clamp(0, _stepLabels.length - 1);
    return _stepLabels[index];
  }

  Color _stepColor(bool isDark) {
    if (_attendanceSent || _livenessValid) {
      return const Color(0xFF16A34A);
    }
    final palette = isDark ? _stepColorsDark : _stepColorsLight;
    final index = _currentStep.clamp(0, palette.length - 1);
    return palette[index];
  }

  IconData _statusIcon() {
    if (_attendanceSent || _livenessValid) {
      return Icons.check_circle;
    }
    if (_attendanceMode == AttendanceMode.outsideHours) {
      return Icons.access_time_filled;
    }
    if (_isProcessingAttendance) {
      return Icons.verified;
    }
    return Icons.face_retouching_natural;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bgColor = isDark ? const Color(0xFF0F172A) : Colors.white;
    final primaryColor = isDark
        ? const Color(0xFFA78BFA)
        : const Color(0xFF0A2647);

    if (_showInstructions) {
      return _buildInstructionScreen(colorScheme);
    }

    return Scaffold(
      backgroundColor: bgColor,
      appBar: AppBar(
        backgroundColor: bgColor,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: true,
        leading: IconButton(
          icon: Icon(
            Icons.arrow_back_ios_new_rounded,
            color: primaryColor,
            size: 20,
          ),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(
          'Verifikasi Wajah',
          style: GoogleFonts.outfit(
            color: primaryColor,
            fontSize: 20,
            fontWeight: FontWeight.w700,
          ),
        ),
        actions: [
          IconButton(
            icon: Icon(
              _torchOn ? Icons.flash_on_rounded : Icons.flash_off_rounded,
              color: primaryColor,
            ),
            onPressed: _toggleTorch,
          ),
        ],
      ),
      body: !_isInitialized
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (_isPreparingCamera)
                      const CircularProgressIndicator()
                    else
                      const Icon(
                        Icons.videocam_off_rounded,
                        color: Colors.redAccent,
                        size: 42,
                      ),
                    const SizedBox(height: 16),
                    Text(
                      _isPreparingCamera ? 'Menyiapkan kamera...' : _statusText,
                      textAlign: TextAlign.center,
                      style: GoogleFonts.outfit(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: isDark ? Colors.white70 : Colors.grey[700],
                      ),
                    ),
                    if (!_isPreparingCamera) ...[
                      const SizedBox(height: 16),
                      ElevatedButton(
                        onPressed: _startVerification,
                        child: const Text('Coba Lagi'),
                      ),
                    ],
                  ],
                ),
              ),
            )
          : SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(24, 10, 24, 32),
                child: Column(
                  children: [
                    _buildTopProgressBar(isDark),
                    const SizedBox(height: 24),
                    _buildStepIndicator(isDark),
                    const SizedBox(height: 20),
                    _buildChallengeBanner(isDark),
                    const SizedBox(height: 24),
                    _buildCameraCircle(),
                    const SizedBox(height: 24),
                    _buildWarningBox(isDark),
                    const SizedBox(height: 18),
                    _buildBottomStatus(),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildTopProgressBar(bool isDark) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20),
      child: LinearProgressIndicator(
        value: _progressValue(),
        minHeight: 6,
        backgroundColor: isDark ? Colors.white.withOpacity(0.08) : Colors.black.withOpacity(0.05),
        valueColor: AlwaysStoppedAnimation<Color>(_stepColor(isDark)),
      ),
    );
  }

  Widget _buildStepIndicator(bool isDark) {
    final activeStep = (_attendanceSent || _livenessValid) ? 3 : _currentStep;

    Widget circle(int index) {
      final isDone = index < activeStep;
      final isCurrent = index == activeStep;
      final color = isDone
          ? const Color(0xFF16A34A)
          : isCurrent
              ? _stepColor(isDark)
              : (isDark ? Colors.white.withOpacity(0.15) : Colors.black.withOpacity(0.1));

      return Container(
        width: 34,
        height: 34,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: isDone || isCurrent ? color : Colors.transparent,
          border: Border.all(color: color, width: 2),
        ),
        child: isDone
            ? const Icon(Icons.check_rounded, color: Colors.white, size: 18)
            : Text(
                '${index + 1}',
                style: GoogleFonts.outfit(
                  color: isCurrent ? Colors.white : (isDark ? Colors.white54 : Colors.black45),
                  fontWeight: FontWeight.w800,
                  fontSize: 14,
                ),
              ),
      );
    }

    Widget connector(int index) {
      final isDone = index < activeStep;
      return Expanded(
        child: Container(
          height: 3,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          color: isDone
              ? const Color(0xFF16A34A)
              : (isDark ? Colors.white.withOpacity(0.12) : Colors.black.withOpacity(0.08)),
        ),
      );
    }

    return Row(
      children: [
        circle(0),
        connector(0),
        circle(1),
        connector(1),
        circle(2),
      ],
    );
  }

  Widget _buildChallengeBanner(bool isDark) {
    final color = _stepColor(isDark);
    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      decoration: BoxDecoration(
        color: color.withOpacity(isDark ? 0.16 : 0.1),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: color.withOpacity(0.3)),
      ),
      child: Text(
        _stepTitle(),
        textAlign: TextAlign.center,
        style: GoogleFonts.outfit(
          color: color,
          fontSize: 15,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.3,
        ),
      ),
    );
  }

  Widget _buildWarningBox(bool isDark) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF7F1D1D).withOpacity(0.35) : const Color(0xFFFEE2E2),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(
            Icons.warning_amber_rounded,
            color: isDark ? const Color(0xFFFCA5A5) : const Color(0xFFDC2626),
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Gunakan wajah asli. Foto/Video akan ditolak sistem.',
              style: GoogleFonts.outfit(
                color: isDark ? const Color(0xFFFCA5A5) : const Color(0xFFB91C1C),
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }



  Widget _buildCameraCircle() {
    final circleSize = MediaQuery.of(context).size.width * 0.74;
    final controller = _cameraController;

    return SizedBox(
      width: circleSize,
      height: circleSize,
      child: Stack(
        alignment: Alignment.center,
        children: [
          ClipOval(
            child: SizedBox(
              width: circleSize,
              height: circleSize,
              child: controller == null || !controller.value.isInitialized
                  ? const Center(child: CircularProgressIndicator())
                  : FittedBox(
                      fit: BoxFit.cover,
                      child: SizedBox(
                        width: circleSize,
                        height: circleSize * controller.value.aspectRatio,
                        child: CameraPreview(controller),
                      ),
                    ),
            ),
          ),
          AnimatedBuilder(
            animation: _pulseController,
            builder: (context, child) {
              final pulse = _attendanceMode == AttendanceMode.outsideHours
                  ? 1.0
                  : 1.0 + (_pulseController.value * 0.015);

              return Transform.scale(
                scale: pulse,
                child: CustomPaint(
                  size: Size(circleSize, circleSize),
                  painter: _ProgressArcPainter(
                    color: _guideColor(),
                    progress: _progressValue(),
                    backgroundColor: Theme.of(context).brightness == Brightness.dark
                        ? Colors.white.withOpacity(0.08)
                        : Colors.grey.shade200,
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildBottomStatus() {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final bgColor = _attendanceSent || _livenessValid
        ? (isDark ? const Color(0xFF064E3B) : const Color(0xFFECFDF5))
        : _attendanceMode == AttendanceMode.outsideHours
        ? (isDark ? const Color(0xFF7C2D12) : const Color(0xFFFFF7ED))
        : _isProcessingAttendance
        ? (isDark ? const Color(0xFF2E1065) : const Color(0xFFF5F3FF))
        : colorScheme.surfaceContainerHighest;

    final iconColor = _attendanceSent || _livenessValid
        ? (isDark ? const Color(0xFF34D399) : const Color(0xFF16A34A))
        : _attendanceMode == AttendanceMode.outsideHours
        ? (isDark ? const Color(0xFFFBBF24) : const Color(0xFFF59E0B))
        : _isProcessingAttendance
        ? (isDark ? const Color(0xFFA78BFA) : const Color(0xFF7C3AED))
        : colorScheme.onSurfaceVariant;

    return AnimatedContainer(
      duration: const Duration(milliseconds: 250),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(_statusIcon(), color: iconColor),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              _statusText,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: iconColor,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInstructionScreen(ColorScheme colorScheme) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final primaryColor = isDark
        ? const Color(0xFFA78BFA)
        : const Color(0xFF0A2647);
    final bgColor = isDark ? const Color(0xFF0F172A) : Colors.white;

    return Scaffold(
      backgroundColor: bgColor,
      body: Stack(
        children: [
          Positioned.fill(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: isDark
                      ? [primaryColor.withOpacity(0.08), bgColor]
                      : [primaryColor.withOpacity(0.04), bgColor],
                ),
              ),
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 30),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const SizedBox(height: 20),
                  Hero(
                    tag: 'verify_icon',
                    child: Container(
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        color: primaryColor.withOpacity(0.1),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: primaryColor.withOpacity(0.2),
                          width: 2,
                        ),
                      ),
                      child: Icon(
                        Icons.face_unlock_rounded,
                        size: 64,
                        color: primaryColor,
                      ),
                    ),
                  ),
                  const SizedBox(height: 32),
                  Text(
                    'Panduan Verifikasi',
                    textAlign: TextAlign.center,
                    style: GoogleFonts.outfit(
                      fontSize: 32,
                      fontWeight: FontWeight.w900,
                      letterSpacing: -0.5,
                      color: isDark ? Colors.white : const Color(0xFF0A2647),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Posisikan wajah Anda pada kamera lalu ikuti instruksi seperti berkedip dan menggelengkan kepala.',
                    textAlign: TextAlign.center,
                    style: GoogleFonts.outfit(
                      fontSize: 16,
                      color: isDark ? Colors.white70 : Colors.grey[600],
                      height: 1.5,
                    ),
                  ),
                  const SizedBox(height: 40),
                  Expanded(
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(32),
                      child: Container(
                        decoration: BoxDecoration(
                          color: isDark
                              ? Colors.white.withOpacity(0.03)
                              : const Color(0xFF0A2647).withOpacity(0.02),
                          borderRadius: BorderRadius.circular(32),
                          border: Border.all(
                            color: isDark
                                ? Colors.white.withOpacity(0.08)
                                : const Color(0xFF0A2647).withOpacity(0.05),
                            width: 1.5,
                          ),
                        ),
                        child: ListView(
                          padding: const EdgeInsets.all(24),
                          physics: const BouncingScrollPhysics(),
                          children: [
                            _buildInstructionItem(
                              Icons.center_focus_strong_rounded,
                              'Posisikan wajah di dalam frame kamera.',
                              isDark,
                            ),
                            _buildInstructionItem(
                              Icons.light_mode_rounded,
                              'Pastikan cahaya cukup dan hindari cahaya dari belakang.',
                              isDark,
                            ),
                            _buildInstructionItem(
                              Icons.no_accounts_rounded,
                              'Lepas masker, kacamata, atau penutup wajah lainnya.',
                              isDark,
                            ),
                            _buildInstructionItem(
                              Icons.person_outline_rounded,
                              'Ikuti instruksi "Kedip" dan "Geleng" di layar HP Anda.',
                              isDark,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 32),
                  Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(20),
                      boxShadow: [
                        BoxShadow(
                          color: primaryColor.withOpacity(0.3),
                          blurRadius: 20,
                          offset: const Offset(0, 10),
                        ),
                      ],
                    ),
                    child: ElevatedButton(
                      onPressed: _startVerification,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: primaryColor,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(20),
                        ),
                        elevation: 0,
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            'MULAI VERIFIKASI',
                            style: GoogleFonts.outfit(
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                              letterSpacing: 2,
                            ),
                          ),
                          const SizedBox(width: 12),
                          const Icon(Icons.arrow_forward_rounded, size: 22),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInstructionItem(
    IconData icon,
    String text,
    bool isDark, {
    bool isWarning = false,
  }) {
    final primaryColor = isDark
        ? const Color(0xFFA78BFA)
        : const Color(0xFF0A2647);

    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: isWarning
                  ? Colors.amber.withOpacity(0.1)
                  : primaryColor.withOpacity(0.08),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: isWarning
                    ? Colors.amber.withOpacity(0.2)
                    : primaryColor.withOpacity(0.15),
                width: 1,
              ),
            ),
            child: Icon(
              icon,
              size: 22,
              color: isWarning ? Colors.amber[600] : primaryColor,
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  text,
                  style: GoogleFonts.outfit(
                    fontSize: 15,
                    fontWeight: isWarning ? FontWeight.w700 : FontWeight.w600,
                    color: isWarning
                        ? (isDark ? Colors.amber[200] : Colors.amber[900])
                        : (isDark
                              ? Colors.white.withOpacity(0.9)
                              : Colors.blueGrey[800]),
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ProgressArcPainter extends CustomPainter {
  final Color color;
  final Color backgroundColor;
  final double progress;

  _ProgressArcPainter({
    required this.color,
    required this.backgroundColor,
    required this.progress,
  });

  @override
  void paint(Canvas canvas, Size size) {
    const strokeWidth = 14.0;
    final radius =
        (size.width < size.height ? size.width : size.height) / 2 -
        strokeWidth / 2;
    final center = Offset(size.width / 2, size.height / 2);

    final backgroundPaint = Paint()
      ..color = backgroundColor
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    final activePaint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    const startAngle = -1.5708 + 0.12;
    const totalSweep = 3.14159 * 1.76;

    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      startAngle,
      totalSweep,
      false,
      backgroundPaint,
    );

    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      startAngle,
      totalSweep * progress,
      false,
      activePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ProgressArcPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.progress != progress ||
        oldDelegate.backgroundColor != backgroundColor;
  }
}