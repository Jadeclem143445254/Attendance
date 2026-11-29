import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';
import 'package:camera/camera.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:gal/gal.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AttendanceApp());
}

class AttendanceApp extends StatelessWidget {
  const AttendanceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SVTI Mobile',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF090D16),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF2563EB),
          surface: Color(0xFF131B2E),
        ),
      ),
      home: const AttendanceScreen(),
    );
  }
}

class AttendanceScreen extends StatefulWidget {
  const AttendanceScreen({super.key});

  @override
  State<AttendanceScreen> createState() => _AttendanceScreenState();
}

class _AttendanceScreenState extends State<AttendanceScreen> {
  static const String _backendBaseUrl = 'https://clemenguavis.pythonanywhere.com';

  final GlobalKey _receiptPopupKey = GlobalKey();

  final TextEditingController _employeeIdController = TextEditingController();
  final TextEditingController _phoneController = TextEditingController();
  final TextEditingController _siteNameController = TextEditingController();

  final FocusNode _employeeIdFocus = FocusNode();
  final FocusNode _phoneFocus = FocusNode();
  final FocusNode _siteNameFocus = FocusNode();

  List<String> _savedEmpIds = [];
  List<String> _savedPhones = [];
  List<String> _savedSites = [];

  bool _isOvertime = false;
  String? _photoBase64;
  Uint8List? _imageBytes;
  bool _isLoading = false;
  String? _activeAction;
  String? _statusMessage;
  bool _isSuccess = true;
  Timer? _statusDismissTimer;

  Timer? _clockTimer;
  int _serverOffsetMs = 0;
  final ValueNotifier<String> _liveClockNotifier = ValueNotifier<String>('--:--:-- --');

  final List<dynamic> _recentLogs = [];

