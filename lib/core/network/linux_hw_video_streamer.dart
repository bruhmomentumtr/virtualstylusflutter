import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

class LinuxGpuProbeResult {
  final bool ffmpegAvailable;
  final bool isWayland;
  final String? renderNode;
  final String? h264Encoder;
  final String? h264Tag;
  final String? h265Encoder;
  final String? h265Tag;

  const LinuxGpuProbeResult({
    required this.ffmpegAvailable,
    required this.isWayland,
    this.renderNode,
    this.h264Encoder,
    this.h264Tag,
    this.h265Encoder,
    this.h265Tag,
  });

  bool get hasAnyGpuEncoder => h264Encoder != null || h265Encoder != null;

  Map<String, dynamic> toCapabilityMap() {
    return {
      'h264': h264Encoder != null,
      'h265': h265Encoder != null,
      'vp8': false,
      'vp9': false,
      'av1': false,
      'details': {
        'h264': h264Tag != null ? [h264Tag!] : <String>[],
        'h265': h265Tag != null ? [h265Tag!] : <String>[],
        'vp8': <String>[],
        'vp9': <String>[],
        'av1': <String>[],
      },
    };
  }
}

class LinuxHwStreamConfig {
  final bool useHevc;
  final int targetHeight;
  final int fps;
  final int maxMbps;
  final int monitorLeft;
  final int monitorTop;
  final int monitorWidth;
  final int monitorHeight;
  final String displayEnv;
  final int port;

  const LinuxHwStreamConfig({
    required this.useHevc,
    required this.targetHeight,
    required this.fps,
    required this.maxMbps,
    required this.monitorLeft,
    required this.monitorTop,
    required this.monitorWidth,
    required this.monitorHeight,
    required this.displayEnv,
    this.port = 4002,
  });
}

/// Linux X11 GPU hardware screen streamer over TCP 4002 using ffmpeg
/// (NVENC / VA-API / QSV) -> raw Annex-B H.264/HEVC framed identically to the
/// Windows HwVideoStreamer protocol consumed by Android's HardwareVideoPlayer.
class LinuxHwVideoStreamer {
  LinuxGpuProbeResult _probe = const LinuxGpuProbeResult(
    ffmpegAvailable: false,
    isWayland: false,
  );

  ServerSocket? _server;
  Socket? _client;
  Process? _ffmpeg;
  StreamSubscription<List<int>>? _stdoutSub;
  LinuxHwStreamConfig? _config;
  int _sessionGen = 0;

  bool _running = false;
  bool _clientConnected = false;
  bool _activeHevc = false;
  int _encWidth = 0;
  int _encHeight = 0;
  String _activeEncoderName = '';
  double _liveFps = 0.0;
  double _liveMbps = 0.0;

  // Frame stats window
  DateTime _statWindowStart = DateTime.now();
  int _framesInWindow = 0;
  int _bytesInWindow = 0;

  LinuxGpuProbeResult get probeResult => _probe;

  static Future<String?> _findDrmRenderNode() async {
    try {
      final dir = Directory('/dev/dri');
      if (!await dir.exists()) return null;
      final nodes = <String>[];
      await for (final entity in dir.list()) {
        final name = entity.path.split('/').last;
        if (name.startsWith('renderD')) {
          nodes.add(entity.path);
        }
      }
      nodes.sort();
      return nodes.isNotEmpty ? nodes.first : null;
    } catch (_) {
      return null;
    }
  }

  static List<String> _buildEncoderArgs(
    String encoder, {
    required int fps,
    required int mbps,
  }) {
    if (encoder.endsWith('_nvenc')) {
      return [
        '-c:v', encoder,
        '-preset', 'p1',
        '-rc', 'cbr',
        '-b:v', '${mbps}M',
        '-maxrate', '${mbps}M',
        '-bufsize', '${(mbps / 2).ceil().clamp(1, 50)}M',
        '-g', '$fps',
        '-bf', '0',
      ];
    } else if (encoder.endsWith('_vaapi')) {
      return [
        '-c:v', encoder,
        '-rc_mode', 'CBR',
        '-b:v', '${mbps}M',
        '-maxrate', '${mbps}M',
        '-g', '$fps',
        '-bf', '0',
      ];
    }
    return [
      '-c:v', encoder,
      '-b:v', '${mbps}M',
      '-maxrate', '${mbps}M',
      '-g', '$fps',
      '-bf', '0',
    ];
  }

