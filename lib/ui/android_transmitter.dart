import 'dart:async';
import 'dart:ui';
import 'dart:convert';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import '../core/network/udp_client.dart';
import '../core/network/stylus_event.dart';
import '../core/network/webrtc_signaler.dart';
import '../core/network/stream_quality.dart';
import '../core/network/ipv4_utils.dart';
import '../core/network/lan_discovery.dart';

class ShortcutItem {
  final String label;
  final IconData icon;
  final int vkCode;
  final int modifiers;

  ShortcutItem({
    required this.label,
    required this.icon,
    required this.vkCode,
    required this.modifiers,
  });

  Map<String, dynamic> toMap() => {
        'label': label,
        'icon': icon.codePoint,
        'vkCode': vkCode,
        'modifiers': modifiers,
      };

  factory ShortcutItem.fromMap(Map<String, dynamic> map) {
    int code = map['icon'];
    IconData iconData = Icons.keyboard;
    if (code == Icons.undo.codePoint) iconData = Icons.undo;
    if (code == Icons.redo.codePoint) iconData = Icons.redo;

    return ShortcutItem(
      label: map['label'],
      icon: iconData,
      vkCode: map['vkCode'],
      modifiers: map['modifiers'],
    );
  }
}

class AndroidTransmitterScreen extends StatefulWidget {
  const AndroidTransmitterScreen({super.key});

  @override
  State<AndroidTransmitterScreen> createState() => _AndroidTransmitterScreenState();
}