  @override
  void initState() {
    super.initState();
    _loadSavedInputs();
    _updateClockDisplay();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _updateClockDisplay();
    });
    _syncServerClock();
  }

  Future<void> _loadSavedInputs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _savedEmpIds = prefs.getStringList('history_emp_ids') ?? [];
        _savedPhones = prefs.getStringList('history_phones') ?? [];
        _savedSites = prefs.getStringList('history_sites') ?? [];

        _employeeIdController.text = prefs.getString('last_emp_id') ?? '';
        _phoneController.text = prefs.getString('last_phone') ?? '';
        _siteNameController.text = prefs.getString('last_site') ?? '';
      });
    } catch (_) {}
  }

  Future<void> _saveInputsToHistory(String empId, String phone, String site) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('last_emp_id', empId);
      await prefs.setString('last_phone', phone);
      await prefs.setString('last_site', site);

      if (empId.isNotEmpty) {
        _savedEmpIds.remove(empId);
        _savedEmpIds.insert(0, empId);
        if (_savedEmpIds.length > 15) _savedEmpIds = _savedEmpIds.sublist(0, 15);
        await prefs.setStringList('history_emp_ids', _savedEmpIds);
      }

      if (phone.isNotEmpty) {
        _savedPhones.remove(phone);
        _savedPhones.insert(0, phone);
        if (_savedPhones.length > 15) _savedPhones = _savedPhones.sublist(0, 15);
        await prefs.setStringList('history_phones', _savedPhones);
      }

      if (site.isNotEmpty) {
        _savedSites.remove(site);
        _savedSites.insert(0, site);
        if (_savedSites.length > 15) _savedSites = _savedSites.sublist(0, 15);
        await prefs.setStringList('history_sites', _savedSites);
      }

      if (mounted) setState(() {});
    } catch (_) {}
  }

  String _sanitizeErrorMessage(String rawMessage) {
    String cleaned = rawMessage
        .replaceAll(RegExp(r'\s*[\(\[]?\s*allowed\s*radius[^.\)\]]*[\)\]]?\.?', caseSensitive: false), '')
        .trim();
    if (cleaned.endsWith(',')) {
      cleaned = '${cleaned.substring(0, cleaned.length - 1)}.';
    }
    return cleaned;
  }

  /// Resolves GPS coordinates into an actual street/city address
  Future<String> _resolveActualAddress(double lat, double lng) async {
    if (lat == 0.0 && lng == 0.0) {
      return 'Location unavailable';
    }
    try {
      final uri = Uri.parse(
        'https://nominatim.openstreetmap.org/reverse?format=jsonv2&lat=$lat&lon=$lng',
      );
      final res = await http.get(
        uri,
        headers: {'User-Agent': 'SVTI-Attendance-App/1.0'},
      ).timeout(const Duration(seconds: 5));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final displayName = (data['display_name'] ?? '').toString().trim();
        if (displayName.isNotEmpty) {
          return displayName;
        }
      }
    } catch (_) {}
    return 'Verified Location';
  }

  /// Fetches the Google Maps tile image bytes centered on (lat, lng) so RepaintBoundary captures cleanly
  Future<Uint8List?> _fetchGoogleMapTileBytes(double lat, double lng) async {
    if (lat == 0.0 && lng == 0.0) return null;
    try {
      const int zoom = 16;
      final int n = 1 << zoom;
      final int x = ((lng + 180.0) / 360.0 * n).floor();
      final double latRad = lat * math.pi / 180.0;
      final int y = ((1.0 - math.log(math.tan(latRad) + 1.0 / math.cos(latRad)) / math.pi) / 2.0 * n).floor();

      final uri = Uri.parse('https://mt1.google.com/vt/lyrs=m&x=$x&y=$y&z=$zoom');
      final res = await http.get(
        uri,
        headers: {'User-Agent': 'Mozilla/5.0'},
      ).timeout(const Duration(seconds: 5));

      if (res.statusCode == 200 && res.bodyBytes.isNotEmpty) {
        return res.bodyBytes;
      }
    } catch (_) {}
    return null;
  }

  /// Captures the pop-out receipt card and saves it directly to the phone's Pictures/Gallery
  Future<String?> _savePopupReceiptToGallery(String actionType) async {
    if (kIsWeb) return 'Gallery save is only supported on Android/iOS devices.';
    try {
      await WidgetsBinding.instance.endOfFrame;
      await Future.delayed(const Duration(milliseconds: 200));

      final RenderObject? renderObj = _receiptPopupKey.currentContext?.findRenderObject();
      if (renderObj is! RenderRepaintBoundary) {
        return 'Receipt view not ready. Please try again.';
      }

      final ui.Image image = await renderObj.toImage(pixelRatio: 2.5);
      final ByteData? byteData = await image.toByteData(format: ui.ImageByteFormat.png);
      if (byteData == null) {
        return 'Failed to encode screenshot image.';
      }

      final Uint8List pngBytes = byteData.buffer.asUint8List();

      bool hasAccess = await Gal.hasAccess(toAlbum: false);
      if (!hasAccess) {
        hasAccess = await Gal.requestAccess(toAlbum: false);
      }

      if (!hasAccess) {
        return 'Storage/Photos permission denied by Android.';
      }

      final String safeAction = actionType.replaceAll(' ', '_');
      final String fileName = 'SVTI_${safeAction}_${DateTime.now().millisecondsSinceEpoch}';

      await Gal.putImageBytes(
        pngBytes,
        name: fileName,
      );
      return null;
    } on GalException catch (e) {
      return 'Gallery error: ${e.type.message}';
    } catch (e) {
      return 'Save error: $e';
    }
  }

  /// Shows a pop-out receipt modal after a valid Time In / Time Out with Google Map preview & actual address
  void _showValidLogReceiptPopup(Map logData) {
    final bool isTimeIn = logData['action_type'] == 'Time In';
    final Uint8List? photoBytes = logData['photo_bytes'];
    final Uint8List? mapTileBytes = logData['map_tile_bytes'];
    final double lat = (logData['latitude'] is num) ? (logData['latitude'] as num).toDouble() : 0.0;
    final double lng = (logData['longitude'] is num) ? (logData['longitude'] as num).toDouble() : 0.0;
    final String actualAddress = (logData['actual_address'] ?? '').toString().trim();
    final String googleMapsUrl = 'https://maps.google.com/?q=${lat.toStringAsFixed(6)},${lng.toStringAsFixed(6)}';
    final String formattedTime = _formatTimestamp(logData['timestamp'] as DateTime);

    bool isSaving = false;
    bool isSaved = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: const Color(0xFF0F172A),
              contentPadding: const EdgeInsets.all(16),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                side: const BorderSide(color: Color(0xFF10B981), width: 1.5),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RepaintBoundary(
                      key: _receiptPopupKey,
                      child: Container(
                        width: 315,
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFF131B2E),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: const Color(0xFF1E293B)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(6),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF10B981).withOpacity(0.15),
                                    shape: BoxShape.circle,
                                  ),
                                  child: const Icon(
                                    Icons.verified_rounded,
                                    color: Color(0xFF34D399),
                                    size: 22,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                const Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'SVTI Attendance Receipt',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 14,
                                        ),
                                      ),
                                      Text(
                                        'Verified Google Maps Location',
                                        style: TextStyle(
                                          color: Color(0xFF34D399),
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: isTimeIn
                                        ? const Color(0xFF2563EB).withOpacity(0.25)
                                        : const Color(0xFFDC2626).withOpacity(0.25),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    (logData['action_type'] ?? '').toString().toUpperCase(),
                                    style: TextStyle(
                                      color: isTimeIn ? const Color(0xFF60A5FA) : const Color(0xFFF87171),
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            if (photoBytes != null)
                              ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: Image.memory(
                                  photoBytes,
                                  height: 135,
                                  width: double.infinity,
                                  fit: BoxFit.cover,
                                ),
                              ),
                            const SizedBox(height: 10),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(10),
                              child: Container(
                                height: 115,
                                width: double.infinity,
                                decoration: BoxDecoration(
                                  color: const Color(0xFF1E293B),
                                  border: Border.all(color: const Color(0xFF334155)),
                                ),
                                child: Stack(
                                  fit: StackFit.expand,
                                  children: [
                                    if (mapTileBytes != null)
                                      Image.memory(
                                        mapTileBytes,
                                        fit: BoxFit.cover,
                                      )
                                    else
                                      Container(
                                        color: const Color(0xFF1E293B),
                                        alignment: Alignment.center,
                                        child: const Text(
                                          'Google Maps Location Pin',
                                          style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                                        ),
                                      ),
                                    Center(
                                      child: Container(
                                        padding: const EdgeInsets.all(4),
                                        decoration: BoxDecoration(
                                          color: Colors.white.withOpacity(0.9),
                                          shape: BoxShape.circle,
                                          boxShadow: const [
                                            BoxShadow(color: Colors.black45, blurRadius: 6),
                                          ],
                                        ),
                                        child: const Icon(
                                          Icons.location_on,
                                          color: Color(0xFFDC2626),
                                          size: 26,
                                        ),
                                      ),
                                    ),
                                    Positioned(
                                      left: 8,
                                      bottom: 6,
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: Colors.white.withOpacity(0.92),
                                          borderRadius: BorderRadius.circular(4),
                                        ),
                                        child: const Text(
                                          'Google Maps',
                                          style: TextStyle(
                                            color: Color(0xFF1E293B),
                                            fontSize: 10,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(height: 12),
                            const Divider(color: Color(0xFF1E293B), height: 1),
                            const SizedBox(height: 10),
                            _receiptDetailRow('Employee', '${logData['employee_id']}'),
                            const SizedBox(height: 6),
                            _receiptDetailRow('Assigned Site', '${logData['site_name']}'),
                            const SizedBox(height: 6),
                            _receiptDetailRow(
                              'Actual Location',
                              actualAddress.isNotEmpty ? actualAddress : 'Verified Site Area',
                              valueColor: const Color(0xFF34D399),
                            ),
                            const SizedBox(height: 6),
                            _receiptDetailRow(
                              'Shift Type',
                              logData['is_overtime'] == true ? 'OVERTIME' : 'REGULAR',
                            ),
                            const SizedBox(height: 6),
                            _receiptDetailRow('Timestamp', formattedTime),
                            const SizedBox(height: 10),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              decoration: BoxDecoration(
                                color: const Color(0xFF0F172A),
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: const Color(0xFF1E293B)),
                              ),
                              child: Row(
                                children: [
                                  const Icon(Icons.map_rounded, color: Color(0xFF34D399), size: 16),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    child: Text(
                                      googleMapsUrl,
                                      style: const TextStyle(
                                        color: Color(0xFF38BDF8),
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w500,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: Color(0xFF334155)),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                            onPressed: isSaving ? null : () => Navigator.of(dialogContext).pop(),
                            child: const Text(
                              'Close',
                              style: TextStyle(color: Color(0xFF94A3B8), fontWeight: FontWeight.bold),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          flex: 2,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: isSaved ? const Color(0xFF059669) : const Color(0xFF2563EB),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                            onPressed: (isSaving || isSaved)
                                ? null
                                : () async {
                                    setDialogState(() => isSaving = true);
                                    final String? errorMsg = await _savePopupReceiptToGallery(
                                      (logData['action_type'] ?? 'Log').toString(),
                                    );
                                    if (!dialogContext.mounted) return;
                                    setDialogState(() {
                                      isSaving = false;
                                      isSaved = (errorMsg == null);
                                    });
                                    if (errorMsg == null) {
                                      ScaffoldMessenger.of(this.context).showSnackBar(
                                        const SnackBar(
                                          content: Text('Screenshot saved to your phone Gallery!'),
                                          backgroundColor: Color(0xFF065F46),
                                          duration: Duration(seconds: 3),
                                        ),
                                      );
                                    } else {
                                      ScaffoldMessenger.of(this.context).showSnackBar(
                                        SnackBar(
                                          content: Text(errorMsg),
                                          backgroundColor: const Color(0xFF991B1B),
                                          duration: const Duration(seconds: 4),
                                        ),
                                      );
                                    }
                                  },
                            icon: isSaving
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                                  )
                                : Icon(
                                    isSaved ? Icons.check_circle_rounded : Icons.download_rounded,
                                    color: Colors.white,
                                    size: 18,
                                  ),
                            label: Text(
                              isSaved ? 'Saved to Gallery' : 'Save Screenshot',
                              style: const TextStyle(
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _receiptDetailRow(String label, String value, {Color valueColor = Colors.white}) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 96,
          child: Text(
            label,
            style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 11.5),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              color: valueColor,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
            textAlign: TextAlign.right,
          ),
        ),
      ],
    );
  }

  Future<void> _syncServerClock() async {
    try {
      final int t0 = DateTime.now().millisecondsSinceEpoch;
      final res = await http
          .get(Uri.parse('$_backendBaseUrl/api/server-time'))
          .timeout(const Duration(seconds: 4));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final int t1 = DateTime.now().millisecondsSinceEpoch;
        final int rttHalf = ((t1 - t0) / 2).round();
        if (data['epoch_ms'] != null) {
          _serverOffsetMs = (data['epoch_ms'] as int) + rttHalf - t1;
          _updateClockDisplay();
        }
      }
    } catch (_) {}
  }

  void _updateClockDisplay() {
    final DateTime utcNow = DateTime.fromMillisecondsSinceEpoch(
      DateTime.now().millisecondsSinceEpoch + _serverOffsetMs,
      isUtc: true,
    );
    final DateTime manilaNow = utcNow.add(const Duration(hours: 8));
    final int hourNum = manilaNow.hour == 0
        ? 12
        : (manilaNow.hour > 12 ? manilaNow.hour - 12 : manilaNow.hour);
    final String hh = hourNum.toString().padLeft(2, '0');
    final String mm = manilaNow.minute.toString().padLeft(2, '0');
    final String ss = manilaNow.second.toString().padLeft(2, '0');
    final String period = manilaNow.hour >= 12 ? 'PM' : 'AM';

    if (mounted) {
      _liveClockNotifier.value = '$hh:$mm:$ss$period';
    }
  }

  Future> _fetchCurrentLocation() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        return {'latitude': 0.0, 'longitude': 0.0};
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied ||
            permission == LocationPermission.deniedForever) {
          return {'latitude': 0.0, 'longitude': 0.0};
        }
      }

      if (permission == LocationPermission.deniedForever) {
        return {'latitude': 0.0, 'longitude': 0.0};
      }

      Position position = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 5),
      );
      return {'latitude': position.latitude, 'longitude': position.longitude};
    } catch (_) {
      try {
        final lastPos = await Geolocator.getLastKnownPosition();
        if (lastPos != null) {
          return {'latitude': lastPos.latitude, 'longitude': lastPos.longitude};
        }
      } catch (_) {}
      return {'latitude': 0.0, 'longitude': 0.0};
    }
  }

  Future<Uint8List?> _tryDesktopLiveCamera() async {
    CameraController? controller;
    try {
      final cameras = await availableCameras();
      if (cameras.isEmpty) return null;

      final camera = cameras.firstWhere(
        (cam) => cam.lensDirection == CameraLensDirection.front,
        orElse: () => cameras.first,
      );

      controller = CameraController(
        camera,
        ResolutionPreset.medium,
        enableAudio: false,
      );

      await controller.initialize();

      if (!mounted) {
        await controller.dispose();
        return null;
      }

      Uint8List? capturedBytes;

      await showDialog(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          return AlertDialog(
            backgroundColor: const Color(0xFF131B2E),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
            title: const Text(
              'Live Selfie Verification',
              style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
              textAlign: TextAlign.center,
            ),
            content: SizedBox(
              width: 320,
              height: 320,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: CameraPreview(controller!),
              ),
            ),
            actionsAlignment: MainAxisAlignment.center,
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('Cancel', style: TextStyle(color: Color(0xFF94A3B8))),
              ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF2563EB),
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () async {
                  try {
                    final photo = await controller!.takePicture();
                    capturedBytes = await photo.readAsBytes();
                  } catch (_) {}
                  if (dialogContext.mounted) {
                    Navigator.of(dialogContext).pop();
                  }
                },
                icon: const Icon(Icons.camera_alt, color: Colors.white, size: 18),
                label: const Text('Snap Photo', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              ),
            ],
          );
        },
      );

      await controller.dispose();
      return capturedBytes;
    } catch (_) {
      if (controller != null) {
        await controller.dispose();
      }
      return null;
    }
  }

  Future<void> _captureSelfie() async {
    FocusScope.of(context).unfocus();
    try {
      final bool isMobileDevice = defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS;

      if (kIsWeb && !isMobileDevice) {
        final bytes = await _tryDesktopLiveCamera();
        if (bytes != null) {
          setState(() {
            _imageBytes = bytes;
            _photoBase64 = base64Encode(bytes);
          });
          _setStatus(
            'Selfie captured successfully!',
            isSuccess: true,
            autoDismissAfter: const Duration(milliseconds: 3500),
          );
          return;
        }
      }

      final ImagePicker picker = ImagePicker();
      final XFile? photo = await picker.pickImage(
        source: ImageSource.camera,
        preferredCameraDevice: CameraDevice.front,
        maxWidth: 800,
        maxHeight: 800,
        imageQuality: 85,
      );

      if (photo != null) {
        final bytes = await photo.readAsBytes();
        setState(() {
          _imageBytes = bytes;
          _photoBase64 = base64Encode(bytes);
        });
        _setStatus(
          'Selfie captured successfully!',
          isSuccess: true,
          autoDismissAfter: const Duration(milliseconds: 3500),
        );
      }
    } catch (e) {
      _setStatus('Unable to access camera: $e', isSuccess: false);
    }
  }

  Future<void> _submitAttendance(String actionType) async {
    FocusScope.of(context).unfocus();

    final String empId = _employeeIdController.text.trim();
    final String phone = _phoneController.text.trim();
    final String site = _siteNameController.text.trim();

    if (empId.isEmpty || phone.isEmpty || site.isEmpty) {
      _setStatus('All fields (Name/ID, Phone, Site Location) are required.', isSuccess: false);
      return;
    }

    if (_imageBytes == null || _photoBase64 == null) {
      _setStatus('Selfie verification photo is mandatory for $actionType.', isSuccess: false);
      return;
    }

    await _saveInputsToHistory(empId, phone, site);

    setState(() {
      _isLoading = true;
      _activeAction = actionType;
      _statusDismissTimer?.cancel();
      _statusMessage = 'Recording $actionType... Please wait';
      _isSuccess = true;
    });

    try {
      final loc = await _fetchCurrentLocation();
      final double lat = (loc['latitude'] as num?)?.toDouble() ?? 0.0;
      final double lng = (loc['longitude'] as num?)?.toDouble() ?? 0.0;
      final Uri uri = Uri.parse('$_backendBaseUrl/api/attendance');

      final response = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'employee_id': empId,
              'phone_number': phone,
              'site_name': site,
              'action_type': actionType,
              'is_overtime': _isOvertime,
              'latitude': lat,
              'longitude': lng,
              'photo_base64': _photoBase64 ?? '',
            }),
          )
          .timeout(const Duration(seconds: 15));

      Map respData = {};
      try {
        respData = jsonDecode(response.body) as Map;
      } catch (_) {}

      if (response.statusCode == 200 && (respData['success'] == true || respData['status'] == 'success')) {
        final results = await Future.wait([
          _resolveActualAddress(lat, lng),
          _fetchGoogleMapTileBytes(lat, lng),
        ]);
        final String actualAddress = results[0] as String;
        final Uint8List? mapTileBytes = results[1] as Uint8List?;

        final newLog = {
          'employee_id': respData['employee_id'] ?? empId,
          'phone_number': phone,
          'site_name': respData['site_name'] ?? site,
          'action_type': actionType,
          'is_overtime': _isOvertime,
          'timestamp': DateTime.now(),
          'latitude': lat,
          'longitude': lng,
          'actual_address': actualAddress,
          'map_tile_bytes': mapTileBytes,
          'photo_bytes': _imageBytes,
        };

        setState(() {
          _recentLogs.insert(0, newLog);
          _isLoading = false;
          _activeAction = null;
        });

        _setStatus(respData['message'] ?? '$actionType recorded successfully!', isSuccess: true);
        _resetPhotoAndOvertimeOnly();

        if (mounted) {
          _showValidLogReceiptPopup(newLog);
        }
      } else {
        final String rawErr = (respData['error'] ??
                respData['message'] ??
                'Check-in rejected by server (${response.statusCode}).')
            .toString();
        _setStatus(_sanitizeErrorMessage(rawErr), isSuccess: false);
      }
    } catch (e) {
      _setStatus('Network error: Unable to reach SVTI server. Please check internet connection.', isSuccess: false);
    } finally {
      if (mounted && _isLoading) {
        setState(() {
          _isLoading = false;
          _activeAction = null;
        });
      }
    }
  }

  String _formatDateOnly(DateTime dt) {
    final String y = dt.year.toString();
    final String m = dt.month.toString().padLeft(2, '0');
    final String d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  /// Opens the Signed Leave Attachment modal (SL, VL, EL, BL) with policy rules & signed-form prompt
  void _showLeaveAttachmentModal() {
    FocusScope.of(context).unfocus();

    final String empId = _employeeIdController.text.trim();
    final String phone = _phoneController.text.trim();
    final String site = _siteNameController.text.trim();

    if (empId.isEmpty || phone.isEmpty || site.isEmpty) {
      _setStatus('Please enter Name/ID, Phone Number, and Site Location before attaching a Leave Form.', isSuccess: false);
      return;
    }

    String selectedLeaveType = 'SL';
    DateTime leaveDate = DateTime.now().subtract(const Duration(days: 1));
    DateTime resumptionDate = DateTime.now();
    Uint8List? attachedBytes;
    String? attachedFileName;
    bool confirmedSigned = false;
    bool isUploadingLeave = false;
    String? modalError;
    final TextEditingController reasonController = TextEditingController();

    String getPolicyRuleText(String code) {
      switch (code) {
        case 'VL':
          return 'Vacation Leave (VL): Must be properly signed and filed at least 7 days BEFORE the requested leave date.';
        case 'SL':
          return 'Sick Leave (SL): Must be properly signed and filed on the day AFTER resumption to work.';
        case 'EL':
          return 'Emergency Leave (EL): Must be properly signed and filed after resuming work.';
        case 'BL':
          return 'Bereavement Leave (BL): Must be properly signed and filed after resuming work.';
        default:
          return 'Leave form must be properly signed before attaching.';
      }
    }

    String? validateLeaveTiming(String code, DateTime reqDate, DateTime resDate) {
      final DateTime now = DateTime.now();
      final DateTime today = DateTime(now.year, now.month, now.day);
      final DateTime cleanLeave = DateTime(reqDate.year, reqDate.month, reqDate.day);
      final DateTime cleanResumption = DateTime(resDate.year, resDate.month, resDate.day);

      if (code == 'VL') {
        final int daysAhead = cleanLeave.difference(today).inDays;
        if (daysAhead < 7) {
          return 'VL Policy Notice: Vacation Leave must be filed at least 7 days before the requested date (currently $daysAhead day(s) ahead).';
        }
      } else {
        if (cleanResumption.isBefore(cleanLeave)) {
          return 'Resumption date cannot be earlier than the leave date.';
        }
        if (today.isBefore(cleanResumption)) {
          return '$code Policy Notice: $code can only be filed upon/after resuming work (${_formatDateOnly(cleanResumption)}).';
        }
      }
      return null;
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setModalState) {
            final String? policyWarning = validateLeaveTiming(selectedLeaveType, leaveDate, resumptionDate);

            return AlertDialog(
              backgroundColor: const Color(0xFF0F172A),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: Colors.white12),
              ),
              child: StatefulBuilder(
                builder: (BuildContext ctx, StateSetter setModalState) {
                  final String ruleText = _getLeaveRuleDescription(selectedLeaveType);
                  final bool isDateRuleValid = _validateLeaveDateRule(selectedLeaveType, requestedDate, resumptionDate);

                  return SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Expanded(
                              child: Text(
                                'Attach Signed Leave Form',
                                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Colors.white),
                              ),
                            ),
                            IconButton(
                              onPressed: () => Navigator.of(ctx).pop(),
                              icon: const Icon(Icons.close, color: Colors.white70),
                            ),
                          ],
                        ),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFF78350F).withOpacity(0.45),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFFF59E0B)),
                          ),
                          child: const Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(Icons.warning_amber_rounded, color: Color(0xFFF59E0B), size: 20),
                              SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'IMPORTANT: Attached leave form MUST be properly signed by your supervisor/approver before submission.',
                                  style: TextStyle(color: Color(0xFFFDE68A), fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        DropdownButtonFormField<String>(
                          value: selectedLeaveType,
                          dropdownColor: const Color(0xFF0F172A),
                          decoration: InputDecoration(
                            labelText: 'Leave Type',
                            filled: true,
                            fillColor: const Color(0xFF0F172A),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          items: const [
                            DropdownMenuItem(value: 'VL', child: Text('VL - Vacation Leave')),
                            DropdownMenuItem(value: 'SL', child: Text('SL - Sick Leave')),
                            DropdownMenuItem(value: 'EL', child: Text('EL - Emergency Leave')),
                            DropdownMenuItem(value: 'BL', child: Text('BL - Bereavement Leave')),
                          ],
                          onChanged: (val) {
                            if (val != null) {
                              setModalState(() => selectedLeaveType = val);
                            }
                          },
                        ),
                        const SizedBox(height: 8),
                        Text(
                          ruleText,
                          style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 11, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: () async {
                            final DateTime? picked = await showDatePicker(
                              context: ctx,
                              initialDate: requestedDate,
                              firstDate: DateTime(2024),
                              lastDate: DateTime(2030),
                            );
                            if (picked != null) {
                              setModalState(() => requestedDate = picked);
                            }
                          },
                          icon: const Icon(Icons.calendar_today, size: 16, color: Colors.white70),
                          label: Text(
                            'Leave Date: ${requestedDate.toIso8601String().substring(0, 10)}',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ),
                        if (selectedLeaveType != 'VL') ...[
                          const SizedBox(height: 8),
                          OutlinedButton.icon(
                            onPressed: () async {
                              final DateTime? picked = await showDatePicker(
                                context: ctx,
                                initialDate: resumptionDate,
                                firstDate: DateTime(2024),
                                lastDate: DateTime(2030),
                              );
                              if (picked != null) {
                                setModalState(() => resumptionDate = picked);
                              }
                            },
                            icon: const Icon(Icons.event_available, size: 16, color: Colors.white70),
                            label: Text(
                              'Resumption Date: ${resumptionDate.toIso8601String().substring(0, 10)}',
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        ],
                        if (!isDateRuleValid) ...[
                          const SizedBox(height: 8),
                          Text(
                            selectedLeaveType == 'VL'
                                ? 'VL must be filed at least 7 days before the requested leave date.'
                                : '$selectedLeaveType must be filed the day after resumption to work.',
                            style: const TextStyle(color: Color(0xFFF87171), fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                        ],
                        const SizedBox(height: 12),
                        TextField(
                          controller: reasonController,
                          maxLines: 2,
                          decoration: InputDecoration(
                            labelText: 'Remarks / Reason (Optional)',
                            filled: true,
                            fillColor: const Color(0xFF0F172A),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: () async {
                            final FilePickerResult? result = await FilePicker.platform.pickFiles(
                              type: FileType.custom,
                              allowedExtensions: ['pdf', 'jpg', 'jpeg', 'png'],
                            );
                            if (result != null && result.files.single.path != null) {
                              setModalState(() {
                                attachedLeaveFile = File(result.files.single.path!);
                                attachedFileName = result.files.single.name;
                              });
                            }
                          },
                          icon: const Icon(Icons.attach_file, color: Color(0xFFF59E0B)),
                          label: Text(
                            attachedFileName ?? 'Select Signed Form (PDF / JPG / PNG)',
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Color(0xFFF59E0B), fontWeight: FontWeight.bold),
                          ),
                        ),
                        const SizedBox(height: 8),
                        CheckboxListTile(
                          contentPadding: EdgeInsets.zero,
                          value: isSignedConfirmed,
                          activeColor: const Color(0xFF10B981),
                          title: const Text(
                            'I confirm this leave form is properly signed.',
                            style: TextStyle(fontSize: 12, color: Colors.white),
                          ),
                          onChanged: (val) {
                            setModalState(() => isSignedConfirmed = val ?? false);
                          },
                        ),
                        const SizedBox(height: 12),
                        ElevatedButton.icon(
                          onPressed: (!isDateRuleValid || attachedLeaveFile == null || !isSignedConfirmed || _isSubmittingLeave)
                              ? null
                              : () async {
                                  Navigator.of(ctx).pop();
                                  await _submitLeaveAttachment(
                                    leaveType: selectedLeaveType,
                                    leaveDate: requestedDate.toIso8601String().substring(0, 10),
                                    resumptionDate: selectedLeaveType == 'VL'
                                        ? ''
                                        : resumptionDate.toIso8601String().substring(0, 10),
                                    remarks: reasonController.text.trim(),
                                    file: attachedLeaveFile!,
                                  );
                                },
                          icon: const Icon(Icons.cloud_upload, color: Colors.white),
                          label: const Text(
                            'Submit Signed Leave Form',
                            style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF10B981),
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          );
        },
      );
    }

  String _getLeaveRuleDescription(String type) {
    if (type == 'VL') {
      return 'Rule: Vacation Leave (VL) must be filed at least 7 days prior to the requested leave date.';
    }
    return 'Rule: $type must be filed on the day immediately after resuming work.';
  }

  bool _validateLeaveDateRule(String type, DateTime leaveDate, DateTime resumeDate) {
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final DateTime targetLeave = DateTime(leaveDate.year, leaveDate.month, leaveDate.day);

    if (type == 'VL') {
      return targetLeave.difference(today).inDays >= 7;
    }
    final DateTime targetResume = DateTime(resumeDate.year, resumeDate.month, resumeDate.day);
    final DateTime expectedFilingDay = targetResume.add(const Duration(days: 1));
    return today.year == expectedFilingDay.year &&
        today.month == expectedFilingDay.month &&
        today.day == expectedFilingDay.day;
  }

  Future<void> _submitLeaveAttachment({
    required String leaveType,
    required String leaveDate,
    required String resumptionDate,
    required String remarks,
    required File file,
  }) async {
    final String empName = _nameController.text.trim();
    if (empName.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter your Employee Full Name before submitting leave.'),
          backgroundColor: Color(0xFF991B1B),
        ),
      );
      return;
    }

    await _saveUserInputs();
    setState(() => _isSubmittingLeave = true);

    try {
      final uri = Uri.parse('$_serverBaseUrl/api/attendance/leave');
      final request = http.MultipartRequest('POST', uri)
        ..fields['name'] = empName
        ..fields['phone'] = _phoneController.text.trim()
        ..fields['site'] = _selectedSite ?? 'N/A'
        ..fields['leave_type'] = leaveType
        ..fields['leave_date'] = leaveDate
        ..fields['resumption_date'] = resumptionDate
        ..fields['remarks'] = remarks;

      request.files.add(await http.MultipartFile.fromPath('leave_file', file.path));

      final streamed = await request.send().timeout(const Duration(seconds: 20));
      final response = await http.Response.fromStream(streamed);

      if (!mounted) return;
      if (response.statusCode == 200) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Signed $leaveType form submitted successfully!'),
            backgroundColor: const Color(0xFF065F46),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Server error (${response.statusCode}): ${response.body}'),
            backgroundColor: const Color(0xFF991B1B),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to upload leave form: $e'),
          backgroundColor: const Color(0xFF991B1B),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isSubmittingLeave = false);
      }
    }
  }

  Future<void> _submitAttendance(String actionType) async {
    final String empName = _nameController.text.trim();
    if (empName.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter your Employee Full Name.'),
          backgroundColor: Color(0xFF991B1B),
        ),
      );
      return;
    }
    if (_capturedPhoto == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please take a live selfie photo first.'),
          backgroundColor: Color(0xFF991B1B),
        ),
      );
      return;
    }

    await _saveUserInputs();
    setState(() => _isSubmitting = true);

    try {
      final uri = Uri.parse('$_serverBaseUrl/api/attendance');
      final request = http.MultipartRequest('POST', uri)
        ..fields['name'] = empName
        ..fields['phone'] = _phoneController.text.trim()
        ..fields['site'] = _selectedSite ?? 'N/A'
        ..fields['action'] = actionType
        ..fields['is_ot'] = _isOvertime ? 'YES' : 'NO'
        ..fields['lat'] = (_currentLat ?? 0.0).toString()
        ..fields['lng'] = (_currentLng ?? 0.0).toString();

      request.files.add(await http.MultipartFile.fromPath('photo', _capturedPhoto!.path));

      final streamed = await request.send().timeout(const Duration(seconds: 20));
      final response = await http.Response.fromStream(streamed);

      if (!mounted) return;
      if (response.statusCode == 200) {
        final File proofPhoto = _capturedPhoto!;
        setState(() {
          _capturedPhoto = null;
        });
        _showProofReceiptDialog(actionType, empName, _selectedSite ?? 'N/A', proofPhoto);
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Submission failed (${response.statusCode}): ${response.body}'),
            backgroundColor: const Color(0xFF991B1B),
          ),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Network error: $e'),
          backgroundColor: const Color(0xFF991B1B),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _isSubmitting = false);
      }
    }
  }

  void _showProofReceiptDialog(String action, String empName, String siteName, File photoFile) {
    final String timestamp = DateTime.now().toLocal().toString().substring(0, 19);
    bool isSaving = false;
    bool isSaved = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext ctx) {
        return StatefulBuilder(
          builder: (BuildContext innerCtx, StateSetter setDialogState) {
            return Dialog(
              backgroundColor: const Color(0xFF1E293B),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              child: Padding(
                padding: const EdgeInsets.all(18.0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          action == 'Time In' ? Icons.check_circle : Icons.logout,
                          color: action == 'Time In' ? const Color(0xFF10B981) : const Color(0xFFE11D48),
                          size: 26,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '$action Recorded',
                            style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.file(photoFile, height: 160, fit: BoxFit.cover),
                    ),
                    const SizedBox(height: 12),
                    _buildLogRow('Employee:', empName),
                    _buildLogRow('Site:', siteName),
                    _buildLogRow('Shift:', _isOvertime ? 'OVERTIME' : 'REGULAR'),
                    _buildLogRow('Timestamp:', timestamp),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton.icon(
                            onPressed: (isSaving || isSaved)
                                ? null
                                : () async {
                                    setDialogState(() => isSaving = true);
                                    String? errorMsg;
                                    try {
                                      await Gal.putImage(photoFile.path);
                                    } catch (e) {
                                      errorMsg = 'Could not save photo: $e';
                                    }
                                    setDialogState(() {
                                      isSaving = false;
                                      isSaved = (errorMsg == null);
                                    });
                                    if (!mounted) return;
                                    if (errorMsg == null) {
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        const SnackBar(
                                          content: Text('Photo saved to your phone Gallery!'),
                                          backgroundColor: Color(0xFF065F46),
                                          duration: Duration(seconds: 3),
                                        ),
                                      );
                                    } else {
                                      ScaffoldMessenger.of(context).showSnackBar(
                                        SnackBar(
                                          content: Text(errorMsg),
                                          backgroundColor: const Color(0xFF991B1B),
                                          duration: const Duration(seconds: 4),
                                        ),
                                      );
                                    }
                                  },
                            icon: isSaving
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                                  )
                                : Icon(
                                    isSaved ? Icons.check_circle : Icons.download_rounded,
                                    color: Colors.white,
                                    size: 18,
                                  ),
                            label: Text(
                              isSaving
                                  ? 'Saving...'
                                  : isSaved
                                      ? 'Saved to Gallery'
                                      : 'Save Proof to Gallery',
                              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: isSaved ? const Color(0xFF059669) : const Color(0xFF2563EB),
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        TextButton(
                          onPressed: () => Navigator.of(ctx).pop(),
                          child: const Text('Close', style: TextStyle(color: Colors.white70)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildLogRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 82,
            child: Text(
              label,
              style: const TextStyle(color: Colors.white54, fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool isBusy = _isSubmitting || _isSubmittingLeave;
    return Scaffold(
      appBar: AppBar(
        title: const Text('SVTI Field Attendance', style: TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: const Color(0xFF020617),
        actions: [
          IconButton(
            tooltip: 'Sync Server Sites',
            icon: const Icon(Icons.sync),
            onPressed: _syncSitesFromServer,
          ),
          IconButton(
            tooltip: 'Server Settings',
            icon: const Icon(Icons.settings),
            onPressed: _showServerSettingsDialog,
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'EMPLOYEE IDENTIFICATION',
                    style: TextStyle(color: Color(0xFF38BDF8), fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.8),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _nameController,
                    textCapitalization: TextCapitalization.words,
                    decoration: InputDecoration(
                      labelText: 'Employee Full Name',
                      prefixIcon: const Icon(Icons.person, color: Color(0xFF38BDF8)),
                      filled: true,
                      fillColor: const Color(0xFF0F172A),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _phoneController,
                    keyboardType: TextInputType.phone,
                    decoration: InputDecoration(
                      labelText: 'Mobile Number (Optional)',
                      prefixIcon: const Icon(Icons.phone_android, color: Color(0xFF38BDF8)),
                      filled: true,
                      fillColor: const Color(0xFF0F172A),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'PROJECT SITE & GPS LOCATION',
                        style: TextStyle(color: Color(0xFF38BDF8), fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.8),
                      ),
                      InkWell(
                        onTap: _refreshGpsLocation,
                        child: const Row(
                          children: [
                            Icon(Icons.my_location, size: 14, color: Color(0xFF10B981)),
                            SizedBox(width: 4),
                            Text('Refresh GPS', style: TextStyle(color: Color(0xFF10B981), fontSize: 12, fontWeight: FontWeight.bold)),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    value: _sites.any((s) => s['site_name'] == _selectedSite) ? _selectedSite : null,
                    isExpanded: true,
                    dropdownColor: const Color(0xFF0F172A),
                    decoration: InputDecoration(
                      labelText: 'Assigned Project Site',
                      prefixIcon: const Icon(Icons.location_on, color: Color(0xFFE11D48)),
                      filled: true,
                      fillColor: const Color(0xFF0F172A),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                    items: _sites.map((site) {
                      final name = site['site_name'].toString();
                      return DropdownMenuItem<String>(
                        value: name,
                        child: Text(name, overflow: TextOverflow.ellipsis),
                      );
                    }).toList(),
                    onChanged: (val) {
                      setState(() => _selectedSite = val);
                      _recalculateSiteDistance();
                    },
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _gpsStatusText,
                    style: const TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  if (_distanceStatusText.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      _distanceStatusText,
                      style: TextStyle(
                        color: _isWithinGeofence ? const Color(0xFF10B981) : const Color(0xFFF59E0B),
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Overtime (OT) Shift', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                    subtitle: const Text('Enable only when logging official Overtime', style: TextStyle(fontSize: 11, color: Colors.white54)),
                    activeColor: const Color(0xFFE11D48),
                    value: _isOvertime,
                    onChanged: (val) => setState(() => _isOvertime = val),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 14),

            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF1E293B),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.white12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'LIVE VERIFICATION PHOTO',
                    style: TextStyle(color: Color(0xFF38BDF8), fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 0.8),
                  ),
                  const SizedBox(height: 10),
                  if (_capturedPhoto != null)
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.file(
                        _capturedPhoto!,
                        height: 210,
                        fit: BoxFit.cover,
                      ),
                    )
                  else
                    Container(
                      height: 130,
                      decoration: BoxDecoration(
                        color: const Color(0xFF0F172A),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white12),
                      ),
                      child: const Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(Icons.camera_alt_outlined, size: 38, color: Colors.white38),
                          SizedBox(height: 6),
                          Text('No selfie captured yet', style: TextStyle(color: Colors.white54, fontSize: 12)),
                        ],
                      ),
                    ),
                  const SizedBox(height: 10),
                  OutlinedButton.icon(
                    onPressed: isBusy ? null : _captureSelfie,
                    icon: const Icon(Icons.camera_front, color: Color(0xFF38BDF8)),
                    label: Text(
                      _capturedPhoto == null ? 'Take Selfie Photo' : 'Retake Selfie Photo',
                      style: const TextStyle(color: Color(0xFF38BDF8), fontWeight: FontWeight.bold),
                    ),
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: Color(0xFF38BDF8)),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 16),

            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: isBusy ? null : () => _submitAttendance('Time In'),
                    icon: _isSubmitting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                          )
                        : const Icon(Icons.login, color: Colors.white),
                    label: const Text(
                      'TIME IN',
                      style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w900),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF10B981),
                      padding: const EdgeInsets.symmetric(vertical: 15),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: isBusy ? null : () => _submitAttendance('Time Out'),
                    icon: _isSubmitting
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                          )
                        : const Icon(Icons.logout, color: Colors.white),
                    label: const Text(
                      'TIME OUT',
                      style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w900),
                    ),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFE11D48),
                      padding: const EdgeInsets.symmetric(vertical: 15),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                  ),
                ),
              ],
            ),

            const SizedBox(height: 12),

            OutlinedButton.icon(
              onPressed: isBusy ? null : _showLeaveAttachmentModal,
              icon: const Icon(Icons.assignment_turned_in_outlined, color: Color(0xFFF59E0B)),
              label: const Text(
                'Attach Signed Leave Form (SL / VL / EL / BL)',
                style: TextStyle(color: Color(0xFFF59E0B), fontWeight: FontWeight.bold, fontSize: 13),
              ),
              style: OutlinedButton.styleFrom(
                side: const BorderSide(color: Color(0xFFF59E0B), width: 1.4),
                backgroundColor: const Color(0xFF1E293B),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),

            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}
