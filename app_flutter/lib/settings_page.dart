import 'package:flutter/material.dart';

class SettingsPage extends StatefulWidget {
  final bool isDarkMode;
  final Future<void> Function(bool) onThemeChanged;
  final bool isVibrationEnabled;
  final ValueChanged<bool> onVibrationChanged;

  const SettingsPage({
    super.key,
    required this.isDarkMode,
    required this.onThemeChanged,
    required this.isVibrationEnabled,
    required this.onVibrationChanged,
  });

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late bool _isDark;
  late bool _isVibrate;

  @override
  void initState() {
    super.initState();
    _isDark = widget.isDarkMode;
    _isVibrate = widget.isVibrationEnabled;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Cài đặt hệ thống',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
        centerTitle: true,
        backgroundColor: _isDark ? const Color(0xFF1E1E2E) : Colors.white,
        iconTheme: IconThemeData(color: _isDark ? Colors.red : Colors.black),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16.0),
        children: [
          const Text(
            'Giao diện & Hiển thị',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 10),
          SwitchListTile(
            title: const Text('Bật background sáng màu'),
            subtitle: const Text('Chuyển đổi giao diện nền sáng / tối'),
            value: !_isDark, // Nếu đang tối thì switch tắt, sáng thì switch bật
            activeThumbColor: Colors.red,
            onChanged: (bool value) async {
              setState(() {
                _isDark = !value; // Đảo ngược giá trị cho DarkMode
              });
              await widget.onThemeChanged(_isDark);
            },
          ),
          const Divider(color: Colors.white10, height: 30),
          const Text(
            'Cảnh báo & Phản hồi',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 10),
          SwitchListTile(
            title: const Text('Bật/tắt rung cảnh báo'),
            subtitle: const Text('Rung thiết bị khi thông số vượt ngưỡng an toàn'),
            value: _isVibrate,
            activeThumbColor: Colors.red,
            onChanged: (bool value) {
              setState(() {
                _isVibrate = value;
              });
              widget.onVibrationChanged(_isVibrate); // Cập nhật trạng thái rung
            },
          ),
        ],
      ),
    );
  }
}