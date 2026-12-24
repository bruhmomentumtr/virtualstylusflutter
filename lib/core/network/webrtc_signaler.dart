import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';

class WebRtcSignaler {
  ServerSocket? _server;
  Socket? _socket;
  StreamSubscription<Uint8List>? _socketSub;
  Timer? _heartbeatTimer;
  DateTime _lastRxTime = DateTime.now();
  final List<int> _rxBytes = <int>[];

  final int port;
  final bool enableHeartbeat;
  final Function(Map<String, dynamic> data)? onMessage;
  final Function(String ip)? onConnect;
  final VoidCallback? onDisconnect;
  final Function(int rttMs)? onPingRtt;

  static const Duration _heartbeatInterval = Duration(milliseconds: 2500);
  static const Duration _heartbeatTimeout = Duration(seconds: 8);
  static const Duration _staleReplaceThreshold = Duration(seconds: 4);

  WebRtcSignaler({
    this.port = 4001,
    this.enableHeartbeat = true,
    this.onMessage,
    this.onConnect,
    this.onDisconnect,
    this.onPingRtt,
  });

  bool get isConnected => _socket != null;

  // Windows side starts server
  Future<void> startServer() async {
    try {
      _server = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        port,
        shared: true,
      );
      debugPrint("Signaler listening on port $port");
      _server!.listen((Socket socket) {
        final incomingIp = socket.remoteAddress.address;
        if (_socket != null) {
          String? activeIp;
          try {
            activeIp = _socket!.remoteAddress.address;
          } catch (_) {}
          final isSamePeer = activeIp != null && activeIp == incomingIp;
          final isGhost =
              DateTime.now().difference(_lastRxTime) > _staleReplaceThreshold;
          if (isSamePeer || isGhost) {
            // Replace ghost or reconnecting socket cleanly without firing a
            // spurious disconnect after the new connection is active.
            _detachActiveSocket(notifyDisconnect: false);
          } else {
            // Reject simultaneous connection from a different device.
            socket.destroy();
            return;
          }
        }
        _attachSocket(socket, incomingIp);
      });
    } catch (e) {
      debugPrint("Failed to start signaler server: $e");
    }
  }

  // Android side connects to server; returns true iff TCP handshake succeeds.
  Future<bool> connect(
    String targetIp, {
    Duration timeout = const Duration(seconds: 4),
  }) async {
    _detachActiveSocket(notifyDisconnect: false);
    try {
      final socket = await Socket.connect(targetIp, port, timeout: timeout);
      debugPrint("Signaler connected to $targetIp:$port");
      _attachSocket(socket, targetIp);
      return true;
    } catch (e) {
      debugPrint("Failed to connect signaler to $targetIp: $e");
      return false;
    }
  }

  void _attachSocket(Socket socket, String peerIp) {
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    _rxBytes.clear();
    _lastRxTime = DateTime.now();
    _socket = socket;

    _startHeartbeat(socket);
    _listenToSocket(socket);
    onConnect?.call(peerIp);
  }

  void _startHeartbeat(Socket activeSocket) {
    _heartbeatTimer?.cancel();
    if (!enableHeartbeat) return;
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      if (_socket != activeSocket) {
        _heartbeatTimer?.cancel();
        return;
      }
      if (DateTime.now().difference(_lastRxTime) > _heartbeatTimeout) {
        debugPrint("Signaler heartbeat timeout — closing dead socket");
        _detachActiveSocket(notifyDisconnect: true);
        return;
      }
      sendMessage({
        'type': '_ping',
        'ts': DateTime.now().millisecondsSinceEpoch,
      });
    });
  }

  void _listenToSocket(Socket activeSocket) {
    _socketSub?.cancel();
    _socketSub = activeSocket.listen(
      (Uint8List data) {
        if (_socket != activeSocket) return;
        _lastRxTime = DateTime.now();
        _rxBytes.addAll(data);

        // Extract complete newline-delimited UTF-8 JSON frames safely so
        // multi-byte characters split across TCP chunks never throw.
        while (true) {
          final nlIdx = _rxBytes.indexOf(0x0A);
          if (nlIdx < 0) break;
          final lineBytes = _rxBytes.sublist(0, nlIdx);
          _rxBytes.removeRange(0, nlIdx + 1);
          if (lineBytes.isEmpty) continue;

          try {
            final msgStr = utf8.decode(lineBytes, allowMalformed: true).trim();
            if (msgStr.isEmpty) continue;
            final decoded = jsonDecode(msgStr);
            if (decoded is! Map) continue;
            final msg = Map<String, dynamic>.from(decoded);
            final type = msg['type'];
            if (type == '_ping') {
              sendMessage({'type': '_pong', 'ts': msg['ts']});
              continue;
            }
            if (type == '_pong') {
              final ts = (msg['ts'] as num?)?.toInt();
              if (ts != null) {
                final rtt = DateTime.now().millisecondsSinceEpoch - ts;
                if (rtt >= 0 && rtt < 10000) {
                  onPingRtt?.call(rtt);
                }
              }
              continue;
            }
            onMessage?.call(msg);
          } catch (e) {
            debugPrint("Failed to parse message: $e");
          }
        }

        // Prevent unbounded memory growth if malformed garbage lacks newlines.
        if (_rxBytes.length > 512 * 1024) {
          _rxBytes.clear();
        }
      },
      onDone: () {
        if (_socket != activeSocket) return;
        _detachActiveSocket(notifyDisconnect: true);
      },
      onError: (e) {
        if (_socket != activeSocket) return;
        debugPrint("Signaler socket error: $e");
        _detachActiveSocket(notifyDisconnect: true);
      },
      cancelOnError: true,
    );
  }

  void _detachActiveSocket({required bool notifyDisconnect}) {
    final prev = _socket;
    _socket = null;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _socketSub?.cancel();
    _socketSub = null;
    _rxBytes.clear();
    if (prev != null) {
      try {
        prev.destroy();
      } catch (_) {}
      if (notifyDisconnect) {
        onDisconnect?.call();
      }
    }
  }

  void sendMessage(Map<String, dynamic> message) {
    final sock = _socket;
    if (sock == null) return;
    try {
      final str = '${jsonEncode(message)}\n';
      sock.write(str);
    } catch (e) {
      debugPrint("Failed to write signaler message: $e");
      _detachActiveSocket(notifyDisconnect: true);
    }
  }

  void stop() {
    _detachActiveSocket(notifyDisconnect: false);
    try {
      _server?.close();
    } catch (_) {}
    _server = null;
  }
}
