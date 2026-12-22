import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'ipv4_utils.dart';

const String _kDiscoverMagic = 'VIRTUALSTYLUS_DISCOVER_V1';

class DiscoveredHost {
  final String ip;
  final String hostName;
  final bool mirrorEnabled;
  final bool busy;

  const DiscoveredHost({
    required this.ip,
    required this.hostName,
    required this.mirrorEnabled,
    required this.busy,
  });
}

/// Runs on Windows (UDP 4003) and replies to LAN discovery probes from Android
/// tablets with hostname, best matching IP, and mirroring state.
class LanDiscoveryResponder {
  final int port;
  RawDatagramSocket? _socket;
  String Function()? getPreferredIp;
  List<String> Function()? getAllIps;
  bool Function()? getMirrorEnabled;
  bool Function()? getIsBusy;

  LanDiscoveryResponder({
    this.port = VirtualStylusPorts.discoveryUdp,
    this.getPreferredIp,
    this.getAllIps,
    this.getMirrorEnabled,
    this.getIsBusy,
  });

  Future<void> start() async {
    stop();
    try {
      _socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        port,
        reuseAddress: true,
      );
      _socket!.broadcastEnabled = true;
      _socket!.listen((RawSocketEvent event) {
        if (event != RawSocketEvent.read) return;
        while (true) {
          final datagram = _socket?.receive();
          if (datagram == null) break;
          _handleDatagram(datagram);
        }
      });
    } catch (e) {
      debugPrint('LanDiscoveryResponder failed to bind UDP $port: $e');
    }
  }

  void _handleDatagram(Datagram datagram) {
    try {
      final msg = utf8.decode(datagram.data, allowMalformed: true).trim();
      if (msg != _kDiscoverMagic) return;

      final requesterIp = datagram.address.address;
      final allIps = getAllIps?.call() ?? const <String>[];
      final preferredIp = getPreferredIp?.call() ?? '';

      // Pick an IP on the same /24 subnet as the tablet if available,
      // otherwise use the currently selected adapter IP.
      String replyIp = preferredIp;
      final reqPrefix = _subnet24Prefix(requesterIp);
      if (reqPrefix != null) {
        for (final candidate in allIps) {
          if (_subnet24Prefix(candidate) == reqPrefix) {
            replyIp = candidate;
            break;
          }
        }
      }
      if (!isValidIpv4(replyIp) && allIps.isNotEmpty) {
        replyIp = allIps.first;
      }

      final payload = jsonEncode({
        'app': 'virtualstylus',
        'host': Platform.localHostname,
        'ip': replyIp,
        'mirrorEnabled': getMirrorEnabled?.call() ?? true,
        'busy': getIsBusy?.call() ?? false,
      });

      _socket?.send(
        utf8.encode(payload),
        datagram.address,
        datagram.port,
      );
    } catch (e) {
      debugPrint('LanDiscoveryResponder error: $e');
    }
  }

  void stop() {
    _socket?.close();
    _socket = null;
  }
}

/// Runs on Android to discover VirtualStylus Windows hosts on the local network
/// via UDP 4003 broadcast + targeted /24 unicast fallback (works even on Wi-Fi
/// routers that filter global broadcast packets).
class LanDiscoveryScanner {
  final int port;

  const LanDiscoveryScanner({this.port = VirtualStylusPorts.discoveryUdp});

  Future<List<DiscoveredHost>> scan({
    Duration timeout = const Duration(milliseconds: 1800),
    void Function(DiscoveredHost host)? onHostFound,
  }) async {
    final found = <String, DiscoveredHost>{};
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      final sub = socket.listen((RawSocketEvent event) {
        if (event != RawSocketEvent.read) return;
        while (true) {
          final dg = socket?.receive();
          if (dg == null) break;
          try {
            final text = utf8.decode(dg.data, allowMalformed: true).trim();
            final decoded = jsonDecode(text);
            if (decoded is! Map || decoded['app'] != 'virtualstylus') continue;
            final advertisedIp = (decoded['ip'] as String?)?.trim() ?? '';
            final ip = isValidIpv4(advertisedIp)
                ? advertisedIp
                : dg.address.address;
            if (!isValidIpv4(ip)) continue;

            final host = DiscoveredHost(
              ip: ip,
              hostName: (decoded['host'] as String?)?.trim().isNotEmpty == true
                  ? (decoded['host'] as String).trim()
                  : ip,
              mirrorEnabled: decoded['mirrorEnabled'] == true,
              busy: decoded['busy'] == true,
            );
            final isNew = !found.containsKey(ip);
            found[ip] = host;
            if (isNew) {
              onHostFound?.call(host);
            }
          } catch (_) {}
        }
      });

      final probeBytes = utf8.encode(_kDiscoverMagic);

      // Determine local IPv4 subnets so we can send directed broadcast AND
      // targeted /24 unicast probes in case router drops broadcast packets.
      final localAdapters = await listLocalIpv4Adapters();
      final subnetPrefixes = <String>{};
      for (final adapter in localAdapters) {
        final prefix = _subnet24Prefix(adapter.ip);
        if (prefix != null) subnetPrefixes.add(prefix);
      }

      void sendBroadcasts() {
        try {
          socket?.send(probeBytes, InternetAddress('255.255.255.255'), port);
        } catch (_) {}
        for (final prefix in subnetPrefixes) {
          try {
            socket?.send(probeBytes, InternetAddress('$prefix.255'), port);
          } catch (_) {}
        }
      }

      // Send initial broadcast immediately.
      sendBroadcasts();

      // After 250ms, send a second broadcast and also fire fast /24 unicast
      // probes on the primary subnet if nothing replied yet (handles routers
      // that filter broadcast).
      await Future.delayed(const Duration(milliseconds: 250));
      sendBroadcasts();

      if (found.isEmpty && subnetPrefixes.isNotEmpty) {
        final primaryPrefix = subnetPrefixes.first;
        final ownIps = localAdapters.map((a) => a.ip).toSet();
        for (int hostId = 1; hostId <= 254; hostId++) {
          final target = '$primaryPrefix.$hostId';
          if (ownIps.contains(target)) continue;
          try {
            socket.send(probeBytes, InternetAddress(target), port);
          } catch (_) {}
          if (hostId % 32 == 0) {
            await Future.delayed(const Duration(milliseconds: 4));
          }
        }
      }

      final remaining = timeout - const Duration(milliseconds: 300);
      if (remaining > Duration.zero) {
        await Future.delayed(remaining);
      }

      await sub.cancel();
    } catch (e) {
      debugPrint('LanDiscoveryScanner error: $e');
    } finally {
      socket?.close();
    }

    final list = found.values.toList()
      ..sort((a, b) => a.hostName.toLowerCase().compareTo(b.hostName.toLowerCase()));
    return list;
  }
}

String? _subnet24Prefix(String ip) {
  final parts = ip.split('.');
  if (parts.length != 4) return null;
  return '${parts[0]}.${parts[1]}.${parts[2]}';
}
