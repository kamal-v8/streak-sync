import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

class LanPeer {
  const LanPeer({
    required this.deviceId,
    required this.name,
    required this.host,
    required this.port,
    this.lastSeenAt,
    this.lastSyncAt,
  });

  final String deviceId;
  final String name;
  final String host;
  final int port;
  final DateTime? lastSeenAt;
  final DateTime? lastSyncAt;

  String get key => deviceId.isNotEmpty ? deviceId : '$host:$port';

  String get displayName => name.trim().isNotEmpty ? name.trim() : host;

  LanPeer copyWith({
    String? deviceId,
    String? name,
    String? host,
    int? port,
    DateTime? lastSeenAt,
    DateTime? lastSyncAt,
  }) =>
      LanPeer(
        deviceId: deviceId ?? this.deviceId,
        name: name ?? this.name,
        host: host ?? this.host,
        port: port ?? this.port,
        lastSeenAt: lastSeenAt ?? this.lastSeenAt,
        lastSyncAt: lastSyncAt ?? this.lastSyncAt,
      );

  Map<String, Object?> toMap() => {
        'deviceId': deviceId,
        'name': name,
        'host': host,
        'port': port,
        if (lastSeenAt != null) 'lastSeenAt': lastSeenAt!.toIso8601String(),
        if (lastSyncAt != null) 'lastSyncAt': lastSyncAt!.toIso8601String(),
      };

  static LanPeer? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final host = '${raw['host'] ?? ''}'.trim();
    final portRaw = raw['port'];
    final port = portRaw is int
        ? portRaw
        : int.tryParse('$portRaw') ?? LanSyncProtocol.defaultPort;
    if (host.isEmpty || port < 1 || port > 65535) return null;
    return LanPeer(
      deviceId: '${raw['deviceId'] ?? ''}'.trim(),
      name: '${raw['name'] ?? ''}'.trim(),
      host: host,
      port: port,
      lastSeenAt: DateTime.tryParse('${raw['lastSeenAt'] ?? ''}'),
      lastSyncAt: DateTime.tryParse('${raw['lastSyncAt'] ?? ''}'),
    );
  }
}

class LanSyncProtocol {
  const LanSyncProtocol._();

  static const int protocolVersion = 1;
  static const int defaultPort = 47832;
  static const int discoveryPort = 47833;
  static const String filePrefix = 'streak-sync-file:';
  static const Duration maxClockSkew = Duration(minutes: 5);
  static const int maxFileBytes = 25 * 1024 * 1024;
  static const Set<String> mediaFolders = {'covers', 'journey', 'todos', 'focus'};

  static const _alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

  static String generateSecret() {
    final random = Random.secure();
    String chunk() => List.generate(
          4,
          (_) => _alphabet[random.nextInt(_alphabet.length)],
        ).join();
    return '${chunk()}-${chunk()}';
  }

  static String normalizeSecret(String value) =>
      value.trim().toUpperCase().replaceAll(RegExp(r'[\s-]+'), '');

