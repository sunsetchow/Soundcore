part of 'recorder_controller.dart';

/// Evidence for a single, uninterrupted take. No queue survives disconnect,
/// pause, a change of preference, another take, or process restart.
class _MicTake {
  _MicTake(this.deviceId, this.existing);
  final String deviceId;
  final Set<int> existing;
  final elapsed = Stopwatch()..start();
  int? notifiedId;
  Timer? fallback;
  bool streamed = false;
  bool received = false;
  bool stopping = false;
}

extension _MicCleanup on RecorderController {
  void _micStatusChanged() {
    final take = _micTake;
    if (take == null) return;
    if (!microphone.temporaryMode) {
      _cancelMicTake();
      notifyListeners();
    } else if (take.streamed && microphone.receiving &&
        _realtime.temporaryFileId == take.notifiedId && recording) {
      take.received = true;
    }
  }

  void _cancelMicTake() {
    if (_micTake == null) return;
    _micTake?.fallback?.cancel();
    _micTake = null;
    microphone.showCleanupNote('自动清理已取消，请查看设备录音');
    _scheduleAutoTransferMissing();
  }

  void _micRecordEvent(int status, int previous, int? id, String source) {
    if (!Platform.isMacOS) return;
    if (status == 1 && previous == 0) {
      _cancelMicTake();
      final device = activeDevice?.id;
      if (microphone.temporaryMode && connected && device != null &&
          info?.reportedRecordStatus == 0 && source != 'device_info' &&
          !realtimeState.active && !_stoppingRecording) {
        _micTake = _MicTake(device, {
          for (final file in files) file.fileId,
          ...localPathsByFileId.keys,
          ...locallyDeletedFileIds,
        });
        microphone.showCleanupNote('');
      }
    }
    final take = _micTake;
    if (take == null) return;
    if (status == 2 || (id != null && take.notifiedId != null && take.notifiedId != id)) {
      _cancelMicTake();
      return;
    }
    // A list's newest file or current transfer cursor is never proof of birth.
    if (status == 1 && source == '1A06' && id != null) {
      if (take.existing.contains(id) || (take.notifiedId == null &&
          (take.elapsed.elapsed > const Duration(seconds: 8) ||
           _realtime.state.active && _realtime.temporaryFileId != id))) {
        _cancelMicTake();
        return;
      }
      take.fallback?.cancel();
      take.notifiedId = id;
    }
    if (status != 0 || take.stopping) return;
    take.elapsed.stop();
    take.stopping = true;
    microphone.showCleanupNote('正在核对临时录音…');
    if (take.notifiedId == null || !take.streamed || !take.received ||
        source == 'device_info') {
      _cancelMicTake();
      return;
    }
    unawaited(_finishMicTake(take, take.notifiedId!));
  }

  bool _streamMicOnly(int id) {
    final take = _micTake;
    if (take == null || !microphone.temporaryMode || take.stopping ||
        !connected || !recording || take.deviceId != activeDevice?.id ||
        take.notifiedId != id) return false;
    take.streamed = true;
    return true;
  }

  bool _sameIdleTake(_MicTake take) =>
      !_disposed && identical(_micTake, take) && microphone.temporaryMode &&
      connected && _ble.isConnected && activeDevice?.id == take.deviceId &&
      !recording && _recordWireStatus == 0 && info?.recording == false &&
      _currentRecording?.fileId == take.notifiedId &&
      !_wifiExportStarting && !isWifiExportSession && !isExporting &&
      downloadingFileId == null && !_relinking;

  Future<bool> _readMicInventory(_MicTake take) async {
    if (!_sameIdleTake(take) || phase != AppPhase.ready) return false;
    final revision = _completeInventoryRevision;
    await refreshDeviceFiles();
    return _sameIdleTake(take) && revision < _completeInventoryRevision &&
        !_loadingFileListPages && errorMessage == null;
  }

  Future<void> _finishMicTake(_MicTake take, int id) async {
    var note = '未能核实临时录音，已跳过删除';
    try {
      // Allow the tail of the live stream and any stop acknowledgements to settle.
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      for (var i = 0; i < 50 && _sameIdleTake(take) &&
          (_stoppingRecording || realtimeState.active || _realtimeActive ||
           _liveProcessing || phase == AppPhase.busy || _autoTransferRunning); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (!_sameIdleTake(take) || _stoppingRecording || _liveProcessing) return;
      await _runSerializedDelete(() async {
        if (!_sameIdleTake(take) || _infoCompleter != null ||
            !await probeDeviceHealth() || !_sameIdleTake(take) ||
            info?.reportedRecordStatus != 0 || !await _readMicInventory(take)) return;
        final before = {for (final file in files) file.fileId: file};
        final file = before[id];
        if (file == null || file.durationMs <= 0 ||
            file.durationMs > take.elapsed.elapsedMilliseconds + 8000 ||
            localPathsByFileId.containsKey(id) || _liveProcessing ||
            _autoTransferRunning || phase != AppPhase.ready ||
            info?.reportedRecordStatus != 0 || !_sameIdleTake(take)) return;
        final ack = _deleteAckCompleter = Completer<bool>();
        note = '未确认清理结果，请刷新设备录音列表';
        try {
          if (!await _sendChecked(DeviceCommands.deleteFile(id), label: '正在清理临时录音…') ||
              !await ack.future.timeout(deleteAckTimeout)) return;
        } finally {
          if (identical(_deleteAckCompleter, ack)) _deleteAckCompleter = null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 300));
        if (!await _readMicInventory(take)) return;
        final after = files.map((f) => f.fileId).toSet();
        if (after.contains(id) || before.keys.any((key) => key != id && !after.contains(key))) return;
        note = '已清理本次临时录音';
      });
    } catch (error) {
      debugPrint('[Mic] Cleanup skipped: $error');
    } finally {
      if (!_disposed && identical(_micTake, take)) {
        _micTake = null;
        microphone.showCleanupNote(note);
        notifyListeners();
        _scheduleAutoTransferMissing();
      }
    }
  }
}
