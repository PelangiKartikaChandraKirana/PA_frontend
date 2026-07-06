import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_face_detection/google_mlkit_face_detection.dart';

/// Urutan tantangan liveness yang harus dilalui pengguna.
enum LivenessStep {
  positioning,
  blink,
  turnHead,
  lookStraight,
  done,
}

/// Hasil pemrosesan satu frame kamera.
class LivenessResult {
  final LivenessStep step;
  final String instruction;
  final String? warning;

  const LivenessResult({
    required this.step,
    required this.instruction,
    this.warning,
  });

  bool get isDone => step == LivenessStep.done;
}

/// Deteksi liveness on-device berbasis ML Kit Face Detection.
///
/// Verifikasi bertahap: wajah terdeteksi & terposisi -> kedip mata ->
/// geleng kepala (kiri dan kanan) -> hadap lurus kembali. Semua dihitung
/// dari probabilitas mata terbuka dan sudut Euler Y kepala, sehingga foto
/// statis / gambar di layar tidak bisa lolos.
class LivenessDetector {
  LivenessDetector()
      : _detector = FaceDetector(
          options: FaceDetectorOptions(
            performanceMode: FaceDetectorMode.fast,
            enableClassification: true, // eyeOpenProbability
            enableTracking: true,
            minFaceSize: 0.2,
          ),
        );

  final FaceDetector _detector;

  static const double _eyeClosedThreshold = 0.25;
  static const double _eyeOpenThreshold = 0.6;
  static const double _headTurnThreshold = 15.0;
  static const double _headStraightThreshold = 8.0;
  static const int _maxLostFrames = 8;

  LivenessStep _step = LivenessStep.positioning;
  bool _eyesClosedSeen = false;
  bool _turnedLeft = false;
  bool _turnedRight = false;
  int? _trackedFaceId;
  int _lostFrames = 0;
  bool _isProcessing = false;

  LivenessStep get currentStep => _step;

  /// Mengulang seluruh tantangan dari awal (dipakai saat retry / resume).
  void reset() {
    _step = LivenessStep.positioning;
    _eyesClosedSeen = false;
    _turnedLeft = false;
    _turnedRight = false;
    _trackedFaceId = null;
    _lostFrames = 0;
  }

  Future<void> dispose() => _detector.close();

  /// Proses satu frame dari [CameraController.startImageStream].
  /// Mengembalikan null jika frame dilewati (masih memproses frame lain
  /// atau format tidak didukung).
  Future<LivenessResult?> processFrame(
    CameraImage image,
    CameraDescription camera,
    DeviceOrientation deviceOrientation,
  ) async {
    if (_isProcessing || _step == LivenessStep.done) return null;

    final inputImage = _toInputImage(image, camera, deviceOrientation);
    if (inputImage == null) return null;

    _isProcessing = true;
    try {
      final faces = await _detector.processImage(inputImage);
      return _evaluate(faces, Size(image.width.toDouble(), image.height.toDouble()));
    } finally {
      _isProcessing = false;
    }
  }

