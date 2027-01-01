import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'notification_service.dart';

const String kFirebaseUrl =
    'https://realtime-b0825-default-rtdb.asia-southeast1.firebasedatabase.app';

// ===== UUID: phải khớp với code ESP32 =====
final Guid kHrService = Guid('180D'); // Heart Rate chuẩn
final Guid kHrMeasurement = Guid('2A37');
final Guid kHealthService = Guid('7a1c0001-5d3e-4b7a-9c1e-2f6b8a4d9e10');
final Guid kHealthData = Guid('7a1c0002-5d3e-4b7a-9c1e-2f6b8a4d9e10');
final Guid kHealthConfig = Guid('7a1c0003-5d3e-4b7a-9c1e-2f6b8a4d9e10');
final Guid kHealthSync = Guid('7a1c0004-5d3e-4b7a-9c1e-2f6b8a4d9e10');

// Bù nhiệt độ (°C) cộng vào số đọc của MLX90614 trước khi hiển thị và đánh giá.
// Cảm biến hồng ngoại đo nhiệt độ BỀ MẶT DA nên thường thấp hơn nhiệt độ cơ thể.
// Hãy so với nhiệt kế thật rồi chỉnh số này (ví dụ 1.5 hoặc 2.0).
const double kTempOffset = 0.0;

// Chỉ cảnh báo sau khi đặt tay ổn định đủ số giây này
// (vài nhịp đầu của MAX30102 chưa chính xác)
const int kWarmupSeconds = 10;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await NotificationService.initialize();
  runApp(const HealthApp());
}

// ===================== MODEL =====================
enum ActivityType {
  idle(0, 'Dung yen', 'Đứng yên', Icons.accessibility_new, Colors.blueGrey),
  walk(1, 'Di bo', 'Đi bộ', Icons.directions_walk, Colors.green),
  jog(2, 'Chay bo', 'Chạy bộ', Icons.directions_run, Colors.blue),
  sprint(3, 'Chay nhanh', 'Chạy nhanh', Icons.bolt, Colors.deepOrange),
  fall(4, 'Te nga!', 'Té ngã!', Icons.warning_amber_rounded, Colors.red);

  const ActivityType(this.code, this.raw, this.label, this.icon, this.color);

  final int code;
  final String raw;
  final String label;
  final IconData icon;
  final Color color;

  static ActivityType fromCode(int code) => switch (code) {
        1 => ActivityType.walk,
        2 => ActivityType.jog,
        3 => ActivityType.sprint,
        4 => ActivityType.fall,
        _ => ActivityType.idle,
      };

  static ActivityType fromRaw(dynamic value, {bool fallFlag = false}) {
    if (fallFlag) return ActivityType.fall;
    if (value is num) return fromCode(value.toInt());
    if (value is String) {
      switch (value.trim().toLowerCase()) {
        case 'di bo':
        case 'đi bộ':
          return ActivityType.walk;
        case 'chay bo':
        case 'chạy bộ':
          return ActivityType.jog;
        case 'chay nhanh':
        case 'chạy nhanh':
          return ActivityType.sprint;
        case 'te nga!':
        case 'te nga':
        case 'té ngã!':
        case 'té ngã':
          return ActivityType.fall;
        default:
          return ActivityType.idle;
      }
    }
    return ActivityType.idle;
  }
}

class HealthData {
  int bpm = 0;
  int spo2 = 0;
  double? tempC;
  int steps = 0;
  int activity = 0; // 0 đứng yên, 1 đi bộ, 2 chạy bộ, 3 chạy nhanh, 4 té ngã
  bool fingerOn = false;
  bool maxOk = false;
  bool mpuOk = false;
  bool mlxOk = false;
  bool sos = false;
  bool fall = false;
  DateTime? updatedAt;
  DateTime? fingerSince;

  ActivityType get activityType =>
      fall ? ActivityType.fall : ActivityType.fromCode(activity);

  String get activityText => activityType.label;

  bool get isFall => activityType == ActivityType.fall;

  bool get warmedUp =>
      fingerOn &&
      fingerSince != null &&
      DateTime.now().difference(fingerSince!).inSeconds >= kWarmupSeconds;

  double? get tempAdjusted => tempC == null ? null : tempC! + kTempOffset;

  void reset() {
    bpm = 0;
    spo2 = 0;
    tempC = null;
    steps = 0;
    activity = 0;
    fingerOn = false;
    maxOk = mpuOk = mlxOk = false;
    sos = false;
    fall = false;
    updatedAt = null;
    fingerSince = null;
  }

  Map<String, dynamic> toJson(String profileId) => {
        'bpm': bpm,
        'spo2': spo2,
        'tempC': tempC,
        'steps': steps,
        'activity': activityType.code,
        'activityText': activityType.raw,
        'fingerOn': fingerOn,
        'warmedUp': warmedUp,
        'profileId': profileId,
        'sos': sos,
        'fall': isFall,
        'updatedAt': (updatedAt ?? DateTime.now()).millisecondsSinceEpoch,
      };

  static HealthData fromJson(Map<String, dynamic> m) {
    final fallFlag = m['fall'] == true;
    final act = ActivityType.fromRaw(
      m['activityText'] ?? m['activity'],
      fallFlag: fallFlag,
    );
    final d = HealthData()
      ..bpm = (m['bpm'] as num?)?.toInt() ?? 0
      ..spo2 = (m['spo2'] as num?)?.toInt() ?? 0
      ..tempC = (m['tempC'] as num?)?.toDouble()
      ..steps = (m['steps'] as num?)?.toInt() ?? 0
      ..activity = act.code
      ..fingerOn = m['fingerOn'] == true
      ..sos = m['sos'] == true
      ..fall = act == ActivityType.fall;
    if (d.fingerOn && m['warmedUp'] == true) {
      d.fingerSince =
          DateTime.now().subtract(const Duration(seconds: kWarmupSeconds + 1));
    }
    final ts = (m['updatedAt'] as num?)?.toInt();
    if (ts != null) d.updatedAt = DateTime.fromMillisecondsSinceEpoch(ts);
    return d;
  }
}

// ===================== ĐỐI TƯỢNG SỬ DỤNG & NGƯỠNG =====================
enum Severity { normal, caution, danger }

/// Bộ ngưỡng cho từng đối tượng. Các số này chỉ mang tính THAM KHẢO.
/// - Ngưỡng "Warn": vượt ra ngoài khoảng bình thường -> Chú ý (viền cam)
/// - Ngưỡng "Alert": vượt ngưỡng cảnh báo -> Cảnh báo (viền đỏ)
class ProfileConfig {
  const ProfileConfig({
    required this.id,
    required this.name,
    required this.description,
    required this.icon,
    required this.hrLowWarn,
    required this.hrHighWarn,
    required this.hrLowAlert,
    required this.hrHighAlert,
    required this.spo2Warn,
    required this.spo2Alert,
    required this.tempLowAlert,
    required this.tempLowWarn,
    required this.tempHighWarn,
    required this.tempHighAlert,
  });

  final String id; // dùng để lưu vào shared_preferences
  final String name;
  final String description;
  final IconData icon;

  // Nhịp tim (bpm): bình thường trong [hrLowWarn, hrHighWarn]
  final int hrLowWarn;
  final int hrHighWarn;
  final int hrLowAlert; // thấp hơn mức này -> cảnh báo
  final int hrHighAlert; // cao hơn mức này -> cảnh báo

  // SpO2 (%): thấp hơn spo2Warn -> chú ý, thấp hơn spo2Alert -> cảnh báo
  final int spo2Warn;
  final int spo2Alert;

  // Nhiệt độ (°C): đánh giá cả ngưỡng thấp và ngưỡng cao (khớp ESP32)
  final double tempLowAlert;
  final double tempLowWarn;
  final double tempHighWarn;
  final double tempHighAlert;

  Severity hrSeverity(int bpm) {
    if (bpm < hrLowAlert || bpm > hrHighAlert) return Severity.danger;
    if (bpm < hrLowWarn || bpm > hrHighWarn) return Severity.caution;
    return Severity.normal;
  }

  Severity spo2Severity(int v) {
    if (v < spo2Alert) return Severity.danger;
    if (v < spo2Warn) return Severity.caution;
    return Severity.normal;
  }

  Severity tempSeverity(double t) {
    if (t <= tempLowAlert || t >= tempHighAlert) return Severity.danger;
    if (t <= tempLowWarn || t >= tempHighWarn) return Severity.caution;
    return Severity.normal;
  }

  String get summary =>
      'Nhịp tim $hrLowWarn–$hrHighWarn bpm · SpO2 ≥$spo2Warn% · '
      'Nhiệt độ ${tempLowWarn.toStringAsFixed(1)}–${tempHighWarn.toStringAsFixed(1)}°C';

  String get detail =>
      'Nhịp tim bình thường $hrLowWarn–$hrHighWarn bpm, cảnh báo khi <$hrLowAlert hoặc >$hrHighAlert\n'
      'SpO2 bình thường ≥$spo2Warn%, cảnh báo khi <$spo2Alert%\n'
      'Nhiệt độ chú ý ≤${tempLowWarn.toStringAsFixed(1)}°C hoặc ≥${tempHighWarn.toStringAsFixed(1)}°C, '
      'cảnh báo ≤${tempLowAlert.toStringAsFixed(1)}°C hoặc ≥${tempHighAlert.toStringAsFixed(1)}°C';
}

const List<ProfileConfig> kProfiles = [
  ProfileConfig(
    id: 'adult',
    name: 'Người trưởng thành',
    description: 'Người khỏe mạnh bình thường',
    icon: Icons.person,
    hrLowWarn: 60,
    hrHighWarn: 100,
    hrLowAlert: 50,
    hrHighAlert: 120,
    spo2Warn: 95,
    spo2Alert: 92,
    tempLowAlert: 35.0,
    tempLowWarn: 36.0,
    tempHighWarn: 37.5,
    tempHighAlert: 38.0,
  ),
  ProfileConfig(
    id: 'athlete',
    name: 'Vận động viên',
    description: 'Nhịp tim nghỉ thấp, chịu được cường độ tập luyện cao',
    icon: Icons.directions_run,
    hrLowWarn: 40,
    hrHighWarn: 160,
    hrLowAlert: 35,
    hrHighAlert: 185,
    spo2Warn: 94,
    spo2Alert: 90,
    tempLowAlert: 35.0,
    tempLowWarn: 35.8,
    tempHighWarn: 38.0,
    tempHighAlert: 39.5,
  ),
  ProfileConfig(
    id: 'elder',
    name: 'Người lớn tuổi',
    description: 'Từ 60 tuổi trở lên, ngưỡng cảnh báo chặt hơn',
    icon: Icons.elderly,
    hrLowWarn: 55,
    hrHighWarn: 100,
    hrLowAlert: 50,
    hrHighAlert: 110,
    spo2Warn: 95,
    spo2Alert: 93,
    tempLowAlert: 35.2,
    tempLowWarn: 36.0,
    tempHighWarn: 37.2,
    tempHighAlert: 37.8,
  ),
];

// ===================== BLE CONTROLLER =====================
class BleController extends ChangeNotifier {
  final HealthData data = HealthData();
  final List<ScanResult> results = [];

  bool scanning = false;
  bool connecting = false;
  bool connected = false;
  String status = 'Chưa kết nối';
  BluetoothDevice? device;
  BluetoothCharacteristic? _configChar;