  static String generateNonce() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(16).toRadixString(16),
    ).join();
  }

  static String bodyHash(List<int> bytes) => sha256.convert(bytes).toString();

  static String sign({
    required String secret,
    required String method,
    required String path,
    required String deviceId,
    required int timestampMs,
    required String nonce,
    required String bodySha256,
  }) {
    final key = utf8.encode(normalizeSecret(secret));
    final message = utf8.encode(
      '${method.toUpperCase()}\n$path\n$deviceId\n$timestampMs\n$nonce\n$bodySha256',
    );
    return Hmac(sha256, key).convert(message).toString();
  }

  static bool verifyHeaders({
    required String secret,
    required String method,
    required String path,
    required String deviceId,
    required String timestampHeader,
    required String nonce,
    required String signature,
    required String bodySha256,
    int? nowMs,
  }) {
    final cleanSecret = normalizeSecret(secret);
    if (cleanSecret.isEmpty ||
        deviceId.trim().isEmpty ||
        nonce.trim().isEmpty ||
        signature.trim().isEmpty) {
      return false;
    }
    final ts = int.tryParse(timestampHeader.trim());
    if (ts == null) return false;
    final current = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if ((current - ts).abs() > maxClockSkew.inMilliseconds) return false;
    final expected = sign(
      secret: cleanSecret,
      method: method,
      path: path,
      deviceId: deviceId.trim(),
      timestampMs: ts,
      nonce: nonce.trim(),
      bodySha256: bodySha256,
    );
    return _constantTimeEquals(expected, signature.trim().toLowerCase());
  }

  static List<int> encodeBeacon({
    required String secret,
    required String deviceId,
    required String name,
    required int port,
    int? timestampMs,
  }) {
    final ts = timestampMs ?? DateTime.now().millisecondsSinceEpoch;
    final cleanSecret = normalizeSecret(secret);
    final tag = _signBeacon(
      secret: cleanSecret,
      deviceId: deviceId,
      port: port,
      timestampMs: ts,
    );
    return utf8.encode(
      jsonEncode({
        'app': 'streak',
        'v': protocolVersion,
        'device': deviceId,
        'name': name,
        'port': port,
        'ts': ts,
        'tag': tag,
      }),
    );
  }

  static ({String deviceId, String name, int port, int timestampMs})?
      decodeBeacon(
    List<int> bytes, {
    required String secret,
    int? nowMs,
  }) {
    final cleanSecret = normalizeSecret(secret);
    if (cleanSecret.isEmpty) return null;
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map) return null;
      if (decoded['app'] != 'streak') return null;
      final deviceId = '${decoded['device'] ?? ''}'.trim();
      final name = '${decoded['name'] ?? ''}'.trim();
      final port = decoded['port'];
      final ts = decoded['ts'];
      final tag = '${decoded['tag'] ?? ''}'.trim().toLowerCase();
      if (deviceId.isEmpty ||
          port is! int ||
          port < 1 ||
          port > 65535 ||
          ts is! int ||
          tag.isEmpty) {
        return null;
      }
      final current = nowMs ?? DateTime.now().millisecondsSinceEpoch;
      if ((current - ts).abs() > maxClockSkew.inMilliseconds) return null;
      final expected = _signBeacon(
        secret: cleanSecret,
        deviceId: deviceId,
        port: port,
        timestampMs: ts,
      );
      if (!_constantTimeEquals(expected, tag)) return null;
      return (
        deviceId: deviceId,
        name: name,
        port: port,
        timestampMs: ts,
      );
    } catch (_) {
      return null;
    }
  }

  static String _signBeacon({
    required String secret,
    required String deviceId,
    required int port,
    required int timestampMs,
  }) {
    final key = utf8.encode(secret);
    final msg = utf8.encode('discover\n$deviceId\n$port\n$timestampMs');
    return Hmac(sha256, key).convert(msg).toString();
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static String normalizeDir(String path) =>
      path.replaceAll(r'\', '/').replaceAll(RegExp(r'/+$'), '');

  static (String, String) splitSuffix(String value) {
    final cut = value.indexOf(RegExp(r'[?|]'));
    return cut < 0
        ? (value, '')
        : (value.substring(0, cut), value.substring(cut));
  }

  static bool isValidMediaRef(String ref) {
    final clean = ref.replaceAll(r'\', '/');
    final parts = clean.split('/');
    if (parts.length != 2) return false;
    final folder = parts[0];
    final file = parts[1];
    if (!mediaFolders.contains(folder)) return false;
    if (file.isEmpty ||
        file == '.' ||
        file == '..' ||
        file.contains('..') ||
        file.startsWith('.')) {
      return false;
    }
    return true;
  }

  static Map<String, Object?> dehydratePayload(
    Map<String, Object?> payload,
    String dataDir,
  ) {
    final root = normalizeDir(dataDir);
    if (root.isEmpty) return payload;
    final prefix = '$root/';

    Object? walk(Object? value) => switch (value) {
          Map() => <String, Object?>{
              for (final entry in value.entries)
                '${entry.key}': walk(entry.value),
            },
          List() => [for (final item in value) walk(item)],
          String() => _dehydrateString(value, prefix),
          _ => value,
        };

    return walk(payload) as Map<String, Object?>;
  }

  static String _dehydrateString(String value, String prefix) {
    final (rawPath, suffix) = splitSuffix(value);
    final normalized = rawPath.replaceAll(r'\', '/');
    if (normalized.startsWith(prefix)) {
      final rel = normalized.substring(prefix.length);
      if (isValidMediaRef(rel)) return '$filePrefix$rel$suffix';
    }
    return value;
  }

  static Map<String, Object?> hydratePayload(
    Map<String, Object?> payload,
    String dataDir,
  ) {
    final root = normalizeDir(dataDir);
    if (root.isEmpty) return payload;

    Object? walk(Object? value) => switch (value) {
          Map() => <String, Object?>{
              for (final entry in value.entries)
                '${entry.key}': walk(entry.value),
            },
          List() => [for (final item in value) walk(item)],
          String() => _hydrateString(value, root),
          _ => value,
        };

    return walk(payload) as Map<String, Object?>;
  }

  static String _hydrateString(String value, String root) {
    if (!value.startsWith(filePrefix)) return value;
    final (rawRef, suffix) = splitSuffix(value.substring(filePrefix.length));
    if (!isValidMediaRef(rawRef)) return value;
    return '$root/$rawRef$suffix';
  }

  static Set<String> collectMediaRefs(Map<String, Object?> dehydratedPayload) {
    final refs = <String>{};
    void walk(Object? value) {
      if (value is Map) {
        for (final v in value.values) {
          walk(v);
        }
      } else if (value is List) {
        for (final item in value) {
          walk(item);
        }
      } else if (value is String && value.startsWith(filePrefix)) {
        final (ref, _) = splitSuffix(value.substring(filePrefix.length));
        if (isValidMediaRef(ref)) refs.add(ref);
      }
    }

    walk(dehydratedPayload);
    return refs;
  }

  static List<String> missingMediaRefs(
    Map<String, Object?> dehydratedPayload,
    String dataDir,
  ) {
    final root = normalizeDir(dataDir);
    if (root.isEmpty) return const [];
    final missing = <String>[];
    for (final ref in collectMediaRefs(dehydratedPayload)) {
      if (!File('$root/$ref').existsSync()) missing.add(ref);
    }
    return missing..sort();
  }
}
