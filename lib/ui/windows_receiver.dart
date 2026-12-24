import 'dart:async';
import 'dart:ui';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../core/network/udp_server.dart';
import '../core/network/stylus_event.dart';
import '../core/network/webrtc_signaler.dart';
import '../core/network/stream_quality.dart';
import '../core/network/ipv4_utils.dart';
import '../core/network/lan_discovery.dart';

class MonitorInfo {
  final int index;
  final String deviceName;
  final String friendlyName;
  final int left;
  final int top;
  final int width;
  final int height;
  final int hz;
  final bool isPrimary;

  const MonitorInfo({
    required this.index,
    required this.deviceName,
    required this.friendlyName,
    required this.left,
    required this.top,
    required this.width,
    required this.height,
    required this.hz,
    required this.isPrimary,
  });

  String get title => 'Ekran ${index + 1}${isPrimary ? ' (Ana)' : ''}';
  String get subtitle => '${width}×$height @ ${hz}Hz';
}

class WindowsReceiverScreen extends StatefulWidget {
  const WindowsReceiverScreen({super.key});

  @override
  State<WindowsReceiverScreen> createState() => _WindowsReceiverScreenState();
}

class _WindowsReceiverScreenState extends State<WindowsReceiverScreen> {
  final UdpServer _server = UdpServer(port: VirtualStylusPorts.stylusUdp);
  late final LanDiscoveryResponder _discoveryResponder;
  static const MethodChannel _channel = MethodChannel('com.virtualstylus/pen');

  // Network adapter selection & dynamic QR
  List<NetworkAdapterInfo> _adapters = const [];
  String? _selectedAdapterName;
  String _localIp = 'Ağ taranıyor...';
  bool _isScanningAdapters = false;

  // Multi-monitor selection (B5)
  List<MonitorInfo> _monitors = const [];
  String? _selectedMonitorDeviceName;
  bool _isScanningMonitors = false;

  // Video Streaming (Native HW DXGI+MF primary, WebRTC fallback)
  bool _enableScreenMirroring = true;
  bool _peerMirrorEnabled = true;
  bool _usingNativeHwStream = false;
  int _streamGeneration = 0;
  VideoCodecPreference? _activeStreamCodec;
  Timer? _handshakeStartTimer;
  StreamQualityMode _qualityMode = StreamQualityMode.balanced;
  ManualStreamSettings _manualSettings = const ManualStreamSettings();
  VideoCodecPreference _videoCodec = VideoCodecPreference.auto;
  Map<VideoCodecPreference, CodecCapability> _codecCapabilities = {};
  Map<VideoCodecPreference, CodecCapability> _tabletCodecCapabilities = {};
  int _captureSourceWidth = 1920;
  int _captureSourceHeight = 1080;
  int _pcRefreshRate = 60;
  int? _tabletRefreshRate;
  String? _captureSourceId;
  int _currentCaptureFps = 0;
  String? _connectedIp;
  int? _pingRttMs;
  String? _liveStatsSummary;
  Timer? _statsTimer;
  WebRtcSignaler? _signaler;
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;

  MonitorInfo? get _selectedMonitor {
    if (_monitors.isEmpty) return null;
    if (_selectedMonitorDeviceName != null) {
      for (final m in _monitors) {
        if (m.deviceName == _selectedMonitorDeviceName) return m;
      }
    }
    for (final m in _monitors) {
      if (m.isPrimary) return m;
    }
    return _monitors.first;
  }

  bool get _isMirroringActive => _enableScreenMirroring && _peerMirrorEnabled;

  VideoCodecPreference get _effectiveCodec =>
      _videoCodec == VideoCodecPreference.auto
          ? resolveAutoCodec(_codecCapabilities, _tabletCodecCapabilities)
          : _videoCodec;

  bool get _shouldUseNativeHwStream {
    final codec = _effectiveCodec;
    if (codec != VideoCodecPreference.h264 && codec != VideoCodecPreference.h265) {
      return false;
    }
    return _codecCapabilities[codec]?.hardware == true;
  }

  String get _sessionModeTitle =>
      _isMirroringActive ? 'Stylus + Görüntü Modu' : 'Yalnızca Stylus Modu';

  String get _sessionModeSubtitle {
    if (_connectedIp == null) {
      return _enableScreenMirroring
          ? 'Hazır • Görüntü aktarımı açık'
          : 'Hazır • Görüntü aktarımı kapalı (yalnızca kalem/dokunma)';
    }
    if (_isMirroringActive) {
      return _usingNativeHwStream
          ? 'Bağlı • Native Donanım Akışı (${_effectiveCodec.label})'
          : 'Bağlı • WebRTC Akışı (${_effectiveCodec.label})';
    }
    if (!_enableScreenMirroring && !_peerMirrorEnabled) {
      return 'Her iki tarafta görüntü aktarımı kapalı';
    }
    if (!_enableScreenMirroring) {
      return 'PC tarafında görüntü aktarımı kapalı';
    }
    return 'Tablet tarafında görüntü aktarımı kapalı';
  }

  Map<String, dynamic> _buildHwStreamArgs() {
    final cfg = _activeQualityConfig;
    int targetHeight = 0;
    if (_qualityMode == StreamQualityMode.performance) {
      targetHeight = 720;
    } else if (_qualityMode == StreamQualityMode.manual) {
      targetHeight = _manualSettings.targetHeight;
    }
    return {
      'useHevc': _effectiveCodec == VideoCodecPreference.h265,
      'targetHeight': targetHeight,
      'fps': cfg.maxFramerate,
      'maxMbps': (cfg.maxBitrateKbps / 1000).round().clamp(2, kMaxManualMbps),
      'monitorDeviceName': _selectedMonitor?.deviceName ?? '',
      'port': VirtualStylusPorts.hwVideoTcp,
    };
  }

  Future<void> _stopHwStream() async {
    _usingNativeHwStream = false;
    try {
      await _channel.invokeMethod('stopHwStream');
    } catch (_) {}
  }

  Future<void> _stopAllVideoStreaming({bool notifyPeer = false}) async {
    _streamGeneration++;
    _handshakeStartTimer?.cancel();
    _handshakeStartTimer = null;
    _activeStreamCodec = null;
    await _stopHwStream();
    _closeWebRtc();
    if (mounted) {
      setState(() {
        _liveStatsSummary = null;
      });
    } else {
      _liveStatsSummary = null;
    }
    if (notifyPeer && _connectedIp != null) {
      _signaler?.sendMessage({
        'type': 'stream_mode',
        'mode': 'stylus_only',
      });
    }
  }

