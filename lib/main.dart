import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SvtiAttendanceApp());
}

class SvtiAttendanceApp extends StatelessWidget {
  const SvtiAttendanceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SVTI Field Attendance',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0F172A),
        primaryColor: const Color(0xFFE11D48),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFE11D48),
          secondary: Color(0xFF38BDF8),
          surface: Color(0xFF1E293B),
        ),
      ),
      home: const AttendanceHomeScreen(),
    );
  }
}

class AttendanceHomeScreen extends StatefulWidget {
  const AttendanceHomeScreen({super.key});

  @override
  State<AttendanceHomeScreen> createState() => _AttendanceHomeScreenState();
}

class _AttendanceHomeScreenState extends State<AttendanceHomeScreen> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _phoneController = TextEditingController();
  final ImagePicker _imagePicker = ImagePicker();

  String _serverBaseUrl = 'http://192.168.1.100:5000';
  List<dynamic> _sites = [];
  String? _selectedSite;

  double? _currentLat;
  double? _currentLng;
  String _gpsStatusText = 'Acquiring GPS location...';
  String _distanceStatusText = '';
  bool _isWithinGeofence = false;
  bool _isOvertime = false;

  File? _capturedPhoto;
  bool _isSubmitting = false;
  bool _isSubmittingLeave = false;

  @override
  void initState() {
    super.initState();
    _loadSavedPreferences();
  }

  @override
  void dispose() {
    _nameController.dispose();
    _phoneController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedPreferences() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _serverBaseUrl = prefs.getString('server_url') ?? 'http://192.168.1.100:5000';
      _nameController.text = prefs.getString('emp_name') ?? '';
      _phoneController.text = prefs.getString('emp_phone') ?? '';
      _selectedSite = prefs.getString('selected_site');
    });
    await _syncSitesFromServer();
    await _refreshGpsLocation();
  }

  Future<void> _saveUserInputs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('emp_name', _nameController.text.trim());
    await prefs.setString('emp_phone', _phoneController.text.trim());
    if (_selectedSite != null) {
      await prefs.setString('selected_site', _selectedSite!);
    }
  }

  Future<void> _syncSitesFromServer() async {
    try {
      final uri = Uri.parse('$_serverBaseUrl/api/site-locations');
      final response = await http.get(uri).timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final decoded = jsonDecode(response.body);
        if (decoded is List) {
          setState(() {
            _sites = decoded.map((e) => Map<String, dynamic>.from(e)).toList();
            if (_sites.isNotEmpty && !_sites.any((s) => s['site_name'] == _selectedSite)) {
              _selectedSite = _sites.first['site_name']?.toString();
            }
          });
          _recalculateSiteDistance();
        }
      }
    } catch (_) {
      // Keep cached or empty sites if server is unreachable
    }
  }

  Future<void> _refreshGpsLocation() async {
    setState(() {
      _gpsStatusText = 'Updating GPS coordinates...';
    });

    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        setState(() {
          _gpsStatusText = 'Location services are disabled. Please enable GPS.';
          _isWithinGeofence = false;
        });
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          setState(() {
            _gpsStatusText = 'Location permission denied.';
            _isWithinGeofence = false;
          });
          return;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        setState(() {
          _gpsStatusText = 'Location permission permanently denied in settings.';
          _isWithinGeofence = false;
        });
        return;
      }

      final Position pos = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
      ).timeout(const Duration(seconds: 15));

      setState(() {
        _currentLat = pos.latitude;
        _currentLng = pos.longitude;
        _gpsStatusText = 'GPS: ${pos.latitude.toStringAsFixed(6)}, ${pos.longitude.toStringAsFixed(6)}';
      });
      _recalculateSiteDistance();
    } catch (e) {
      setState(() {
        _gpsStatusText = 'GPS error: $e';
        _isWithinGeofence = false;
      });
    }
  }

  void _recalculateSiteDistance() {
    if (_currentLat == null || _currentLng == null || _selectedSite == null) {
      setState(() => _distanceStatusText = '');
      return;
    }

    final siteMatch = _sites.where((s) => s['site_name'] == _selectedSite).toList();
    if (siteMatch.isEmpty) {
      setState(() => _distanceStatusText = '');
      return;
    }

    final site = siteMatch.first;
    final double? siteLat = double.tryParse(site['latitude']?.toString() ?? '');
    final double? siteLng = double.tryParse(site['longitude']?.toString() ?? '');
    final double radiusMeters = double.tryParse(site['radius']?.toString() ?? '150') ?? 150.0;

    if (siteLat == null || siteLng == null) {
      setState(() => _distanceStatusText = 'Site coordinates not configured');
      return;
    }

    final double dist = _calculateHaversineMeters(_currentLat!, _currentLng!, siteLat, siteLng);
    final bool inside = dist <= radiusMeters;

    setState(() {
      _isWithinGeofence = inside;
      _distanceStatusText = inside
          ? 'Within site geofence (${dist.toStringAsFixed(0)}m / ${radiusMeters.toStringAsFixed(0)}m)'
          : 'Outside geofence: ${dist.toStringAsFixed(0)}m away (Max ${radiusMeters.toStringAsFixed(0)}m)';
    });
  }

  double _calculateHaversineMeters(double lat1, double lon1, double lat2, double lon2) {
    const double earthRadius = 6371000.0;
    final double dLat = (lat2 - lat1) * pi / 180.0;
    final double dLon = (lon2 - lon1) * pi / 180.0;
    final double a = sin(dLat / 2) * sin(dLat / 2) +
        cos(lat1 * pi / 180.0) * cos(lat2 * pi / 180.0) * sin(dLon / 2) * sin(dLon / 2);
    final double c = 2 * atan2(sqrt(a), sqrt(1 - a));
    return earthRadius * c;
  }

  Future<void> _captureSelfie() async {
    try {
      final XFile? picked = await _imagePicker.pickImage(
        source: ImageSource.camera,
        preferredCameraDevice: CameraDevice.front,
        imageQuality: 80,
        maxWidth: 1080,
      );
      if (picked != null) {
        setState(() {
          _capturedPhoto = File(picked.path);
        });
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Camera error: $e'),
          backgroundColor: const Color(0xFF991B1B),
        ),
      );
    }
  }

  void _showServerSettingsDialog() {
    final TextEditingController urlController = TextEditingController(text: _serverBaseUrl);
    showDialog(
      context: context,
      builder: (BuildContext ctx) {
        return AlertDialog(
          backgroundColor: const Color(0xFF1E293B),
          title: const Text('Server Connection URL', style: TextStyle(color: Colors.white)),
          content: TextField(
            controller: urlController,
            decoration: const InputDecoration(
              labelText: 'Server URL (e.g. http://192.168.1.100:5000)',
              border: OutlineInputBorder(),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel', style: TextStyle(color: Colors.white70)),
            ),
            ElevatedButton(
              onPressed: () async {
                final String cleaned = urlController.text.trim().replaceAll(RegExp(r'/$'), '');
                if (cleaned.isNotEmpty) {
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.setString('server_url', cleaned);
                  setState(() => _serverBaseUrl = cleaned);
                  await _syncSitesFromServer();
                }
                if (ctx.mounted) Navigator.of(ctx).pop();
              },
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF10B981)),
              child: const Text('Save & Sync', style: TextStyle(color: Colors.white)),
            ),
          ],
        );
      },
    );
  }

  void _showLeaveAttachmentModal() {
    String selectedLeaveType = 'VL';
    DateTime requestedDate = DateTime.now().add(const Duration(days: 7));
    DateTime resumptionDate = DateTime.now().subtract(const Duration(days: 1));
    final TextEditingController reasonController = TextEditingController();
    File? attachedLeaveFile;
    String? attachedFileName;
    bool isSignedConfirmed = false;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext dialogContext) {
        return Dialog(
          backgroundColor: const Color(0xFF1E293B),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          child: Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: const Color(0xFF1E293B),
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
