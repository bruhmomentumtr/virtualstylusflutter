import 'dart:io';
import 'package:flutter/services.dart';

/// Shared network port constants used by VirtualStylus.
class VirtualStylusPorts {
  static const int stylusUdp = 4000;
  static const int controlTcp = 4001;
  static const int hwVideoTcp = 4002;
  static const int discoveryUdp = 4003;

  static const String footerLabel =
      'UDP $stylusUdp (Stylus) • TCP $controlTcp (Kontrol/Sinyal) • TCP $hwVideoTcp (HW Görüntü) • UDP $discoveryUdp (Ağ Tarama) • Dinamik UDP (WebRTC Yedek)';
}

/// Validates a strict canonical IPv4 address (4 octets, 0..255 each).
bool isValidIpv4(String input) {
  final trimmed = input.trim();
  if (trimmed.isEmpty) return false;
  final parts = trimmed.split('.');
  if (parts.length != 4) return false;
  for (final part in parts) {
    if (part.isEmpty || part.length > 3) return false;
    if (part.length > 1 && part.startsWith('0')) return false;
    final val = int.tryParse(part);
    if (val == null || val < 0 || val > 255) return false;
  }
  return true;
}

/// Extracts a valid IPv4 address from a QR code payload.
/// Accepts plain IPv4 (`192.168.1.50`), `virtualstylus://192.168.1.50`,
/// or `192.168.1.50:4001`.
String? extractIpv4FromQr(String? raw) {
  if (raw == null) return null;
  var text = raw.trim();
  if (text.isEmpty) return null;

  if (text.toLowerCase().startsWith('virtualstylus://')) {
    text = text.substring('virtualstylus://'.length);
    final slashIdx = text.indexOf('/');
    if (slashIdx >= 0) text = text.substring(0, slashIdx);
    final queryIdx = text.indexOf('?');
    if (queryIdx >= 0) text = text.substring(0, queryIdx);
  }

  final colonIdx = text.indexOf(':');
  if (colonIdx > 0) {
    text = text.substring(0, colonIdx);
  }

  if (isValidIpv4(text)) return text;

  final match = RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}\b').firstMatch(raw);
  if (match != null) {
    final candidate = match.group(0)!;
    if (isValidIpv4(candidate)) return candidate;
  }
  return null;
}

/// Strict IPv4 input formatter for mobile keyboards:
/// - Converts `,` to `.` (Turkish & European numeric keypads)
/// - Strips invalid characters (`:`, spaces, letters, etc.)
/// - Blocks leading dots, double dots, >3 dots, and octets >255
/// - Auto-inserts `.` when typing a 4th digit or a digit that would exceed 255
///   (only on insertion, so backspace always works naturally)
class Ipv4TextInputFormatter extends TextInputFormatter {
  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    // Allow full clearing or deletion without auto-dot interference.
    final isDeleting = newValue.text.length < oldValue.text.length;
    if (newValue.text.isEmpty) {
      return newValue;
    }

    // Normalize comma (common on Turkish decimal keyboards) to dot and strip
    // anything that is not a digit or dot.
    final normalized = newValue.text.replaceAll(',', '.');
    final filtered = StringBuffer();
    for (int i = 0; i < normalized.length; i++) {
      final ch = normalized[i];
      if ((ch.codeUnitAt(0) >= 48 && ch.codeUnitAt(0) <= 57) || ch == '.') {
        filtered.write(ch);
      }
    }

    final raw = filtered.toString();
    if (raw.isEmpty) {
      return const TextEditingValue(
        text: '',
        selection: TextSelection.collapsed(offset: 0),
      );
    }

    // Rebuild strictly valid partial IPv4.
    final out = StringBuffer();
    int dots = 0;
    String currentOctet = '';

    for (int i = 0; i < raw.length; i++) {
      final ch = raw[i];
      if (ch == '.') {
        if (currentOctet.isEmpty || dots >= 3) {
          continue; // Disallow leading dot, consecutive dots, or >3 dots.
        }
        out.write('.');
        dots++;
        currentOctet = '';
        continue;
      }

      // Digit
      final nextOctet = currentOctet + ch;

      // Disallow leading zeros like "00" or "01"; if user types digit after "0",
      // auto-advance to next octet when inserting.
      if (currentOctet == '0') {
        if (!isDeleting && dots < 3) {
          out.write('.');
          dots++;
          out.write(ch);
          currentOctet = ch;
        }
        continue;
      }

      final nextVal = int.tryParse(nextOctet);
      if (nextVal != null && nextVal <= 255 && nextOctet.length <= 3) {
        out.write(ch);
        currentOctet = nextOctet;
        // Auto-append dot after completing a 3-digit octet (e.g., 192 -> 192.)
        // only when inserting at the end and fewer than 3 dots exist.
        if (!isDeleting &&
            currentOctet.length == 3 &&
            dots < 3 &&
            i == raw.length - 1 &&
            newValue.selection.baseOffset == newValue.text.length) {
          out.write('.');
          dots++;
          currentOctet = '';
        }
      } else {
        // Adding this digit exceeds 255 or 3 digits: start next octet if room.
        if (!isDeleting && dots < 3 && currentOctet.isNotEmpty) {
          out.write('.');
          dots++;
          out.write(ch);
          currentOctet = ch;
        }
      }
    }