  Future<void> _syncMirroringPipeline({bool forceRestart = false}) async {
    if (_connectedIp == null) return;
    _handshakeStartTimer?.cancel();
    _handshakeStartTimer = null;

    if (!_isMirroringActive) {
      await _stopAllVideoStreaming(notifyPeer: true);
      return;
    }

    final desiredHw = _shouldUseNativeHwStream;
    final desiredCodec = _effectiveCodec;

    if (!forceRestart) {
      if (desiredHw && _usingNativeHwStream && _activeStreamCodec == desiredCodec) {
        try {
          await _channel.invokeMethod('updateHwStream', _buildHwStreamArgs());
        } catch (_) {}
        return;
      }
      if (!desiredHw &&
          !_usingNativeHwStream &&
          _peerConnection != null &&
          _activeStreamCodec == desiredCodec) {
        return;
      }
    }

    await _startMirroringSession();
  }

  Future<void> _startMirroringSession() async {
    if (!_isMirroringActive || _connectedIp == null) {
      await _stopAllVideoStreaming(notifyPeer: _connectedIp != null);
      return;
    }
    final gen = ++_streamGeneration;
    final desiredCodec = _effectiveCodec;
    if (_shouldUseNativeHwStream) {
      _closeWebRtc();
      try {
        await _channel.invokeMethod('startHwStream', _buildHwStreamArgs());
        if (gen != _streamGeneration || !_isMirroringActive || _connectedIp == null) {
          await _stopHwStream();
          return;
        }
        _usingNativeHwStream = true;
        _activeStreamCodec = desiredCodec;
        if (mounted) setState(() {});
        _signaler?.sendMessage({
          'type': 'stream_mode',
          'mode': 'native_hw',
          'port': VirtualStylusPorts.hwVideoTcp,
        });
        _startStatsPolling();
        return;
      } catch (e) {
        debugPrint('Failed to start Native HW stream, falling back to WebRTC: $e');
        _usingNativeHwStream = false;
      }
    }

    await _stopHwStream();
    if (gen != _streamGeneration || !_isMirroringActive || _connectedIp == null) {
      return;
    }
    _activeStreamCodec = desiredCodec;
    if (mounted) setState(() {});
    _signaler?.sendMessage({
      'type': 'stream_mode',
      'mode': 'webrtc',
    });
    await _setupWebRtcAndSendOffer(gen);
  }

  int get _effectiveMaxHz =>
      computeEffectiveMaxHz(_pcRefreshRate, _tabletRefreshRate);

  StreamQualityConfig get _activeQualityConfig => _qualityMode.resolveConfig(
        manual: _manualSettings,
        sourceHeight: _captureSourceHeight,
        maxDisplayHz: _effectiveMaxHz,
      );

  void _detectScreenDimensions() {
    final selected = _selectedMonitor;
    if (selected != null) {
      _captureSourceWidth = selected.width;
      _captureSourceHeight = selected.height;
      return;
    }
    try {
      final views = PlatformDispatcher.instance.views;
      if (views.isNotEmpty) {
        final size = views.first.display.size;
        final w = size.width.round();
        final h = size.height.round();
        if (w > 0 && h > 0) {
          _captureSourceWidth = w;
          _captureSourceHeight = h;
        }
      }
    } catch (_) {}
  }

  Future<void> _applyTargetMonitorToNative(MonitorInfo? monitor) async {
    try {
      if (monitor == null) {
        await _channel.invokeMethod('setTargetMonitor', null);
      } else {
        await _channel.invokeMethod('setTargetMonitor', {
          'left': monitor.left,
          'top': monitor.top,
          'width': monitor.width,
          'height': monitor.height,
        });
      }
    } catch (e) {
      debugPrint('Failed to apply target monitor: $e');
    }
  }

  Future<void> _refreshMonitors({bool notifyIfConnected = false}) async {
    if (mounted) {
      setState(() => _isScanningMonitors = true);
    }
    try {
      final raw = await _channel.invokeMethod('getMonitors');
      final parsed = <MonitorInfo>[];
      if (raw is List) {
        for (final item in raw) {
          if (item is Map) {
            parsed.add(MonitorInfo(
              index: (item['index'] as num?)?.toInt() ?? parsed.length,
              deviceName: (item['deviceName'] as String?) ?? '',
              friendlyName: (item['friendlyName'] as String?) ?? '',
              left: (item['left'] as num?)?.toInt() ?? 0,
              top: (item['top'] as num?)?.toInt() ?? 0,
              width: (item['width'] as num?)?.toInt() ?? 1920,
              height: (item['height'] as num?)?.toInt() ?? 1080,
              hz: ((item['hz'] as num?)?.toInt() ?? 60)
                  .clamp(30, kMaxSupportedFps),
              isPrimary: item['isPrimary'] == true,
            ));
          }
        }
      }

      MonitorInfo? chosen;
      if (_selectedMonitorDeviceName != null) {
        for (final m in parsed) {
          if (m.deviceName == _selectedMonitorDeviceName) {
            chosen = m;
            break;
          }
        }
      }
      if (chosen == null && parsed.isNotEmpty) {
        chosen = parsed.firstWhere(
          (m) => m.isPrimary,
          orElse: () => parsed.first,
        );
      }

      if (mounted) {
        setState(() {
          _monitors = parsed;
          _selectedMonitorDeviceName = chosen?.deviceName;
          if (chosen != null) {
            _captureSourceWidth = chosen.width;
            _captureSourceHeight = chosen.height;
            _pcRefreshRate = chosen.hz;
          }
          _isScanningMonitors = false;
        });
      } else {
        _monitors = parsed;
        _selectedMonitorDeviceName = chosen?.deviceName;
        if (chosen != null) {
          _captureSourceWidth = chosen.width;
          _captureSourceHeight = chosen.height;
          _pcRefreshRate = chosen.hz;
        }
        _isScanningMonitors = false;
      }

      await _applyTargetMonitorToNative(chosen);
      if (notifyIfConnected && _connectedIp != null && chosen != null) {
        _sendCodecCapabilitiesToPeer();
        _sendMirrorStateToPeer();
      }
    } catch (e) {
      debugPrint('Failed to enumerate monitors: $e');
      if (mounted) {
        setState(() => _isScanningMonitors = false);
      }
    }
  }