  static Future<bool> _testFfmpegEncoder(
    String encoder,
    String? renderNode,
  ) async {
    final args = <String>['-hide_banner', '-loglevel', 'error'];
    if (encoder.endsWith('_vaapi')) {
      if (renderNode == null) return false;
      args.addAll(['-vaapi_device', renderNode]);
    }
    args.addAll([
      '-f', 'lavfi',
      '-i', 'color=c=black:s=256x256:d=0.05',
      '-frames:v', '1',
    ]);
    if (encoder.endsWith('_vaapi')) {
      args.addAll(['-vf', 'format=nv12,hwupload']);
    } else {
      args.addAll(['-pix_fmt', 'yuv420p']);
    }
    args.addAll(_buildEncoderArgs(encoder, fps: 60, mbps: 8));
    args.addAll(['-f', 'null', '-']);

    try {
      final proc = await Process.start('ffmpeg', args);
      final exitCode = await proc.exitCode.timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          proc.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      return exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Probes ffmpeg + actual working GPU hardware encoders on Linux X11.
  /// On Wayland, x11grab cannot capture native Wayland surfaces, so this
  /// reports Wayland cleanly and lets the receiver fall back to WebRTC.
  Future<LinuxGpuProbeResult> probeHardwareEncoders({
    required String sessionType,
  }) async {
    final isWayland = sessionType.toLowerCase() == 'wayland';
    final renderNode = await _findDrmRenderNode();

    String encodersOutput = '';
    bool ffmpegAvailable = false;
    try {
      final res = await Process.run(
        'ffmpeg',
        ['-hide_banner', '-encoders'],
      ).timeout(const Duration(seconds: 3));
      if (res.exitCode == 0) {
        ffmpegAvailable = true;
        encodersOutput = res.stdout.toString();
      }
    } catch (_) {
      ffmpegAvailable = false;
    }

    if (!ffmpegAvailable || isWayland) {
      _probe = LinuxGpuProbeResult(
        ffmpegAvailable: ffmpegAvailable,
        isWayland: isWayland,
        renderNode: renderNode,
      );
      return _probe;
    }

    Future<(String?, String?)> findBest(List<(String, String)> candidates) async {
      for (final (enc, tag) in candidates) {
        if (!encodersOutput.contains(enc)) continue;
        if (await _testFfmpegEncoder(enc, renderNode)) {
          return (enc, tag);
        }
      }
      return (null, null);
    }

    final h264 = await findBest(const [
      ('h264_nvenc', 'NVENC'),
      ('h264_vaapi', 'VA-API'),
      ('h264_qsv', 'QSV'),
    ]);
    final h265 = await findBest(const [
      ('hevc_nvenc', 'NVENC'),
      ('hevc_vaapi', 'VA-API'),
      ('hevc_qsv', 'QSV'),
    ]);

    _probe = LinuxGpuProbeResult(
      ffmpegAvailable: true,
      isWayland: false,
      renderNode: renderNode,
      h264Encoder: h264.$1,
      h264Tag: h264.$2,
      h265Encoder: h265.$1,
      h265Tag: h265.$2,
    );
    return _probe;
  }

  Future<bool> start(LinuxHwStreamConfig config) async {
    await stop();
    if (!_probe.hasAnyGpuEncoder) return false;
    _config = config;
    final gen = ++_sessionGen;

    try {
      _server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        config.port,
        shared: true,
      );
      _running = true;
      _server!.listen(
        (socket) => _handleClient(socket, gen),
        onError: (_) {},
        onDone: () {
          if (gen == _sessionGen) {
            _running = false;
          }
        },
      );
      return true;
    } catch (_) {
      await stop();
      return false;
    }
  }

  Future<void> updateConfig(LinuxHwStreamConfig config) async {
    _config = config;
    if (_client != null && _running) {
      await _restartEncoderForCurrentClient(_sessionGen);
    }
  }

  Future<void> stop() async {
    _sessionGen++;
    _running = false;
    _clientConnected = false;
    _liveFps = 0.0;
    _liveMbps = 0.0;
    await _stopFfmpeg();
    try {
      _client?.destroy();
    } catch (_) {}
    _client = null;
    try {
      await _server?.close();
    } catch (_) {}
    _server = null;
  }

  Map<String, dynamic> getStats() {
    return {
      'running': _running,
      'clientConnected': _clientConnected,
      'hevc': _activeHevc,
      'width': _encWidth,
      'height': _encHeight,
      'fps': _liveFps,
      'encodeMs': 0.0,
      'mbps': _liveMbps,
      'encoderName': _activeEncoderName,
    };
  }

  void _handleClient(Socket socket, int gen) async {
    if (gen != _sessionGen) {
      socket.destroy();
      return;
    }
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    // Replace any previous client cleanly.
    await _stopFfmpeg();
    try {
      _client?.destroy();
    } catch (_) {}
    _client = socket;
    _clientConnected = true;

    socket.listen(
      (_) {},
      onError: (_) {
        if (identical(_client, socket)) {
          _clientConnected = false;
          _client = null;
          _stopFfmpeg();
        }
      },
      onDone: () {
        if (identical(_client, socket)) {
          _clientConnected = false;
          _client = null;
          _stopFfmpeg();
        }
      },
      cancelOnError: true,
    );

    await _restartEncoderForCurrentClient(gen);
  }

  Future<void> _stopFfmpeg() async {
    await _stdoutSub?.cancel();
    _stdoutSub = null;
    final proc = _ffmpeg;
    _ffmpeg = null;
    if (proc != null) {
      try {
        proc.kill(ProcessSignal.sigterm);
      } catch (_) {}
      try {
        await proc.exitCode.timeout(
          const Duration(milliseconds: 500),
          onTimeout: () {
            proc.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
      } catch (_) {}
    }
  }

  Future<void> _restartEncoderForCurrentClient(int gen) async {
    await _stopFfmpeg();
    if (gen != _sessionGen || _client == null || _config == null) return;

    final cfg = _config!;
    final wantHevc = cfg.useHevc && _probe.h265Encoder != null;
    final encoder = wantHevc ? _probe.h265Encoder! : _probe.h264Encoder;
    if (encoder == null) return;

    _activeHevc = wantHevc;
    _activeEncoderName = wantHevc
        ? (_probe.h265Tag ?? encoder)
        : (_probe.h264Tag ?? encoder);

    final srcW = cfg.monitorWidth > 0 ? cfg.monitorWidth : 1920;
    final srcH = cfg.monitorHeight > 0 ? cfg.monitorHeight : 1080;
    int encW;
    int encH;
    if (cfg.targetHeight > 0 && cfg.targetHeight < srcH) {
      encH = cfg.targetHeight & ~1;
      encW = ((srcW * encH) ~/ srcH) & ~1;
    } else {
      encW = srcW & ~1;
      encH = srcH & ~1;
    }
    if (encW < 64) encW = 64;
    if (encH < 64) encH = 64;

    final fps = cfg.fps.clamp(15, 240);
    final mbps = cfg.maxMbps.clamp(2, 100);
    _encWidth = encW;
    _encHeight = encH;

    // Send 8-byte 0x01 config packet matching Windows HwVideoStreamer.
    final hdr = Uint8List(8);
    hdr[0] = 0x01;
    hdr[1] = wantHevc ? 1 : 0;
    hdr[2] = encW & 0xFF;
    hdr[3] = (encW >> 8) & 0xFF;
    hdr[4] = encH & 0xFF;
    hdr[5] = (encH >> 8) & 0xFF;
    hdr[6] = fps & 0xFF;
    hdr[7] = (fps >> 8) & 0xFF;
    try {
      _client!.add(hdr);
    } catch (_) {
      return;
    }

    final display = cfg.displayEnv.isNotEmpty ? cfg.displayEnv : ':0';
    final grabInput = '$display+${cfg.monitorLeft},${cfg.monitorTop}';

    final args = <String>[
      '-hide_banner',
      '-loglevel', 'error',
      '-fflags', 'nobuffer',
      '-flags', 'low_delay',
    ];
    if (encoder.endsWith('_vaapi') && _probe.renderNode != null) {
      args.addAll(['-vaapi_device', _probe.renderNode!]);
    }
    args.addAll([
      '-f', 'x11grab',
      '-framerate', '$fps',
      '-video_size', '${srcW}x$srcH',
      '-draw_mouse', '1',
      '-i', grabInput,
      '-an',
    ]);

    if (encoder.endsWith('_vaapi')) {
      final vf = (encW != srcW || encH != srcH)
          ? 'format=nv12,hwupload,scale_vaapi=w=$encW:h=$encH'
          : 'format=nv12,hwupload';
      args.addAll(['-vf', vf]);
    } else if (encoder.endsWith('_nvenc')) {
      final vf = (encW != srcW || encH != srcH)
          ? 'scale=$encW:$encH,format=yuv420p'
          : 'format=yuv420p';
      args.addAll(['-vf', vf]);
    } else {
      final vf = (encW != srcW || encH != srcH)
          ? 'scale=$encW:$encH,format=nv12'
          : 'format=nv12';
      args.addAll(['-vf', vf]);
    }
    args.addAll(_buildEncoderArgs(encoder, fps: fps, mbps: mbps));

    args.addAll([
      '-flush_packets', '1',
      '-f', wantHevc ? 'hevc' : 'h264',
      'pipe:1',
    ]);

    try {
      final proc = await Process.start('ffmpeg', args);
      if (gen != _sessionGen || _client == null) {
        proc.kill(ProcessSignal.sigterm);
        return;
      }
      _ffmpeg = proc;
      // Drain stderr so ffmpeg never blocks on stderr pipe.
      proc.stderr.listen((_) {});

      _statWindowStart = DateTime.now();
      _framesInWindow = 0;
      _bytesInWindow = 0;

      final parser = _AnnexBFrameSplitter(
        hevc: wantHevc,
        onFrame: (Uint8List payload, bool isKeyframe) {
          final sock = _client;
          if (sock == null || gen != _sessionGen) return;
          final frameHdr = Uint8List(6);
          final len = payload.length;
          frameHdr[0] = 0x02;
          frameHdr[1] = isKeyframe ? 1 : 0;
          frameHdr[2] = len & 0xFF;
          frameHdr[3] = (len >> 8) & 0xFF;
          frameHdr[4] = (len >> 16) & 0xFF;
          frameHdr[5] = (len >> 24) & 0xFF;
          try {
            sock.add(frameHdr);
            sock.add(payload);
            _framesInWindow++;
            _bytesInWindow += len;
            final now = DateTime.now();
            final elapsedMs = now.difference(_statWindowStart).inMilliseconds;
            if (elapsedMs >= 1000) {
              final sec = elapsedMs / 1000.0;
              _liveFps = _framesInWindow / sec;
              _liveMbps = (_bytesInWindow * 8.0) / (sec * 1000000.0);
              _framesInWindow = 0;
              _bytesInWindow = 0;
              _statWindowStart = now;
            }
          } catch (_) {
            _stopFfmpeg();
          }
        },
      );

      _stdoutSub = proc.stdout.listen(
        parser.addChunk,
        onDone: () {
          parser.flush();
        },
        onError: (_) {},
        cancelOnError: true,
      );
    } catch (_) {
      await _stopFfmpeg();
    }
  }
}

/// Splits a raw Annex-B H.264 / HEVC byte stream into complete Access Units
/// (video frames) so each 0x02 TCP packet carries one clean frame for Android
/// MediaCodec.
class _AnnexBFrameSplitter {
  final bool hevc;
  final void Function(Uint8List payload, bool isKeyframe) onFrame;

  final BytesBuilder _streamBuf = BytesBuilder(copy: false);
  final BytesBuilder _auBuf = BytesBuilder(copy: false);
  bool _auHasVcl = false;
  bool _auIsKeyframe = false;

  _AnnexBFrameSplitter({required this.hevc, required this.onFrame});

  void addChunk(List<int> chunk) {
    if (chunk.isEmpty) return;
    _streamBuf.add(chunk);
    final data = _streamBuf.takeBytes();
    final starts = _findStartCodes(data);
    if (starts.length < 2) {
      // Keep buffered until we see the start of the next NAL unit.
      _streamBuf.add(data);
      return;
    }

    // Process every complete NAL unit between starts[i] and starts[i+1].
    for (int i = 0; i < starts.length - 1; i++) {
      final s = starts[i];
      final e = starts[i + 1];
      _processNal(Uint8List.sublistView(data, s, e));
    }

    // Keep trailing partial NAL unit starting at starts.last.
    final tailStart = starts.last;
    if (tailStart < data.length) {
      _streamBuf.add(Uint8List.sublistView(data, tailStart));
    }
  }

  void flush() {
    final rem = _streamBuf.takeBytes();
    if (rem.length >= 4) {
      _processNal(rem);
    }
    _emitCurrentAu();
  }

  List<int> _findStartCodes(Uint8List data) {
    final out = <int>[];
    final len = data.length;
    int i = 0;
    while (i + 3 < len) {
      if (data[i] == 0x00 && data[i + 1] == 0x00) {
        if (data[i + 2] == 0x01) {
          out.add(i);
          i += 3;
          continue;
        } else if (data[i + 2] == 0x00 && data[i + 3] == 0x01) {
          out.add(i);
          i += 4;
          continue;
        }
      }
      i++;
    }
    return out;
  }

  void _processNal(Uint8List nal) {
    int hdrOffset = 0;
    if (nal.length >= 4 &&
        nal[0] == 0x00 &&
        nal[1] == 0x00 &&
        nal[2] == 0x00 &&
        nal[3] == 0x01) {
      hdrOffset = 4;
    } else if (nal.length >= 3 &&
        nal[0] == 0x00 &&
        nal[1] == 0x00 &&
        nal[2] == 0x01) {
      hdrOffset = 3;
    } else {
      return;
    }
    if (hdrOffset >= nal.length) return;

    bool isVcl = false;
    bool isKeyframeNal = false;
    bool startsNewAu = false;

    if (hevc) {
      final nalType = (nal[hdrOffset] >> 1) & 0x3F;
      isVcl = nalType <= 31;
      isKeyframeNal =
          nalType == 19 || nalType == 20 || nalType == 21 ||
          nalType == 32 || nalType == 33;
      if (nalType == 32 || nalType == 33 || nalType == 34 || nalType == 35 ||
          nalType == 39) {
        // VPS / SPS / PPS / AUD / PREFIX_SEI
        startsNewAu = _auHasVcl;
      } else if (isVcl && hdrOffset + 2 < nal.length) {
        // first_slice_segment_in_pic_flag is MSB of byte after 2-byte header.
        final firstSlice = (nal[hdrOffset + 2] & 0x80) != 0;
        startsNewAu = _auHasVcl && firstSlice;
      }
    } else {
      final nalType = nal[hdrOffset] & 0x1F;
      isVcl = nalType >= 1 && nalType <= 5;
      isKeyframeNal = nalType == 5 || nalType == 7;
      if (nalType == 6 || nalType == 7 || nalType == 8 || nalType == 9) {
        // SEI / SPS / PPS / AUD
        startsNewAu = _auHasVcl;
      } else if (isVcl && hdrOffset + 1 < nal.length) {
        // first_mb_in_slice == 0 (Exp-Golomb '1') => MSB is 1.
        final firstMbZero = (nal[hdrOffset + 1] & 0x80) != 0;
        startsNewAu = _auHasVcl && firstMbZero;
      }
    }

    if (startsNewAu) {
      _emitCurrentAu();
    }

    _auBuf.add(nal);
    if (isVcl) _auHasVcl = true;
    if (isKeyframeNal) _auIsKeyframe = true;
  }

  void _emitCurrentAu() {
    if (_auBuf.isEmpty) return;
    final bytes = _auBuf.takeBytes();
    final key = _auIsKeyframe;
    _auHasVcl = false;
    _auIsKeyframe = false;
    onFrame(bytes, key);
  }
}