    final resultText = out.toString();
    int selectionOffset = newValue.selection.end;
    if (selectionOffset > resultText.length) {
      selectionOffset = resultText.length;
    }
    if (!isDeleting &&
        newValue.selection.baseOffset == newValue.text.length) {
      selectionOffset = resultText.length;
    }

    return TextEditingValue(
      text: resultText,
      selection: TextSelection.collapsed(offset: selectionOffset),
    );
  }
}

/// Represents a local IPv4 network adapter on Windows.
class NetworkAdapterInfo {
  final String name;
  final String ip;
  final bool isVirtual;
  final bool isLinkLocal;

  const NetworkAdapterInfo({
    required this.name,
    required this.ip,
    required this.isVirtual,
    required this.isLinkLocal,
  });

  String get displayLabel => isVirtual ? '$name (Sanal)' : name;
}

bool _isVirtualAdapterName(String name) {
  final lower = name.toLowerCase();
  const virtualKeywords = [
    'vethernet',
    'wsl',
    'hyper-v',
    'vmware',
    'vmnet',
    'virtualbox',
    'vbox',
    'docker',
    'tailscale',
    'zerotier',
    'hamachi',
    'wireguard',
    'nordlynx',
    'radmin',
    'openvpn',
    'tap-windows',
    'wintun',
    'bluetooth',
    'loopback',
    'virtual',
    'pseudo',
    'teredo',
    'isatap',
  ];
  for (final kw in virtualKeywords) {
    if (lower.contains(kw)) return true;
  }
  return false;
}

int _adapterPriorityScore(NetworkAdapterInfo a) {
  int score = 0;
  if (!a.isVirtual) score += 100;
  if (!a.isLinkLocal) score += 50;

  final lower = a.name.toLowerCase();
  if (lower.contains('wi-fi') ||
      lower.contains('wifi') ||
      lower.contains('wlan') ||
      lower.contains('wireless')) {
    score += 30;
  } else if (lower.contains('ethernet') || lower.startsWith('eth')) {
    score += 25;
  }

  // Prefer standard RFC1918 LAN ranges (192.168.x.x highest for home/office Wi-Fi).
  if (a.ip.startsWith('192.168.')) {
    score += 20;
  } else if (a.ip.startsWith('10.')) {
    score += 15;
  } else if (RegExp(r'^172\.(1[6-9]|2\d|3[0-1])\.').hasMatch(a.ip)) {
    score += 10;
  }
  return score;
}

/// Lists all non-loopback IPv4 network adapters sorted with physical LAN
/// adapters (Wi-Fi / Ethernet) first and virtual adapters last.
Future<List<NetworkAdapterInfo>> listLocalIpv4Adapters() async {
  final interfaces = await NetworkInterface.list(
    type: InternetAddressType.IPv4,
    includeLoopback: false,
    includeLinkLocal: true,
  );

  final adapters = <NetworkAdapterInfo>[];
  final seenIps = <String>{};

  for (final iface in interfaces) {
    for (final addr in iface.addresses) {
      if (addr.type != InternetAddressType.IPv4 || addr.isLoopback) continue;
      final ip = addr.address;
      if (!seenIps.add(ip)) continue;
      final linkLocal = ip.startsWith('169.254.');
      final virtual = _isVirtualAdapterName(iface.name) || linkLocal;
      adapters.add(
        NetworkAdapterInfo(
          name: iface.name,
          ip: ip,
          isVirtual: virtual,
          isLinkLocal: linkLocal,
        ),
      );
    }
  }

  adapters.sort((a, b) {
    final diff = _adapterPriorityScore(b).compareTo(_adapterPriorityScore(a));
    if (diff != 0) return diff;
    return a.name.compareTo(b.name);
  });

  // Hide APIPA 169.254.x.x if any real IPv4 address exists.
  final nonLinkLocal = adapters.where((a) => !a.isLinkLocal).toList();
  return nonLinkLocal.isNotEmpty ? nonLinkLocal : adapters;
}