  LivenessResult _evaluate(List<Face> faces, Size imageSize) {
    if (faces.isEmpty) {
      _lostFrames++;
      if (_lostFrames > _maxLostFrames) {
        // Wajah hilang terlalu lama: ulangi tantangan agar tidak bisa
        // ganti orang/foto di tengah proses.
        reset();
      }
      return _resultFor(warning: 'Wajah tidak terdeteksi. Posisikan wajah di dalam lingkaran.');
    }

    if (faces.length > 1) {
      return _resultFor(warning: 'Terdeteksi lebih dari satu wajah. Pastikan hanya wajah Anda.');
    }

    final face = faces.first;
    _lostFrames = 0;

    // Pastikan wajah yang sama sepanjang proses (anti tukar wajah).
    if (_trackedFaceId != null &&
        face.trackingId != null &&
        face.trackingId != _trackedFaceId) {
      reset();
      return _resultFor(warning: 'Wajah berganti. Verifikasi diulang dari awal.');
    }
    _trackedFaceId ??= face.trackingId;

    final faceWidthRatio = face.boundingBox.width / imageSize.shortestSide;
    final headY = face.headEulerAngleY ?? 0;
    final leftEye = face.leftEyeOpenProbability;
    final rightEye = face.rightEyeOpenProbability;

    switch (_step) {
      case LivenessStep.positioning:
        if (faceWidthRatio < 0.3) {
          return _resultFor(warning: 'Dekatkan wajah ke kamera.');
        }
        if (headY.abs() > _headStraightThreshold) {
          return _resultFor(warning: 'Hadapkan wajah lurus ke kamera.');
        }
        _step = LivenessStep.blink;
        return _resultFor();

      case LivenessStep.blink:
        if (leftEye == null || rightEye == null) {
          return _resultFor();
        }
        if (leftEye < _eyeClosedThreshold && rightEye < _eyeClosedThreshold) {
          _eyesClosedSeen = true;
        } else if (_eyesClosedSeen &&
            leftEye > _eyeOpenThreshold &&
            rightEye > _eyeOpenThreshold) {
          // Satu siklus tutup-buka mata terdeteksi.
          _step = LivenessStep.turnHead;
        }
        return _resultFor();

      case LivenessStep.turnHead:
        if (headY > _headTurnThreshold) _turnedLeft = true;
        if (headY < -_headTurnThreshold) _turnedRight = true;
        if (_turnedLeft && _turnedRight) {
          _step = LivenessStep.lookStraight;
        }
        return _resultFor();

      case LivenessStep.lookStraight:
        final eyesOpen = (leftEye ?? 1) > _eyeOpenThreshold &&
            (rightEye ?? 1) > _eyeOpenThreshold;
        if (headY.abs() < _headStraightThreshold && eyesOpen) {
          _step = LivenessStep.done;
        }
        return _resultFor();

      case LivenessStep.done:
        return _resultFor();
    }
  }

  LivenessResult _resultFor({String? warning}) {
    final instruction = switch (_step) {
      LivenessStep.positioning => 'Posisikan wajah di dalam lingkaran',
      LivenessStep.blink => 'Kedipkan mata Anda',
      LivenessStep.turnHead => _turnedLeft || _turnedRight
          ? 'Gelengkan kepala ke sisi satunya'
          : 'Gelengkan kepala ke kiri dan kanan',
      LivenessStep.lookStraight => 'Hadap lurus ke kamera',
      LivenessStep.done => 'Liveness berhasil diverifikasi!',
    };
    return LivenessResult(step: _step, instruction: instruction, warning: warning);
  }

  static const _deviceOrientations = {
    DeviceOrientation.portraitUp: 0,
    DeviceOrientation.landscapeLeft: 90,
    DeviceOrientation.portraitDown: 180,
    DeviceOrientation.landscapeRight: 270,
  };

  /// Konversi [CameraImage] menjadi [InputImage] ML Kit.
  /// Butuh format nv21 (Android) atau bgra8888 (iOS) dengan satu plane.
  InputImage? _toInputImage(
    CameraImage image,
    CameraDescription camera,
    DeviceOrientation deviceOrientation,
  ) {
    InputImageRotation? rotation;
    if (Platform.isIOS) {
      rotation = InputImageRotationValue.fromRawValue(camera.sensorOrientation);
    } else {
      final rotationCompensation = _deviceOrientations[deviceOrientation];
      if (rotationCompensation == null) return null;
      final compensated = camera.lensDirection == CameraLensDirection.front
          ? (camera.sensorOrientation + rotationCompensation) % 360
          : (camera.sensorOrientation - rotationCompensation + 360) % 360;
      rotation = InputImageRotationValue.fromRawValue(compensated);
    }
    if (rotation == null) return null;

    final format = InputImageFormatValue.fromRawValue(image.format.raw);
    final supported = Platform.isAndroid
        ? format == InputImageFormat.nv21
        : format == InputImageFormat.bgra8888;
    if (format == null || !supported || image.planes.length != 1) {
      return null;
    }

    final plane = image.planes.first;
    return InputImage.fromBytes(
      bytes: plane.bytes,
      metadata: InputImageMetadata(
        size: Size(image.width.toDouble(), image.height.toDouble()),
        rotation: rotation,
        format: format,
        bytesPerRow: plane.bytesPerRow,
      ),
    );
  }
}