  Future<void> _selectMonitor(MonitorInfo monitor) async {
    final changed = _selectedMonitorDeviceName != monitor.deviceName;
    setState(() {
      _selectedMonitorDeviceName = monitor.deviceName;
      _captureSourceWidth = monitor.width;
      _captureSourceHeight = monitor.height;
      _pcRefreshRate = monitor.hz;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('preferredMonitorDeviceName', monitor.deviceName);
    await _applyTargetMonitorToNative(monitor);

    if (changed && _connectedIp != null) {
      _sendCodecCapabilitiesToPeer();
      _sendMirrorStateToPeer();
      if (_isMirroringActive) {
        if (_usingNativeHwStream) {
          try {
            await _channel.invokeMethod('updateHwStream', _buildHwStreamArgs());
          } catch (e) {
            debugPrint('Failed to switch HW stream monitor: $e');
          }
        } else {
          await _syncMirroringPipeline(forceRestart: true);
        }
      }
    }
  }

  Future<MediaStream> _openDesktopStream(String sourceId, int fps) async {
    // flutter_webrtc's Windows FlutterScreenCapture::GetDisplayMedia reads:
    //   video.deviceId.exact      -> desktop source ID
    //   video.mandatory.frameRate -> capture FPS as a double (defaults to 30.0!)
    final mediaConstraints = <String, dynamic>{
      'audio': false,
      'video': {
        'deviceId': {'exact': sourceId},
        'mandatory': {
          'frameRate': fps.toDouble(),
        },
      },
    };
    return navigator.mediaDevices.getDisplayMedia(mediaConstraints);
  }

  Future<void> _restartCaptureForFps(int targetFps) async {
    if (_peerConnection == null || _captureSourceId == null) return;
    if (_currentCaptureFps == targetFps) return;
    try {
      final newStream = await _openDesktopStream(_captureSourceId!, targetFps);
      final newTracks = newStream.getVideoTracks();
      if (newTracks.isEmpty) {
        await newStream.dispose();
        return;
      }
      final newTrack = newTracks.first;
      final senders = await _peerConnection!.getSenders();
      for (final sender in senders) {
        if (sender.track?.kind == 'video') {
          await sender.replaceTrack(newTrack);
        }
      }
      final oldStream = _localStream;
      _localStream = newStream;
      _currentCaptureFps = targetFps;
      oldStream?.getTracks().forEach((track) => track.stop());
      await oldStream?.dispose();
    } catch (e) {
      debugPrint('Failed to restart capture at $targetFps FPS: $e');
    }
  }

  @override
  void initState() {
    super.initState();
    _detectScreenDimensions();
    _discoveryResponder = LanDiscoveryResponder(
      port: VirtualStylusPorts.discoveryUdp,
      getPreferredIp: () => _localIp,
      getAllIps: () => _adapters.map((a) => a.ip).toList(),
      getMirrorEnabled: () => _enableScreenMirroring,
      getIsBusy: () => _connectedIp != null,
    );
    _initAll();
  }

  Future<void> _initAll() async {
    await _loadPrefs();
    await _refreshMonitors();
    _detectCodecCapabilities();
    await _initServer();
    await _startSignalingServer();
    await _discoveryResponder.start();
  }

  Future<void> _refreshNetworkAdapters() async {
    if (mounted) {
      setState(() => _isScanningAdapters = true);
    }
    try {
      final adapters = await listLocalIpv4Adapters();
      NetworkAdapterInfo? chosen;
      if (_selectedAdapterName != null) {
        for (final a in adapters) {
          if (a.name == _selectedAdapterName) {
            chosen = a;
            break;
          }
        }
      }
      chosen ??= adapters.isNotEmpty ? adapters.first : null;

      if (mounted) {
        setState(() {
          _adapters = adapters;
          _selectedAdapterName = chosen?.name;
          _localIp = chosen?.ip ?? 'Ağ bağdaştırıcısı bulunamadı';
          _isScanningAdapters = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _localIp = 'Ağ tarama hatası: $e';
          _isScanningAdapters = false;
        });
      }
    }
  }

  Future<void> _selectAdapter(NetworkAdapterInfo adapter) async {
    setState(() {
      _selectedAdapterName = adapter.name;
      _localIp = adapter.ip;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('preferredAdapterName', adapter.name);
  }

  Future<void> _detectCodecCapabilities() async {
    if (_selectedMonitor == null) {
      try {
        final hz = await _channel.invokeMethod<int>('getDisplayRefreshRate');
        if (hz != null && hz >= 30) {
          _pcRefreshRate = hz.clamp(30, kMaxSupportedFps);
        }
      } catch (_) {}
    }

    Map<String, bool> hwMap = {};
    Map<String, List<String>> engineMap = {};
    try {
      final raw = await _channel.invokeMethod('getHardwareEncoders');
      if (raw is Map) {
        for (final entry in raw.entries) {
          final key = entry.key.toString();
          if (key == 'details' && entry.value is Map) {
            final details = entry.value as Map;
            for (final dEntry in details.entries) {
              if (dEntry.value is List) {
                engineMap[dEntry.key.toString()] =
                    (dEntry.value as List).map((e) => e.toString()).toList();
              }
            }
          } else {
            hwMap[key] = entry.value == true;
          }
        }
      }
    } catch (e) {
      debugPrint('Failed to query hardware encoders: $e');
    }

    final webrtcSupported = await probeWebRtcVideoCodecs();
    final caps = <VideoCodecPreference, CodecCapability>{};
    for (final codec in VideoCodecPreference.values) {
      if (codec == VideoCodecPreference.auto) continue;
      final isHw = hwMap[codec.name] == true;
      // Native DXGI+MediaFoundation streamer supports H264 and H265 (HEVC)
      // directly in hardware even when libwebrtc doesn't expose H265.
      final nativeHwSupported = isHw &&
          (codec == VideoCodecPreference.h264 ||
              codec == VideoCodecPreference.h265);
      caps[codec] = CodecCapability(
        supported: webrtcSupported.contains(codec) || nativeHwSupported,
        hardware: isHw,
        engines: engineMap[codec.name] ?? const [],
      );
    }

    if (mounted) {
      setState(() {
        _codecCapabilities = caps;
      });
    } else {
      _codecCapabilities = caps;
    }

    if (_connectedIp != null) {
      _sendCodecCapabilitiesToPeer();
      await _syncMirroringPipeline();
    }
  }

  void _sendCodecCapabilitiesToPeer() {
    if (_signaler == null || _codecCapabilities.isEmpty) return;
    _detectScreenDimensions();
    final serialized = <String, dynamic>{};
    for (final entry in _codecCapabilities.entries) {
      serialized[entry.key.name] = entry.value.toMap();
    }
    _signaler?.sendMessage({
      'type': 'codec_capabilities',
      'codec': _videoCodec.name,
      'pcHz': _pcRefreshRate,
      'pcWidth': _captureSourceWidth,
      'pcHeight': _captureSourceHeight,
      'mirrorEnabled': _enableScreenMirroring,
      'capabilities': serialized,
    });
  }

  void _sendMirrorStateToPeer() {
    _detectScreenDimensions();
    _signaler?.sendMessage({
      'type': 'mirror_state',
      'enabled': _enableScreenMirroring,
      'pcWidth': _captureSourceWidth,
      'pcHeight': _captureSourceHeight,
    });
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final savedMode = prefs.getString('streamQualityMode');
    final savedCodec = prefs.getString('videoCodecPreference');
    final savedHeight = prefs.getInt('manualTargetHeight') ?? 1080;
    final savedFps = prefs.getInt('manualFps') ?? 60;
    final savedMbps = prefs.getInt('manualMaxMbps') ?? 25;
    final savedMirror = prefs.getBool('enableScreenMirroring') ?? true;
    final savedAdapter = prefs.getString('preferredAdapterName');
    final savedMonitor = prefs.getString('preferredMonitorDeviceName');
    if (mounted) {
      setState(() {
        _enableScreenMirroring = savedMirror;
        _selectedAdapterName = savedAdapter;
        _selectedMonitorDeviceName = savedMonitor;
        _qualityMode = streamQualityModeFromName(savedMode);
        _videoCodec = videoCodecPreferenceFromName(savedCodec);
        _manualSettings = ManualStreamSettings(
          targetHeight: savedHeight < 0 ? 0 : savedHeight,
          fps: savedFps.clamp(15, kMaxSupportedFps),
          maxMbps: savedMbps.clamp(2, kMaxManualMbps),
        );
      });
    }
  }

  Future<void> _setVideoCodec(
    VideoCodecPreference codec, {
    bool notifyPeer = true,
  }) async {
    final changed = _videoCodec != codec;
    if (mounted) {
      setState(() {
        _videoCodec = codec;
      });
    } else {
      _videoCodec = codec;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('videoCodecPreference', codec.name);

    if (notifyPeer && _connectedIp != null) {
      _signaler?.sendMessage({
        'type': 'codec_mode',
        'codec': codec.name,
      });
    }

    if (changed && _connectedIp != null && _isMirroringActive) {
      if (_shouldUseNativeHwStream && _usingNativeHwStream) {
        _activeStreamCodec = _effectiveCodec;
        try {
          await _channel.invokeMethod('updateHwStream', _buildHwStreamArgs());
        } catch (e) {
          debugPrint('Failed to update HW stream codec: $e');
        }
      } else {
        await _startMirroringSession();
      }
    }
  }

  Future<void> _setQualityMode(
    StreamQualityMode mode, {
    ManualStreamSettings? manual,
    bool notifyPeer = true,
  }) async {
    final nextManual = manual ?? _manualSettings;
    if (mounted) {
      setState(() {
        _qualityMode = mode;
        _manualSettings = nextManual;
      });
    } else {
      _qualityMode = mode;
      _manualSettings = nextManual;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('streamQualityMode', mode.name);
    await prefs.setInt('manualTargetHeight', nextManual.targetHeight);
    await prefs.setInt('manualFps', nextManual.fps);
    await prefs.setInt('manualMaxMbps', nextManual.maxMbps);

    if (_isMirroringActive && _usingNativeHwStream) {
      try {
        await _channel.invokeMethod('updateHwStream', _buildHwStreamArgs());
      } catch (e) {
        debugPrint('Failed to update HW stream quality: $e');
      }
    } else if (_isMirroringActive && _peerConnection != null) {
      final cfg = _activeQualityConfig;
      if (cfg.maxFramerate != _currentCaptureFps) {
        await _restartCaptureForFps(cfg.maxFramerate);
      }
      await applyVideoSenderParameters(_peerConnection!, cfg);
    }

    if (notifyPeer && _connectedIp != null) {
      _signaler?.sendMessage({
        'type': 'quality_mode',
        'mode': mode.name,
        'manual': nextManual.toMap(),
      });
    }
  }

  Future<void> _initServer() async {
    await _refreshNetworkAdapters();
    try {
      await _server.start();
      _server.events.listen((event) {
        _injectEvent(event);
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _localIp = 'UDP Hatası: $e';
        });
      }
    }
  }

  Future<void> _injectEvent(StylusEvent event) async {
    try {
      await _channel.invokeMethod('injectPenEvent', {
        'action': event.action.index,
        'kind': event.kind.index,
        'x': event.x,
        'y': event.y,
        'pressure': event.pressure,
        'pointerId': event.pointerId,
        'activeTouchMask': event.activeTouchMask,
        'sequence': event.sequence,
        'penButtons': event.penButtons,
        'tiltX': event.tiltX,
        'tiltY': event.tiltY,
      });
    } catch (e) {
      debugPrint("Failed to inject event: $e");
    }
  }

  Future<void> _clearTouches() async {
    try {
      await _channel.invokeMethod('clearTouches');
    } catch (e) {
      debugPrint("Failed to clear touches: $e");
    }
  }

  Future<void> _toggleScreenMirroring(bool value) async {
    setState(() {
      _enableScreenMirroring = value;
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('enableScreenMirroring', value);

    // Keep TCP 4001 control connection alive! Only toggle video streaming and
    // sync the active mode (Stylus Only vs Stylus + Görüntü) with Android.
    if (_connectedIp != null) {
      _sendMirrorStateToPeer();
      await _syncMirroringPipeline();
    }
  }

  Future<void> _startSignalingServer() async {
    _signaler?.stop();
    _signaler = WebRtcSignaler(
      port: VirtualStylusPorts.controlTcp,
      onConnect: (ip) {
        _clearTouches();
        _handshakeStartTimer?.cancel();
        _streamGeneration++;
        setState(() {
          _connectedIp = ip;
          _pingRttMs = null;
          _peerMirrorEnabled = true;
        });
        _server.lockedIp = ip;
        _sendCodecCapabilitiesToPeer();
        _sendMirrorStateToPeer();

        // Wait briefly for Android's mirror_state & tablet_codec_capabilities
        // handshake (~10ms on LAN) before starting any video pipeline.
        if (_enableScreenMirroring) {
          _handshakeStartTimer = Timer(const Duration(milliseconds: 450), () {
            if (_connectedIp != null) {
              _syncMirroringPipeline();
            }
          });
        } else {
          _stopAllVideoStreaming(notifyPeer: true);
        }
      },
      onDisconnect: () {
        _streamGeneration++;
        _handshakeStartTimer?.cancel();
        _handshakeStartTimer = null;
        _clearTouches();
        _stopHwStream();
        _activeStreamCodec = null;
        setState(() {
          _connectedIp = null;
          _pingRttMs = null;
          _peerMirrorEnabled = true;
          _tabletCodecCapabilities = {};
          _tabletRefreshRate = null;
          _liveStatsSummary = null;
        });
        _server.lockedIp = null;
        _closeWebRtc();
      },
      onPingRtt: (rtt) {
        if (mounted) {
          setState(() => _pingRttMs = rtt);
        }
      },
      onMessage: _handleSignalingMessage,
    );
    await _signaler!.startServer();
  }

  void _stopSignalingServer() {
    _streamGeneration++;
    _handshakeStartTimer?.cancel();
    _handshakeStartTimer = null;
    _signaler?.stop();
    _signaler = null;
    _stopHwStream();
    _closeWebRtc();
  }

  Future<void> _setupWebRtcAndSendOffer(int generation) async {
    bool isStale() =>
        generation != _streamGeneration ||
        !_isMirroringActive ||
        _connectedIp == null;

    if (isStale()) return;

    _isRemoteSet = false;
    _remoteCandidates.clear();

    final configuration = {
      "iceServers": [], // P2P local network, no stun needed
      "sdpSemantics": "unified-plan",
    };

    final pc = await createPeerConnection(configuration);
    if (isStale()) {
      await pc.close();
      return;
    }
    _peerConnection = pc;

    pc.onIceCandidate = (candidate) {
      if (isStale()) return;
      _signaler?.sendMessage({
        'type': 'candidate',
        'candidate': candidate.candidate,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
    };

    // Get screen stream
    try {
      _detectScreenDimensions();
      final sources = await desktopCapturer.getSources(types: [SourceType.Screen]);
      if (isStale()) {
        _closeWebRtc();
        return;
      }
      if (sources.isNotEmpty) {
        DesktopCapturerSource source = sources.first;
        final selected = _selectedMonitor;
        if (selected != null && sources.length > 1) {
          final devLower = selected.deviceName.toLowerCase();
          final byName = sources.where((s) {
            final n = s.name.toLowerCase();
            final id = s.id.toLowerCase();
            return (devLower.isNotEmpty &&
                    (n.contains(devLower) || id.contains(devLower))) ||
                n.contains('screen ${selected.index + 1}') ||
                n.contains('display ${selected.index + 1}');
          });
          if (byName.isNotEmpty) {
            source = byName.first;
          } else if (selected.index >= 0 && selected.index < sources.length) {
            source = sources[selected.index];
          }
        }
        _captureSourceId = source.id;
        final cfg = _activeQualityConfig;
        final stream = await _openDesktopStream(source.id, cfg.maxFramerate);
        if (isStale()) {
          for (final track in stream.getTracks()) {
            track.stop();
          }
          await stream.dispose();
          _closeWebRtc();
          return;
        }
        _localStream = stream;
        _currentCaptureFps = cfg.maxFramerate;

        for (final track in stream.getTracks()) {
          await pc.addTrack(track, stream);
        }

        final resolvedCfg = _activeQualityConfig;
        await applyVideoSenderParameters(pc, resolvedCfg);

        final RTCSessionDescription rawOffer = await pc.createOffer();
        if (isStale()) {
          _closeWebRtc();
          return;
        }
        final optimizedSdp = optimizeVideoSdp(
          rawOffer.sdp ?? '',
          resolvedCfg,
          codecPreference: _effectiveCodec,
        );
        final offer = RTCSessionDescription(optimizedSdp, rawOffer.type);
        await pc.setLocalDescription(offer);
        if (isStale()) {
          _closeWebRtc();
          return;
        }

        _signaler?.sendMessage({
          'type': 'offer',
          'sdp': offer.sdp,
        });
      }
    } catch (e) {
      debugPrint("Error capturing screen: $e");
    }
  }

  List<RTCIceCandidate> _remoteCandidates = [];
  bool _isRemoteSet = false;

  void _startStatsPolling() {
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_usingNativeHwStream) {
        try {
          final raw = await _channel.invokeMethod('getHwStreamStats');
          if (raw is Map && mounted) {
            final fps = (raw['fps'] as num?)?.toDouble() ?? 0.0;
            final w = (raw['width'] as num?)?.toInt() ?? 0;
            final h = (raw['height'] as num?)?.toInt() ?? 0;
            final hevc = raw['hevc'] == true;
            final encMs = (raw['encodeMs'] as num?)?.toDouble() ?? 0.0;
            final mbps = (raw['mbps'] as num?)?.toDouble() ?? 0.0;
            final codecLabel = hevc ? 'H265 HW' : 'H264 HW';
            setState(() {
              _liveStatsSummary =
                  '${fps.round()} fps • ${w}x$h • $codecLabel • ${encMs.toStringAsFixed(1)}ms enc • ${mbps.toStringAsFixed(1)} Mbps';
            });
          }
        } catch (_) {}
        return;
      }
      final pc = _peerConnection;
      if (pc == null) return;
      final summary = await readVideoStatsSummary(pc, inbound: false);
      if (mounted && summary != null) {
        setState(() => _liveStatsSummary = summary);
      }
    });
  }

  void _handleSignalingMessage(Map<String, dynamic> message) async {
    final type = message['type'];
    if (type == 'mirror_state') {
      final enabled = message['enabled'] == true;
      if (mounted) {
        setState(() {
          _peerMirrorEnabled = enabled;
        });
      } else {
        _peerMirrorEnabled = enabled;
      }
      // If we already have tablet capabilities (or tablet turned mirror off),
      // apply immediately without waiting for the handshake timer.
      if (!enabled || _tabletCodecCapabilities.isNotEmpty) {
        await _syncMirroringPipeline();
      }
      return;
    }
    if (type == 'quality_mode') {
      final mode = streamQualityModeFromName(message['mode'] as String?);
      final manualMap = message['manual'] is Map
          ? Map<String, dynamic>.from(message['manual'] as Map)
          : null;
      await _setQualityMode(
        mode,
        manual: manualMap != null ? ManualStreamSettings.fromMap(manualMap) : null,
        notifyPeer: false,
      );
      return;
    }
    if (type == 'codec_mode') {
      final codec = videoCodecPreferenceFromName(message['codec'] as String?);
      await _setVideoCodec(codec, notifyPeer: false);
      return;
    }
    if (type == 'tablet_codec_capabilities') {
      final rawCaps = message['capabilities'];
      final parsed = <VideoCodecPreference, CodecCapability>{};
      if (rawCaps is Map) {
        for (final entry in rawCaps.entries) {
          final pref = videoCodecPreferenceFromName(entry.key.toString());
          if (pref == VideoCodecPreference.auto) continue;
          if (entry.value is Map) {
            parsed[pref] = CodecCapability.fromMap(entry.value as Map);
          }
        }
      }
      final tabHz = (message['tabletHz'] as num?)?.toInt();
      final peerMirror = message['mirrorEnabled'];
      if (mounted) {
        setState(() {
          _tabletCodecCapabilities = parsed;
          if (tabHz != null && tabHz >= 30) {
            _tabletRefreshRate = tabHz.clamp(30, kMaxSupportedFps);
          }
          if (peerMirror is bool) {
            _peerMirrorEnabled = peerMirror;
          }
        });
      } else {
        _tabletCodecCapabilities = parsed;
        if (tabHz != null && tabHz >= 30) {
          _tabletRefreshRate = tabHz.clamp(30, kMaxSupportedFps);
        }
        if (peerMirror is bool) {
          _peerMirrorEnabled = peerMirror;
        }
      }
      // Re-evaluate pipeline now that BOTH PC and Tablet capabilities & Hz are known
      // (switches immediately to Native HW H264/H265 instead of software VP8).
      await _syncMirroringPipeline();
      return;
    }

    if (!_isMirroringActive || _peerConnection == null) return;

    if (type == 'answer') {
      final resolvedCfg = _activeQualityConfig;
      final optimizedAnswerSdp = optimizeVideoSdp(
        (message['sdp'] as String?) ?? '',
        resolvedCfg,
        codecPreference: _effectiveCodec,
      );
      await _peerConnection!.setRemoteDescription(
        RTCSessionDescription(optimizedAnswerSdp, type),
      );
      _isRemoteSet = true;
      for (var cand in _remoteCandidates) {
        await _peerConnection!.addCandidate(cand);
      }
      _remoteCandidates.clear();
      // Ensure capture FPS matches the latest synced mode (handles race when
      // Android sends quality_mode while initial offer is still being created).
      if (_activeQualityConfig.maxFramerate != _currentCaptureFps) {
        await _restartCaptureForFps(_activeQualityConfig.maxFramerate);
      }
      await applyVideoSenderParameters(_peerConnection!, _activeQualityConfig);
      _startStatsPolling();
    } else if (type == 'candidate') {
      final cand = RTCIceCandidate(message['candidate'], message['sdpMid'], message['sdpMLineIndex']);
      if (_isRemoteSet) {
        await _peerConnection!.addCandidate(cand);
      } else {
        _remoteCandidates.add(cand);
      }
    }
  }

  void _closeWebRtc() {
    _statsTimer?.cancel();
    _statsTimer = null;
    _localStream?.getTracks().forEach((track) => track.stop());
    _localStream?.dispose();
    _localStream = null;
    _currentCaptureFps = 0;
    _peerConnection?.close();
    _peerConnection = null;
  }

  @override
  void dispose() {
    _handshakeStartTimer?.cancel();
    _discoveryResponder.stop();
    _clearTouches();
    _stopSignalingServer();
    _server.stop();
    super.dispose();
  }

  Widget _buildGlassCard({required Widget child, EdgeInsetsGeometry? padding}) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
        child: Container(
          padding: padding ?? const EdgeInsets.all(32),
          decoration: BoxDecoration(
            color: Colors.white.withOpacity(0.05),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: Colors.white.withOpacity(0.1)),
            boxShadow: [
              BoxShadow(color: Colors.black.withOpacity(0.2), blurRadius: 30, offset: const Offset(0, 10))
            ],
          ),
          child: child,
        ),
      ),
    );
  }

  Color _pingColor(int ms) {
    if (ms <= 15) return Colors.greenAccent;
    if (ms <= 45) return Colors.amberAccent;
    return Colors.redAccent;
  }

  Widget _buildModeBadge() {
    final activeMirror = _isMirroringActive;
    final accent = _connectedIp == null
        ? (_enableScreenMirroring ? Colors.blueAccent : Colors.amberAccent)
        : (activeMirror ? Colors.greenAccent : Colors.amberAccent);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: accent.withOpacity(0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: accent.withOpacity(0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            activeMirror ? Icons.cast_connected : Icons.edit_outlined,
            color: accent,
            size: 20,
          ),
          const SizedBox(width: 10),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                _sessionModeTitle,
                style: TextStyle(
                  color: accent,
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                _sessionModeSubtitle,
                style: const TextStyle(
                  color: Colors.white70,
                  fontSize: 11,
                ),
              ),
            ],
          ),
          if (_connectedIp != null && _pingRttMs != null) ...[
            const SizedBox(width: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: _pingColor(_pingRttMs!).withOpacity(0.16),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: _pingColor(_pingRttMs!).withOpacity(0.45),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.speed,
                    size: 13,
                    color: _pingColor(_pingRttMs!),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    '${_pingRttMs!} ms',
                    style: TextStyle(
                      color: _pingColor(_pingRttMs!),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildAdapterSelector() {
    return Container(
      width: 400,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.28),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withOpacity(0.08)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.lan_outlined, color: Colors.blueAccent, size: 16),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Ağ Bağdaştırıcıları (QR seçilen IP\'ye göre güncellenir)',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                onPressed: _isScanningAdapters ? null : _refreshNetworkAdapters,
                icon: _isScanningAdapters
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 18, color: Colors.blueAccent),
                tooltip: 'Ağ bağdaştırıcılarını yenile',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (_adapters.isEmpty)
            const Text(
              'Aktif IPv4 ağ bağdaştırıcısı bulunamadı.',
              style: TextStyle(color: Colors.white38, fontSize: 12),
            )
          else
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 165),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _adapters.length,
                separatorBuilder: (_, __) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  final adapter = _adapters[index];
                  final selected = adapter.ip == _localIp &&
                      adapter.name == _selectedAdapterName;
                  return InkWell(
                    onTap: () => _selectAdapter(adapter),
                    borderRadius: BorderRadius.circular(10),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? Colors.blueAccent.withOpacity(0.22)
                            : Colors.white.withOpacity(0.04),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: selected
                              ? Colors.blueAccent
                              : Colors.white.withOpacity(0.08),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            selected
                                ? Icons.radio_button_checked
                                : Icons.radio_button_off,
                            size: 16,
                            color: selected ? Colors.blueAccent : Colors.white38,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              adapter.displayLabel,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: adapter.isVirtual
                                    ? Colors.white54
                                    : Colors.white,
                                fontSize: 12,
                                fontWeight: selected
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            adapter.ip,
                            style: TextStyle(
                              color: selected
                                  ? Colors.lightBlueAccent
                                  : Colors.white70,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMonitorSelector() {
    if (_monitors.isEmpty) return const SizedBox.shrink();
    return Container(
      width: 400,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.28),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white.withOpacity(0.08)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.monitor, color: Colors.blueAccent, size: 16),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _monitors.length > 1
                      ? 'Hedef Monitör (Kalem + Yayın ekranı)'
                      : 'Aktif Monitör',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                onPressed: _isScanningMonitors
                    ? null
                    : () => _refreshMonitors(notifyIfConnected: true),
                icon: _isScanningMonitors
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 18, color: Colors.blueAccent),
                tooltip: 'Monitörleri yenile',
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _monitors.map((m) {
              final selected = m.deviceName == _selectedMonitor?.deviceName;
              return InkWell(
                onTap: () => _selectMonitor(m),
                borderRadius: BorderRadius.circular(10),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: selected
                        ? Colors.blueAccent.withOpacity(0.22)
                        : Colors.white.withOpacity(0.04),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: selected
                          ? Colors.blueAccent
                          : Colors.white.withOpacity(0.08),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        selected
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        size: 15,
                        color: selected ? Colors.blueAccent : Colors.white38,
                      ),
                      const SizedBox(width: 6),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            m.title,
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: selected
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                            ),
                          ),
                          Text(
                            m.subtitle,
                            style: TextStyle(
                              color: selected
                                  ? Colors.lightBlueAccent
                                  : Colors.white54,
                              fontSize: 10,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final validLocalIp = isValidIpv4(_localIp);
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF0F172A), Color(0xFF1E1B4B), Color(0xFF000000)],
          ),
        ),
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 16),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                _buildGlassCard(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.blueAccent.withOpacity(0.1),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.wifi_tethering, size: 56, color: Colors.blueAccent),
                      ),
                      const SizedBox(height: 18),
                      const Text(
                        'VirtualStylus',
                        style: TextStyle(color: Colors.white, fontSize: 34, fontWeight: FontWeight.w800, letterSpacing: 1.2),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        _connectedIp != null
                            ? 'Cihaz güvenli şekilde bağlandı.'
                            : 'Sunucu çalışıyor ve bağlantıya hazır',
                        style: TextStyle(color: _connectedIp != null ? Colors.greenAccent : Colors.white60, fontSize: 15),
                      ),
                      const SizedBox(height: 14),
                      _buildModeBadge(),
                      const SizedBox(height: 22),

                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
                        decoration: BoxDecoration(
                          color: _connectedIp != null ? Colors.green.withOpacity(0.2) : Colors.black.withOpacity(0.3),
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: _connectedIp != null ? Colors.green.withOpacity(0.5) : Colors.blueAccent.withOpacity(0.3), width: 1),
                        ),
                        child: Column(
                          children: [
                            Text(
                              _connectedIp != null
                                  ? 'BAĞLI CİHAZ IP ADRESİ'
                                  : (_selectedAdapterName != null
                                      ? 'SEÇİLİ AĞ • $_selectedAdapterName'
                                      : 'YEREL IP ADRESİ'),
                              style: TextStyle(
                                color: _connectedIp != null ? Colors.greenAccent : Colors.blueAccent,
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                letterSpacing: 1.5,
                              ),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              _connectedIp ?? _localIp,
                              style: const TextStyle(color: Colors.white, fontSize: 38, fontWeight: FontWeight.w300, letterSpacing: 2.5),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 20),

                      if (_connectedIp == null) ...[
                        _buildAdapterSelector(),
                        if (validLocalIp) ...[
                          const SizedBox(height: 20),
                          Container(
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(20),
                              boxShadow: [
                                BoxShadow(color: Colors.blueAccent.withOpacity(0.2), blurRadius: 20, spreadRadius: 5)
                              ],
                            ),
                            child: QrImageView(
                              key: ValueKey(_localIp),
                              data: _localIp,
                              version: QrVersions.auto,
                              size: 170.0,
                              eyeStyle: const QrEyeStyle(eyeShape: QrEyeShape.square, color: Colors.black87),
                              dataModuleStyle: const QrDataModuleStyle(dataModuleShape: QrDataModuleShape.circle, color: Colors.black87),
                            ),
                          ),
                        ],
                      ],

                      if (_connectedIp != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 20.0),
                          child: Icon(
                            _isMirroringActive ? Icons.check_circle_outline : Icons.draw_outlined,
                            size: 86,
                            color: _isMirroringActive ? Colors.greenAccent : Colors.amberAccent,
                          ),
                        ),

