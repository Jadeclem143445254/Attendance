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
  List> _sites = [];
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
        });
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          setState(() {
            _gpsStatusText = 'Location permission denied.';
          });
          return;
        }
      }

      if (permission == LocationPermission.deniedForever) {
        setState(() {
          _gpsStatusText = 'Location permission permanently denied in Settings.';
        });
        return;
      }

      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 12),
        ),
      );

      setState(() {
        _currentLat = pos.latitude;
        _currentLng = pos.longitude;
        _gpsStatusText =
            'GPS Locked: ${pos.latitude.toStringAsFixed(6)},${pos.longitude.toStringAsFixed(6)}';
      });
      _recalculateSiteDistance();
    } catch (e) {
      setState(() {
        _gpsStatusText = 'Unable to acquire GPS fix. Tap Refresh GPS.';
      });
    }
  }

  double _calculateHaversineMeters(double lat1, double lon1, double lat2, double lon2) {
    const double earthRadiusMeters = 6371000.0;
    final double dLat = (lat2 - lat1) * (pi / 180.0);
    final double dLon = (lon2 - lon1) * (pi / 180.0);
    final double a = sin(dLat / 2) * sin(dLat / 2) +
        cos(lat1 * (pi / 180.0)) *
            cos(lat2 * (pi / 180.0)) *
            sin(dLon / 2) *
            sin(dLon / 2);
    final double c = 2 * atan2(sqrt(a), sqrt(1 - a));
    return earthRadiusMeters * c;
  }

  void _recalculateSiteDistance() {
    if (_currentLat == null || _currentLng == null || _selectedSite == null) {
      setState(() {
        _distanceStatusText = '';
        _isWithinGeofence = false;
      });
      return;
    }

    final siteObj = _sites.firstWhere(
      (s) => s['site_name'] == _selectedSite,
      orElse: () => {},
    );
    if (siteObj.isEmpty) return;

    final double siteLat = double.tryParse(siteObj['latitude']?.toString() ?? '0') ?? 0.0;
    final double siteLng = double.tryParse(siteObj['longitude']?.toString() ?? '0') ?? 0.0;
    final double radius = double.tryParse(siteObj['radius_meters']?.toString() ?? '50') ?? 50.0;
    final bool overrideLimit =
        siteObj['use_mobile_pushed_location'] == true || siteObj['use_mobile_pushed_location'] == 1;

    if (overrideLimit || (siteLat == 0.0 && siteLng == 0.0)) {
      setState(() {
        _isWithinGeofence = true;
        _distanceStatusText = '✓ Mobile Location Override Active';
      });
      return;
    }

    final double dist = _calculateHaversineMeters(_currentLat!, _currentLng!, siteLat, siteLng);
    setState(() {
      _isWithinGeofence = dist <= radius;
      _distanceStatusText = _isWithinGeofence
          ? '✓ Within Site Geofence (${dist.toStringAsFixed(1)}m / ${radius.toStringAsFixed(0)}m)'
          : '⚠️ Outside Geofence (${dist.toStringAsFixed(1)}m away, limit${radius.toStringAsFixed(0)}m)';
    });
  }

  Future<void> _captureSelfie() async {
    try {
      final XFile? picked = await _imagePicker.pickImage(
        source: ImageSource.camera,
        preferredCameraDevice: CameraDevice.front,
        imageQuality: 75,
        maxWidth: 1024,
      );
      if (picked != null) {
        setState(() {
          _capturedPhoto = File(picked.path);
        });
      }
    } catch (e) {
      _showSnackBar('Camera error: $e', isError: true);
    }
  }

  void _showSnackBar(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(fontWeight: FontWeight.w600)),
        backgroundColor: isError ? const Color(0xFF991B1B) : const Color(0xFF065F46),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  String _formatDateYMD(DateTime dt) {
    final String y = dt.year.toString().padLeft(4, '0');
    final String m = dt.month.toString().padLeft(2, '0');
    final String d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  String _getLeaveRuleDescription(String leaveType) {
    switch (leaveType) {
      case 'VL':
        return 'Vacation Leave (VL): Must be filed at least 7 days BEFORE the requested leave date.';
      case 'SL':
        return 'Sick Leave (SL): Must be filed on the day AFTER resumption to work.';
      case 'BL':
        return 'Bereavement Leave (BL): Must be filed AFTER resuming work (same rule as SL).';
      case 'EL':
        return 'Emergency Leave (EL): Must be properly signed and supported upon resumption to work.';
      default:
        return 'Ensure your leave form is properly signed before attaching.';
    }
  }

  String? _validateLeaveFilingRule({
    required String leaveType,
    required DateTime leaveStartDate,
    required DateTime leaveEndDate,
    DateTime? resumptionDate,
  }) {
    final DateTime now = DateTime.now();
    final DateTime today = DateTime(now.year, now.month, now.day);
    final DateTime startDay = DateTime(leaveStartDate.year, leaveStartDate.month, leaveStartDate.day);
    final DateTime endDay = DateTime(leaveEndDate.year, leaveEndDate.month, leaveEndDate.day);

    if (endDay.isBefore(startDay)) {
      return 'Leave End Date cannot be earlier than Leave Start Date.';
    }

    if (leaveType == 'VL') {
      final int daysAdvance = startDay.difference(today).inDays;
      if (daysAdvance < 7) {
        return 'Vacation Leave (VL) must be filed at least 7 days before the requested start date (currently $daysAdvance day(s) in advance).';
      }
    } else if (leaveType == 'SL' || leaveType == 'BL') {
      if (resumptionDate == null) {
        return 'Please select your Resumption to Work Date.';
      }
      final DateTime resumeDay =
          DateTime(resumptionDate.year, resumptionDate.month, resumptionDate.day);
      if (!resumeDay.isAfter(endDay)) {
        return 'Resumption Date must be after the last day of your leave (${_formatDateYMD(endDay)}).';
      }
      if (leaveType == 'SL') {
        final DateTime expectedFilingDay = resumeDay.add(const Duration(days: 1));
        if (today.isBefore(expectedFilingDay)) {
          return 'Sick Leave (SL) must be filed the day after resumption to work (${_formatDateYMD(expectedFilingDay)}).';
        }
      } else if (leaveType == 'BL') {
        if (today.isBefore(resumeDay)) {
          return 'Bereavement Leave (BL) must be filed after resuming work (${_formatDateYMD(resumeDay)} or later).';
        }
      }
    } else if (leaveType == 'EL') {
      if (resumptionDate != null) {
        final DateTime resumeDay =
            DateTime(resumptionDate.year, resumptionDate.month, resumptionDate.day);
        if (!resumeDay.isAfter(endDay)) {
          return 'Resumption Date must be after the Emergency Leave end date.';
        }
      }
    }
    return null;
  }

  Future<void> _showLeaveAttachmentModal() async {
    final String empName = _nameController.text.trim();
    if (empName.isEmpty) {
      _showSnackBar('Please enter your Employee Full Name first.', isError: true);
      return;
    }

    // Mandatory prompt reminding user that the leave form must be properly signed
    final bool? acknowledged = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Row(
          children: [
            Icon(Icons.verified_user_rounded, color: Color(0xFFF59E0B)),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Signed Leave Form Required',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
            ),
          ],
        ),
        content: const Text(
          'IMPORTANT REMINDER:\n\n'
          '• The attached Leave Form MUST be properly signed by the employee and immediate supervisor/approver.\n'
          '• Vacation Leave (VL): File at least 7 days before the requested leave date.\n'
          '• Sick Leave (SL): File on the day after resumption to work.\n'
          '• Bereavement Leave (BL): File after resuming work (same as SL).\n'
          '• Emergency Leave (EL): Attach properly signed form with supporting details.',
          style: TextStyle(fontSize: 13, color: Colors.white70, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFF59E0B)),
            child: const Text(
              'I Understand, Continue',
              style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );

    if (acknowledged != true || !mounted) return;

    String selectedLeaveType = 'VL';
    DateTime leaveStartDate = DateTime.now().add(const Duration(days: 7));
    DateTime leaveEndDate = DateTime.now().add(const Duration(days: 7));
    DateTime? resumptionDate;
    File? attachedLeaveFile;
    String attachedFileName = '';
    bool isSignedConfirmed = false;
    final TextEditingController reasonController = TextEditingController();

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1E293B),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (modalCtx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final bool requiresResumption =
                selectedLeaveType == 'SL' || selectedLeaveType == 'BL' || selectedLeaveType == 'EL';

            Future<void> pickDate({
              required DateTime initialDate,
              required ValueChanged<DateTime> onSelected,
            }) async {
              final DateTime? picked = await showDatePicker(
                context: ctx,
                initialDate: initialDate,
                firstDate: DateTime(2024, 1, 1),
                lastDate: DateTime(2030, 12, 31),
              );
              if (picked != null) {
                setModalState(() => onSelected(picked));
              }
            }

            Future<void> pickLeaveDocument() async {
              try {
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
              } catch (e) {
                _showSnackBar('File picker error: $e', isError: true);
              }
            }

            return Padding(
              padding: EdgeInsets.only(
                left: 18,
                right: 18,
                top: 18,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 20,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Attach Signed Leave Form',
                          style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Colors.white),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close, color: Colors.white70),
                          onPressed: () => Navigator.of(modalCtx).pop(),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),

                    // Leave Type Selector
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
                        DropdownMenuItem(value: 'VL', child: Text('VL - Vacation Leave (7 Days Advance)')),
                        DropdownMenuItem(value: 'SL', child: Text('SL - Sick Leave (Day After Resumption)')),
                        DropdownMenuItem(value: 'EL', child: Text('EL - Emergency Leave')),
                        DropdownMenuItem(value: 'BL', child: Text('BL - Bereavement Leave (After Resumption)')),
                      ],
                      onChanged: (val) {
                        if (val == null) return;
                        setModalState(() {
                          selectedLeaveType = val;
                          if (val == 'VL') {
                            leaveStartDate = DateTime.now().add(const Duration(days: 7));
                            leaveEndDate = leaveStartDate;
                            resumptionDate = null;
                          } else {
                            leaveStartDate = DateTime.now().subtract(const Duration(days: 2));
                            leaveEndDate = DateTime.now().subtract(const Duration(days: 2));
                            resumptionDate = DateTime.now().subtract(const Duration(days: 1));
                          }
                        });
                      },
                    ),
                    const SizedBox(height: 8),

                    // Dynamic Rule Banner
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0F172A),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: const Color(0xFFF59E0B).withValues(alpha: 0.6)),
                      ),
                      child: Text(
                        _getLeaveRuleDescription(selectedLeaveType),
                        style: const TextStyle(color: Color(0xFFFBBF24), fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                    const SizedBox(height: 12),

                    // Leave Start & End Date Pickers
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => pickDate(
                              initialDate: leaveStartDate,
                              onSelected: (d) {
                                leaveStartDate = d;
                                if (leaveEndDate.isBefore(d)) leaveEndDate = d;
                              },
                            ),
                            icon: const Icon(Icons.calendar_today, size: 15, color: Color(0xFF38BDF8)),
                            label: Text(
                              'Start: ${_formatDateYMD(leaveStartDate)}',
                              style: const TextStyle(color: Colors.white, fontSize: 12),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => pickDate(
                              initialDate: leaveEndDate,
                              onSelected: (d) => leaveEndDate = d,
                            ),
                            icon: const Icon(Icons.event, size: 15, color: Color(0xFF38BDF8)),
                            label: Text(
                              'End: ${_formatDateYMD(leaveEndDate)}',
                              style: const TextStyle(color: Colors.white, fontSize: 12),
                            ),
                          ),
                        ),
                      ],
                    ),

                    if (requiresResumption) ...[
                      const SizedBox(height: 8),
                      OutlinedButton.icon(
                        onPressed: () => pickDate(
                          initialDate: resumptionDate ?? leaveEndDate.add(const Duration(days: 1)),
                          onSelected: (d) => resumptionDate = d,
                        ),
                        icon: const Icon(Icons.work_history_outlined, size: 16, color: Color(0xFF10B981)),
                        label: Text(
                          resumptionDate == null
                              ? 'Select Resumption to Work Date'
                              : 'Resumption Date: ${_formatDateYMD(resumptionDate!)}',
                          style: const TextStyle(color: Color(0xFF10B981), fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],

                    const SizedBox(height: 10),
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
                    const SizedBox(height: 10),

                    // File Picker Button
                    OutlinedButton.icon(
                      onPressed: pickLeaveDocument,
                      icon: const Icon(Icons.attach_file, color: Color(0xFF38BDF8)),
                      label: Text(
                        attachedFileName.isEmpty
                            ? 'Select Signed Leave Form (PDF / JPG / PNG)'
                            : 'Attached: $attachedFileName',
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: Color(0xFF38BDF8), fontWeight: FontWeight.bold),
                      ),
                      style: OutlinedButton.styleFrom(
                        side: const BorderSide(color: Color(0xFF38BDF8)),
                        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 12),
                      ),
                    ),
                    const SizedBox(height: 6),

                    // Signed Confirmation Checkbox
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      activeColor: const Color(0xFF10B981),
                      value: isSignedConfirmed,
                      onChanged: (val) => setModalState(() => isSignedConfirmed = val ?? false),
                      title: const Text(
                        'I confirm that the attached leave form is properly signed.',
                        style: TextStyle(fontSize: 12, color: Colors.white),
                      ),
                    ),
                    const SizedBox(height: 10),

                    // Submit Leave Form Button
                    ElevatedButton.icon(
                      onPressed: _isSubmittingLeave
                          ? null
                          : () async {
                              if (attachedLeaveFile == null) {
                                _showSnackBar('Please attach the signed leave form file first.', isError: true);
                                return;
                              }
                              if (!isSignedConfirmed) {
                                _showSnackBar(
                                  'Please check the confirmation box that the leave form is properly signed.',
                                  isError: true,
                                );
                                return;
                              }
                              final String? ruleError = _validateLeaveFilingRule(
                                leaveType: selectedLeaveType,
                                leaveStartDate: leaveStartDate,
                                leaveEndDate: leaveEndDate,
                                resumptionDate: resumptionDate,
                              );
                              if (ruleError != null) {
                                _showSnackBar(ruleError, isError: true);
                                return;
                              }

                              Navigator.of(modalCtx).pop();
                              await _submitLeaveAttachment(
                                leaveType: selectedLeaveType,
                                startDate: _formatDateYMD(leaveStartDate),
                                endDate: _formatDateYMD(leaveEndDate),
                                resumptionDate:
                                    resumptionDate != null ? _formatDateYMD(resumptionDate!) : '',
                                reason: reasonController.text.trim(),
                                attachmentFile: attachedLeaveFile!,
                              );
                            },
                      icon: const Icon(Icons.cloud_upload, color: Colors.white),
                      label: const Text(
                        'SUBMIT SIGNED LEAVE FORM',
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFF59E0B),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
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

  Future<void> _submitLeaveAttachment({
    required String leaveType,
    required String startDate,
    required String endDate,
    required String resumptionDate,
    required String reason,
    required File attachmentFile,
  }) async {
    setState(() => _isSubmittingLeave = true);
    await _saveUserInputs();

    try {
      final uri = Uri.parse('$_serverBaseUrl/api/attendance/leave');
      final request = http.MultipartRequest('POST', uri)
        ..fields['name'] = _nameController.text.trim()
        ..fields['phone'] = _phoneController.text.trim()
        ..fields['site_name'] = _selectedSite ?? 'N/A'
        ..fields['leave_type'] = leaveType
        ..fields['start_date'] = startDate
        ..fields['end_date'] = endDate
        ..fields['resumption_date'] = resumptionDate
        ..fields['reason'] = reason
        ..fields['is_signed'] = 'YES';

      request.files.add(await http.MultipartFile.fromPath('leave_form', attachmentFile.path));

      final streamed = await request.send().timeout(const Duration(seconds: 20));
      final response = await http.Response.fromStream(streamed);

      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = jsonDecode(response.body);
        if (data['status'] == 'success') {
          _showSnackBar('Signed $leaveType leave form submitted successfully!');
        } else {
          _showSnackBar(data['error']?.toString() ?? 'Failed to submit leave form.', isError: true);
        }
      } else {
        _showSnackBar('Server error (${response.statusCode}) submitting leave form.', isError: true);
      }
    } catch (e) {
      _showSnackBar('Network error submitting leave form: $e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _isSubmittingLeave = false);
      }
    }
  }

  Future<void> _submitAttendance(String actionType) async {
    final String empName = _nameController.text.trim();
    if (empName.isEmpty) {
      _showSnackBar('Please enter your Employee Full Name.', isError: true);
      return;
    }
    if (_selectedSite == null || _selectedSite!.isEmpty) {
      _showSnackBar('Please select an Assigned Project Site.', isError: true);
      return;
    }
    if (_capturedPhoto == null) {
      _showSnackBar('Please capture a live verification selfie first.', isError: true);
      return;
    }

    setState(() => _isSubmitting = true);
    await _saveUserInputs();

    try {
      if (_currentLat == null || _currentLng == null) {
        await _refreshGpsLocation();
      }

      final uri = Uri.parse('$_serverBaseUrl/api/attendance');
      final request = http.MultipartRequest('POST', uri)
        ..fields['name'] = empName
        ..fields['phone'] = _phoneController.text.trim()
        ..fields['site_name'] = _selectedSite!
        ..fields['action'] = actionType
        ..fields['is_ot'] = _isOvertime ? 'YES' : 'NO'
        ..fields['latitude'] = (_currentLat ?? 0.0).toString()
        ..fields['longitude'] = (_currentLng ?? 0.0).toString();

      request.files.add(await http.MultipartFile.fromPath('photo', _capturedPhoto!.path));

      final streamed = await request.send().timeout(const Duration(seconds: 20));
      final response = await http.Response.fromStream(streamed);
      final data = jsonDecode(response.body);

      if (response.statusCode == 200 && data['status'] == 'success') {
        final File proofPhoto = _capturedPhoto!;
        final String recordedTime = data['timestamp']?.toString() ?? DateTime.now().toString();
        setState(() {
          _capturedPhoto = null;
        });
        await _showProofDialog(
          empName: empName,
          siteName: _selectedSite!,
          actionType: actionType,
          timestamp: recordedTime,
          photoFile: proofPhoto,
        );
      } else {
        _showSnackBar(data['error']?.toString() ?? 'Attendance submission rejected.', isError: true);
      }
    } catch (e) {
      _showSnackBar('Network error: $e', isError: true);
    } finally {
      if (mounted) {
        setState(() => _isSubmitting = false);
      }
    }
  }

  Future<void> _showProofDialog({
    required String empName,
    required String siteName,
    required String actionType,
    required String timestamp,
    required File photoFile,
  }) async {
    bool isSaving = false;
    bool isSaved = false;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (dialogCtx, setDialogState) {
            return Dialog(
              backgroundColor: const Color(0xFF1E293B),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              child: Padding(
                padding: const EdgeInsets.all(18.0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.check_circle, color: Color(0xFF10B981), size: 44),
                    const SizedBox(height: 8),
                    Text(
                      '$actionType Recorded!',
                      style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Colors.white),
                    ),
                    const SizedBox(height: 12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.file(photoFile, height: 160, width: double.infinity, fit: BoxFit.cover),
                    ),
                    const SizedBox(height: 12),
                    _buildLogRow('Employee:', empName),
                    _buildLogRow('Site:', siteName),
                    _buildLogRow('Action:', actionType),
                    _buildLogRow('Timestamp:', timestamp),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton.icon(
                            onPressed: isSaving
                                ? null
                                : () async {
                                    setDialogState(() => isSaving = true);
                                    String? errorMsg;
                                    try {
                                      await Gal.putImage(photoFile.path);
                                    } catch (e) {
                                      errorMsg = 'Failed to save image: $e';
                                    }
                                    setDialogState(() {
                                      isSaving = false;
                                      isSaved = (errorMsg == null);
                                    });
                                    if (errorMsg == null) {
                                      _showSnackBar('Verification photo saved to your phone Gallery!');
                                    } else {
                                      _showSnackBar(errorMsg, isError: true);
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

  void _showServerSettingsDialog() {
    final TextEditingController urlController = TextEditingController(text: _serverBaseUrl);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E293B),
        title: const Text('Server Connection Settings', style: TextStyle(fontSize: 16)),
        content: TextField(
          controller: urlController,
          decoration: const InputDecoration(
            labelText: 'SVTI Server URL',
            hintText: 'http://192.168.1.100:5000',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel', style: TextStyle(color: Colors.white54)),
          ),
          ElevatedButton(
            onPressed: () async {
              final String newUrl = urlController.text.trim().replaceAll(RegExp(r'/+$'), '');
              if (newUrl.isNotEmpty) {
                final prefs = await SharedPreferences.getInstance();
                await prefs.setString('server_url', newUrl);
                setState(() => _serverBaseUrl = newUrl);
                if (ctx.mounted) Navigator.of(ctx).pop();
                await _syncSitesFromServer();
                _showSnackBar('Server URL updated.');
              }
            },
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2563EB)),
            child: const Text('Save', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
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
            // EMPLOYEE DETAILS CARD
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
                    style: TextStyle(
                      color: Color(0xFF38BDF8),
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      letterSpacing: 0.8,
                    ),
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

            // GPS SITE SELECTION CARD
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
                        style: TextStyle(
                          color: Color(0xFF38BDF8),
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          letterSpacing: 0.8,
                        ),
                      ),
                      InkWell(
                        onTap: _refreshGpsLocation,
                        child: const Row(
                          children: [
                            Icon(Icons.my_location, size: 14, color: Color(0xFF10B981)),
                            SizedBox(width: 4),
                            Text(
                              'Refresh GPS',
                              style: TextStyle(
                                color: Color(0xFF10B981),
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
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

            // SELFIE CAPTURE CARD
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

            // TIME IN / TIME OUT ACTION BUTTONS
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

            // FILE LEAVE ATTACHMENT BUTTON (SL / VL / EL / BL)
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
