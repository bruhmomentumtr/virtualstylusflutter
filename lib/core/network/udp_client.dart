import 'dart:io';
import 'stylus_event.dart';

class UdpClient {
  final String targetIp;
  final int port;
  RawDatagramSocket? _socket;
  InternetAddress? _targetAddress;

  UdpClient({required this.targetIp, this.port = 4000});

  Future<void> connect() async {
    _targetAddress = InternetAddress.tryParse(targetIp);
    _socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    print('UDP Client ready on port ${_socket?.port}, targeting $targetIp:$port');
  }

  void sendEvent(StylusEvent event) {
    final sock = _socket;
    final address = _targetAddress;
    if (sock == null || address == null) return;
    try {
      sock.send(event.toBytes(), address, port);
    } catch (e) {
      print('Error sending event: $e');
    }
  }

  void dispose() {
    _socket?.close();
    _socket = null;
    _targetAddress = null;
  }
}