                      if (_monitors.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        _buildMonitorSelector(),
                      ],

                      const SizedBox(height: 20),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Switch(
                            value: _enableScreenMirroring,
                            onChanged: _toggleScreenMirroring,
                            activeColor: Colors.blueAccent,
                            activeTrackColor: Colors.blueAccent.withOpacity(0.3),
                            inactiveThumbColor: Colors.white54,
                            inactiveTrackColor: Colors.black45,
                          ),
                          const SizedBox(width: 12),
                          const Text(
                            'Ekran Görüntü Aktarımı',
                            style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w500),
                          ),
                        ],
                      ),
                      if (_enableScreenMirroring) ...[
                        const SizedBox(height: 16),
                        Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            color: Colors.black.withOpacity(0.35),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: Colors.white.withOpacity(0.08)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: StreamQualityMode.values.map((mode) {
                              final selected = _qualityMode == mode;
                              return Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 2),
                                child: InkWell(
                                  onTap: () => _setQualityMode(mode),
                                  borderRadius: BorderRadius.circular(10),
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 160),
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                    decoration: BoxDecoration(
                                      color: selected ? Colors.blueAccent : Colors.transparent,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Text(
                                      mode.config.label,
                                      style: TextStyle(
                                        color: selected ? Colors.white : Colors.white60,
                                        fontSize: 13,
                                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            }).toList(),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _activeQualityConfig.description,
                          style: const TextStyle(color: Colors.white38, fontSize: 12),
                        ),
                        if (_qualityMode == StreamQualityMode.manual) ...[
                          const SizedBox(height: 14),
                          Container(
                            width: 360,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: Colors.black.withOpacity(0.3),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: Colors.white.withOpacity(0.08)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text(
                                  'Resolution',
                                  style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: kManualResolutionHeights.map((h) {
                                    final selected = _manualSettings.targetHeight == h;
                                    final label = h == 0 ? 'Native' : '${h}p';
                                    return ChoiceChip(
                                      label: Text(label, style: const TextStyle(fontSize: 12)),
                                      selected: selected,
                                      selectedColor: Colors.blueAccent,
                                      backgroundColor: Colors.white.withOpacity(0.08),
                                      labelStyle: TextStyle(color: selected ? Colors.white : Colors.white70),
                                      side: BorderSide.none,
                                      visualDensity: VisualDensity.compact,
                                      onSelected: (_) => _setQualityMode(
                                        StreamQualityMode.manual,
                                        manual: _manualSettings.copyWith(targetHeight: h),
                                      ),
                                    );
                                  }).toList(),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _tabletRefreshRate != null
                                      ? 'FPS (PC: ${_pcRefreshRate}Hz • Tab: ${_tabletRefreshRate}Hz)'
                                      : 'FPS (PC: ${_pcRefreshRate}Hz)',
                                  style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                                const SizedBox(height: 6),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: buildFpsOptionsForMaxHz(_effectiveMaxHz).map((fps) {
                                    final selected = _manualSettings.fps == fps;
                                    return ChoiceChip(
                                      label: Text('$fps', style: const TextStyle(fontSize: 12)),
                                      selected: selected,
                                      selectedColor: Colors.blueAccent,
                                      backgroundColor: Colors.white.withOpacity(0.08),
                                      labelStyle: TextStyle(color: selected ? Colors.white : Colors.white70),
                                      side: BorderSide.none,
                                      visualDensity: VisualDensity.compact,
                                      onSelected: (_) => _setQualityMode(
                                        StreamQualityMode.manual,
                                        manual: _manualSettings.copyWith(fps: fps),
                                      ),
                                    );
                                  }).toList(),
                                ),
                                const SizedBox(height: 12),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    const Text(
                                      'Bitrate',
                                      style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600),
                                    ),
                                    Text(
                                      '${_manualSettings.maxMbps} Mbps',
                                      style: const TextStyle(color: Colors.blueAccent, fontSize: 12, fontWeight: FontWeight.bold),
                                    ),
                                  ],
                                ),
                                Slider(
                                  value: _manualSettings.maxMbps.toDouble().clamp(2.0, kMaxManualMbps.toDouble()),
                                  min: 2,
                                  max: kMaxManualMbps.toDouble(),
                                  divisions: kMaxManualMbps - 2,
                                  activeColor: Colors.blueAccent,
                                  inactiveColor: Colors.white24,
                                  onChanged: (val) => _setQualityMode(
                                    StreamQualityMode.manual,
                                    manual: _manualSettings.copyWith(maxMbps: val.round()),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 16),
                        const Text(
                          'Video Codec (PC Enc • Tablet Dec)',
                          style: TextStyle(color: Colors.white54, fontSize: 12, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          alignment: WrapAlignment.center,
                          children: VideoCodecPreference.values.map((codec) {
                            final selected = _videoCodec == codec;
                            final pcCap = _codecCapabilities[codec];
                            final tabCap = _tabletCodecCapabilities[codec];
                            final isAuto = codec == VideoCodecPreference.auto;
                            final pcSupported = isAuto || (pcCap?.supported ?? true);
                            final tabSupported = isAuto || (tabCap?.supported ?? true);
                            final supported = pcSupported && tabSupported;
                            final bothHw = !isAuto &&
                                (pcCap?.supported == true && pcCap?.hardware == true) &&
                                (tabCap?.supported == true && tabCap?.hardware == true);

                            Widget buildSideBadge(String prefix, CodecCapability? cap) {
                              final text = cap == null ? '$prefix:...' : '$prefix:${cap.badge}';
                              final color = cap == null
                                  ? Colors.white38
                                  : (!cap.supported
                                      ? Colors.white24
                                      : (cap.hardware ? Colors.greenAccent : Colors.amberAccent));
                              return Container(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                decoration: BoxDecoration(
                                  color: selected
                                      ? Colors.black.withOpacity(0.25)
                                      : color.withOpacity(0.15),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  text,
                                  style: TextStyle(
                                    color: selected ? Colors.white : color,
                                    fontSize: 9,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              );
                            }

                            return InkWell(
                              onTap: supported ? () => _setVideoCodec(codec) : null,
                              borderRadius: BorderRadius.circular(10),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 160),
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                                decoration: BoxDecoration(
                                  color: selected
                                      ? Colors.blueAccent
                                      : Colors.black.withOpacity(supported ? 0.35 : 0.18),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: selected
                                        ? Colors.blueAccent
                                        : (bothHw
                                            ? Colors.greenAccent.withOpacity(0.55)
                                            : Colors.white.withOpacity(supported ? 0.1 : 0.04)),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      codec.label,
                                      style: TextStyle(
                                        color: !supported
                                            ? Colors.white30
                                            : (selected ? Colors.white : Colors.white70),
                                        fontSize: 12,
                                        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                      ),
                                    ),
                                    if (!isAuto) ...[
                                      const SizedBox(width: 5),
                                      buildSideBadge('PC', pcCap),
                                      if (_tabletCodecCapabilities.isNotEmpty) ...[
                                        const SizedBox(width: 3),
                                        buildSideBadge('Tab', tabCap),
                                      ],
                                    ],
                                  ],
                                ),
                              ),
                            );
                          }).toList(),
                        ),
                        if (_codecCapabilities.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Container(
                            width: 380,
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: Colors.black.withOpacity(0.25),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: Colors.white.withOpacity(0.06)),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'PC HW: ${formatDetectedHardwareSummary(_codecCapabilities)}',
                                  style: const TextStyle(color: Colors.white60, fontSize: 11),
                                ),
                                if (_tabletCodecCapabilities.isNotEmpty) ...[
                                  const SizedBox(height: 3),
                                  Text(
                                    'Tab HW: ${formatDetectedHardwareSummary(_tabletCodecCapabilities)}',
                                    style: const TextStyle(color: Colors.white60, fontSize: 11),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                        if (_liveStatsSummary != null) ...[
                          const SizedBox(height: 10),
                          Text(
                            _liveStatsSummary!,
                            style: const TextStyle(color: Colors.greenAccent, fontSize: 11),
                          ),
                        ],
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.28),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: Colors.white.withOpacity(0.06)),
                  ),
                  child: const Text(
                    'Aktif Portlar: ${VirtualStylusPorts.footerLabel}',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 11, letterSpacing: 0.4),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
