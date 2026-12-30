import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Mirrors live Opus packets to the Mac only. The normal recorder owns BLE,
/// file storage and transcription even if the audio driver is unavailable.
class VirtualMicrophone extends ChangeNotifier {
  static const _channel = MethodChannel('com.anker.anker_recorder/mic');
  static const _audio = BasicMessageChannel<ByteData?>(
    'com.anker.anker_recorder/mic/opus',
    BinaryCodec(),
  );

  bool enabled = false;
  bool autoDelete = false;
  bool receiving = false;
  bool get temporaryMode => enabled && autoDelete;
  String cleanupNote = '';

  void setAutoDelete(bool value) => unawaited(_send('autoDelete', value));

  void showCleanupNote(String message) {
    if (_disposed) return;
    cleanupNote = message;
    unawaited(_send('cleanupNote', message));
    notifyListeners();
  }

  bool _disposed = false;
  int _pending = 0;
  String status = '在语音输入应用中选择 BlackHole 2ch，录音时即可收音。';
  ({bool online, bool recording, bool ready, bool paused, bool temporary, bool canSwitch})? _last;

  Future<void> initialize(Future<void> Function(bool) record) async {
    if (!Platform.isMacOS) return;
    _channel.setMethodCallHandler((call) async {
      if (_disposed) return;
      switch (call.method) {
        case 'status':
          final data = call.arguments as Map;
          enabled = data['enabled'] as bool;
          status = data['status'] as String;
          autoDelete = data['autoDelete'] == true;
          receiving = data['receiving'] == true;
          notifyListeners();
        case 'record':
          await record(call.arguments as bool);
      }
    });
    await _send('initialize');
  }

  Future<void> _send(String action, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(action, arguments);
    } on PlatformException catch (e) {
      if (_disposed) return;
      status = e.message ?? '无法连接虚拟麦克风';
      notifyListeners();
    } on MissingPluginException {
      if (_disposed) return;
      status = '此版本未包含虚拟麦克风组件';
      notifyListeners();
    }
  }

  void setEnabled(bool value) => unawaited(_send('enable', value));

  void sync({
    required bool online,
    required bool recording,
    required bool ready,
    required bool paused,
    required bool temporary,
    required bool canSwitch,
  }) {
    if (!Platform.isMacOS || _disposed) return;
    final next = (online: online, recording: recording, ready: ready, paused: paused, temporary: temporary, canSwitch: canSwitch);
    if (_last == next) return;
    _last = next;
    unawaited(_send('state', {
      'canSwitch': canSwitch,
      'online': online, 'recording': recording, 'ready': ready, 'paused': paused, 'temporary': temporary,
    }));
  }

  Future<void> feed(Uint8List packet) async {
    // Cap unacknowledged 20 ms packets so a stalled Mac never queues a backlog.
    if (!enabled || _disposed || packet.length != 160 || _pending >= 5) return;
    _pending++;
    try {
      await _audio.send(ByteData.sublistView(packet));
    } on PlatformException catch (e) {
      debugPrint('Virtual microphone: ${e.code}');
    } finally {
      _pending--;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    if (Platform.isMacOS) {
      _channel.setMethodCallHandler(null);
      unawaited(_send('detach'));
    }
    super.dispose();
  }
}