class _AndroidTransmitterScreenState extends State<AndroidTransmitterScreen>
    with WidgetsBindingObserver {
  final TextEditingController _ipController = TextEditingController();
  final LanDiscoveryScanner _lanScanner = const LanDiscoveryScanner();
  UdpClient? _client;
  bool _isConnected = false;
  bool _isConnecting = false;
  bool _isScanning = false;
  bool _qrConnectLock = false;
  MobileScannerController? _scannerController;

  // LAN Discovery state
  bool _isScanningLan = false;
  bool _hasScannedLanOnce = false;
  List<DiscoveredHost> _discoveredHosts = const [];

  bool _shortcutsOnLeft = true;
  List<ShortcutItem> _shortcuts = [
    ShortcutItem(label: 'Undo', icon: Icons.undo, vkCode: 90, modifiers: 1), // Z + Ctrl
    ShortcutItem(label: 'Redo', icon: Icons.redo, vkCode: 89, modifiers: 1), // Y + Ctrl
  ];

  // Multi-touch slot management (1..16) to prevent modulo collisions and
  // synchronize active finger bitmask across UDP packets.
  static const int _maxTouchContacts = 16;
  final Map<int, int> _activeTouchSlots = <int, int>{};
  int _touchSequence = 0;
  bool _penDownActive = false;

  // Video Streaming (Native MediaCodec HW primary, WebRTC fallback)
  static const MethodChannel _deviceChannel = MethodChannel('com.virtualstylus/device');
  bool _mirrorScreen = true;
  bool _hostMirrorEnabled = true;
  bool _usingNativeHwStream = false;
  int _videoGeneration = 0;
  int? _nativeTextureId;
  int _nativeVideoWidth = 0;
  int _nativeVideoHeight = 0;
  int _pcScreenWidth = 0;
  int _pcScreenHeight = 0;
  int _tabletRefreshRate = 60;
  int? _pcRefreshRate;
  String? _connectedHostIp;
  StreamQualityMode _qualityMode = StreamQualityMode.balanced;
  ManualStreamSettings _manualSettings = const ManualStreamSettings();
  VideoCodecPreference _videoCodec = VideoCodecPreference.auto;
  Map<VideoCodecPreference, CodecCapability> _pcCodecCapabilities = {};
  Map<VideoCodecPreference, CodecCapability> _tabletCodecCapabilities = {};
  WebRtcSignaler? _signaler;
  RTCPeerConnection? _peerConnection;
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();

  bool get _isMirroringActive => _mirrorScreen && _hostMirrorEnabled;

  String get _sessionModeTitle =>
      _isMirroringActive ? 'Stylus + Görüntü Modu' : 'Yalnızca Stylus Modu';

  String get _sessionModeSubtitle {
    if (!_isConnected) {
      return _mirrorScreen
          ? 'Görüntü aktarımı açık • Stylus + Ekran'
          : 'Görüntü aktarımı kapalı • Yalnızca kalem/dokunma';
    }
    if (_isMirroringActive) {
      return _usingNativeHwStream
          ? 'Native Donanım Akışı (${_effectiveCodec.label})'
          : 'WebRTC Akışı (${_effectiveCodec.label})';
    }
    if (!_mirrorScreen && !_hostMirrorEnabled) {
      return 'Her iki tarafta görüntü aktarımı kapalı';
    }
    if (!_hostMirrorEnabled) {
      return 'PC tarafında görüntü aktarımı kapalı';
    }
    return 'Tablet tarafında görüntü aktarımı kapalı';
  }

  int get _effectiveMaxHz =>
      computeEffectiveMaxHz(_pcRefreshRate, _tabletRefreshRate);

  StreamQualityConfig get _activeQualityConfig => _qualityMode.resolveConfig(
        manual: _manualSettings,
        maxDisplayHz: _effectiveMaxHz,
      );

  VideoCodecPreference get _effectiveCodec =>
      _videoCodec == VideoCodecPreference.auto
          ? resolveAutoCodec(_pcCodecCapabilities, _tabletCodecCapabilities)
          : _videoCodec;

  int? _allocateTouchSlot(int flutterPointer) {
    final existing = _activeTouchSlots[flutterPointer];
    if (existing != null) return existing;
    final usedSlots = _activeTouchSlots.values.toSet();
    for (int slot = 1; slot <= _maxTouchContacts; slot++) {
      if (!usedSlots.contains(slot)) {
        _activeTouchSlots[flutterPointer] = slot;
        return slot;
      }
    }
    return null;
  }

  int _computeActiveTouchMask() {
    int mask = 0;
    for (final slot in _activeTouchSlots.values) {
      if (slot >= 1 && slot <= _maxTouchContacts) {
        mask |= 1 << (slot - 1);
      }
    }
    return mask;
  }

  int _nextTouchSequence() {
    _touchSequence = (_touchSequence + 1) & 0xFFFF;
    return _touchSequence;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _deviceChannel.setMethodCallHandler((call) async {
      if (call.method == 'onNativeVideoDimensions') {
        final args = call.arguments;
        if (args is Map && mounted) {
          final w = (args['width'] as num?)?.toInt() ?? 0;
          final h = (args['height'] as num?)?.toInt() ?? 0;
          if (w > 0 && h > 0) {
            setState(() {
              _nativeVideoWidth = w;
              _nativeVideoHeight = h;
            });
          }
        }
      }
    });
    _loadPrefs();
    _detectTabletCodecCapabilities();
    _remoteRenderer.initialize();
  }

  Future<void> _setKeepScreenOn(bool enabled) async {
    try {
      await _deviceChannel.invokeMethod('setKeepScreenOn', {
        'enabled': enabled,
      });
    } catch (_) {}
  }

  void _releaseAllActivePointers() {
    final client = _client;
    if (client == null) {
      _activeTouchSlots.clear();
      _penDownActive = false;
      return;
    }
    if (_activeTouchSlots.isNotEmpty) {
      final activeSlots = _activeTouchSlots.values.toList();
      _activeTouchSlots.clear();
      for (final slot in activeSlots) {
        final cancelEvent = StylusEvent(
          action: EventAction.cancel,
          kind: PointerKind.touch,
          x: 0.0,
          y: 0.0,
          pressure: 0.0,
          pointerId: slot,
          activeTouchMask: 0,
          sequence: _nextTouchSequence(),
        );
        client.sendEvent(cancelEvent);
      }
    }
    if (_penDownActive) {
      _penDownActive = false;
      final penCancel = StylusEvent(
        action: EventAction.cancel,
        kind: PointerKind.stylus,
        x: 0.0,
        y: 0.0,
        pressure: 0.0,
        pointerId: 1,
        activeTouchMask: 0,
      );
      client.sendEvent(penCancel);
      client.sendEvent(penCancel);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      if (_isConnected) {
        _releaseAllActivePointers();
      }
    }
  }

  Future<void> _startNativeVideo(int port) async {
    final hostIp = _connectedHostIp;
    if (!_isMirroringActive || hostIp == null || hostIp.isEmpty) return;
    final gen = ++_videoGeneration;
    try {
      final texId = await _deviceChannel.invokeMethod<int>('startNativeVideo', {
        'hostIp': hostIp,
        'port': port,
      });
      if (gen != _videoGeneration ||
          !_isMirroringActive ||
          !(_isConnected || _isConnecting)) {
        await _stopNativeVideo();
        return;
      }
      if (mounted && texId != null && texId >= 0) {
        setState(() {
          _nativeTextureId = texId;
          _usingNativeHwStream = true;
        });
      }
    } catch (e) {
      debugPrint('Failed to start native HW video: $e');
    }
  }

  Future<void> _stopNativeVideo() async {
    try {
      await _deviceChannel.invokeMethod('stopNativeVideo');
    } catch (_) {}
    if (mounted) {
      setState(() {
        _usingNativeHwStream = false;
        _nativeTextureId = null;
        _nativeVideoWidth = 0;
        _nativeVideoHeight = 0;
      });
    } else {
      _usingNativeHwStream = false;
      _nativeTextureId = null;
      _nativeVideoWidth = 0;
      _nativeVideoHeight = 0;
    }
  }

  Future<void> _detectTabletCodecCapabilities() async {
    try {
      final hz = await _deviceChannel.invokeMethod<int>('getDisplayRefreshRate');
      if (hz != null && hz >= 30) {
        _tabletRefreshRate = hz.clamp(30, kMaxSupportedFps);
      }
    } catch (_) {}

    Map<String, bool> hwMap = {};
    Map<String, List<String>> engineMap = {};
    try {
      final raw = await _deviceChannel.invokeMethod('getHardwareDecoders');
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
      debugPrint('Failed to query tablet hardware decoders: $e');
    }

    final webrtcSupported = await probeWebRtcVideoCodecs();
    final caps = <VideoCodecPreference, CodecCapability>{};
    for (final codec in VideoCodecPreference.values) {
      if (codec == VideoCodecPreference.auto) continue;
      final isHw = hwMap[codec.name] == true;
      // Native MediaCodec player supports H264 and H265 (HEVC) directly in HW.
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
        _tabletCodecCapabilities = caps;
      });
    } else {
      _tabletCodecCapabilities = caps;
    }

    _sendTabletCodecCapabilitiesToPeer();
  }

  void _sendTabletCodecCapabilitiesToPeer() {
    if (_signaler == null || _tabletCodecCapabilities.isEmpty) return;
    final serialized = <String, dynamic>{};
    for (final entry in _tabletCodecCapabilities.entries) {
      serialized[entry.key.name] = entry.value.toMap();
    }
    _signaler?.sendMessage({
      'type': 'tablet_codec_capabilities',
      'tabletHz': _tabletRefreshRate,
      'mirrorEnabled': _mirrorScreen,
      'capabilities': serialized,
    });
  }

  void _sendMirrorStateToPeer() {
    _signaler?.sendMessage({
      'type': 'mirror_state',
      'enabled': _mirrorScreen,
    });
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final savedHeight = prefs.getInt('manualTargetHeight') ?? 1080;
    final savedFps = prefs.getInt('manualFps') ?? 60;
    final savedMbps = prefs.getInt('manualMaxMbps') ?? 25;
    final savedIp = prefs.getString('lastHostIp');
    if (savedIp != null && isValidIpv4(savedIp) && _ipController.text.isEmpty) {
      _ipController.text = savedIp;
    }
    setState(() {
      _shortcutsOnLeft = prefs.getBool('shortcutsOnLeft') ?? true;
      _mirrorScreen = prefs.getBool('mirrorScreen') ?? true;
      _qualityMode = streamQualityModeFromName(prefs.getString('streamQualityMode'));
      _videoCodec = videoCodecPreferenceFromName(prefs.getString('videoCodecPreference'));
      _manualSettings = ManualStreamSettings(
        targetHeight: savedHeight < 0 ? 0 : savedHeight,
        fps: savedFps.clamp(15, kMaxSupportedFps),
        maxMbps: savedMbps.clamp(2, kMaxManualMbps),
      );
      final savedShortcuts = prefs.getString('shortcuts');
      if (savedShortcuts != null) {
        final List decoded = jsonDecode(savedShortcuts);
        _shortcuts = decoded.map((e) => ShortcutItem.fromMap(e)).toList();
      }
    });
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('shortcutsOnLeft', _shortcutsOnLeft);
    await prefs.setBool('mirrorScreen', _mirrorScreen);
    await prefs.setString('streamQualityMode', _qualityMode.name);
    await prefs.setString('videoCodecPreference', _videoCodec.name);
    await prefs.setInt('manualTargetHeight', _manualSettings.targetHeight);
    await prefs.setInt('manualFps', _manualSettings.fps);
    await prefs.setInt('manualMaxMbps', _manualSettings.maxMbps);
    final encoded = jsonEncode(_shortcuts.map((e) => e.toMap()).toList());
    await prefs.setString('shortcuts', encoded);
  }

  Future<void> _toggleMirrorScreen(bool val) async {
    setState(() {
      _mirrorScreen = val;
    });
    await _savePrefs();
    if (_isConnected) {
      if (!val) {
        await _stopVideoOnly();
      }
      _sendMirrorStateToPeer();
    }
  }

  Future<void> _stopVideoOnly() async {
    _videoGeneration++;
    await _stopNativeVideo();
    await _peerConnection?.close();
    _peerConnection = null;
    _remoteRenderer.srcObject = null;
    if (mounted) setState(() {});
  }

  void _setVideoCodec(VideoCodecPreference codec, {bool notifyPeer = true}) {
    setState(() {
      _videoCodec = codec;
    });
    _savePrefs();
    if (notifyPeer) {
      _signaler?.sendMessage({
        'type': 'codec_mode',
        'codec': codec.name,
      });
    }
  }

  void _setQualityMode(
    StreamQualityMode mode, {
    ManualStreamSettings? manual,
    bool notifyPeer = true,
  }) {
    final nextManual = manual ?? _manualSettings;
    setState(() {
      _qualityMode = mode;
      _manualSettings = nextManual;
    });
    _savePrefs();
    if (notifyPeer) {
      _signaler?.sendMessage({
        'type': 'quality_mode',
        'mode': mode.name,
        'manual': nextManual.toMap(),
      });
    }
  }

  void _openQrScanner() {
    _disposeQrController();
    _qrConnectLock = false;
    _scannerController = MobileScannerController(
      detectionSpeed: DetectionSpeed.noDuplicates,
      formats: const [BarcodeFormat.qrCode],
    );
    setState(() {
      _isScanning = true;
    });
  }

  void _disposeQrController() {
    final ctrl = _scannerController;
    _scannerController = null;
    ctrl?.dispose();
  }

  void _closeQrScanner() {
    final ctrl = _scannerController;
    _scannerController = null;
    if (mounted) {
      setState(() {
        _isScanning = false;
      });
    }
    if (ctrl != null) {
      ctrl.stop().catchError((_) {}).whenComplete(ctrl.dispose);
    }
  }

  void _handleQrDetect(BarcodeCapture capture) {
    if (_qrConnectLock) return;
    for (final barcode in capture.barcodes) {
      final ip = extractIpv4FromQr(barcode.rawValue);
      if (ip != null) {
        _qrConnectLock = true;
        final ctrl = _scannerController;
        _scannerController = null;
        _ipController.text = ip;
        if (mounted) {
          setState(() {
            _isScanning = false;
          });
        }
        if (ctrl != null) {
          ctrl.stop().catchError((_) {}).whenComplete(ctrl.dispose);
        }
        _connect(ip);
        return;
      }
    }
  }

  Future<void> _scanLan() async {
    if (_isScanningLan) return;
    setState(() {
      _isScanningLan = true;
      _hasScannedLanOnce = true;
      _discoveredHosts = const [];
    });

    final results = await _lanScanner.scan(
      onHostFound: (host) {
        if (!mounted) return;
        setState(() {
          final updated = Map<String, DiscoveredHost>.fromEntries(
            _discoveredHosts.map((h) => MapEntry(h.ip, h)),
          );
          updated[host.ip] = host;
          _discoveredHosts = updated.values.toList()
            ..sort((a, b) => a.hostName.toLowerCase().compareTo(b.hostName.toLowerCase()));
        });
      },
    );

    if (mounted) {
      setState(() {
        _discoveredHosts = results;
        _isScanningLan = false;
      });
    }
  }

  void _connect([String? ipAddr]) async {
    if (_isConnecting) return;
    final ip = (ipAddr ?? _ipController.text).trim();
    if (!isValidIpv4(ip)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Lütfen geçerli bir IPv4 adresi girin (örn: 192.168.1.100)'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    _disposeQrController();
    _ipController.text = ip;
    if (mounted) {
      setState(() {
        _isConnecting = true;
        _isScanning = false;
      });
    }

    _activeTouchSlots.clear();
    _touchSequence = 0;
    _penDownActive = false;
    _connectedHostIp = ip;
    _hostMirrorEnabled = true;

    // Verify TCP 4001 control connection first so unreachable IPs never enter a
    // broken "connected" drawing screen.
    final connected = await _startWebRtcSignaling(ip);
    if (!connected) {
      _connectedHostIp = null;
      if (mounted) {
        setState(() {
          _isConnecting = false;
          _isConnected = false;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'PC\'ye bağlanılamadı ($ip:${VirtualStylusPorts.controlTcp}). PC uygulamasının açık ve aynı Wi-Fi ağında olduğundan emin olun.',
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('lastHostIp', ip);

    // Connect UDP 4000 for Stylus Data
    _client?.dispose();
    _client = UdpClient(targetIp: ip, port: VirtualStylusPorts.stylusUdp);
    await _client?.connect();

    if (mounted) {
      setState(() {
        _isConnecting = false;
        _isConnected = true;
        _isScanning = false;
      });
    }

    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await _setKeepScreenOn(true);
  }

  Future<bool> _startWebRtcSignaling(String targetIp) async {
    _signaler?.stop();
    _signaler = WebRtcSignaler(
      port: VirtualStylusPorts.controlTcp,
      onConnect: (_) {
        _sendMirrorStateToPeer();
        _signaler?.sendMessage({
          'type': 'quality_mode',
          'mode': _qualityMode.name,
          'manual': _manualSettings.toMap(),
        });
        _sendTabletCodecCapabilitiesToPeer();
      },
      onMessage: _handleSignalingMessage,
      onDisconnect: _handleUnexpectedDisconnect,
    );
    return _signaler!.connect(targetIp);
  }

  void _handleUnexpectedDisconnect() {
    final wasConnected = _isConnected;
    _releaseAllActivePointers();
    _touchSequence = 0;
    _client?.dispose();
    _client = null;
    _closeWebRtc();
    _setKeepScreenOn(false);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    if (mounted) {
      setState(() {
        _isConnected = false;
        _isConnecting = false;
        _hostMirrorEnabled = true;
      });
      if (wasConnected) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('PC ile bağlantı kesildi.'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  List<RTCIceCandidate> _remoteCandidates = [];
  bool _isRemoteSet = false;

  void _handleSignalingMessage(Map<String, dynamic> message) async {
    final type = message['type'];

    if (type == 'mirror_state') {
      final enabled = message['enabled'] == true;
      final pcW = (message['pcWidth'] as num?)?.toInt();
      final pcH = (message['pcHeight'] as num?)?.toInt();
      if (mounted) {
        setState(() {
          _hostMirrorEnabled = enabled;
          if (pcW != null && pcW > 0 && pcH != null && pcH > 0) {
            _pcScreenWidth = pcW;
            _pcScreenHeight = pcH;
          }
        });
      } else {
        _hostMirrorEnabled = enabled;
        if (pcW != null && pcW > 0 && pcH != null && pcH > 0) {
          _pcScreenWidth = pcW;
          _pcScreenHeight = pcH;
        }
      }
      if (!enabled) {
        await _stopVideoOnly();
      }
      return;
    }

    if (type == 'quality_mode') {
      final mode = streamQualityModeFromName(message['mode'] as String?);
      final manualMap = message['manual'] is Map
          ? Map<String, dynamic>.from(message['manual'] as Map)
          : null;
      _setQualityMode(
        mode,
        manual: manualMap != null ? ManualStreamSettings.fromMap(manualMap) : null,
        notifyPeer: false,
      );
      return;
    }

    if (type == 'codec_mode') {
      final codec = videoCodecPreferenceFromName(message['codec'] as String?);
      _setVideoCodec(codec, notifyPeer: false);
      return;
    }

    if (type == 'stream_mode') {
      final mode = message['mode'] as String?;
      if (mode == 'native_hw') {
        if (!_isMirroringActive) return;
        final port = (message['port'] as num?)?.toInt() ?? VirtualStylusPorts.hwVideoTcp;
        await _peerConnection?.close();
        _peerConnection = null;
        _remoteRenderer.srcObject = null;
        await _startNativeVideo(port);
      } else if (mode == 'stylus_only') {
        await _stopVideoOnly();
      } else {
        await _stopNativeVideo();
      }
      return;
    }

    if (type == 'codec_capabilities') {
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
      final pcCodec = message['codec'] as String?;
      final pcHz = (message['pcHz'] as num?)?.toInt();
      final pcW = (message['pcWidth'] as num?)?.toInt();
      final pcH = (message['pcHeight'] as num?)?.toInt();
      final hostMirror = message['mirrorEnabled'];
      setState(() {
        _pcCodecCapabilities = parsed;
        if (pcHz != null && pcHz >= 30) {
          _pcRefreshRate = pcHz.clamp(30, kMaxSupportedFps);
        }
        if (pcW != null && pcW > 0 && pcH != null && pcH > 0) {
          _pcScreenWidth = pcW;
          _pcScreenHeight = pcH;
        }
        if (hostMirror is bool) {
          _hostMirrorEnabled = hostMirror;
        }
        if (pcCodec != null) {
          _videoCodec = videoCodecPreferenceFromName(pcCodec);
        }
      });
      if (hostMirror == false) {
        await _stopVideoOnly();
      }
      return;
    }

    if (type == 'offer') {
      if (!_isMirroringActive) return;
      final gen = ++_videoGeneration;
      bool isStale() =>
          gen != _videoGeneration ||
          !_isMirroringActive ||
          !(_isConnected || _isConnecting);

      if (_peerConnection != null) {
        await _peerConnection!.close();
        _peerConnection = null;
      }
      if (isStale()) return;

      _isRemoteSet = false;
      _remoteCandidates.clear();

      final configuration = {
        "iceServers": [],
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

      pc.onAddStream = (stream) {
        if (!isStale()) {
          _remoteRenderer.srcObject = stream;
          setState(() {}); // trigger rebuild to show video
        }
      };

      pc.onTrack = (event) {
        if (!isStale() && event.track.kind == 'video') {
          _remoteRenderer.srcObject = event.streams[0];
          setState(() {});
        }
      };

      await pc.setRemoteDescription(
        RTCSessionDescription(message['sdp'], type),
      );
      if (isStale()) {
        await _stopVideoOnly();
        return;
      }

      _isRemoteSet = true;
      for (var cand in _remoteCandidates) {
        await pc.addCandidate(cand);
      }
      _remoteCandidates.clear();

      final rawAnswer = await pc.createAnswer();
      if (isStale()) {
        await _stopVideoOnly();
        return;
      }
      final optimizedSdp = optimizeVideoSdp(
        rawAnswer.sdp ?? '',
        _activeQualityConfig,
        codecPreference: _effectiveCodec,
      );
      final answer = RTCSessionDescription(optimizedSdp, rawAnswer.type);
      await pc.setLocalDescription(answer);
      if (isStale()) {
        await _stopVideoOnly();
        return;
      }

      _signaler?.sendMessage({
        'type': 'answer',
        'sdp': answer.sdp,
      });

    } else if (type == 'candidate') {
      if (!_isMirroringActive) return;
      final cand = RTCIceCandidate(message['candidate'], message['sdpMid'], message['sdpMLineIndex']);
      if (_isRemoteSet && _peerConnection != null) {
        await _peerConnection!.addCandidate(cand);
      } else {
        _remoteCandidates.add(cand);
      }
    }
  }

  void _closeWebRtc() {
    _videoGeneration++;
    _stopNativeVideo();
    _peerConnection?.close();
    _peerConnection = null;
    _signaler?.stop();
    _signaler = null;
    _remoteRenderer.srcObject = null;
  }

  void _disconnect() {
    _releaseAllActivePointers();
    _touchSequence = 0;
    _client?.dispose();
    _client = null;
    _closeWebRtc();
    _setKeepScreenOn(false);
    if (mounted) {
      setState(() {
        _isConnected = false;
        _isConnecting = false;
        _hostMirrorEnabled = true;
      });
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  Size _resolveTargetAspectSize() {
    if (_usingNativeHwStream &&
        _nativeVideoWidth > 0 &&
        _nativeVideoHeight > 0) {
      return Size(_nativeVideoWidth.toDouble(), _nativeVideoHeight.toDouble());
    }
    if (_remoteRenderer.value.width > 0 && _remoteRenderer.value.height > 0) {
      return Size(
        _remoteRenderer.value.width.toDouble(),
        _remoteRenderer.value.height.toDouble(),
      );
    }
    if (_pcScreenWidth > 0 && _pcScreenHeight > 0) {
      return Size(_pcScreenWidth.toDouble(), _pcScreenHeight.toDouble());
    }
    return const Size(16.0, 9.0);
  }

  Rect _computeActiveCanvasRect(BoxConstraints constraints) {
    final target = _resolveTargetAspectSize();
    final screenWidth = constraints.maxWidth;
    final screenHeight = constraints.maxHeight;
    if (screenWidth <= 0 || screenHeight <= 0) {
      return Rect.zero;
    }

    final videoRatio = target.width / target.height;
    final screenRatio = screenWidth / screenHeight;

    double drawnWidth;
    double drawnHeight;
    if (videoRatio > screenRatio) {
      drawnWidth = screenWidth;
      drawnHeight = screenWidth / videoRatio;
    } else {
      drawnHeight = screenHeight;
      drawnWidth = screenHeight * videoRatio;
    }

    final xOffset = (screenWidth - drawnWidth) / 2.0;
    final yOffset = (screenHeight - drawnHeight) / 2.0;
    return Rect.fromLTWH(xOffset, yOffset, drawnWidth, drawnHeight);
  }

  void _handlePointerEvent(PointerEvent event, BoxConstraints constraints) {
    if (_client == null) return;

    final activeRect = _computeActiveCanvasRect(constraints);
    if (activeRect.width <= 0 || activeRect.height <= 0) return;

    final x = ((event.localPosition.dx - activeRect.left) / activeRect.width).clamp(0.0, 1.0);
    final y = ((event.localPosition.dy - activeRect.top) / activeRect.height).clamp(0.0, 1.0);

    EventAction action = EventAction.move;
    if (event is PointerDownEvent) {
      action = EventAction.down;
    } else if (event is PointerUpEvent) {
      action = EventAction.up;
    } else if (event is PointerCancelEvent) {
      action = EventAction.cancel;
    } else if (event is PointerHoverEvent) {
      action = EventAction.hover;
    }

    PointerKind kind = PointerKind.touch;
    if (event.kind == PointerDeviceKind.stylus) kind = PointerKind.stylus;
    if (event.kind == PointerDeviceKind.invertedStylus) kind = PointerKind.invertedStylus;
    if (event.kind == PointerDeviceKind.mouse) kind = PointerKind.mouse;

    // Normalize stylus pressure using device-reported [pressureMin, pressureMax]
    // so EMR/S-Pen styluses with pressureMax > 1.0 do not clip prematurely.
    double normalizedPressure = event.pressure;
    final pMin = event.pressureMin;
    final pMax = event.pressureMax;
    if (pMax > pMin && pMax > 0) {
      normalizedPressure = ((event.pressure - pMin) / (pMax - pMin)).clamp(0.0, 1.0);
    } else {
      normalizedPressure = event.pressure.clamp(0.0, 1.0);
    }

    int penButtons = 0;
    if (kind != PointerKind.touch) {
      if ((event.buttons & kPrimaryStylusButton) != 0 ||
          (event.buttons & kSecondaryStylusButton) != 0) {
        penButtons |= 1;
      }
      if (action == EventAction.down || action == EventAction.move) {
        _penDownActive = true;
      } else if (action == EventAction.up || action == EventAction.cancel) {
        _penDownActive = false;
      }
    }

    int pointerId = 1;
    int activeMask = _computeActiveTouchMask();
    int sequence = -1;

    if (kind == PointerKind.touch) {
      if (action == EventAction.hover) return;

      int? slot;
      if (action == EventAction.down) {
        slot = _allocateTouchSlot(event.pointer);
      } else if (action == EventAction.move) {
        slot = _activeTouchSlots[event.pointer] ?? _allocateTouchSlot(event.pointer);
      } else if (action == EventAction.up || action == EventAction.cancel) {
        slot = _activeTouchSlots.remove(event.pointer);
      }

      if (slot == null) return;
      pointerId = slot;
      activeMask = _computeActiveTouchMask();
      sequence = _nextTouchSequence();
    }

    final stylusEvent = StylusEvent(
      action: action,
      kind: kind,
      x: x,
      y: y,
      pressure: normalizedPressure,
      pointerId: pointerId,
      activeTouchMask: activeMask,
      sequence: sequence,
      penButtons: penButtons,
    );

    _client!.sendEvent(stylusEvent);

    // Send one redundant UDP copy on stylus lift or last-finger lift so a single
    // dropped UDP packet cannot leave pen or touch stuck down on Windows.
    final isLastTouchLift = kind == PointerKind.touch &&
        (action == EventAction.up || action == EventAction.cancel) &&
        activeMask == 0;
    final isStylusLift = kind != PointerKind.touch &&
        (action == EventAction.up || action == EventAction.cancel);
    if (isLastTouchLift || isStylusLift) {
      _client!.sendEvent(stylusEvent);
    }
  }

  void _sendShortcut(ShortcutItem item) {
    if (_client == null) return;

    final shortcutEvent = StylusEvent(
      action: EventAction.shortcut,
      kind: PointerKind.touch,
      x: item.vkCode.toDouble(),
      y: item.modifiers.toDouble(),
      pressure: 0.0,
    );
    _client!.sendEvent(shortcutEvent);
  }

  Widget _buildManualControls({
    required ManualStreamSettings current,
    required ValueChanged<ManualStreamSettings> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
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
            final selected = current.targetHeight == h;
            final label = h == 0 ? 'Native' : '${h}p';
            return ChoiceChip(
              label: Text(label, style: const TextStyle(fontSize: 12)),
              selected: selected,
              selectedColor: Colors.blueAccent,
              backgroundColor: Colors.white.withOpacity(0.08),
              labelStyle: TextStyle(color: selected ? Colors.white : Colors.white70),
              side: BorderSide.none,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => onChanged(current.copyWith(targetHeight: h)),
            );
          }).toList(),
        ),
        const SizedBox(height: 12),
        Text(
          _pcRefreshRate != null
              ? 'FPS (PC: ${_pcRefreshRate}Hz • Tab: ${_tabletRefreshRate}Hz)'
              : 'FPS (Tab: ${_tabletRefreshRate}Hz)',
          style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: buildFpsOptionsForMaxHz(_effectiveMaxHz).map((fps) {
            final selected = current.fps == fps;
            return ChoiceChip(
              label: Text('$fps', style: const TextStyle(fontSize: 12)),
              selected: selected,
              selectedColor: Colors.blueAccent,
              backgroundColor: Colors.white.withOpacity(0.08),
              labelStyle: TextStyle(color: selected ? Colors.white : Colors.white70),
              side: BorderSide.none,
              visualDensity: VisualDensity.compact,
              onSelected: (_) => onChanged(current.copyWith(fps: fps)),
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
              '${current.maxMbps} Mbps',
              style: const TextStyle(color: Colors.blueAccent, fontSize: 12, fontWeight: FontWeight.bold),
            ),
          ],
        ),
        Slider(
          value: current.maxMbps.toDouble().clamp(2.0, kMaxManualMbps.toDouble()),
          min: 2,
          max: kMaxManualMbps.toDouble(),
          divisions: kMaxManualMbps - 2,
          activeColor: Colors.blueAccent,
          inactiveColor: Colors.white24,
          onChanged: (val) => onChanged(current.copyWith(maxMbps: val.round())),
        ),
      ],
    );
  }

  Widget _buildCodecSelector({
    required VideoCodecPreference selectedCodec,
    required ValueChanged<VideoCodecPreference> onSelected,
  }) {
    Widget buildSideBadge(String prefix, CodecCapability? cap, bool selected) {
      final text = cap == null ? '$prefix:...' : '$prefix:${cap.badge}';
      final color = cap == null
          ? Colors.white38
          : (!cap.supported
              ? Colors.white24
              : (cap.hardware ? Colors.greenAccent : Colors.amberAccent));
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        decoration: BoxDecoration(
          color: selected ? Colors.black.withOpacity(0.25) : color.withOpacity(0.15),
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

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          _pcCodecCapabilities.isNotEmpty
              ? 'Video Codec (PC Enc • Tablet Dec)'
              : 'Video Codec (Tablet Dec)',
          style: const TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: VideoCodecPreference.values.map((codec) {
            final selected = selectedCodec == codec;
            final pcCap = _pcCodecCapabilities[codec];
            final tabCap = _tabletCodecCapabilities[codec];
            final isAuto = codec == VideoCodecPreference.auto;
            final pcSupported = isAuto || (pcCap?.supported ?? true);
            final tabSupported = isAuto || (tabCap?.supported ?? true);
            final supported = pcSupported && tabSupported;
            final bothHw = !isAuto &&
                (pcCap?.supported == true && pcCap?.hardware == true) &&
                (tabCap?.supported == true && tabCap?.hardware == true);

            return InkWell(
              onTap: supported ? () => onSelected(codec) : null,
              borderRadius: BorderRadius.circular(10),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: selected
                      ? Colors.blueAccent
                      : Colors.white.withOpacity(supported ? 0.08 : 0.03),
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
                      if (_pcCodecCapabilities.isNotEmpty) ...[
                        const SizedBox(width: 5),
                        buildSideBadge('PC', pcCap, selected),
                      ],
                      const SizedBox(width: 4),
                      buildSideBadge('Tab', tabCap, selected),
                    ],
                  ],
                ),
              ),
            );
          }).toList(),
        ),
        if (_pcCodecCapabilities.isNotEmpty || _tabletCodecCapabilities.isNotEmpty) ...[
          const SizedBox(height: 8),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.25),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.white.withOpacity(0.06)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_pcCodecCapabilities.isNotEmpty)
                  Text(
                    'PC HW: ${formatDetectedHardwareSummary(_pcCodecCapabilities)}',
                    style: const TextStyle(color: Colors.white60, fontSize: 10),
                  ),
                if (_tabletCodecCapabilities.isNotEmpty) ...[
                  if (_pcCodecCapabilities.isNotEmpty) const SizedBox(height: 2),
                  Text(
                    'Tab HW: ${formatDetectedHardwareSummary(_tabletCodecCapabilities)}',
                    style: const TextStyle(color: Colors.white60, fontSize: 10),
                  ),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  void _showQualityDialog() {
    StreamQualityMode dialogMode = _qualityMode;
    ManualStreamSettings dialogManual = _manualSettings;
    VideoCodecPreference dialogCodec = _videoCodec;
    String? liveStats;
    Timer? dialogStatsTimer;

    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Colors.grey[900],
          title: const Text('Stream Quality & Codec', style: TextStyle(color: Colors.white)),
          content: StatefulBuilder(
            builder: (context, setDialogState) {
              dialogStatsTimer ??= Timer.periodic(const Duration(seconds: 1), (_) async {
                if (_usingNativeHwStream) {
                  try {
                    final raw = await _deviceChannel.invokeMethod('getNativeVideoStats');
                    if (raw is Map && context.mounted) {
                      final fps = (raw['fps'] as num?)?.toInt() ?? 0;
                      final w = (raw['width'] as num?)?.toInt() ?? 0;
                      final h = (raw['height'] as num?)?.toInt() ?? 0;
                      final codec = raw['codec']?.toString() ?? '';
                      final dec = raw['decoder']?.toString() ?? '';
                      final label = dec.isNotEmpty ? '$codec ($dec)' : codec;
                      setDialogState(() {
                        liveStats = '$fps fps • ${w}x$h • $label';
                      });
                    }
                  } catch (_) {}
                  return;
                }
                final pc = _peerConnection;
                if (pc == null) return;
                final s = await readVideoStatsSummary(pc, inbound: true);
                if (s != null && context.mounted) {
                  setDialogState(() => liveStats = s);
                }
              });
              final resolved = dialogMode.resolveConfig(
                manual: dialogManual,
                maxDisplayHz: _effectiveMaxHz,
              );
              return SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (liveStats != null) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: Colors.greenAccent.withOpacity(0.1),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: Colors.greenAccent.withOpacity(0.3)),
                        ),
                        child: Text(
                          liveStats!,
                          style: const TextStyle(color: Colors.greenAccent, fontSize: 11, fontWeight: FontWeight.w600),
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: StreamQualityMode.values.map((mode) {
                        final selected = dialogMode == mode;
                        return ChoiceChip(
                          label: Text(mode.config.label, style: const TextStyle(fontSize: 12)),
                          selected: selected,
                          selectedColor: Colors.blueAccent,
                          backgroundColor: Colors.white.withOpacity(0.08),
                          labelStyle: TextStyle(color: selected ? Colors.white : Colors.white70),
                          side: BorderSide.none,
                          onSelected: (_) {
                            setDialogState(() => dialogMode = mode);
                            _setQualityMode(mode, manual: dialogManual);
                          },
                        );
                      }).toList(),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      resolved.description,
                      style: const TextStyle(color: Colors.white54, fontSize: 12),
                    ),
                    if (dialogMode == StreamQualityMode.manual) ...[
                      const SizedBox(height: 14),
                      _buildManualControls(
                        current: dialogManual,
                        onChanged: (updated) {
                          setDialogState(() => dialogManual = updated);
                          _setQualityMode(StreamQualityMode.manual, manual: updated);
                        },
                      ),
                    ],
                    const SizedBox(height: 16),
                    _buildCodecSelector(
                      selectedCodec: dialogCodec,
                      onSelected: (codec) {
                        setDialogState(() => dialogCodec = codec);
                        _setVideoCodec(codec);
                      },
                    ),
                  ],
                ),
              );
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Done'),
            ),
          ],
        );
      },
    ).whenComplete(() {
      dialogStatsTimer?.cancel();
    });
  }

  void _addNewShortcut() {
    String label = "";
    int vkCode = 65;
    bool ctrl = false;
    bool shift = false;
    bool alt = false;

    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Colors.grey[900],
          title: const Text('Add Custom Shortcut', style: TextStyle(color: Colors.white)),
          content: StatefulBuilder(
            builder: (context, setDialogState) {
              return SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(labelText: 'Label (e.g. Save)', labelStyle: TextStyle(color: Colors.white54)),
                      onChanged: (val) => label = val,
                    ),
                    const SizedBox(height: 10),
                    DropdownButtonFormField<int>(
                      value: vkCode,
                      dropdownColor: Colors.grey[800],
                      style: const TextStyle(color: Colors.white),
                      items: List.generate(26, (index) => DropdownMenuItem(value: 65 + index, child: Text(String.fromCharCode(65 + index))))..add(const DropdownMenuItem(value: 32, child: Text("SPACE"))),
                      onChanged: (val) {
                        if (val != null) setDialogState(() => vkCode = val);
                      },
                      decoration: const InputDecoration(labelText: 'Key', labelStyle: TextStyle(color: Colors.white54)),
                    ),
                    CheckboxListTile(
                      title: const Text('Ctrl', style: TextStyle(color: Colors.white)),
                      value: ctrl,
                      onChanged: (val) => setDialogState(() => ctrl = val!),
                    ),
                    CheckboxListTile(
                      title: const Text('Shift', style: TextStyle(color: Colors.white)),
                      value: shift,
                      onChanged: (val) => setDialogState(() => shift = val!),
                    ),
                    CheckboxListTile(
                      title: const Text('Alt', style: TextStyle(color: Colors.white)),
                      value: alt,
                      onChanged: (val) => setDialogState(() => alt = val!),
                    ),
                  ],
                ),
              );
            },
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
            ElevatedButton(
              onPressed: () {
                if (label.isEmpty) label = String.fromCharCode(vkCode);
                int mods = (ctrl ? 1 : 0) | (shift ? 2 : 0) | (alt ? 4 : 0);
                setState(() {
                  _shortcuts.add(ShortcutItem(label: label, icon: Icons.keyboard, vkCode: vkCode, modifiers: mods));
                  _savePrefs();
                });
                Navigator.pop(context);
              },
              child: const Text('Add'),
            ),
          ],
        );
      },
    );
  }

  Widget _buildCanvas() {
    final hasNativeVideo = _isMirroringActive &&
        _usingNativeHwStream &&
        _nativeTextureId != null;
    final hasWebRtcVideo =
        _isMirroringActive && _remoteRenderer.srcObject != null;

    return Expanded(
      flex: 92,
      child: Container(
        color: const Color(0xFF050508),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final activeRect = _computeActiveCanvasRect(constraints);
            final accentColor =
                _isMirroringActive ? Colors.blueAccent : Colors.amberAccent;
            final aspectLabel = (_pcScreenWidth > 0 && _pcScreenHeight > 0)
                ? '${_pcScreenWidth}×$_pcScreenHeight'
                : '16:9';

            return Stack(
              children: [
                if (hasNativeVideo)
                  Positioned.fill(
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: (_nativeVideoWidth > 0 &&
                                _nativeVideoHeight > 0)
                            ? _nativeVideoWidth / _nativeVideoHeight
                            : 16.0 / 9.0,
                        child: Texture(
                          textureId: _nativeTextureId!,
                          filterQuality: FilterQuality.low,
                        ),
                      ),
                    ),
                  )
                else if (hasWebRtcVideo)
                  Positioned.fill(
                    child: RTCVideoView(
                      _remoteRenderer,
                      objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                      filterQuality: FilterQuality.low,
                    ),
                  )
                else if (activeRect.width > 0 && activeRect.height > 0)
                  Positioned.fromRect(
                    rect: activeRect,
                    child: IgnorePointer(
                      child: Container(
                        decoration: const BoxDecoration(
                          color: Color(0xFF0E1320),
                        ),
                        child: CustomPaint(
                          painter: _SafeAreaFramePainter(accentColor: accentColor),
                          child: Stack(
                            children: [
                              Positioned(
                                top: 10,
                                left: 12,
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withOpacity(0.5),
                                    borderRadius: BorderRadius.circular(8),
                                    border: Border.all(
                                      color: accentColor.withOpacity(0.35),
                                    ),
                                  ),
                                  child: Text(
                                    'Güvenli Çizim Alanı • $aspectLabel',
                                    style: TextStyle(
                                      color: accentColor.withOpacity(0.9),
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                              Center(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 24,
                                    vertical: 16,
                                  ),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withOpacity(0.35),
                                    borderRadius: BorderRadius.circular(18),
                                    border: Border.all(
                                      color: accentColor.withOpacity(0.28),
                                    ),
                                  ),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        _isMirroringActive
                                            ? Icons.cast_connected
                                            : Icons.draw_outlined,
                                        size: 38,
                                        color: accentColor.withOpacity(0.85),
                                      ),
                                      const SizedBox(height: 8),
                                      Text(
                                        _sessionModeTitle,
                                        style: TextStyle(
                                          color: _isMirroringActive
                                              ? Colors.white70
                                              : Colors.amberAccent,
                                          fontSize: 17,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        _isMirroringActive
                                            ? 'PC ekran görüntüsü bekleniyor...'
                                            : '$_sessionModeSubtitle • Kalem ve dokunmatik aktif',
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(
                                          color: Colors.white54,
                                          fontSize: 12,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                Positioned.fill(
                  child: Listener(
                    onPointerDown: (e) => _handlePointerEvent(e, constraints),
                    onPointerMove: (e) => _handlePointerEvent(e, constraints),
                    onPointerUp: (e) => _handlePointerEvent(e, constraints),
                    onPointerCancel: (e) => _handlePointerEvent(e, constraints),
                    onPointerHover: (e) => _handlePointerEvent(e, constraints),
                    behavior: HitTestBehavior.opaque,
                    child: const SizedBox.expand(),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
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

  Widget _buildSidebar() {
    final activeMirror = _isMirroringActive;
    final modeColor = activeMirror ? Colors.greenAccent : Colors.amberAccent;

    return Expanded(
      flex: 8,
      child: ClipRRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 15, sigmaY: 15),
          child: Container(
            decoration: BoxDecoration(
              color: Colors.white.withOpacity(0.05),
              border: Border(
                right: _shortcutsOnLeft ? BorderSide(color: Colors.white.withOpacity(0.1)) : BorderSide.none,
                left: !_shortcutsOnLeft ? BorderSide(color: Colors.white.withOpacity(0.1)) : BorderSide.none,
              )
            ),
            child: Column(
              children: [
                const SizedBox(height: 10),
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.redAccent, size: 28),
                  onPressed: _disconnect,
                  tooltip: 'Bağlantıyı Kes',
                ),
                Divider(color: Colors.white.withOpacity(0.1), height: 24),
                Expanded(
                  child: ListView.builder(
                    itemCount: _shortcuts.length,
                    itemBuilder: (context, index) {
                      final s = _shortcuts[index];
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8.0, horizontal: 4.0),
                        child: Material(
                          color: Colors.transparent,
                          borderRadius: BorderRadius.circular(12),
                          child: InkWell(
                            onTap: () => _sendShortcut(s),
                            onLongPress: () {
                              setState(() {
                                _shortcuts.removeAt(index);
                                _savePrefs();
                              });
                            },
                            borderRadius: BorderRadius.circular(12),
                            child: Tooltip(
                              message: "Dokun: gönder • Basılı tut: sil",
                              child: Container(
                                decoration: BoxDecoration(
                                  color: Colors.white.withOpacity(0.1),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: Colors.white.withOpacity(0.05)),
                                ),
                                padding: const EdgeInsets.all(12),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(s.icon, color: Colors.white70, size: 24),
                                    const SizedBox(height: 4),
                                    Text(
                                      s.label,
                                      style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                      textAlign: TextAlign.center,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                Divider(color: Colors.white.withOpacity(0.1), height: 18),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4.0),
                  child: Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    child: InkWell(
                      onTap: () => _toggleMirrorScreen(!_mirrorScreen),
                      borderRadius: BorderRadius.circular(12),
                      child: Tooltip(
                        message: '$_sessionModeTitle ($_sessionModeSubtitle)',
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 4),
                          decoration: BoxDecoration(
                            color: modeColor.withOpacity(0.15),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: modeColor.withOpacity(0.4)),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                activeMirror ? Icons.cast_connected : Icons.edit_outlined,
                                color: modeColor,
                                size: 18,
                              ),
                              const SizedBox(height: 2),
                              Text(
                                activeMirror ? 'Ekran' : 'Stylus',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: modeColor,
                                  fontSize: 9,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                if (activeMirror) ...[
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4.0),
                    child: Material(
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(12),
                      child: InkWell(
                        onTap: _showQualityDialog,
                        borderRadius: BorderRadius.circular(12),
                        child: Tooltip(
                          message:
                              'Yayın: ${_activeQualityConfig.label} (${_activeQualityConfig.description})',
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
                            decoration: BoxDecoration(
                              color: Colors.blueAccent.withOpacity(0.18),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: Colors.blueAccent.withOpacity(0.35)),
                            ),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _qualityMode == StreamQualityMode.performance
                                      ? Icons.speed
                                      : (_qualityMode == StreamQualityMode.quality
                                          ? Icons.high_quality
                                          : (_qualityMode == StreamQualityMode.manual
                                              ? Icons.display_settings
                                              : Icons.tune)),
                                  color: Colors.blueAccent,
                                  size: 20,
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _activeQualityConfig.shortLabel,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                IconButton(
                  icon: const Icon(Icons.add_circle, color: Colors.blueAccent, size: 32),
                  onPressed: _addNewShortcut,
                  tooltip: 'Kısayol Ekle',
                ),
                const SizedBox(height: 10),
                IconButton(
                  icon: Icon(Icons.swap_horiz, color: Colors.white.withOpacity(0.5)),
                  onPressed: () {
                    setState(() {
                      _shortcutsOnLeft = !_shortcutsOnLeft;
                      _savePrefs();
                    });
                  },
                ),
                const SizedBox(height: 20),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildModeBadge() {
    final accent = _mirrorScreen ? Colors.blueAccent : Colors.amberAccent;
    return Container(
      width: 350,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: accent.withOpacity(0.12),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: accent.withOpacity(0.35)),
      ),
      child: Row(
        children: [
          Icon(
            _mirrorScreen ? Icons.cast_connected : Icons.edit_outlined,
            color: accent,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _mirrorScreen ? 'Stylus + Görüntü Modu' : 'Yalnızca Stylus Modu',
                  style: TextStyle(
                    color: accent,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  _sessionModeSubtitle,
                  style: const TextStyle(color: Colors.white60, fontSize: 11),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLanScannerSection() {
    return SizedBox(
      width: 350,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.03),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: Colors.white.withOpacity(0.08)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.radar, color: Colors.blueAccent, size: 18),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Yerel Ağ Tarayıcı (LAN)',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: _isScanningLan ? null : _scanLan,
                  icon: _isScanningLan
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.search, size: 16),
                  label: Text(_isScanningLan ? 'Taranıyor...' : 'Ağı Tara'),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.lightBlueAccent,
                    visualDensity: VisualDensity.compact,
                  ),
                ),
              ],
            ),
            if (_discoveredHosts.isNotEmpty) ...[
              const SizedBox(height: 8),
              ..._discoveredHosts.map((host) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: InkWell(
                    onTap: () => _connect(host.ip),
                    borderRadius: BorderRadius.circular(12),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.blueAccent.withOpacity(0.14),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: Colors.blueAccent.withOpacity(0.35),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            host.mirrorEnabled
                                ? Icons.desktop_windows
                                : Icons.edit_outlined,
                            color: host.mirrorEnabled
                                ? Colors.lightBlueAccent
                                : Colors.amberAccent,
                            size: 20,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  host.hostName,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                Text(
                                  '${host.ip} • ${host.mirrorEnabled ? 'Stylus + Görüntü' : 'Yalnızca Stylus'}',
                                  style: const TextStyle(
                                    color: Colors.white60,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Icon(
                            Icons.arrow_forward_ios,
                            size: 14,
                            color: Colors.white54,
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ] else if (_hasScannedLanOnce && !_isScanningLan) ...[
              const SizedBox(height: 6),
              const Text(
                'Ağda açık VirtualStylus PC bulunamadı. Aynı Wi-Fi ağında olduğundan ve UDP 4003 portunun izinli olduğundan emin olun.',
                style: TextStyle(color: Colors.white38, fontSize: 11),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _confirmDisconnect() async {
    if (!mounted) return;
    final shouldDisconnect = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text('Bağlantıyı Kes', style: TextStyle(color: Colors.white)),
        content: const Text(
          'PC ile bağlantıyı kapatmak istiyor musunuz?',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('İptal'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Bağlantıyı Kes', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (shouldDisconnect == true && mounted) {
      _disconnect();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _setKeepScreenOn(false);
    _disposeQrController();
    _releaseAllActivePointers();
    _client?.dispose();
    _ipController.dispose();
    _remoteRenderer.dispose();
    _closeWebRtc();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_isConnected) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) {
            _confirmDisconnect();
          }
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: SafeArea(
            child: Row(
              children: _shortcutsOnLeft
                  ? [_buildSidebar(), _buildCanvas()]
                  : [_buildCanvas(), _buildSidebar()],
            ),
          ),
        ),
      );
    }

    if (_isScanning) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) {
            _closeQrScanner();
          }
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          body: Stack(
            children: [
              MobileScanner(
                controller: _scannerController,
                onDetect: _handleQrDetect,
              ),
              Center(
                child: Container(
                  width: 240,
                  height: 240,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: Colors.blueAccent, width: 3),
                  ),
                ),
              ),
              SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      CircleAvatar(
                        backgroundColor: Colors.black54,
                        child: IconButton(
                          icon: const Icon(Icons.flash_on, color: Colors.white),
                          onPressed: () => _scannerController?.toggleTorch(),
                          tooltip: 'Flaş',
                        ),
                      ),
                      CircleAvatar(
                        backgroundColor: Colors.black54,
                        child: IconButton(
                          icon: const Icon(Icons.close, color: Colors.white, size: 28),
                          onPressed: _closeQrScanner,
                          tooltip: 'Kapat',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Positioned(
                left: 24,
                right: 24,
                bottom: 48,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.7),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: const Text(
                    'PC ekranındaki QR kodu okutun — geçerli IPv4 algılandığında anında bağlanacaktır',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w500),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final currentIp = _ipController.text.trim();
    final ipValid = isValidIpv4(currentIp);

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
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _buildGlassCard(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: Colors.blueAccent.withOpacity(0.1),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.edit, size: 52, color: Colors.blueAccent),
                      ),
                      const SizedBox(height: 16),
                      const Text(
                        'VirtualStylus',
                        style: TextStyle(color: Colors.white, fontSize: 32, fontWeight: FontWeight.w800, letterSpacing: 1.2),
                      ),
                      const SizedBox(height: 14),
                      _buildModeBadge(),
                      const SizedBox(height: 24),
                      SizedBox(
                        width: 350,
                        child: TextField(
                          controller: _ipController,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          inputFormatters: [Ipv4TextInputFormatter()],
                          maxLength: 15,
                          onChanged: (_) => setState(() {}),
                          onSubmitted: (_) {
                            if (isValidIpv4(_ipController.text)) {
                              _connect();
                            }
                          },
                          style: const TextStyle(color: Colors.white, fontSize: 22, letterSpacing: 1.5),
                          textAlign: TextAlign.center,
                          decoration: InputDecoration(
                            counterText: '',
                            hintText: '192.168.1.100',
                            hintStyle: TextStyle(color: Colors.white.withOpacity(0.3), letterSpacing: 1),
                            helperText: currentIp.isEmpty
                                ? 'IPv4 formatında girin (sadece rakam ve nokta)'
                                : (ipValid
                                    ? 'Geçerli IPv4 adresi'
                                    : 'Eksik IPv4 adresi (örn: 192.168.1.100)'),
                            helperStyle: TextStyle(
                              color: currentIp.isEmpty
                                  ? Colors.white38
                                  : (ipValid ? Colors.greenAccent : Colors.amberAccent),
                              fontSize: 11,
                            ),
                            suffixIcon: currentIp.isEmpty
                                ? null
                                : Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (ipValid)
                                        const Icon(Icons.check_circle, color: Colors.greenAccent, size: 20),
                                      IconButton(
                                        icon: const Icon(Icons.clear, color: Colors.white54, size: 18),
                                        onPressed: () {
                                          _ipController.clear();
                                          setState(() {});
                                        },
                                      ),
                                    ],
                                  ),
                            filled: true,
                            fillColor: Colors.black.withOpacity(0.4),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide(color: Colors.white.withOpacity(0.1)),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide(
                                color: ipValid
                                    ? Colors.greenAccent.withOpacity(0.5)
                                    : Colors.white.withOpacity(0.12),
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(16),
                              borderSide: BorderSide(
                                color: ipValid ? Colors.greenAccent : Colors.blueAccent,
                              ),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      _buildLanScannerSection(),
                      const SizedBox(height: 20),
                      SizedBox(
                        width: 350,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.03),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: Colors.white.withOpacity(0.05)),
                          ),
                          child: SwitchListTile(
                            title: const Text('Ekran Görüntü Aktarımı', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w500)),
                            subtitle: Text(
                              _mirrorScreen ? 'Stylus + Görüntü Modu' : 'Yalnızca Stylus Modu',
                              style: const TextStyle(color: Colors.white54, fontSize: 12),
                            ),
                            value: _mirrorScreen,
                            activeColor: Colors.blueAccent,
                            activeTrackColor: Colors.blueAccent.withOpacity(0.3),
                            inactiveThumbColor: Colors.white54,
                            inactiveTrackColor: Colors.black45,
                            onChanged: _toggleMirrorScreen,
                          ),
                        ),
                      ),
                      if (_mirrorScreen) ...[
                        const SizedBox(height: 16),
                        SizedBox(
                          width: 350,
                          child: Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: Colors.white.withOpacity(0.03),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(color: Colors.white.withOpacity(0.05)),
                            ),
                            child: Column(
                              children: [
                                Row(
                                  children: StreamQualityMode.values.map((mode) {
                                    final selected = _qualityMode == mode;
                                    return Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 2),
                                        child: InkWell(
                                          onTap: () => _setQualityMode(mode, notifyPeer: false),
                                          borderRadius: BorderRadius.circular(12),
                                          child: AnimatedContainer(
                                            duration: const Duration(milliseconds: 160),
                                            padding: const EdgeInsets.symmetric(vertical: 10),
                                            decoration: BoxDecoration(
                                              color: selected ? Colors.blueAccent : Colors.transparent,
                                              borderRadius: BorderRadius.circular(12),
                                            ),
                                            child: Text(
                                              mode.config.label,
                                              textAlign: TextAlign.center,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: selected ? Colors.white : Colors.white60,
                                                fontSize: 12,
                                                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  _activeQualityConfig.description,
                                  style: const TextStyle(color: Colors.white38, fontSize: 11),
                                ),
                                if (_qualityMode == StreamQualityMode.manual) ...[
                                  const SizedBox(height: 12),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                    child: _buildManualControls(
                                      current: _manualSettings,
                                      onChanged: (updated) => _setQualityMode(
                                        StreamQualityMode.manual,
                                        manual: updated,
                                        notifyPeer: false,
                                      ),
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),
                                Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  child: _buildCodecSelector(
                                    selectedCodec: _videoCodec,
                                    onSelected: (codec) => _setVideoCodec(codec, notifyPeer: false),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 28),
                      Wrap(
                        spacing: 12,
                        runSpacing: 12,
                        alignment: WrapAlignment.center,
                        children: [
                          ElevatedButton.icon(
                            onPressed: (ipValid && !_isConnecting) ? () => _connect() : null,
                            icon: _isConnecting
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.wifi, color: Colors.white),
                            label: Text(
                              _isConnecting ? 'Bağlanıyor...' : 'Bağlan',
                              style: const TextStyle(
                                fontSize: 17,
                                color: Colors.white,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.blueAccent,
                              disabledBackgroundColor: Colors.white12,
                              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 18),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                              elevation: (ipValid && !_isConnecting) ? 10 : 0,
                              shadowColor: Colors.blueAccent.withOpacity(0.5),
                            ),
                          ),
                          ElevatedButton.icon(
                            onPressed: _isConnecting ? null : _openQrScanner,
                            icon: const Icon(Icons.qr_code_scanner, color: Colors.white),
                            label: const Text('QR Tara', style: TextStyle(fontSize: 17, color: Colors.white)),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.white.withOpacity(0.1),
                              padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                              elevation: 0,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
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
                    style: TextStyle(color: Colors.white54, fontSize: 11, letterSpacing: 0.3),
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

class _SafeAreaFramePainter extends CustomPainter {
  final Color accentColor;

  const _SafeAreaFramePainter({required this.accentColor});

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;

    // Subtle 3x3 orientation guide lines inside the active PC screen area.
    final gridPaint = Paint()
      ..color = Colors.white.withOpacity(0.05)
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke;

    for (int i = 1; i <= 2; i++) {
      final dx = size.width * (i / 3.0);
      canvas.drawLine(Offset(dx, 0), Offset(dx, size.height), gridPaint);
      final dy = size.height * (i / 3.0);
      canvas.drawLine(Offset(0, dy), Offset(size.width, dy), gridPaint);
    }

    // Crisp outer border marking exact PC monitor boundaries.
    final borderPaint = Paint()
      ..color = accentColor.withOpacity(0.5)
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    canvas.drawRect(
      Rect.fromLTWH(0.75, 0.75, size.width - 1.5, size.height - 1.5),
      borderPaint,
    );

    // High-contrast corner L-brackets so all 4 screen corners stand out.
    final cornerLen = (size.shortestSide * 0.08).clamp(16.0, 28.0);
    final cornerPaint = Paint()
      ..color = accentColor
      ..strokeWidth = 2.8
      ..strokeCap = StrokeCap.square
      ..style = PaintingStyle.stroke;

    const m = 1.5;
    final w = size.width - m;
    final h = size.height - m;

    // Top-left
    canvas.drawLine(const Offset(m, m), Offset(m + cornerLen, m), cornerPaint);
    canvas.drawLine(const Offset(m, m), Offset(m, m + cornerLen), cornerPaint);
    // Top-right
    canvas.drawLine(Offset(w, m), Offset(w - cornerLen, m), cornerPaint);
    canvas.drawLine(Offset(w, m), Offset(w, m + cornerLen), cornerPaint);
    // Bottom-left
    canvas.drawLine(Offset(m, h), Offset(m + cornerLen, h), cornerPaint);
    canvas.drawLine(Offset(m, h), Offset(m, h - cornerLen), cornerPaint);
    // Bottom-right
    canvas.drawLine(Offset(w, h), Offset(w - cornerLen, h), cornerPaint);
    canvas.drawLine(Offset(w, h), Offset(w, h - cornerLen), cornerPaint);
  }

  @override
  bool shouldRepaint(covariant _SafeAreaFramePainter oldDelegate) =>
      oldDelegate.accentColor != accentColor;
}