  StreamSubscription<List<ScanResult>>? _scanSub;
  StreamSubscription<bool>? _isScanningSub;
  StreamSubscription<BluetoothConnectionState>? _connSub;
  StreamSubscription<List<int>>? _hrSub;
  StreamSubscription<List<int>>? _healthSub;
  StreamSubscription<List<int>>? _configSub;
  StreamSubscription<List<int>>? _syncSub;
  void Function(HealthData)? onOfflineRecord;
  void Function(String profileId)? onProfileChanged;
  String? lastDeviceProfileId;

  BleController() {
    _isScanningSub = FlutterBluePlus.isScanning.listen((v) {
      scanning = v;
      notifyListeners();
    });
    _scanSub = FlutterBluePlus.scanResults.listen((list) {
      results
        ..clear()
        ..addAll(list);
      notifyListeners();
    });
  }

  // ---------- Quét ----------
  Future<void> startScan() async {
    results.clear();
    status = 'Đang quét...';
    notifyListeners();
    try {
      // Android: yêu cầu bật Bluetooth nếu đang tắt.
      // (Trên web không await gì trước startScan để giữ thao tác bấm nút của người dùng)
      if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
        if (FlutterBluePlus.adapterStateNow != BluetoothAdapterState.on) {
          await FlutterBluePlus.turnOn();
        }
      }
      await FlutterBluePlus.startScan(
        withServices: [kHrService],
        // Chrome chỉ cho truy cập service đã khai báo trước
        webOptionalServices: [kHealthService],
        timeout: const Duration(seconds: 10),
      );
    } catch (e) {
      status = 'Lỗi quét: $e';
      notifyListeners();
    }
  }

  // ---------- Kết nối ----------
  Future<void> connect(BluetoothDevice d) async {
    if (connecting || connected) return;
    connecting = true;
    status = 'Đang kết nối...';
    notifyListeners();

    try {
      await FlutterBluePlus.stopScan();
      device = d;

      await _connSub?.cancel();
      _connSub = d.connectionState.listen((s) {
        // Stream phát trạng thái hiện tại ngay khi listen, nên chỉ xử lý
        // "mất kết nối" khi trước đó đã kết nối thành công.
        if (s == BluetoothConnectionState.disconnected && connected) {
          _cancelDataSubs();
          connected = false;
          connecting = false;
          device = null;
          data.reset();
          status = 'Mất kết nối. Hãy quét lại.';
          notifyListeners();
        }
      });

      await d.connect(timeout: const Duration(seconds: 15));

      final services = await d.discoverServices();
      var gotHr = false;
      var gotHealth = false;

      for (final s in services) {
        for (final c in s.characteristics) {
          if (s.uuid == kHrService && c.uuid == kHrMeasurement) {
            _hrSub = c.onValueReceived.listen(_onHr);
            await c.setNotifyValue(true);
            gotHr = true;
          } else if (s.uuid == kHealthService && c.uuid == kHealthData) {
            _healthSub = c.onValueReceived.listen(_onHealth);
            await c.setNotifyValue(true);
            gotHealth = true;
          } else if (s.uuid == kHealthService && c.uuid == kHealthConfig) {
            _configChar = c;
            _configSub = c.onValueReceived.listen(_onConfig);
            try {
              await c.setNotifyValue(true);
            } catch (_) {}
            try {
              final initVal = await c.read();
              if (initVal.isNotEmpty) _onConfig(initVal);
            } catch (_) {}
          } else if (s.uuid == kHealthService && c.uuid == kHealthSync) {
            _syncSub = c.onValueReceived.listen(_onSync);
            await c.setNotifyValue(true);
            await c.write([0x01], withoutResponse: false);
          }
        }
      }

      connected = true;
      connecting = false;
      if (gotHr && gotHealth) {
        status = 'Đã kết nối: ${_nameOf(d)}';
      } else if (gotHr) {
        status = 'Đã kết nối (chỉ nhận được nhịp tim, thiếu dữ liệu riêng)';
      } else {
        status = 'Đã kết nối nhưng không thấy service nhịp tim';
      }
    } catch (e) {
      connecting = false;
      connected = false;
      status = 'Lỗi kết nối: $e';
      try {
        await d.disconnect();
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> sendProfile(String profileId) async {
    if (!connected || _configChar == null) return;
    final idx = kProfiles.indexWhere((p) => p.id == profileId);
    try {
      await _configChar!.write([idx < 0 ? 0 : idx], withoutResponse: false);
    } catch (_) {}
  }

  Future<void> resetSteps() async {
    if (!connected || _configChar == null) return;
    try {
      await _configChar!.write([0x10], withoutResponse: false);
    } catch (_) {}
  }

  Future<bool> sendSosInfo(String payload) async {
    if (!connected || _configChar == null) return false;
    final bytes = utf8.encode(payload);
    final capped = bytes.length > 230 ? bytes.sublist(0, 230) : bytes;
    const chunkMax = 18;
    try {
      if (capped.isEmpty) {
        await _configChar!.write([0x20], withoutResponse: false);
        await _configChar!.write([0x22], withoutResponse: false);
        return true;
      }
      for (var off = 0; off < capped.length; off += chunkMax) {
        final end =
            (off + chunkMax < capped.length) ? off + chunkMax : capped.length;
        final cmd = (off == 0) ? 0x20 : 0x21;
        await _configChar!.write(
          [cmd, ...capped.sublist(off, end)],
          withoutResponse: false,
        );
      }
      await _configChar!.write([0x22], withoutResponse: false);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> disconnect() async {
    final d = device;
    if (d == null) return;
    try {
      await d.disconnect();
    } catch (_) {}
  }

  // ---------- Giải mã dữ liệu ----------
  // Heart Rate Measurement chuẩn: byte 0 = flags, bit0 = 0 -> BPM uint8, = 1 -> uint16
  void _onHr(List<int> v) {
    if (v.length < 2) return;
    final is16 = (v[0] & 0x01) != 0;
    data.bpm = (is16 && v.length >= 3) ? (v[1] | (v[2] << 8)) : v[1];
    data.updatedAt = DateTime.now();
    notifyListeners();
  }

  // Gói riêng 9 byte (little-endian), khớp hàm sendBLE() bên ESP32
  void _onHealth(List<int> v) {
    if (v.length < 9) return;
    final d = ByteData.sublistView(Uint8List.fromList(v));

    data.spo2 = d.getUint8(0);
    final t10 = d.getInt16(1, Endian.little);
    data.tempC = (t10 == 0x7FFF) ? null : t10 / 10.0;
    data.steps = d.getUint32(3, Endian.little);
    data.activity = d.getUint8(7);
    data.fall = data.activity == ActivityType.fall.code;

    final flags = d.getUint8(8);
    final fingerNow = (flags & 0x01) != 0;
    if (fingerNow && !data.fingerOn) data.fingerSince = DateTime.now();
    if (!fingerNow) data.fingerSince = null;
    data.fingerOn = fingerNow;
    data.maxOk = (flags & 0x02) != 0;
    data.mpuOk = (flags & 0x04) != 0;
    data.mlxOk = (flags & 0x08) != 0;
    data.sos = (flags & 0x10) != 0;

    data.updatedAt = DateTime.now();
    notifyListeners();
  }

  // Gói 14 byte (little-endian) xả từ bộ đệm offline trên ESP32
  void _onSync(List<int> v) {
    if (v.length < 14) return;
    final b = ByteData.sublistView(Uint8List.fromList(v));
    final t10 = b.getInt16(2, Endian.little);
    final ageSec = b.getUint32(10, Endian.little);
    final ts = DateTime.now().subtract(Duration(seconds: ageSec));

    final r = HealthData()
      ..bpm = b.getUint8(0)
      ..spo2 = b.getUint8(1)
      ..tempC = (t10 == 0x7FFF) ? null : t10 / 10.0
      ..steps = b.getUint32(4, Endian.little)
      ..activity = b.getUint8(8)
      ..fall = b.getUint8(8) == ActivityType.fall.code
      ..fingerOn = (b.getUint8(9) & 0x01) != 0
      ..sos = (b.getUint8(9) & 0x10) != 0
      ..updatedAt = ts;
    if (r.fingerOn) {
      r.fingerSince = ts.subtract(const Duration(seconds: kWarmupSeconds + 1));
    }
    onOfflineRecord?.call(r);
  }

  void _onConfig(List<int> v) {
    if (v.isEmpty) return;
    final idx = v[0];
    if (idx < 0 || idx >= kProfiles.length) return;
    lastDeviceProfileId = kProfiles[idx].id;
    onProfileChanged?.call(kProfiles[idx].id);
  }

  void _cancelDataSubs() {
    _hrSub?.cancel();
    _healthSub?.cancel();
    _configSub?.cancel();
    _syncSub?.cancel();
    _hrSub = null;
    _healthSub = null;
    _configSub = null;
    _syncSub = null;
    _configChar = null;
  }

  static String _nameOf(BluetoothDevice d) =>
      d.platformName.isNotEmpty ? d.platformName : d.remoteId.str;

  String get connectedDeviceName =>
      device == null ? '' : _nameOf(device!);

  @override
  void dispose() {
    _cancelDataSubs();
    _scanSub?.cancel();
    _isScanningSub?.cancel();
    _connSub?.cancel();
    super.dispose();
  }
}

class FollowerInfo {
  const FollowerInfo({
    required this.id,
    required this.name,
    required this.phone,
    required this.status,
    required this.requestedAt,
  });

  final String id;
  final String name;
  final String phone;
  final String status; // pending, approved, rejected
  final int requestedAt;

  static FollowerInfo? fromJson(String id, dynamic raw) {
    if (raw is! Map) return null;
    final name = (raw['name'] as String?)?.trim() ?? '';
    final phone = (raw['phone'] as String?)?.trim() ?? '';
    final status = (raw['status'] as String?) ?? 'pending';
    final requestedAt = (raw['requestedAt'] as num?)?.toInt() ?? 0;
    if (name.isEmpty && phone.isEmpty) return null;
    return FollowerInfo(
      id: id,
      name: name.isEmpty ? 'Khách' : name,
      phone: phone,
      status: status,
      requestedAt: requestedAt,
    );
  }
}

String _sanitizeRoomCode(String input) =>
    input.trim().replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');

// Bỏ dấu tiếng Việt để hiển thị sắc nét trên font ASCII của màn hình đồng hồ LVGL
String _toAsciiVi(String input) {
  const map = {
    'à': 'a', 'á': 'a', 'ạ': 'a', 'ả': 'a', 'ã': 'a',
    'â': 'a', 'ầ': 'a', 'ấ': 'a', 'ậ': 'a', 'ẩ': 'a', 'ẫ': 'a',
    'ă': 'a', 'ằ': 'a', 'ắ': 'a', 'ặ': 'a', 'ẳ': 'a', 'ẵ': 'a',
    'è': 'e', 'é': 'e', 'ẹ': 'e', 'ẻ': 'e', 'ẽ': 'e',
    'ê': 'e', 'ề': 'e', 'ế': 'e', 'ệ': 'e', 'ể': 'e', 'ễ': 'e',
    'ì': 'i', 'í': 'i', 'ị': 'i', 'ỉ': 'i', 'ĩ': 'i',
    'ò': 'o', 'ó': 'o', 'ọ': 'o', 'ỏ': 'o', 'õ': 'o',
    'ô': 'o', 'ồ': 'o', 'ố': 'o', 'ộ': 'o', 'ổ': 'o', 'ỗ': 'o',
    'ơ': 'o', 'ờ': 'o', 'ớ': 'o', 'ợ': 'o', 'ở': 'o', 'ỡ': 'o',
    'ù': 'u', 'ú': 'u', 'ụ': 'u', 'ủ': 'u', 'ũ': 'u',
    'ư': 'u', 'ừ': 'u', 'ứ': 'u', 'ự': 'u', 'ử': 'u', 'ữ': 'u',
    'ỳ': 'y', 'ý': 'y', 'ỵ': 'y', 'ỷ': 'y', 'ỹ': 'y',
    'đ': 'd',
    'À': 'A', 'Á': 'A', 'Ạ': 'A', 'Ả': 'A', 'Ã': 'A',
    'Â': 'A', 'Ầ': 'A', 'Ấ': 'A', 'Ậ': 'A', 'Ẩ': 'A', 'Ẫ': 'A',
    'Ă': 'A', 'Ằ': 'A', 'Ắ': 'A', 'Ặ': 'A', 'Ẳ': 'A', 'Ẵ': 'A',
    'È': 'E', 'É': 'E', 'Ẹ': 'E', 'Ẻ': 'E', 'Ẽ': 'E',
    'Ê': 'E', 'Ề': 'E', 'Ế': 'E', 'Ệ': 'E', 'Ể': 'E', 'Ễ': 'E',
    'Ì': 'I', 'Í': 'I', 'Ị': 'I', 'Ỉ': 'I', 'Ĩ': 'I',
    'Ò': 'O', 'Ó': 'O', 'Ọ': 'O', 'Ỏ': 'O', 'Õ': 'O',
    'Ô': 'O', 'Ồ': 'O', 'Ố': 'O', 'Ộ': 'O', 'Ổ': 'O', 'Ỗ': 'O',
    'Ơ': 'O', 'Ờ': 'O', 'Ớ': 'O', 'Ợ': 'O', 'Ở': 'O', 'Ỡ': 'O',
    'Ù': 'U', 'Ú': 'U', 'Ụ': 'U', 'Ủ': 'U', 'Ũ': 'U',
    'Ư': 'U', 'Ừ': 'U', 'Ứ': 'U', 'Ự': 'U', 'Ử': 'U', 'Ữ': 'U',
    'Ỳ': 'Y', 'Ý': 'Y', 'Ỵ': 'Y', 'Ỷ': 'Y', 'Ỹ': 'Y',
    'Đ': 'D',
  };
  final sb = StringBuffer();
  for (var i = 0; i < input.length; i++) {
    final ch = input[i];
    final rep = map[ch] ?? ch;
    final code = rep.codeUnitAt(0);
    if (code >= 32 && code <= 126 && rep != '|' && rep != '"') sb.write(rep);
  }
  return sb.toString().trim();
}

// ===================== UI =====================
class HealthApp extends StatefulWidget {
  const HealthApp({super.key});

  @override
  State<HealthApp> createState() => _HealthAppState();
}

class _HealthAppState extends State<HealthApp> {
  final BleController _ble = BleController();

  @override
  void dispose() {
    _ble.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Theo dõi sức khỏe',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.green, useMaterial3: true),
      home: _SessionGate(ctrl: _ble),
    );
  }
}

class _SessionGate extends StatefulWidget {
  const _SessionGate({required this.ctrl});

  final BleController ctrl;

  @override
  State<_SessionGate> createState() => _SessionGateState();
}

class _SessionGateState extends State<_SessionGate> {
  Widget? _target;

  @override
  void initState() {
    super.initState();
    _restoreSession();
  }

  Future<void> _restoreSession() async {
    final p = await SharedPreferences.getInstance();
    final active = p.getBool('session_active') ?? false;
    final role = p.getString('session_role') ?? '';
    final name = (p.getString('session_name') ?? '').trim();
    final room = _sanitizeRoomCode(p.getString('session_room') ?? '');
    final guestId = p.getString('guest_id');

    Widget next;
    if (active && (role == 'user' || role == 'guest') && name.isNotEmpty && room.isNotEmpty) {
      next = HomePage(
        ctrl: widget.ctrl,
        isViewer: role == 'guest',
        displayName: name,
        roomCode: room,
        guestId: role == 'guest' ? guestId : null,
      );
    } else {
      next = RoleSelectPage(ctrl: widget.ctrl);
    }
    if (mounted) setState(() => _target = next);
  }

  @override
  Widget build(BuildContext context) {
    return _target ??
        const Scaffold(
          body: Center(child: CircularProgressIndicator()),
        );
  }
}

// ===================== MÀN HÌNH CHỌN VAI TRÒ =====================
class RoleSelectPage extends StatelessWidget {
  const RoleSelectPage({super.key, required this.ctrl});

  final BleController ctrl;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Theo dõi sức khỏe')),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _RoleBoxButton(
                label: 'Người dùng',
                icon: Icons.watch,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => UserSetupPage(ctrl: ctrl)),
                ),
              ),
              const SizedBox(height: 18),
              _RoleBoxButton(
                label: 'Khách',
                icon: Icons.family_restroom,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => GuestSetupPage(ctrl: ctrl)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RoleBoxButton extends StatelessWidget {
  const _RoleBoxButton({
    required this.label,
    required this.icon,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton.icon(
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.symmetric(vertical: 22),
        side: BorderSide(color: Colors.green.shade700, width: 1.6),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        foregroundColor: Colors.black87,
      ),
      onPressed: onTap,
      icon: Icon(icon, color: Colors.green.shade700),
      label: Text(
        label,
        style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w500),
      ),
    );
  }
}

// ===================== GIAO DIỆN 1: THIẾT LẬP NGƯỜI DÙNG =====================
class UserSetupPage extends StatefulWidget {
  const UserSetupPage({super.key, required this.ctrl});

  final BleController ctrl;

  @override
  State<UserSetupPage> createState() => _UserSetupPageState();
}

class _UserSetupPageState extends State<UserSetupPage> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _codeCtrl = TextEditingController();
  String _error = '';

  @override
  void initState() {
    super.initState();
    _loadSaved();
  }

  Future<void> _loadSaved() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    _nameCtrl.text = p.getString('user_name') ?? '';
    _codeCtrl.text = p.getString('room_code') ?? 'gia-dinh-1';
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _codeCtrl.dispose();
    super.dispose();
  }

  Future<void> _openBlePicker() async {
    widget.ctrl.startScan();
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListenableBuilder(
          listenable: widget.ctrl,
          builder: (_, _) {
            final c = widget.ctrl;
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Chọn thiết bị BLE',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: (c.scanning || c.connecting)
                            ? null
                            : c.startScan,
                        icon: const Icon(Icons.refresh, size: 18),
                        label: Text(c.scanning ? 'Đang quét...' : 'Quét lại'),
                      ),
                    ],
                  ),
                  if (c.connecting)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          SizedBox(width: 10),
                          Text('Đang kết nối thiết bị...'),
                        ],
                      ),
                    ),
                  if (c.results.isEmpty && !c.scanning)
                    const Padding(
                      padding: EdgeInsets.all(20),
                      child: Text(
                        'Chưa tìm thấy thiết bị BLE nào. Hãy kiểm tra đồng hồ đã bật nguồn và Bluetooth đã bật.',
                        textAlign: TextAlign.center,
                      ),
                    )
                  else
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 320),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: c.results.length,
                        itemBuilder: (_, i) {
                          final r = c.results[i];
                          final name = r.device.platformName.isNotEmpty
                              ? r.device.platformName
                              : (r.advertisementData.advName.isNotEmpty
                                  ? r.advertisementData.advName
                                  : 'Thiết bị không tên');
                          return Card(
                            child: ListTile(
                              leading: const Icon(Icons.bluetooth),
                              title: Text(name),
                              subtitle: Text(r.device.remoteId.str),
                              trailing: Text('${r.rssi} dBm'),
                              onTap: c.connecting
                                  ? null
                                  : () async {
                                      if (c.connected) await c.disconnect();
                                      await c.connect(r.device);
                                      if (c.connected && ctx.mounted) {
                                        Navigator.pop(ctx);
                                      }
                                    },
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }

  Future<void> _submit() async {
    final name = _nameCtrl.text.trim();
    final code = _sanitizeRoomCode(_codeCtrl.text);
    if (name.isEmpty) {
      setState(() => _error = 'Vui lòng nhập họ và tên.');
      return;
    }
    if (code.isEmpty) {
      setState(() => _error = 'Vui lòng nhập mã chia sẻ hợp lệ (chữ, số, -, _).');
      return;
    }
    setState(() => _error = '');

    final p = await SharedPreferences.getInstance();
    await p.setString('user_name', name);
    await p.setString('room_code', code);
    await p.setBool('session_active', true);
    await p.setString('session_role', 'user');
    await p.setString('session_name', name);
    await p.setString('session_room', code);

    // Lưu tên chủ phòng lên Firebase để khách biết đang theo dõi ai
    try {
      await http
          .put(
            Uri.parse(
              '$kFirebaseUrl/rooms/${Uri.encodeComponent(code)}/ownerName.json',
            ),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(name),
          )
          .timeout(const Duration(seconds: 4));
    } catch (_) {}

    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(
        builder: (_) => HomePage(
          ctrl: widget.ctrl,
          isViewer: false,
          displayName: name,
          roomCode: code,
        ),
      ),
      (_) => false,
    );
  }

  @override
  Widget build(BuildContext context) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide(color: Colors.green.shade700, width: 1.5),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Theo dõi sức khỏe')),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: widget.ctrl,
          builder: (_, _) {
            final c = widget.ctrl;
            return ListView(
              padding: const EdgeInsets.fromLTRB(28, 24, 28, 24),
              children: [
                TextField(
                  controller: _nameCtrl,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: 'Họ và tên',
                    border: border,
                    enabledBorder: border,
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _codeCtrl,
                  textInputAction: TextInputAction.done,
                  decoration: InputDecoration(
                    labelText: 'Mã chia sẻ',
                    hintText: 'vd: gia-dinh-1',
                    border: border,
                    enabledBorder: border,
                  ),
                ),
                const SizedBox(height: 16),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: _openBlePicker,
                  child: InputDecorator(
                    decoration: InputDecoration(
                      labelText: 'Thiết bị kết nối',
                      border: border,
                      enabledBorder: border,
                      suffixIcon: Icon(
                        c.connected
                            ? Icons.bluetooth_connected
                            : Icons.bluetooth_searching,
                        color: c.connected
                            ? Colors.green.shade700
                            : Colors.grey.shade700,
                      ),
                    ),
                    child: Text(
                      c.connected
                          ? 'Đã kết nối: ${c.connectedDeviceName}'
                          : (c.connecting
                              ? 'Đang kết nối...'
                              : 'Nhấn để chọn thiết bị BLE'),
                      style: TextStyle(
                        color: c.connected
                            ? Colors.green.shade800
                            : Colors.black54,
                        fontWeight:
                            c.connected ? FontWeight.w600 : FontWeight.normal,
                      ),
                    ),
                  ),
                ),
                if (_error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      _error,
                      style: const TextStyle(color: Colors.red),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(28, 8, 28, 20),
          child: Center(
            heightFactor: 1,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(180, 46),
                side: BorderSide(color: Colors.green.shade700, width: 1.6),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                foregroundColor: Colors.black87,
              ),
              onPressed: _submit,
              child: const Text(
                'Khởi tạo',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ===================== GIAO DIỆN 2: THIẾT LẬP KHÁCH =====================
class GuestSetupPage extends StatefulWidget {
  const GuestSetupPage({super.key, required this.ctrl});

  final BleController ctrl;

  @override
  State<GuestSetupPage> createState() => _GuestSetupPageState();
}

class _GuestSetupPageState extends State<GuestSetupPage> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _codeCtrl = TextEditingController();
  final TextEditingController _phoneCtrl = TextEditingController();

  bool _submitting = false;
  bool _waitingApproval = false;
  String _error = '';
  String _guestId = '';
  String _activeRoom = '';
  Timer? _approvalTimer;

  @override
  void initState() {
    super.initState();
    _loadSaved();
  }

  Future<void> _loadSaved() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    _nameCtrl.text = p.getString('guest_name') ?? '';
    _codeCtrl.text = p.getString('guest_room_code') ??
        p.getString('room_code') ??
        'gia-dinh-1';
    _phoneCtrl.text = p.getString('guest_phone') ?? '';
    var gid = p.getString('guest_id') ?? '';
    if (gid.isEmpty) {
      gid = 'g_${DateTime.now().millisecondsSinceEpoch}';
      await p.setString('guest_id', gid);
    }
    _guestId = gid;
  }

  @override
  void dispose() {
    _approvalTimer?.cancel();
    _nameCtrl.dispose();
    _codeCtrl.dispose();
    _phoneCtrl.dispose();
    super.dispose();
  }

  Future<void> _enterViewer(String name, String roomCode) async {
    _approvalTimer?.cancel();
    final p = await SharedPreferences.getInstance();
    await p.setBool('session_active', true);
    await p.setString('session_role', 'guest');
    await p.setString('session_name', name);
    await p.setString('session_room', roomCode);
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(
        builder: (_) => HomePage(
          ctrl: widget.ctrl,
          isViewer: true,
          displayName: name,
          roomCode: roomCode,
          guestId: _guestId,
        ),
      ),
      (_) => false,
    );
  }

  Future<void> _submit() async {
    final name = _nameCtrl.text.trim();
    final code = _sanitizeRoomCode(_codeCtrl.text);
    final phone = _phoneCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Vui lòng nhập họ và tên.');
      return;
    }
    if (code.isEmpty) {
      setState(() => _error = 'Vui lòng nhập mã chia sẻ hợp lệ.');
      return;
    }
    if (phone.isEmpty) {
      setState(() => _error = 'Vui lòng nhập số điện thoại.');
      return;
    }

    setState(() {
      _error = '';
      _submitting = true;
    });

    final p = await SharedPreferences.getInstance();
    if (_guestId.isEmpty) {
      _guestId = 'g_${DateTime.now().millisecondsSinceEpoch}';
      await p.setString('guest_id', _guestId);
    }
    await p.setString('guest_name', name);
    await p.setString('guest_room_code', code);
    await p.setString('guest_phone', phone);

    final followerUrl = Uri.parse(
      '$kFirebaseUrl/followers/${Uri.encodeComponent(code)}/${Uri.encodeComponent(_guestId)}.json',
    );

    try {
      // Nếu đã từng được phê duyệt cho mã này thì vào luôn, chỉ cập nhật tên/SĐT
      var alreadyApproved = false;
      final existingRes =
          await http.get(followerUrl).timeout(const Duration(seconds: 5));
      if (existingRes.statusCode < 400) {
        final decoded = jsonDecode(existingRes.body);
        if (decoded is Map && decoded['status'] == 'approved') {
          alreadyApproved = true;
        }
      }

      final payload = {
        'id': _guestId,
        'name': name,
        'phone': phone,
        'status': alreadyApproved ? 'approved' : 'pending',
        'requestedAt': DateTime.now().millisecondsSinceEpoch,
      };
      final putRes = await http
          .put(
            followerUrl,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 5));

      if (putRes.statusCode >= 400) {
        if (mounted) {
          setState(() {
            _submitting = false;
            _error = 'Lỗi gửi yêu cầu (${putRes.statusCode}).';
          });
        }
        return;
      }

      if (alreadyApproved) {
        _enterViewer(name, code);
        return;
      }

      if (!mounted) return;
      setState(() {
        _submitting = false;
        _waitingApproval = true;
        _activeRoom = code;
      });
      _startApprovalPolling(name, code);
    } catch (_) {
      if (mounted) {
        setState(() {
          _submitting = false;
          _error = 'Không kết nối được Firebase. Kiểm tra lại mạng.';
        });
      }
    }
  }

  void _startApprovalPolling(String name, String code) {
    _approvalTimer?.cancel();
    _approvalTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      try {
        final url = Uri.parse(
          '$kFirebaseUrl/followers/${Uri.encodeComponent(code)}/${Uri.encodeComponent(_guestId)}.json',
        );
        final res = await http.get(url).timeout(const Duration(seconds: 5));
        if (!mounted || !_waitingApproval || res.statusCode >= 400) return;
        final decoded = jsonDecode(res.body);
        if (decoded is! Map) {
          _approvalTimer?.cancel();
          setState(() {
            _waitingApproval = false;
            _error = 'Yêu cầu đã bị hủy hoặc không tồn tại.';
          });
          return;
        }
        final st = decoded['status'];
        if (st == 'approved') {
          _enterViewer(name, code);
        } else if (st == 'rejected') {
          _approvalTimer?.cancel();
          setState(() {
            _waitingApproval = false;
            _error = 'Người dùng đã từ chối yêu cầu kết nối của bạn.';
          });
        }
      } catch (_) {}
    });
  }

  Future<void> _cancelRequest() async {
    _approvalTimer?.cancel();
    final room = _activeRoom;
    setState(() => _waitingApproval = false);
    if (room.isNotEmpty && _guestId.isNotEmpty) {
      try {
        await http
            .delete(
              Uri.parse(
                '$kFirebaseUrl/followers/${Uri.encodeComponent(room)}/${Uri.encodeComponent(_guestId)}.json',
              ),
            )
            .timeout(const Duration(seconds: 4));
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    final border = OutlineInputBorder(
      borderRadius: BorderRadius.circular(8),
      borderSide: BorderSide(color: Colors.green.shade700, width: 1.5),
    );
    return Scaffold(
      appBar: AppBar(title: const Text('Theo dõi sức khỏe')),
      body: SafeArea(
        child: _waitingApproval
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(),
                      const SizedBox(height: 20),
                      Text(
                        'Đã gửi yêu cầu kết nối tới mã "$_activeRoom"',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'Đang chờ người dùng phê duyệt trên ứng dụng...',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 24),
                      OutlinedButton(
                        onPressed: _cancelRequest,
                        child: const Text('Hủy yêu cầu'),
                      ),
                    ],
                  ),
                ),
              )
            : ListView(
                padding: const EdgeInsets.fromLTRB(28, 24, 28, 24),
                children: [
                  TextField(
                    controller: _nameCtrl,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      labelText: 'Họ và tên',
                      border: border,
                      enabledBorder: border,
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _codeCtrl,
                    textInputAction: TextInputAction.next,
                    decoration: InputDecoration(
                      labelText: 'Mã chia sẻ',
                      hintText: 'vd: gia-dinh-1',
                      border: border,
                      enabledBorder: border,
                    ),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _phoneCtrl,
                    keyboardType: TextInputType.phone,
                    textInputAction: TextInputAction.done,
                    decoration: InputDecoration(
                      labelText: 'Số điện thoại',
                      border: border,
                      enabledBorder: border,
                    ),
                  ),
                  if (_error.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        _error,
                        style: const TextStyle(color: Colors.red),
                      ),
                    ),
                ],
              ),
      ),
      bottomNavigationBar: _waitingApproval
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(28, 8, 28, 20),
                child: Center(
                  heightFactor: 1,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(180, 46),
                      side: BorderSide(
                        color: Colors.green.shade700,
                        width: 1.6,
                      ),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                      foregroundColor: Colors.black87,
                    ),
                    onPressed: _submitting ? null : _submit,
                    child: Text(
                      _submitting ? 'Đang gửi...' : 'Gửi yêu cầu',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.ctrl,
    required this.isViewer,
    required this.displayName,
    required this.roomCode,
    this.guestId,
  });

  final BleController ctrl;
  final bool isViewer;
  final String displayName;
  final String roomCode;
  final String? guestId;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  BleController get ctrl => widget.ctrl;

  // Các nhóm ô dữ liệu được phép hiển thị (được lưu lại bằng shared_preferences)
  bool _showHeart = true; // Nhịp tim + SpO2 (cảm biến MAX30102)
  bool _showTemp = true; // Nhiệt độ (cảm biến MLX90614)
  bool _showActivity = true; // Số bước + hoạt động (cảm biến MPU6050)
  String _profileId = 'adult'; // Đối tượng đang chọn

  late bool _viewerMode; // false = Người dùng (BLE), true = Khách (Firebase)
  late String _roomCode;
  HealthData? _remoteData;
  String _viewerStatus = 'Đang kết nối Firebase...';
  bool _accessRevoked = false;
  String _syncError = '';
  int _pendingHistoryCount = 0;
  Timer? _viewerTimer;
  Timer? _followersTimer;
  List<FollowerInfo> _followers = [];
  final Set<String> _seenPendingKeys = {};
  bool _requestDialogOpen = false;
  DateTime? _lastSyncAt;
  DateTime? _lastHistorySaveAt;
  DateTime? _lastNotifyAt;
  DateTime? _localProfilePickedAt;
  bool _syncing = false;
  bool _flushingHistory = false;
  bool _fallAlertShown = false;
  bool _fallDialogOpen = false;
  bool _sosAlertShown = false;
  bool _sosDialogOpen = false;
  int _lastBleSteps = 0;
  String _lastSosInfoFbSent = '';
  String _lastSosInfoBleSent = '';
  bool _syncingSosBle = false;

  @override
  void initState() {
    super.initState();
    _viewerMode = widget.isViewer;
    _roomCode = widget.roomCode;
    ctrl.onOfflineRecord = _enqueueAndFlushOfflineRecord;
    ctrl.onProfileChanged = _onDeviceProfileChanged;
    ctrl.addListener(_onBleChanged);
    _loadPrefs();
  }

  List<FollowerInfo> _readCachedFollowers(SharedPreferences p, String room) {
    final raw = p.getString('cached_followers_$room');
    if (raw == null || raw.isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final out = <FollowerInfo>[];
      for (final item in decoded) {
        if (item is Map) {
          final f = FollowerInfo.fromJson('${item['id'] ?? ''}', item);
          if (f != null && f.status == 'approved') out.add(f);
        }
      }
      return out;
    } catch (_) {
      return [];
    }
  }

  Future<void> _saveCachedFollowers(String room, List<FollowerInfo> list) async {
    final p = await SharedPreferences.getInstance();
    final approved = list
        .where((f) => f.status == 'approved')
        .map(
          (f) => {
            'id': f.id,
            'name': f.name,
            'phone': f.phone,
            'status': f.status,
            'requestedAt': f.requestedAt,
          },
        )
        .toList();
    await p.setString('cached_followers_$room', jsonEncode(approved));
  }

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    final cached = _viewerMode ? <FollowerInfo>[] : _readCachedFollowers(p, _roomCode);
    setState(() {
      _showHeart = p.getBool('show_heart') ?? true;
      _showTemp = p.getBool('show_temp') ?? true;
      _showActivity = p.getBool('show_activity') ?? true;
      _profileId = (!widget.isViewer && ctrl.lastDeviceProfileId != null)
          ? ctrl.lastDeviceProfileId!
          : (p.getString('profile_id') ?? 'adult');
      _pendingHistoryCount = (p.getStringList('offline_history') ?? []).length;
      if (cached.isNotEmpty) _followers = cached;
    });
    if (_viewerMode) {
      _startViewerPolling();
    } else {
      if (ctrl.connected) _syncSosInfo(bleOnly: true);
      _startFollowersPolling();
      if (_pendingHistoryCount > 0) _flushOfflineHistory();
    }
  }

  Future<void> _savePref(String key, bool value) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool(key, value);
  }

  ProfileConfig get _profile => kProfiles.firstWhere(
        (p) => p.id == _profileId,
        orElse: () => kProfiles.first,
      );

  Future<void> _saveProfile(String id) async {
    final p = await SharedPreferences.getInstance();
    await p.setString('profile_id', id);
  }

  Future<void> _confirmResetSteps() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Reset số bước chân?'),
        content: const Text(
          'Số bước trên đồng hồ và ứng dụng sẽ được đặt lại về 0.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Reset'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    if (!_viewerMode && ctrl.connected) {
      await ctrl.resetSteps();
      setState(() => ctrl.data.steps = 0);
      _lastBleSteps = 0;
      _syncToFirebase(ctrl.data, force: true);
    } else {
      try {
        final url = Uri.parse(
          '$kFirebaseUrl/config/${Uri.encodeComponent(_roomCode)}/resetStepsAt.json',
        );
        await http
            .put(
              url,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(DateTime.now().millisecondsSinceEpoch),
            )
            .timeout(const Duration(seconds: 5));
        if (mounted && _remoteData != null) {
          setState(() => _remoteData!.steps = 0);
        }
      } catch (_) {}
    }
  }

  Future<void> _pushProfileToFirebase(String id) async {
    try {
      final url = Uri.parse(
        '$kFirebaseUrl/config/${Uri.encodeComponent(_roomCode)}/profileId.json',
      );
      await http
          .put(
            url,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(id),
          )
          .timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  void _onDeviceProfileChanged(String id) {
    if (!mounted || _profileId == id) return;
    setState(() => _profileId = id);
    _saveProfile(id);
    _pushProfileToFirebase(id);
    if (!_viewerMode && ctrl.connected && ctrl.data.updatedAt != null) {
      _syncToFirebase(ctrl.data, force: true);
    }
  }

  void _onBleChanged() {
    if (_viewerMode) return;
    if (!ctrl.connected) {
      _fallAlertShown = false;
      _sosAlertShown = false;
      _lastBleSteps = 0;
      _lastSosInfoBleSent = '';
      return;
    }
    _syncSosInfo(bleOnly: true);
    if (ctrl.data.updatedAt == null) return;
    final stepsResetOnWatch = ctrl.data.steps == 0 && _lastBleSteps > 0;
    _lastBleSteps = ctrl.data.steps;
    final eval = _evaluate(ctrl.data);
    final temp = ctrl.data.tempAdjusted;
    final isLowTemp = eval.tempSev != null &&
        eval.tempSev != Severity.normal &&
        temp != null &&
        temp <= _profile.tempLowWarn;
    final forceHistory = eval.hasDanger || isLowTemp;
    _maybeNotify(eval.issues, isViewer: false);
    _handleSosAlert(ctrl.data, isViewer: false);
    _handleFallAlert(ctrl.data, isViewer: false);
    _maybeEnqueueHistory(ctrl.data, force: forceHistory);
    _syncToFirebase(ctrl.data, force: eval.hasDanger || stepsResetOnWatch);
  }

  /// Lưu phiên đo vào hàng đợi local trước khi đẩy lên Firebase (tránh mất dữ liệu khi rớt mạng).
  Future<void> _maybeEnqueueHistory(HealthData d, {bool force = false}) async {
    if (!force && (!d.fingerOn || !d.warmedUp)) return;
    final now = DateTime.now();
    final minSeconds = force ? 15 : 300;
    if (_lastHistorySaveAt != null &&
        now.difference(_lastHistorySaveAt!).inSeconds < minSeconds) {
      return;
    }
    _lastHistorySaveAt = now;
    await _enqueueRecord(d);
  }

  Future<void> _enqueueAndFlushOfflineRecord(HealthData d) async {
    await _enqueueRecord(d);
    await _flushOfflineHistory();
  }

  Future<void> _enqueueRecord(HealthData d) async {
    final p = await SharedPreferences.getInstance();
    final queue = List<String>.from(p.getStringList('offline_history') ?? []);
    queue.add(jsonEncode({'room': _roomCode, 'data': d.toJson(_profileId)}));
    if (queue.length > 200) queue.removeRange(0, queue.length - 200);
    await p.setStringList('offline_history', queue);
    if (mounted) setState(() => _pendingHistoryCount = queue.length);
  }

  Future<void> _flushOfflineHistory() async {
    if (_flushingHistory) return;
    _flushingHistory = true;
    try {
      final p = await SharedPreferences.getInstance();
      final queue = List<String>.from(p.getStringList('offline_history') ?? []);
      if (queue.isEmpty) return;

      while (queue.isNotEmpty) {
        final item = jsonDecode(queue.first) as Map<String, dynamic>;
        final room = (item['room'] as String?) ?? _roomCode;
        final url = Uri.parse(
          '$kFirebaseUrl/history/${Uri.encodeComponent(room)}.json',
        );
        final res = await http
            .post(
              url,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(item['data']),
            )
            .timeout(const Duration(seconds: 5));
        if (res.statusCode >= 400) break;
        queue.removeAt(0);
        await p.setStringList('offline_history', queue);
        if (mounted) setState(() => _pendingHistoryCount = queue.length);
      }
    } catch (_) {
      // Còn mạng lỗi thì giữ nguyên các phiên còn lại trong hàng đợi cho lần sau
    } finally {
      _flushingHistory = false;
    }
  }

  Future<void> _syncToFirebase(HealthData d, {bool force = false}) async {
    if (_syncing) return;
    final now = DateTime.now();
    if (!force &&
        _lastSyncAt != null &&
        now.difference(_lastSyncAt!).inMilliseconds < 2000) {
      return;
    }
    _syncing = true;
    _lastSyncAt = now;
    try {
      final url = Uri.parse(
        '$kFirebaseUrl/devices/${Uri.encodeComponent(_roomCode)}.json',
      );
      final res = await http
          .put(
            url,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(d.toJson(_profileId)),
          )
          .timeout(const Duration(seconds: 5));
      if (mounted) {
        setState(() {
          _syncError = res.statusCode >= 400
              ? 'Lỗi đồng bộ (${res.statusCode})'
              : '';
        });
      }
      if (res.statusCode < 400) {
        _flushOfflineHistory();
      }
    } catch (e) {
      if (mounted) setState(() => _syncError = 'Không gửi được lên Firebase');
    } finally {
      _syncing = false;
    }
  }

  String _buildSosInfoPayload() {
    String cut(String s, int maxLen) =>
        s.length > maxLen ? s.substring(0, maxLen) : s;
    final owner = cut(_toAsciiVi(widget.displayName), 28);
    final lines = <String>[owner];
    final approved = _followers.where((f) => f.status == 'approved').take(5);
    for (final f in approved) {
      final n = cut(_toAsciiVi(f.name), 24);
      final ph = cut(_toAsciiVi(f.phone), 16);
      lines.add('$n|$ph');
    }
    return lines.join('\n');
  }

  Future<void> _syncSosInfo({bool bleOnly = false}) async {
    if (_viewerMode) return;
    final payload = _buildSosInfoPayload();
    if (!bleOnly && payload != _lastSosInfoFbSent) {
      _lastSosInfoFbSent = payload;
      try {
        await http
            .put(
              Uri.parse(
                '$kFirebaseUrl/config/${Uri.encodeComponent(_roomCode)}/sosInfo.json',
              ),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(payload),
            )
            .timeout(const Duration(seconds: 5));
      } catch (_) {
        _lastSosInfoFbSent = '';
      }
    }
    if (ctrl.connected && !_syncingSosBle && payload != _lastSosInfoBleSent) {
      _syncingSosBle = true;
      try {
        final ok = await ctrl.sendSosInfo(payload);
        if (ok) _lastSosInfoBleSent = payload;
      } finally {
        _syncingSosBle = false;
      }
    }
  }

  void _startFollowersPolling() {
    _followersTimer?.cancel();
    _fetchFollowers();
    _followersTimer =
        Timer.periodic(const Duration(seconds: 3), (_) => _fetchFollowers());
  }

  Future<void> _fetchFollowers() async {
    if (_viewerMode) return;
    try {
      final url = Uri.parse(
        '$kFirebaseUrl/followers/${Uri.encodeComponent(_roomCode)}.json',
      );
      final res = await http.get(url).timeout(const Duration(seconds: 5));
      if (!mounted || _viewerMode || res.statusCode >= 400) return;
      final decoded = jsonDecode(res.body);
      final list = <FollowerInfo>[];
      if (decoded is Map) {
        decoded.forEach((k, v) {
          final f = FollowerInfo.fromJson('$k', v);
          if (f != null && f.status != 'rejected') list.add(f);
        });
      }
      list.sort((a, b) => b.requestedAt.compareTo(a.requestedAt));
      setState(() => _followers = list);
      _saveCachedFollowers(_roomCode, list);
      _syncSosInfo();

      for (final f in list) {
        if (f.status != 'pending') continue;
        final key = '${f.id}:${f.requestedAt}';
        if (_seenPendingKeys.add(key)) {
          NotificationService.show(
            id: 3,
            title: 'Yêu cầu kết nối theo dõi',
            body: '${f.name} (${f.phone}) muốn theo dõi sức khỏe của bạn',
          );
          _showIncomingRequestDialog(f);
          break;
        }
      }
    } catch (_) {}
  }

  Future<void> _updateFollowerStatus(FollowerInfo f, String? newStatus) async {
    final url = Uri.parse(
      '$kFirebaseUrl/followers/${Uri.encodeComponent(_roomCode)}/${Uri.encodeComponent(f.id)}.json',
    );
    try {
      if (newStatus == null) {
        await http.delete(url).timeout(const Duration(seconds: 5));
      } else {
        await http
            .patch(
              url,
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'status': newStatus}),
            )
            .timeout(const Duration(seconds: 5));
      }
    } catch (_) {}
    await _fetchFollowers();
  }

  void _showIncomingRequestDialog(FollowerInfo f) {
    if (_requestDialogOpen || !mounted) return;
    _requestDialogOpen = true;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.person_add, color: Colors.green, size: 40),
        title: const Text('Yêu cầu theo dõi mới'),
        content: Text(
          'Có người yêu cầu kết nối theo dõi sức khỏe của bạn:\n\n'
          '• Họ và tên: ${f.name}\n'
          '• Số điện thoại: ${f.phone}',
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              _updateFollowerStatus(f, 'rejected');
            },
            child: const Text('Từ chối', style: TextStyle(color: Colors.red)),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              _updateFollowerStatus(f, 'approved');
            },
            child: const Text('Cho phép'),
          ),
        ],
      ),
    ).whenComplete(() {
      _requestDialogOpen = false;
    });
  }

  void _showFollowersSheet() {
    _fetchFollowers();
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final pending =
              _followers.where((f) => f.status == 'pending').toList();
          final approved =
              _followers.where((f) => f.status == 'approved').toList();

          Future<void> act(FollowerInfo f, String? st) async {
            await _updateFollowerStatus(f, st);
            if (ctx.mounted) setSheetState(() {});
          }

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 460),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Quản lý người theo dõi',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 12),
                      if (pending.isNotEmpty) ...[
                        const Text(
                          'Yêu cầu đang chờ duyệt',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            color: Colors.orange,
                          ),
                        ),
                        const SizedBox(height: 6),
                        for (final f in pending)
                          Card(
                            color: Colors.orange.shade50,
                            child: ListTile(
                              leading: const Icon(Icons.person_add_alt_1),
                              title: Text(f.name),
                              subtitle: Text('SĐT: ${f.phone}'),
                              trailing: Wrap(
                                spacing: 4,
                                children: [
                                  IconButton(
                                    tooltip: 'Từ chối',
                                    icon: const Icon(
                                      Icons.close,
                                      color: Colors.red,
                                    ),
                                    onPressed: () => act(f, 'rejected'),
                                  ),
                                  IconButton(
                                    tooltip: 'Cho phép',
                                    icon: const Icon(
                                      Icons.check_circle,
                                      color: Colors.green,
                                    ),
                                    onPressed: () => act(f, 'approved'),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        const SizedBox(height: 12),
                      ],
                      const Text(
                        'Danh sách người theo dõi',
                        style: TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 6),
                      if (approved.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 16),
                          child: Text(
                            'Chưa có người theo dõi nào được phê duyệt.',
                            style: TextStyle(color: Colors.black54),
                          ),
                        )
                      else
                        for (final f in approved)
                          Card(
                            child: ListTile(
                              leading: const Icon(
                                Icons.person,
                                color: Colors.green,
                              ),
                              title: Text(f.name),
                              subtitle: Text('SĐT: ${f.phone}'),
                              trailing: IconButton(
                                tooltip: 'Xóa người theo dõi',
                                icon: const Icon(
                                  Icons.person_remove_outlined,
                                  color: Colors.red,
                                ),
                                onPressed: () => act(f, null),
                              ),
                            ),
                          ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  void _startViewerPolling() {
    _viewerTimer?.cancel();
    _fetchRemote();
    _viewerTimer =
        Timer.periodic(const Duration(seconds: 2), (_) => _fetchRemote());
  }

  Future<void> _fetchRemote() async {
    try {
      // Kiểm tra khách vẫn còn trong danh sách được người dùng phê duyệt
      final gid = widget.guestId;
      if (gid != null && gid.isNotEmpty) {
        final permRes = await http
            .get(
              Uri.parse(
                '$kFirebaseUrl/followers/${Uri.encodeComponent(_roomCode)}/${Uri.encodeComponent(gid)}/status.json',
              ),
            )
            .timeout(const Duration(seconds: 5));
        if (!mounted || !_viewerMode) return;
        if (permRes.statusCode < 400 && jsonDecode(permRes.body) != 'approved') {
          _viewerTimer?.cancel();
          setState(() {
            _accessRevoked = true;
            _remoteData = null;
            _viewerStatus = 'Quyền theo dõi đã bị người dùng thu hồi.';
          });
          return;
        }
      }

      final url = Uri.parse(
        '$kFirebaseUrl/devices/${Uri.encodeComponent(_roomCode)}.json',
      );
      final res = await http.get(url).timeout(const Duration(seconds: 5));
      if (!mounted || !_viewerMode) return;
      if (res.statusCode >= 400) {
        setState(() => _viewerStatus = 'Lỗi Firebase (${res.statusCode})');
        return;
      }
      final decoded = jsonDecode(res.body);
      if (decoded is! Map<String, dynamic>) {
        setState(() {
          _remoteData = null;
          _viewerStatus = 'Chưa có dữ liệu từ mã "$_roomCode"';
        });
        return;
      }
      final remote = HealthData.fromJson(decoded);
      final remoteProf = decoded['profileId'] as String?;
      if (remoteProf == _profileId) _localProfilePickedAt = null;
      final waitingRemoteAck = _localProfilePickedAt != null &&
          DateTime.now().difference(_localProfilePickedAt!).inSeconds < 6;
      final profChanged = !waitingRemoteAck &&
          remoteProf != null &&
          remoteProf != _profileId &&
          kProfiles.any((p) => p.id == remoteProf);
      setState(() {
        _remoteData = remote;
        if (profChanged) _profileId = remoteProf;
        _viewerStatus = 'Đang theo dõi realtime · Mã: $_roomCode';
      });
      if (profChanged) _saveProfile(remoteProf);
      final eval = _evaluate(remote);
      _maybeNotify(eval.issues, isViewer: true);
      _handleSosAlert(remote, isViewer: true);
      _handleFallAlert(remote, isViewer: true);
    } catch (_) {
      if (mounted && _viewerMode) {
        setState(() => _viewerStatus = 'Mất kết nối mạng tới Firebase');
      }
    }
  }

  Future<void> _editRoomCode() async {
    final next = await showDialog<String>(
      context: context,
      builder: (ctx) {
        final c = TextEditingController(text: _roomCode);
        return AlertDialog(
          title: const Text('Mã chia sẻ gia đình'),
          content: TextField(
            controller: c,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: 'Nhập chung mã trên 2 máy',
              hintText: 'vd: gia-dinh-1',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Hủy'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, c.text.trim()),
              child: const Text('Lưu'),
            ),
          ],
        );
      },
    );
    if (next == null || next.isEmpty || !mounted) return;
    final clean = next.replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '');
    if (clean.isEmpty) return;
    setState(() {
      _roomCode = clean;
      _remoteData = null;
      _followers = [];
      _seenPendingKeys.clear();
    });
    final p = await SharedPreferences.getInstance();
    await p.setString('room_code', clean);
    await p.setString('session_room', clean);
    _lastSosInfoFbSent = '';
    _lastSosInfoBleSent = '';
    if (_viewerMode) {
      _startViewerPolling();
    } else {
      final cached = _readCachedFollowers(p, clean);
      if (mounted && cached.isNotEmpty) {
        setState(() => _followers = cached);
      }
      if (ctrl.connected) _syncSosInfo(bleOnly: true);
      _startFollowersPolling();
    }
  }

  void _maybeNotify(List<_Issue> issues, {required bool isViewer}) {
    final dangers = issues
        .where((i) => i.severity == Severity.danger && !i.text.contains('SOS'))
        .toList();
    if (dangers.isEmpty) return;
    final now = DateTime.now();
    if (_lastNotifyAt != null &&
        now.difference(_lastNotifyAt!).inSeconds < 15) {
      return;
    }
    _lastNotifyAt = now;
    NotificationService.show(
      id: 1,
      title: isViewer ? 'Cảnh báo sức khỏe người thân!' : 'Cảnh báo sức khỏe!',
      body: dangers.map((i) => i.text).join(' · '),
    );
  }

  void _handleSosAlert(HealthData d, {required bool isViewer}) {
    if (!d.sos) {
      _sosAlertShown = false;
      return;
    }
    if (_sosAlertShown || _sosDialogOpen || !mounted) return;
    _sosAlertShown = true;
    _sosDialogOpen = true;
    HapticFeedback.heavyImpact();

    final detectedAt = _fmt(d.updatedAt ?? DateTime.now());
    final hrStr = (d.fingerOn && d.bpm > 0) ? '${d.bpm} bpm' : '--';
    final spo2Str = (d.fingerOn && d.spo2 > 0) ? '${d.spo2}%' : '--';
    final temp = d.tempAdjusted;
    final tempStr = temp == null ? '--' : '${temp.toStringAsFixed(1)} °C';

    NotificationService.showSos(
      title: isViewer ? 'KHẨN CẤP: SOS TỪ NGƯỜI THÂN!' : 'KHẨN CẤP: SOS ĐANG BẬT!',
      body: 'Lúc $detectedAt · Tim: $hrStr · SpO2: $spo2Str · Nhiệt độ: $tempStr',
    );

    final approved = _followers.where((f) => f.status == 'approved').toList();
    final contactLines = (!isViewer && approved.isNotEmpty)
        ? '\n\nLiên hệ khẩn cấp:\n'
            '${approved.map((f) => '• ${f.name}: ${f.phone}').join('\n')}'
        : '';

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.red.shade700,
        icon: const Icon(Icons.sos, color: Colors.white, size: 54),
        title: const Text(
          'CẢNH BÁO KHẨN CẤP SOS!',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
          ),
        ),
        content: Text(
          '${isViewer ? 'Người thân' : 'Người dùng ${widget.displayName}'} vừa kích hoạt nút SOS khẩn cấp!\n\n'
          '• Thời điểm: $detectedAt\n'
          '• Nhịp tim: $hrStr\n'
          '• SpO2: $spo2Str\n'
          '• Nhiệt độ: $tempStr$contactLines\n\n'
          'Hãy liên hệ và hỗ trợ ngay. Giữ nút SOS 1.5 giây trên đồng hồ để tắt.',
          style: const TextStyle(color: Colors.white),
        ),
        actions: [
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: Colors.red.shade800,
            ),
            onPressed: () => Navigator.pop(ctx),
            child: const Text(
              'Đã kiểm tra / Đóng',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    ).whenComplete(() {
      _sosDialogOpen = false;
    });
  }

  void _handleFallAlert(HealthData d, {required bool isViewer}) {
    if (!d.isFall) {
      _fallAlertShown = false;
      return;
    }
    if (_fallAlertShown || _fallDialogOpen || !mounted) return;
    _fallAlertShown = true;
    _fallDialogOpen = true;
    HapticFeedback.heavyImpact();

    final detectedAt = _fmt(d.updatedAt ?? DateTime.now());
    final hrStr = (d.fingerOn && d.bpm > 0) ? '${d.bpm} bpm' : '--';
    final spo2Str = (d.fingerOn && d.spo2 > 0) ? '${d.spo2}%' : '--';

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.red.shade50,
        icon: const Icon(
          Icons.warning_amber_rounded,
          color: Colors.red,
          size: 48,
        ),
        title: const Text(
          'CẢNH BÁO TÉ NGÃ!',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Colors.red,
            fontWeight: FontWeight.bold,
          ),
        ),
        content: Text(
          '${isViewer ? 'Thiết bị người thân' : 'Thiết bị'} vừa phát hiện té ngã!\n\n'
          '• Thời điểm: $detectedAt\n'
          '• Nhịp tim: $hrStr\n'
          '• SpO2: $spo2Str\n\n'
          'Hãy kiểm tra tình trạng người đeo ngay. Nhấn giữ nút ENTER 3 giây trên đồng hồ để tắt báo động.',
        ),
        actions: [
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Đã kiểm tra / Đóng'),
          ),
        ],
      ),
    ).whenComplete(() {
      _fallDialogOpen = false;
    });
  }

  Future<void> _showHistoryDialog() async {
    showDialog(
      context: context,
      builder: (ctx) {
        return FutureBuilder<http.Response>(
          future: http.get(
            Uri.parse(
              '$kFirebaseUrl/history/${Uri.encodeComponent(_roomCode)}.json?orderBy="\$key"&limitToLast=20',
            ),
          ),
          builder: (context, snapshot) {
            Widget content;
            if (snapshot.connectionState == ConnectionState.waiting) {
              content = const Center(
                heightFactor: 3,
                child: CircularProgressIndicator(),
              );
            } else if (snapshot.hasError ||
                snapshot.data == null ||
                snapshot.data!.statusCode >= 400) {
              content = const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Lỗi tải lịch sử hoặc chưa có kết nối mạng.'),
              );
            } else {
              final raw = jsonDecode(snapshot.data!.body);
              if (raw == null || raw is! Map) {
                content = const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('Chưa có bản ghi lịch sử nào.'),
                );
              } else {
                final list = <Map<String, dynamic>>[];
                raw.forEach((_, val) {
                  if (val is Map<String, dynamic>) list.add(val);
                });
                list.sort((a, b) {
                  final tA = (a['updatedAt'] as num?)?.toInt() ?? 0;
                  final tB = (b['updatedAt'] as num?)?.toInt() ?? 0;
                  return tB.compareTo(tA); // Mới nhất lên đầu
                });

                content = SizedBox(
                  width: double.maxFinite,
                  height: 350,
                  child: ListView.separated(
                    itemCount: list.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, i) {
                      final item = list[i];
                      final bpm = item['bpm'] ?? 0;
                      final spo2 = item['spo2'] ?? 0;
                      final temp = item['tempC'] != null
                          ? '${(item['tempC'] as num).toDouble().toStringAsFixed(1)}°C'
                          : '--';
                      final ts = item['updatedAt'] != null
                          ? DateTime.fromMillisecondsSinceEpoch(
                              (item['updatedAt'] as num).toInt(),
                            )
                          : null;
                      final timeStr = ts != null ? _fmt(ts) : '--';
                      final act = ActivityType.fromRaw(
                        item['activityText'] ?? item['activity'],
                        fallFlag: item['fall'] == true,
                      );
                      final isFall = act == ActivityType.fall;
                      final isSos = item['sos'] == true;
                      final isUrgent = isFall || isSos;

                      return Container(
                        color: isUrgent ? Colors.red.shade50 : null,
                        child: ListTile(
                          dense: true,
                          leading: Icon(
                            isSos
                                ? Icons.sos
                                : (isFall
                                    ? Icons.warning_amber_rounded
                                    : Icons.favorite),
                            color: Colors.red,
                          ),
                          title: Text(
                            'Tim: $bpm bpm  ·  SpO2: $spo2%',
                            style: isUrgent
                                ? const TextStyle(
                                    color: Colors.red,
                                    fontWeight: FontWeight.bold,
                                  )
                                : null,
                          ),
                          subtitle: Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text('Nhiệt độ: $temp'),
                                if (isSos)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Colors.red,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Text(
                                      'SOS',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.bold,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: act.color.withValues(alpha: 0.14),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: act.color.withValues(alpha: 0.5),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(act.icon, size: 12, color: act.color),
                                      const SizedBox(width: 3),
                                      Text(
                                        act.label,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w600,
                                          color: act.color,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                          trailing: Text(
                            timeStr,
                            style: TextStyle(
                              fontSize: 12,
                              color: isUrgent ? Colors.red : null,
                              fontWeight: isUrgent ? FontWeight.bold : null,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                );
              }
            }

            return AlertDialog(
              title: Text('Lịch sử đo gần đây ($_roomCode)'),
              content: content,
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Đóng'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  void dispose() {
    _viewerTimer?.cancel();
    _followersTimer?.cancel();
    ctrl.removeListener(_onBleChanged);
    if (ctrl.onOfflineRecord == _enqueueAndFlushOfflineRecord) {
      ctrl.onOfflineRecord = null;
    }
    if (ctrl.onProfileChanged == _onDeviceProfileChanged) {
      ctrl.onProfileChanged = null;
    }
    super.dispose();
  }

  Future<void> _logout({bool confirm = true}) async {
    if (confirm) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Thoát đăng nhập?'),
          content: const Text(
            'Bạn sẽ quay về màn hình chọn tài khoản Người dùng / Khách.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Hủy'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Thoát đăng nhập'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }

    _viewerTimer?.cancel();
    _followersTimer?.cancel();
    final p = await SharedPreferences.getInstance();
    await p.setBool('session_active', false);
    if (!_viewerMode && ctrl.connected) {
      await ctrl.disconnect();
    }
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => RoleSelectPage(ctrl: ctrl)),
      (_) => false,
    );
  }

  Widget _buildFollowersCard() {
    final pendingCnt = _followers.where((f) => f.status == 'pending').length;
    final approvedCnt = _followers.where((f) => f.status == 'approved').length;
    final summary = pendingCnt > 0
        ? '$pendingCnt yêu cầu chờ duyệt · $approvedCnt người theo dõi'
        : (approvedCnt > 0
            ? '$approvedCnt người đang theo dõi (nhấn để xem)'
            : 'Chưa có người theo dõi');

    return Card(
      shape: pendingCnt > 0
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: const BorderSide(color: Colors.orange, width: 1.5),
            )
          : null,
      child: ListTile(
        dense: true,
        leading: Icon(
          Icons.people,
          color: pendingCnt > 0 ? Colors.orange.shade800 : Colors.green.shade700,
        ),
        title: const Text('Quản lý người theo dõi'),
        subtitle: Text(summary),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (pendingCnt > 0)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.red,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '$pendingCnt',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            const Icon(Icons.chevron_right),
          ],
        ),
        onTap: _showFollowersSheet,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        return Scaffold(
          appBar: AppBar(
            title: const Text('Theo dõi sức khỏe'),
            actions: [
              IconButton(
                tooltip: 'Lịch sử đo',
                icon: const Icon(Icons.history),
                onPressed: _showHistoryDialog,
              ),
              if (!_viewerMode && ctrl.connected)
                IconButton(
                  tooltip: 'Ngắt kết nối',
                  icon: const Icon(Icons.bluetooth_disabled),
                  onPressed: ctrl.disconnect,
                ),
              IconButton(
                tooltip: 'Thoát đăng nhập',
                icon: const Icon(Icons.logout),
                onPressed: _logout,
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                child: ListTile(
                  dense: true,
                  leading: Icon(
                    _viewerMode ? Icons.family_restroom : Icons.person,
                    color: Colors.green.shade700,
                  ),
                  title: Text(
                    '${_viewerMode ? 'Khách' : 'Người dùng'}: ${widget.displayName}',
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  subtitle: Text('Mã chia sẻ: $_roomCode'),
                  trailing: _viewerMode
                      ? null
                      : TextButton(
                          onPressed: _editRoomCode,
                          child: const Text('Đổi mã'),
                        ),
                ),
              ),
              if (!_viewerMode) ...[
                const SizedBox(height: 6),
                _buildFollowersCard(),
                if (_syncError.isNotEmpty || _pendingHistoryCount > 0)
                  Padding(
                    padding: const EdgeInsets.only(top: 6, left: 4),
                    child: Text(
                      _syncError.isNotEmpty
                          ? (_pendingHistoryCount > 0
                              ? '$_syncError · Chờ gửi $_pendingHistoryCount phiên'
                              : _syncError)
                          : 'Đang đẩy $_pendingHistoryCount phiên offline...',
                      style: TextStyle(
                        fontSize: 12,
                        color:
                            _syncError.isNotEmpty ? Colors.red : Colors.black54,
                      ),
                    ),
                  ),
              ],
              const SizedBox(height: 8),
              if (_viewerMode) ...[
                Card(
                  color: _accessRevoked ? Colors.red.shade50 : null,
                  child: ListTile(
                    leading: Icon(
                      _accessRevoked
                          ? Icons.block
                          : (_remoteData != null
                              ? Icons.cloud_done
                              : Icons.cloud_queue),
                      color: _accessRevoked
                          ? Colors.red
                          : (_remoteData != null
                              ? Colors.green
                              : Colors.orange),
                    ),
                    title: Text(_viewerStatus),
                    trailing: _accessRevoked
                        ? TextButton(
                            onPressed: () => _logout(confirm: false),
                            child: const Text('Quay lại'),
                          )
                        : null,
                  ),
                ),
                const SizedBox(height: 12),
                if (_remoteData != null && !_accessRevoked)
                  ..._buildVitals(_remoteData!, isViewer: true),
              ] else ...[
                _StatusCard(ctrl: ctrl),
                const SizedBox(height: 12),
                if (ctrl.connected)
                  ..._buildVitals(ctrl.data)
                else
                  ..._buildScanSection(),
              ],
              const SizedBox(height: 12),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.red.shade700,
                  side: BorderSide(color: Colors.red.shade300),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                onPressed: _logout,
                icon: const Icon(Icons.logout),
                label: const Text('Thoát đăng nhập'),
              ),
            ],
          ),
        );
      },
    );
  }

  // ---------- Màn hình quét ----------
  List<Widget> _buildScanSection() {
    return [
      FilledButton.icon(
        onPressed: (ctrl.scanning || ctrl.connecting) ? null : ctrl.startScan,
        icon: const Icon(Icons.search),
        label: Text(ctrl.scanning ? 'Đang quét...' : 'Quét thiết bị'),
      ),
      if (kIsWeb)
        const Padding(
          padding: EdgeInsets.only(top: 8),
          child: Text(
            'Trên Chrome: bấm nút rồi chọn thiết bị trong hộp thoại của trình duyệt.',
            style: TextStyle(fontSize: 12),
          ),
        ),
      const SizedBox(height: 12),
      if (ctrl.results.isEmpty && !ctrl.scanning)
        const Padding(
          padding: EdgeInsets.all(16),
          child: Text(
            'Chưa thấy thiết bị nào. Hãy kiểm tra ESP32 đã cấp nguồn, '
            'Bluetooth đã bật (Android 11 trở xuống cần bật cả Vị trí/GPS).',
            textAlign: TextAlign.center,
          ),
        ),
      for (final r in ctrl.results)
        Card(
          child: ListTile(
            leading: const Icon(Icons.bluetooth),
            title: Text(_displayName(r)),
            subtitle: Text(r.device.remoteId.str),
            trailing: Text('${r.rssi} dBm'),
            onTap: ctrl.connecting
                ? null
                : () async {
                    await ctrl.connect(r.device);
                  },
          ),
        ),
    ];
  }

  String _displayName(ScanResult r) {
    if (r.device.platformName.isNotEmpty) return r.device.platformName;
    if (r.advertisementData.advName.isNotEmpty) {
      return r.advertisementData.advName;
    }
    return 'Thiết bị không tên';
  }

  ({
    Severity? hrSev,
    Severity? spo2Sev,
    Severity? tempSev,
    List<_Issue> issues,
    bool hasDanger,
  }) _evaluate(HealthData d) {
    final prof = _profile;
    final temp = d.tempAdjusted;
    final Severity? hrSev =
        (_showHeart && d.warmedUp && d.bpm > 0) ? prof.hrSeverity(d.bpm) : null;
    final Severity? spo2Sev = (_showHeart && d.warmedUp && d.spo2 > 0)
        ? prof.spo2Severity(d.spo2)
        : null;
    final Severity? tempSev =
        (_showTemp && temp != null) ? prof.tempSeverity(temp) : null;

    final issues = <_Issue>[
      if (d.sos)
        const _Issue('Báo động khẩn cấp SOS từ thiết bị!', Severity.danger),
      if (d.isFall)
        const _Issue('Phát hiện té ngã!', Severity.danger),
      if (hrSev != null && hrSev != Severity.normal)
        _Issue(
          d.bpm > prof.hrHighWarn
              ? 'Nhịp tim cao (${d.bpm} bpm)'
              : 'Nhịp tim thấp (${d.bpm} bpm)',
          hrSev,
        ),
      if (spo2Sev != null && spo2Sev != Severity.normal)
        _Issue('SpO2 thấp (${d.spo2}%)', spo2Sev),
      if (tempSev != null && tempSev != Severity.normal)
        _Issue(
          temp! <= prof.tempLowWarn
              ? 'Nhiệt độ thấp (${temp.toStringAsFixed(1)} °C)'
              : 'Nhiệt độ cao (${temp.toStringAsFixed(1)} °C)',
          tempSev,
        ),
    ];
    return (
      hrSev: hrSev,
      spo2Sev: spo2Sev,
      tempSev: tempSev,
      issues: issues,
      hasDanger: issues.any((i) => i.severity == Severity.danger),
    );
  }

  // ---------- Màn hình dữ liệu ----------
  List<Widget> _buildVitals(HealthData d, {bool isViewer = false}) {
    final hrText = (d.fingerOn && d.bpm > 0) ? '${d.bpm}' : '--';
    final temp = d.tempAdjusted;
    final eval = _evaluate(d);
    final hrSev = eval.hrSev;
    final spo2Sev = eval.spo2Sev;
    final tempSev = eval.tempSev;
    final issues = eval.issues;
    final worst = eval.hasDanger ? Severity.danger : Severity.caution;

    // Chỉ thêm vào danh sách những ô đang được tích chọn.
    // Các ô còn lại tự chia đều bề ngang, ô lẻ cuối cùng tự giãn kín hàng.
    final cards = <Widget>[
      if (_showHeart)
        _VitalCard(
          icon: Icons.favorite,
          color: Colors.red,
          label: 'Nhịp tim',
          value: hrText,
          unit: 'bpm',
          big: true,
          severity: hrSev,
        ),
      if (_showHeart)
        _VitalCard(
          icon: Icons.bloodtype,
          color: Colors.blue,
          label: 'SpO2',
          value: (d.fingerOn && d.spo2 > 0) ? '${d.spo2}' : '--',
          unit: '%',
          severity: spo2Sev,
        ),
      if (_showTemp)
        _VitalCard(
          icon: Icons.thermostat,
          color: Colors.orange,
          label: 'Nhiệt độ',
          value: temp == null ? '--' : temp.toStringAsFixed(1),
          unit: '°C',
          severity: tempSev,
        ),
      if (_showActivity)
        _VitalCard(
          icon: Icons.directions_walk,
          color: Colors.green,
          label: 'Số bước',
          value: '${d.steps}',
          unit: 'bước',
          actionLabel: isViewer ? null : 'Reset',
          onAction: isViewer ? null : _confirmResetSteps,
        ),
      if (_showActivity)
        _VitalCard(
          icon: d.activityType.icon,
          color: d.activityType.color,
          label: 'Hoạt động',
          value: d.activityText,
          unit: '',
          severity: d.isFall ? Severity.danger : null,
        ),
    ];

    return [
      if (d.sos)
        Card(
          color: Colors.red.shade700,
          elevation: 6,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Colors.white, width: 2),
          ),
          child: ListTile(
            leading: const Icon(Icons.sos, color: Colors.white, size: 36),
            title: Text(
              isViewer
                  ? 'KHẨN CẤP: SOS TỪ NGƯỜI THÂN!'
                  : 'KHẨN CẤP: SOS ĐANG BẬT!',
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
            ),
            subtitle: const Text(
              'Thiết bị đang phát còi báo động khẩn cấp.\nGiữ nút SOS 1.5s trên đồng hồ để tắt.',
              style: TextStyle(color: Colors.white),
            ),
          ),
        ),
      if (!isViewer) _buildProfileSelector(),
      if (issues.isNotEmpty)
        Card(
          color: worst == Severity.danger
              ? Colors.red.shade100
              : Colors.orange.shade100,
          child: ListTile(
            leading: Icon(
              Icons.warning_amber_rounded,
              color: worst == Severity.danger
                  ? Colors.red
                  : Colors.orange.shade800,
            ),
            title: Text(
              worst == Severity.danger ? 'Cảnh báo' : 'Chú ý',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            subtitle: Text(issues.map((i) => '• ${i.text}').join('\n')),
          ),
        ),
      if (_showHeart && !d.fingerOn)
        Card(
          child: ListTile(
            leading: const Icon(Icons.fingerprint),
            title: Text(
              isViewer
                  ? 'Người đeo chưa đặt ngón tay lên cảm biến'
                  : 'Đặt ngón tay lên cảm biến để đo nhịp tim và SpO2',
            ),
          ),
        )
      else if (_showHeart && !d.warmedUp)
        Card(
          child: ListTile(
            leading: const Icon(Icons.hourglass_top),
            title: Text(
              isViewer
                  ? 'Người đeo đang đo, chờ vài giây...'
                  : 'Đang đo, giữ yên ngón tay vài giây...',
            ),
          ),
        ),
      if (cards.isEmpty)
        const Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'Chưa chọn dữ liệu nào để hiển thị. Hãy tích chọn bên dưới.',
            textAlign: TextAlign.center,
          ),
        )
      else
        _buildCardGrid(cards),
      const SizedBox(height: 8),
      Text(
        d.updatedAt == null
            ? 'Chưa nhận dữ liệu'
            : 'Cập nhật lúc ${_fmt(d.updatedAt!)}',
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 12),
      ),
      const SizedBox(height: 12),
      _buildDisplayOptions(),
    ];
  }

  // Thẻ chọn đối tượng sử dụng (nằm ngay dưới thẻ "Đã kết nối")
  Widget _buildProfileSelector() {
    final prof = _profile;
    return Card(
      child: ListTile(
        leading: Icon(prof.icon),
        title: Text('Đối tượng: ${prof.name}'),
        subtitle: Text(prof.summary),
        trailing: const Icon(Icons.arrow_drop_down),
        onTap: _pickProfile,
      ),
    );
  }

  Future<void> _pickProfile() async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Text(
                  'Chọn đối tượng sử dụng',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
              ),
              for (final p in kProfiles)
                ListTile(
                  leading: Icon(p.icon),
                  title: Text(p.name),
                  subtitle: Text('${p.description}\n${p.detail}'),
                  selected: p.id == _profileId,
                  trailing: p.id == _profileId
                      ? const Icon(Icons.check_circle, color: Colors.green)
                      : null,
                  onTap: () => Navigator.pop(ctx, p.id),
                ),
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text(
                  'Ngưỡng chỉ mang tính tham khảo, không thay thế chẩn đoán của bác sĩ.',
                  style: TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    _localProfilePickedAt = DateTime.now();
    setState(() => _profileId = chosen);
    _saveProfile(chosen);
    ctrl.sendProfile(chosen);
    _pushProfileToFirebase(chosen);
    if (!_viewerMode && ctrl.connected && ctrl.data.updatedAt != null) {
      _syncToFirebase(ctrl.data, force: true);
    }
  }

  // Xếp các ô thành từng hàng 2 ô; nếu còn 1 ô lẻ thì ô đó giãn kín cả hàng
  Widget _buildCardGrid(List<Widget> cards) {
    final rows = <Widget>[];
    for (var i = 0; i < cards.length; i += 2) {
      final hasPair = i + 1 < cards.length;
      rows.add(
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: cards[i]),
              if (hasPair) Expanded(child: cards[i + 1]),
            ],
          ),
        ),
      );
    }
    return Column(children: rows);
  }

  // Khung tích chọn thay cho dòng "Cảm biến: MAX30102 ✓ ..."
  Widget _buildDisplayOptions() {
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Text(
              'Hiển thị dữ liệu',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          _optionTile(
            title: 'Đo nhịp tim',
            subtitle: 'Nhịp tim và SpO2',
            value: _showHeart,
            onChanged: (v) {
              setState(() => _showHeart = v);
              _savePref('show_heart', v);
            },
          ),
          _optionTile(
            title: 'Đo nhiệt độ',
            subtitle: 'Nhiệt độ cơ thể',
            value: _showTemp,
            onChanged: (v) {
              setState(() => _showTemp = v);
              _savePref('show_temp', v);
            },
          ),
          _optionTile(
            title: 'Trạng thái hoạt động',
            subtitle: 'Số bước và trạng thái vận động',
            value: _showActivity,
            onChanged: (v) {
              setState(() => _showActivity = v);
              _savePref('show_activity', v);
            },
          ),
        ],
      ),
    );
  }

  Widget _optionTile({
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return CheckboxListTile(
      dense: true,
      controlAffinity: ListTileControlAffinity.leading,
      title: Text(title),
      subtitle: Text(subtitle),
      value: value,
      onChanged: (v) => onChanged(v ?? false),
    );
  }

  static String _fmt(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}:'
      '${t.second.toString().padLeft(2, '0')}';
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.ctrl});

  final BleController ctrl;

  @override
  Widget build(BuildContext context) {
    final color = ctrl.connected
        ? Colors.green
        : (ctrl.connecting || ctrl.scanning ? Colors.orange : Colors.grey);
    return Card(
      child: ListTile(
        leading: Icon(Icons.bluetooth, color: color),
        title: Text(ctrl.status),
        trailing: (ctrl.connecting || ctrl.scanning)
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
      ),
    );
  }
}

