import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'browser.dart';
import 'theme.dart';

/// Все настройки приложения. Сохраняются между запусками.
class AppSettings extends ChangeNotifier {
  ThemeMode themeMode = ThemeMode.system;
  int accent = 0;
  int connections = 8;
  String? downloadDir;
  bool bgPopups = false;

  Future<void> load() async {
    final p = await SharedPreferences.getInstance();
    themeMode = ThemeMode.values[
        (p.getInt('theme') ?? 0).clamp(0, ThemeMode.values.length - 1).toInt()];
    accent = (p.getInt('accent') ?? 0).clamp(0, accentColors.length - 1).toInt();
    connections = p.getInt('connections') ?? 8;
    downloadDir = p.getString('downloadDir');
    bgPopups = await loadBackgroundPopups();
    notifyListeners();
  }

  Future<void> _write(void Function(SharedPreferences p) fn) async {
    fn(await SharedPreferences.getInstance());
  }

  void setThemeMode(ThemeMode m) {
    themeMode = m;
    notifyListeners();
    _write((p) => p.setInt('theme', m.index));
  }

  void setAccent(int i) {
    accent = i;
    notifyListeners();
    _write((p) => p.setInt('accent', i));
  }

  void setConnections(int n) {
    connections = n;
    notifyListeners();
    _write((p) => p.setInt('connections', n));
  }

  Future<void> setDownloadDir(String? dir) async {
    downloadDir = dir;
    notifyListeners();
    await _write((p) {
      if (dir == null) {
        p.remove('downloadDir');
      } else {
        p.setString('downloadDir', dir);
      }
    });
  }

  Future<void> setBgPopups(bool v) async {
    bgPopups = v;
    notifyListeners();
    await saveBackgroundPopups(v);
  }
}