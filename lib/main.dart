import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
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

  /// Returns current Manila Date (date-only, 00:00:00) synced with server offset
  DateTime _getManilaTodayDateOnly() {
    final DateTime utcNow = DateTime.fromMillisecondsSinceEpoch(
      DateTime.now().millisecondsSinceEpoch + _serverOffsetMs,
      isUtc: true,
    );
    final DateTime manilaNow = utcNow.add(const Duration(hours: 8));
    return DateTime(manilaNow.year, manilaNow.month, manilaNow.day);
  }

  String _formatDateOnly(DateTime dt) {
    final String y = dt.year.toString();
    final String m = dt.month.toString().padLeft(2, '0');
    final String d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  String _getLeaveTypeTitle(String code) {
    switch (code) {
      case 'VL':
        return 'VL - Vacation Leave';
      case 'SL':
        return 'SL - Sick Leave';
      case 'EL':
        return 'EL - Emergency Leave';
      case 'BL':
        return 'BL - Bereavement Leave';
      default:
        return code;
    }
  }

  String _getLeavePolicyNotice(String code) {
    switch (code) {
      case 'VL':
        return 'VACATION LEAVE (VL) POLICY:\n'
            '• Attached Leave Form MUST be properly signed.\n'
            '• Must be filed & attached at least 7 DAYS BEFORE the requested leave date.';
      case 'SL':
        return 'SICK LEAVE (SL) POLICY:\n'
            '• Attached Leave Form MUST be properly signed.\n'
            '• Must be filed & attached on the DAY AFTER RESUMPTION TO WORK.';
      case 'EL':
        return 'EMERGENCY LEAVE (EL) POLICY:\n'
            '• Attached Leave Form MUST be properly signed.\n'
            '• Must be filed & attached AFTER RESUMING WORK (same rule as SL).';
      case 'BL':
        return 'BEREAVEMENT LEAVE (BL) POLICY:\n'
            '• Attached Leave Form MUST be properly signed.\n'
            '• Must be filed & attached AFTER RESUMING WORK (same rule as SL).';
      default:
        return 'Attached Leave Form MUST be properly signed.';
    }
  }

  /// Opens the Leave Attachment Modal for SL, VL, EL, and BL
  void _openLeaveAttachmentDialog() {
    FocusScope.of(context).unfocus();

    final String empId = _employeeIdController.text.trim();
    final String phone = _phoneController.text.trim();
    final String site = _siteNameController.text.trim();

    if (empId.isEmpty || phone.isEmpty || site.isEmpty) {
      _setStatus(
        'Please enter Full Name/ID, Phone Number, and Site Location first before attaching a Leave Form.',
        isSuccess: false,
      );
      return;
    }

    final DateTime today = _getManilaTodayDateOnly();
    String selectedLeaveType = 'VL';
    DateTime leaveDate = today.add(const Duration(days: 7));
    DateTime resumptionDate = today;

    String? attachedFileName;
    String? attachedFileExt;
    String? attachedFileBase64;
    int? attachedFileSizeBytes;
    bool isSubmittingLeave = false;
    String? dialogError;

    final TextEditingController reasonController = TextEditingController();

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final bool isVL = selectedLeaveType == 'VL';

            String? validateRule() {
              if (attachedFileBase64 == null || attachedFileName == null) {
                return 'Please attach the properly signed Leave Form (PDF or Image).';
              }
              if (isVL) {
                final int daysAdvance = leaveDate.difference(today).inDays;
                if (daysAdvance < 7) {
                  return 'VL Rule Violation: Vacation Leave must be filed at least 7 days before the requested date (Earliest valid date: ${_formatDateOnly(today.add(const Duration(days: 7)))}).';
                }
              } else {
                // SL, EL, BL: must be filed on or after resumption to work (not before resuming)
                if (leaveDate.isAfter(today)) {
                  return '$selectedLeaveType Rule Violation: Leave date cannot be in the future. Attach after resuming work.';
                }
                if (resumptionDate.isAfter(today)) {
                  return '$selectedLeaveType Rule Violation: You may only attach the signed form on or after your Resumption Date.';
                }
                if (resumptionDate.isBefore(leaveDate)) {
                  return 'Resumption date cannot be earlier than the leave date.';
                }
              }
              return null;
            }

            Future<void> pickSignedLeaveFile() async {
              // Prompt the employee BEFORE opening file picker that form must be properly signed
              final bool? acknowledged = await showDialog<bool>(
                context: dialogContext,
                builder: (warnCtx) => AlertDialog(
                  backgroundColor: const Color(0xFF0F172A),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: const BorderSide(color: Color(0xFFF59E0B), width: 1.5),
                  ),
                  title: const Row(
                    children: [
                      Icon(Icons.verified_user_rounded, color: Color(0xFFF59E0B), size: 22),
                      SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Signed Leave Form Required',
                          style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ),
                  content: Text(
                    'IMPORTANT REMINDER:\n\n'
                    '1. The Leave Form you attach MUST BE PROPERLY SIGNED by you and your approving supervisor/manager.\n\n'
                    '2. ${isVL ? "For VL: Must be attached at least 7 DAYS BEFORE the requested leave date." : "For $selectedLeaveType: Must be attached AFTER RESUMPTION TO WORK (day after return)."}',
                    style: const TextStyle(color: Color(0xFFE2E8F0), fontSize: 13, height: 1.4),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.of(warnCtx).pop(false),
                      child: const Text('Cancel', style: TextStyle(color: Color(0xFF94A3B8))),
                    ),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF2563EB),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                      onPressed: () => Navigator.of(warnCtx).pop(true),
                      child: const Text(
                        'I Confirm It Is Signed',
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ],
                ),
              );

              if (acknowledged != true) return;

              try {
                final FilePickerResult? result = await FilePicker.platform.pickFiles(
                  type: FileType.custom,
                  allowedExtensions: ['pdf', 'jpg', 'jpeg', 'png'],
                  withData: true,
                );

                if (result != null && result.files.isNotEmpty) {
                  final PlatformFile file = result.files.first;
                  final Uint8List? bytes = file.bytes;
                  if (bytes == null || bytes.isEmpty) {
                    setDialogState(() {
                      dialogError = 'Unable to read selected file. Please choose another file.';
                    });
                    return;
                  }
                  if (bytes.length > 8 * 1024 * 1024) {
                    setDialogState(() {
                      dialogError = 'File is too large (Max 8 MB allowed).';
                    });
                    return;
                  }

                  setDialogState(() {
                    attachedFileName = file.name;
                    attachedFileExt = (file.extension ?? '').toLowerCase();
                    attachedFileBase64 = base64Encode(bytes);
                    attachedFileSizeBytes = bytes.length;
                    dialogError = null;
                  });
                }
              } catch (e) {
                setDialogState(() {
                  dialogError = 'Error selecting file: $e';
                });
              }
            }

            Future<void> selectLeaveDate() async {
              final DateTime initial = isVL
                  ? (leaveDate.isBefore(today.add(const Duration(days: 7)))
                      ? today.add(const Duration(days: 7))
                      : leaveDate)
                  : (leaveDate.isAfter(today) ? today : leaveDate);

              final DateTime? picked = await showDatePicker(
                context: dialogContext,
                initialDate: initial,
                firstDate: isVL ? today.add(const Duration(days: 7)) : DateTime(today.year - 1),
                lastDate: isVL ? DateTime(today.year + 2) : today,
              );
              if (picked != null) {
                setDialogState(() {
                  leaveDate = DateTime(picked.year, picked.month, picked.day);
                  if (!isVL && resumptionDate.isBefore(leaveDate)) {
                    resumptionDate = leaveDate.add(const Duration(days: 1)).isAfter(today)
                        ? today
                        : leaveDate.add(const Duration(days: 1));
                  }
                  dialogError = null;
                });
              }
            }

            Future<void> selectResumptionDate() async {
              final DateTime? picked = await showDatePicker(
                context: dialogContext,
                initialDate: resumptionDate.isAfter(today) ? today : resumptionDate,
                firstDate: leaveDate,
                lastDate: today,
              );
              if (picked != null) {
                setDialogState(() {
                  resumptionDate = DateTime(picked.year, picked.month, picked.day);
                  dialogError = null;
                });
              }
            }

            return AlertDialog(
              backgroundColor: const Color(0xFF0F172A),
              contentPadding: const EdgeInsets.all(18),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
                side: const BorderSide(color: Color(0xFF8B5CF6), width: 1.5),
              ),
              title: const Row(
                children: [
                  Icon(Icons.assignment_turned_in_rounded, color: Color(0xFFA78BFA), size: 22),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Attach Signed Leave Form',
                      style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 350,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Employee summary badge
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: const Color(0xFF131B2E),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFF1E293B)),
                        ),
                        child: Text(
                          '👤 $empId  •  📍 $site',
                          style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12, fontWeight: FontWeight.w600),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Leave Type Selector (SL, VL, EL, BL)
                      const Text(
                        'Leave Category *',
                        style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: const Color(0xFF182238),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFF334155)),
                        ),
                        child: DropdownButtonHideUnderline(
                          child: DropdownButton<String>(
                            value: selectedLeaveType,
                            dropdownColor: const Color(0xFF1E293B),
                            isExpanded: true,
                            style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w600),
                            items: const [
                              DropdownMenuItem(value: 'VL', child: Text('VL - Vacation Leave (7 Days Advance)')),
                              DropdownMenuItem(value: 'SL', child: Text('SL - Sick Leave (After Resumption)')),
                              DropdownMenuItem(value: 'EL', child: Text('EL - Emergency Leave (After Resumption)')),
                              DropdownMenuItem(value: 'BL', child: Text('BL - Bereavement Leave (After Resumption)')),
                            ],
                            onChanged: (val) {
                              if (val == null) return;
                              setDialogState(() {
                                selectedLeaveType = val;
                                dialogError = null;
                                if (selectedLeaveType == 'VL') {
                                  leaveDate = today.add(const Duration(days: 7));
                                } else {
                                  leaveDate = today.subtract(const Duration(days: 1));
                                  resumptionDate = today;
                                }
                              });
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),

                      // Policy Rule Banner
                      Container(
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1E1B4B),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFF6366F1)),
                        ),
                        child: Text(
                          _getLeavePolicyNotice(selectedLeaveType),
                          style: const TextStyle(color: Color(0xFFC7D2FE), fontSize: 11.5, height: 1.35),
                        ),
                      ),
                      const SizedBox(height: 12),

                      // Requested / Leave Date Picker
                      Text(
                        isVL ? 'Requested Leave Date (Min. 7 Days Advance) *' : 'Actual Leave Date *',
                        style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      InkWell(
                        onTap: selectLeaveDate,
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                          decoration: BoxDecoration(
                            color: const Color(0xFF182238),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: const Color(0xFF334155)),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                _formatDateOnly(leaveDate),
                                style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.bold),
                              ),
                              const Icon(Icons.calendar_today_rounded, color: Color(0xFF38BDF8), size: 18),
                            ],
                          ),
                        ),
                      ),

                      // Resumption Date Picker (For SL, EL, BL)
                      if (!isVL) ...[
                        const SizedBox(height: 12),
                        const Text(
                          'Date of Resumption to Work *',
                          style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 6),
                        InkWell(
                          onTap: selectResumptionDate,
                          borderRadius: BorderRadius.circular(10),
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                            decoration: BoxDecoration(
                              color: const Color(0xFF182238),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: const Color(0xFF334155)),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text(
                                  _formatDateOnly(resumptionDate),
                                  style: const TextStyle(color: Color(0xFF34D399), fontSize: 13.5, fontWeight: FontWeight.bold),
                                ),
                                const Icon(Icons.event_available_rounded, color: Color(0xFF34D399), size: 18),
                              ],
                            ),
                          ),
                        ),
                      ],

                      const SizedBox(height: 12),

                      // Optional Additional Note / Remarks
                      const Text(
                        'Reason / Additional Remarks (Optional)',
                        style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 6),
                      TextField(
                        controller: reasonController,
                        maxLines: 2,
                        style: const TextStyle(color: Colors.white, fontSize: 13),
                        decoration: InputDecoration(
                          hintText: 'e.g., Medical check-up, Family emergency...',
                          hintStyle: const TextStyle(color: Color(0xFF64748B), fontSize: 12),
                          filled: true,
                          fillColor: const Color(0xFF182238),
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(color: Color(0xFF334155)),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: const BorderSide(color: Color(0xFF334155)),
                          ),
                        ),
                      ),

                      const SizedBox(height: 14),

                      // Attach Signed Form Button
                      InkWell(
                        onTap: isSubmittingLeave ? null : pickSignedLeaveFile,
                        borderRadius: BorderRadius.circular(10),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                          decoration: BoxDecoration(
                            color: attachedFileName == null
                                ? const Color(0xFF182238)
                                : const Color(0xFF064E3B).withOpacity(0.5),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: attachedFileName == null ? const Color(0xFFF59E0B) : const Color(0xFF10B981),
                              width: 1.3,
                            ),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                attachedFileName == null ? Icons.attach_file_rounded : Icons.check_circle_rounded,
                                color: attachedFileName == null ? const Color(0xFFF59E0B) : const Color(0xFF34D399),
                                size: 20,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  attachedFileName == null
                                      ? 'Attach Properly Signed Leave Form (PDF/JPG/PNG) *'
                                      : '$attachedFileName (${((attachedFileSizeBytes ?? 0) / 1024).toStringAsFixed(1)} KB)',
                                  style: TextStyle(
                                    color: attachedFileName == null ? const Color(0xFFFBBF24) : const Color(0xFF34D399),
                                    fontSize: 12,
                                    fontWeight: FontWeight.bold,
                                  ),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      if (dialogError != null) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFF450A0A),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFFDC2626)),
                          ),
                          child: Text(
                            dialogError!,
                            style: const TextStyle(color: Color(0xFFF87171), fontSize: 11.5, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: isSubmittingLeave ? null : () => Navigator.of(dialogContext).pop(),
                  child: const Text('Cancel', style: TextStyle(color: Color(0xFF94A3B8))),
                ),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF7C3AED),
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: isSubmittingLeave
                      ? null
                      : () async {
                          final String? validationErr = validateRule();
                          if (validationErr != null) {
                            setDialogState(() => dialogError = validationErr);
                            return;
                          }

                          setDialogState(() {
                            isSubmittingLeave = true;
                            dialogError = null;
                          });

                          await _saveInputsToHistory(empId, phone, site);

                          try {
                            final String leaveDateStr = _formatDateOnly(leaveDate);
                            final String resumptionDateStr = isVL ? '' : _formatDateOnly(resumptionDate);
                            final String userNote = reasonController.text.trim();
                            final String autoRemark = isVL
                                ? 'On $selectedLeaveType (Signed Form Attached - Filed in Advance for $leaveDateStr)${userNote.isNotEmpty ? " | Note: $userNote" : ""}'
                                : 'On $selectedLeaveType (Signed Form Attached upon Resumption $resumptionDateStr for $leaveDateStr)${userNote.isNotEmpty ? " | Note: $userNote" : ""}';

                            final Uri uri = Uri.parse('$_backendBaseUrl/api/leaves');
                            final response = await http
                                .post(
                                  uri,
                                  headers: {'Content-Type': 'application/json'},
                                  body: jsonEncode({
                                    'employee_id': empId,
                                    'phone_number': phone,
                                    'site_name': site,
                                    'leave_type': selectedLeaveType,
                                    'leave_date': leaveDateStr,
                                    'resumption_date': resumptionDateStr,
                                    'remarks': autoRemark,
                                    'file_name': attachedFileName,
                                    'file_ext': attachedFileExt,
                                    'attachment_base64': attachedFileBase64,
                                  }),
                                )
                                .timeout(const Duration(seconds: 20));

                            Map respData = {};
                            try {
                              respData = jsonDecode(response.body) as Map;
                            } catch (_) {}

                            if (response.statusCode == 200 &&
                                (respData['success'] == true || respData['status'] == 'success')) {
                              if (dialogContext.mounted) {
                                Navigator.of(dialogContext).pop();
                              }
                              _setStatus(
                                respData['message'] ??
                                    '${_getLeaveTypeTitle(selectedLeaveType)} form ($leaveDateStr) submitted with signed attachment!',
                                isSuccess: true,
                              );
                            } else {
                              setDialogState(() {
                                isSubmittingLeave = false;
                                dialogError = (respData['error'] ??
                                        respData['message'] ??
                                        'Server rejected leave submission (${response.statusCode}).')
                                    .toString();
                              });
                            }
                          } catch (e) {
                            setDialogState(() {
                              isSubmittingLeave = false;
                              dialogError = 'Network error: Unable to upload leave form. Check your internet connection.';
                            });
                          }
                        },
                  icon: isSubmittingLeave
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                        )
                      : const Icon(Icons.cloud_upload_rounded, color: Colors.white, size: 18),
                  label: Text(
                    isSubmittingLeave ? 'Uploading...' : 'Submit Signed Leave',
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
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