class _Issue {
  const _Issue(this.text, this.severity);

  final String text;
  final Severity severity;
}

class _VitalCard extends StatelessWidget {
  const _VitalCard({
    required this.icon,
    required this.color,
    required this.label,
    required this.value,
    required this.unit,
    this.big = false,
    this.severity,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final Color color;
  final String label;
  final String value;
  final String unit;
  final bool big;
  final Severity? severity; // null = không đánh giá (ví dụ số bước)
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final sev = severity;
    Color? statusColor;
    String? statusText;
    if (sev == Severity.normal) {
      statusColor = Colors.green.shade700;
      statusText = 'Bình thường';
    } else if (sev == Severity.caution) {
      statusColor = Colors.orange.shade800;
      statusText = 'Chú ý';
    } else if (sev == Severity.danger) {
      statusColor = Colors.red;
      statusText = 'Cảnh báo';
    }
    final highlight = sev == Severity.caution || sev == Severity.danger;

    return Card(
      color: sev == Severity.danger ? Colors.red.shade50 : null,
      shape: highlight
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: statusColor!, width: 2),
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, color: color, size: 20),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                value,
                maxLines: 1,
                softWrap: false,
                style: TextStyle(
                  fontSize: big ? 44 : 30,
                  fontWeight: FontWeight.bold,
                  color: color,
                ),
              ),
            ),
            // Luôn có 1 dòng đơn vị (dù rỗng) để các ô cao bằng nhau
            Text(unit.isEmpty ? ' ' : unit),
            if (statusText != null)
              Text(
                statusText,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: statusColor,
                ),
              ),
            if (actionLabel != null && onAction != null)
              TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  minimumSize: const Size(0, 28),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: onAction,
                icon: const Icon(Icons.refresh, size: 14),
                label: Text(actionLabel!, style: const TextStyle(fontSize: 12)),
              ),
          ],
        ),
      ),
    );
  }
}