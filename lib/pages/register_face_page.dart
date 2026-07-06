import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';

import '../services/api_service.dart';
import '../services/liveness_detector.dart';

class RegisterFacePage extends StatefulWidget {
  const RegisterFacePage({super.key});

  @override
  State<RegisterFacePage> createState() => _RegisterFacePageState();
}

class _RegisterFacePageState extends State<RegisterFacePage>
    with WidgetsBindingObserver {
  CameraController? _controller;
  bool _isCameraReady = false;
  bool _isLoading = false;
  String _errorMessage = '';

  // Liveness on-device: wajah harus lolos tantangan kedip + geleng
  // sebelum foto pendaftaran bisa diambil (mencegah daftar pakai foto).
  final LivenessDetector _livenessDetector = LivenessDetector();
  bool _livenessPassed = false;
  String _livenessInstruction = 'Posisikan wajah pada lingkaran';
  DateTime _lastFrameAt = DateTime.fromMillisecondsSinceEpoch(0);

  final ApiService _apiService = ApiService();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initCamera();
  }

  Future<void> _initCamera() async {
    try {
      final cameras = await availableCameras();

      if (cameras.isEmpty) {
        if (!mounted) return;
        setState(() {
          _errorMessage = 'Kamera tidak tersedia';
        });
        return;
      }

      final camera = cameras.firstWhere(
        (cam) => cam.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );

      _controller = CameraController(
        camera,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: Platform.isAndroid
            ? ImageFormatGroup.nv21
            : ImageFormatGroup.bgra8888,
      );

      await _controller!.initialize();
      // Matikan flash agar tidak menyala saat ambil foto wajah
      await _controller!.setFlashMode(FlashMode.off);

      if (!mounted) {
        unawaited(_controller?.dispose());
        return;
      }

      _livenessDetector.reset();
      _livenessPassed = false;
      await _controller!.startImageStream(_onCameraFrame);

      if (!mounted) return;
      setState(() {
        _isCameraReady = true;
        _errorMessage = '';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Gagal mengakses kamera: $e';
      });
    }
  }

  Future<void> _onCameraFrame(CameraImage image) async {
    if (_livenessPassed || _isLoading || !mounted) return;

    // Batasi ~4 frame/detik supaya deteksi tetap ringan.
    final now = DateTime.now();
    if (now.difference(_lastFrameAt).inMilliseconds < 250) return;
    _lastFrameAt = now;

    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;

    try {
      final result = await _livenessDetector.processFrame(
        image,
        controller.description,
        controller.value.deviceOrientation,
      );

      if (result == null || !mounted || _livenessPassed) return;

      setState(() {
        _livenessInstruction = result.warning ?? result.instruction;
        if (result.isDone) {
          _livenessPassed = true;
          _livenessInstruction =
              'Verifikasi berhasil! Tekan tombol untuk mendaftarkan wajah.';
        }
      });
    } catch (e) {
      debugPrint('Liveness frame error: $e');
    }
  }

  Future<void> _registerFace() async {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) {
      _showMessage('Kamera belum siap');
      return;
    }

    if (!_livenessPassed) {
      _showMessage('Selesaikan verifikasi liveness terlebih dahulu');
      return;
    }

    if (_isLoading) return;

    setState(() {
      _isLoading = true;
    });

    File? captureFile;
    try {
      if (controller.value.isStreamingImages) {
        await controller.stopImageStream();
      }

      final image = await controller.takePicture();
      captureFile = File(image.path);

      final result = await _apiService.registerFace(
        filePath: image.path,
      );

      if (!mounted) return;

      final message =
          result['message']?.toString() ?? 'Wajah berhasil didaftarkan';

      Navigator.pop(context, {
        'success': true,
        'message': message,
      });
    } catch (e) {
      if (!mounted) return;
      _showMessage(
        e.toString().replaceFirst('Exception: ', ''),
      );
      // Ulangi verifikasi liveness sebelum percobaan berikutnya.
      setState(() {
        _livenessPassed = false;
        _livenessInstruction = 'Posisikan wajah pada lingkaran';
      });
      _livenessDetector.reset();
      if (controller.value.isInitialized &&
          !controller.value.isStreamingImages) {
        unawaited(controller.startImageStream(_onCameraFrame));
      }
    } finally {
      if (captureFile != null && captureFile.existsSync()) {
        try {
          captureFile.deleteSync();
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _isLoading = false;
        });
      }
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused) {
      final controller = _controller;
      _controller = null;
      _isCameraReady = false;
      if (controller != null) {
        unawaited(controller.dispose());
      }
    } else if (state == AppLifecycleState.resumed && !_isLoading) {
      unawaited(_initCamera());
    }
  }

  Widget _buildBody() {
    final colorScheme = Theme.of(context).colorScheme;
    if (_errorMessage.isNotEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.camera_alt_outlined,
                size: 64,
                color: colorScheme.error,
              ),
              const SizedBox(height: 16),
              Text(
                _errorMessage,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: colorScheme.error,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 20),
              ElevatedButton(
                onPressed: _initCamera,
                child: const Text('Coba Lagi'),
              ),
            ],
          ),
        ),
      );
    }

    if (!_isCameraReady || _controller == null) {
      return const Center(
        child: CircularProgressIndicator(),
      );
    }

    return Stack(
      fit: StackFit.expand,
      children: [
        CameraPreview(_controller!),
        Container(
          color: Colors.black.withOpacity(0.2),
        ),
        Center(
          child: Container(
            width: 260,
            height: 260,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: _livenessPassed ? Colors.greenAccent : colorScheme.primary,
                width: 4,
              ),
            ),
          ),
        ),
        Positioned(
          top: 30,
          left: 16,
          right: 16,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: Colors.black54,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Text(
              _livenessInstruction,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
              ),
            ),
          ),
        ),
        Positioned(
          bottom: 30,
          left: 16,
          right: 16,
          child: ElevatedButton(
            onPressed: (_isLoading || !_livenessPassed) ? null : _registerFace,
            style: ElevatedButton.styleFrom(
              backgroundColor: colorScheme.primary,
              foregroundColor: colorScheme.onPrimary,
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
            ),
            child: _isLoading
                ? SizedBox(
                    height: 22,
                    width: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: colorScheme.onPrimary,
                    ),
                  )
                : Text(
                    _livenessPassed
                        ? 'Daftarkan Wajah'
                        : 'Selesaikan Verifikasi Wajah',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
          ),
        ),
      ],
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller?.dispose();
    unawaited(_livenessDetector.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Daftar Wajah'),
        centerTitle: true,
      ),
      body: _buildBody(),
    );
  }
}
