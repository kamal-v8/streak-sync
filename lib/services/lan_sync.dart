import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:streak/core/database/local_store.dart';
import 'package:streak/core/utils/app_dirs.dart';
import 'package:streak/services/backup_service.dart';
import 'package:streak/services/folder_sync.dart';
import 'package:streak/services/lan_sync_protocol.dart';

class LanSyncResult {
  const LanSyncResult({
    required this.syncedPeers,
    required this.broughtChanges,
    this.errors = const [],
  });

  final int syncedPeers;
  final int broughtChanges;
  final List<String> errors;

  bool get ok => errors.isEmpty;
}

class LanSyncService extends ChangeNotifier {
  LanSyncService._();

  static final LanSyncService instance = LanSyncService._();

  static const _enabledKey = 'lanSyncEnabled';
  static const _autoKey = 'lanSyncAuto';
  static const _portKey = 'lanSyncPort';
  static const _secretKey = 'lanSyncSecret';
  static const _nameKey = 'lanSyncDeviceName';
  static const _peersKey = 'lanSyncPeers';

  static const _settle = Duration(seconds: 4);
  static const _periodic = Duration(seconds: 60);
  static const _connectTimeout = Duration(seconds: 8);
  static const _requestTimeout = Duration(seconds: 25);
  static const _platformChannel = MethodChannel('streak/app_icon');

  HttpServer? _server;
  RawDatagramSocket? _discoverySocket;
  Timer? _soon;
  Timer? _ticker;
  Future<void> Function()? _reload;

  bool _active = false;
  bool _busy = false;
  bool _again = false;
  bool _dirty = false;
  DateTime? _lastSyncAt;
  String? _lastError;
  int? _boundPort;

  bool get enabled => LocalStore.setting(_enabledKey, false);
  bool get autoSync => LocalStore.setting(_autoKey, true);
  int get port => LocalStore.setting(_portKey, LanSyncProtocol.defaultPort);
  int? get activePort => _boundPort ?? _server?.port;
  bool get isRunning => _server != null;
  bool get isSyncing => _busy;
  DateTime? get lastSyncAt => _lastSyncAt;
  String? get lastError => _lastError;

  String get secret {
    final saved = LocalStore.setting(_secretKey, '');
    if (saved.isNotEmpty) return saved;
    final generated = LanSyncProtocol.generateSecret();
    LocalStore.writeSetting(_secretKey, generated);
    return generated;
  }

  String get deviceName {
    final saved = LocalStore.setting(_nameKey, '');
    if (saved.isNotEmpty) return saved;
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) return host;
    } catch (_) {}
    return Platform.operatingSystem;
  }

  List<LanPeer> get peers {
    final raw = LocalStore.setting<List<dynamic>>(_peersKey, const []);
    final out = <LanPeer>[];
    for (final item in raw) {
      final peer = LanPeer.fromMap(item);
      if (peer != null) out.add(peer);
    }
    return out;
  }

  Future<void> start({required Future<void> Function() reload}) async {
    _reload = reload;
    _active = true;
    await resume();
  }

  Future<void> resume() async {
    _active = true;
    if (!enabled) {
      await _shutdownSockets();
      return;
    }
    await _ensureServer();
    await _ensureDiscovery();
    _ticker?.cancel();
    _ticker = Timer.periodic(_periodic, (_) {
      unawaited(broadcastPresence());
      if (autoSync) unawaited(syncAll(quiet: true));
    });
    unawaited(broadcastPresence());
    if (autoSync) unawaited(syncAll(quiet: true));
  }

  Future<void> pause() async {
    _active = false;
    _ticker?.cancel();
    _ticker = null;
    _soon?.cancel();
    if (_dirty && enabled && autoSync) {
      await syncAll(quiet: true);
    }
    await _shutdownSockets();
  }

  Future<void> stop() async {
    _active = false;
    _ticker?.cancel();
    _ticker = null;
    _soon?.cancel();
    await _shutdownSockets();
  }

  void notifyLocalChange() {
    _dirty = true;
    if (!enabled || !autoSync || !_active) return;
    _soon?.cancel();
    _soon = Timer(_settle, () => unawaited(syncAll(quiet: true)));
  }

  Future<void> setEnabled(bool value) async {
    await LocalStore.writeSetting(_enabledKey, value);
    if (value) {
      if (LocalStore.setting(_secretKey, '').isEmpty) {
        await LocalStore.writeSetting(
          _secretKey,
          LanSyncProtocol.generateSecret(),
        );
      }
      if (_active) {
        await resume();
      } else {
        await _ensureServer();
        await _ensureDiscovery();
      }
    } else {
      _ticker?.cancel();
      _ticker = null;
      _soon?.cancel();
      await _shutdownSockets();
    }
    notifyListeners();
  }

  Future<void> setAutoSync(bool value) async {
    await LocalStore.writeSetting(_autoKey, value);
    if (_active && enabled) {
      if (value) {
        await resume();
      } else {
        _soon?.cancel();
      }
    }
    notifyListeners();
  }

  Future<void> setDeviceName(String value) async {
    final trimmed = value.trim();
    await LocalStore.writeSetting(_nameKey, trimmed);
    if (enabled && _active) unawaited(broadcastPresence());
    notifyListeners();
  }

  Future<void> setSecret(String value) async {
    final display = value.trim().toUpperCase();
    if (LanSyncProtocol.normalizeSecret(display).isEmpty) return;
    await LocalStore.writeSetting(_secretKey, display);
    if (enabled && _active) unawaited(broadcastPresence());
    notifyListeners();
  }

  Future<String> regenerateSecret() async {
    final next = LanSyncProtocol.generateSecret();
    await LocalStore.writeSetting(_secretKey, next);
    if (enabled && _active) unawaited(broadcastPresence());
    notifyListeners();
    return next;
  }

  Future<void> setPort(int value) async {
    if (value < 1024 || value > 65535) return;
    await LocalStore.writeSetting(_portKey, value);
    if (enabled) {
      await _stopServer();
      await _ensureServer();
      if (_active) unawaited(broadcastPresence());
    }
    notifyListeners();
  }

  Future<void> removePeer(LanPeer target) async {
    final next = peers.where((p) => p.key != target.key).toList();
    await _savePeers(next);
    notifyListeners();
  }

  Future<List<String>> localAddresses() async {
    final preferred = <String>[];
    final fallback = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        final virtual = _isVirtualInterface(iface.name);
        for (final addr in iface.addresses) {
          if (addr.isLoopback) continue;
          final ip = addr.address;
          if (virtual) {
            if (!fallback.contains(ip) && !preferred.contains(ip)) {
              fallback.add(ip);
            }
          } else if (!preferred.contains(ip)) {
            preferred.add(ip);
          }
        }
      }
    } catch (e) {
      debugPrint('Could not list network interfaces: $e');
    }
    return preferred.isNotEmpty ? preferred : fallback;
  }

  static bool _isVirtualInterface(String name) {
    final lower = name.toLowerCase();
    const prefixes = [
      'virbr',
      'docker',
      'br-',
      'veth',
      'vmnet',
      'vboxnet',
      'lxc',
      'lxd',
      'podman',
      'cni',
      'flannel',
      'dummy',
      'rmnet',
    ];
    for (final prefix in prefixes) {
      if (lower.startsWith(prefix)) return true;
    }
    return false;
  }

  Future<void> _setAndroidMulticastLock(bool acquire) async {
    if (!Platform.isAndroid) return;
    try {
      await _platformChannel.invokeMethod<void>(
        'setMulticastLock',
        {'enabled': acquire},
      );
    } catch (_) {}
  }

  @visibleForTesting
  Future<int> startServerForTest({
    InternetAddress? address,
    int? listenPort,
    Future<void> Function()? reload,
  }) async {
    _reload = reload;
    await _stopServer();
    _server = await HttpServer.bind(
      address ?? InternetAddress.loopbackIPv4,
      listenPort ?? 0,
      shared: true,
    );
    _boundPort = _server!.port;
    _server!.listen(_handleHttp);
    return _boundPort!;
  }

  @visibleForTesting
  Future<void> stopForTest() => _shutdownSockets();

  Future<void> _ensureServer() async {
    if (_server != null) return;
    try {
      _server = await HttpServer.bind(
        InternetAddress.anyIPv4,
        port,
        shared: true,
      );
      _boundPort = _server!.port;
      _lastError = null;
      _server!.listen(
        _handleHttp,
        onError: (Object e) => debugPrint('LAN sync server error: $e'),
      );
    } catch (e) {
      _lastError = 'Could not bind port $port: $e';
      debugPrint(_lastError);
    }
    notifyListeners();
  }

  Future<void> _stopServer() async {
    final srv = _server;
    _server = null;
    _boundPort = null;
    if (srv != null) {
      await srv.close(force: true);
    }
  }

  Future<void> _ensureDiscovery() async {
    if (_discoverySocket != null) return;
    await _setAndroidMulticastLock(true);
    try {
      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        LanSyncProtocol.discoveryPort,
        reuseAddress: true,
      );
      socket.broadcastEnabled = true;
      _discoverySocket = socket;
      socket.listen(
        (event) {
          if (event != RawSocketEvent.read) return;
          final datagram = socket.receive();
          if (datagram == null) return;
          _onBeacon(datagram);
        },
        onError: (Object e) => debugPrint('LAN discovery error: $e'),
      );
    } catch (e) {
      debugPrint('Could not bind LAN discovery socket: $e');
    }
  }

  Future<void> _shutdownSockets() async {
    await _stopServer();
    final udp = _discoverySocket;
    _discoverySocket = null;
    udp?.close();
    await _setAndroidMulticastLock(false);
    notifyListeners();
  }

  Future<void> broadcastPresence() async {
    if (!enabled) return;
    final socket = _discoverySocket;
    if (socket == null) return;
    final payload = LanSyncProtocol.encodeBeacon(
      secret: secret,
      deviceId: LocalStore.deviceId,
      name: deviceName,
      port: activePort ?? port,
    );
    final targets = <InternetAddress>{InternetAddress('255.255.255.255')};
    for (final ip in await localAddresses()) {
      final parts = ip.split('.');
      if (parts.length == 4) {
        targets.add(InternetAddress('${parts[0]}.${parts[1]}.${parts[2]}.255'));
      }
    }
    for (final target in targets) {
      try {
        socket.send(payload, target, LanSyncProtocol.discoveryPort);
      } catch (_) {}
    }
  }

  void _onBeacon(Datagram datagram) {
    final parsed = LanSyncProtocol.decodeBeacon(
      datagram.data,
      secret: secret,
    );
    if (parsed == null || parsed.deviceId == LocalStore.deviceId) return;
    final host = datagram.address.address;
    final existing = peers.where((p) => p.deviceId == parsed.deviceId).firstOrNull;
    final next = LanPeer(
      deviceId: parsed.deviceId,
      name: parsed.name,
      host: host,
      port: parsed.port,
      lastSeenAt: DateTime.now(),
      lastSyncAt: existing?.lastSyncAt,
    );
    unawaited(_upsertPeer(next));
  }

  Future<void> _upsertPeer(LanPeer peer) async {
    final current = peers;
    final updated = <LanPeer>[];
    var replaced = false;
    for (final item in current) {
      final sameDevice = peer.deviceId.isNotEmpty && item.deviceId == peer.deviceId;
      final sameAddr = item.host == peer.host && item.port == peer.port;
      if (sameDevice || sameAddr) {
        if (!replaced) {
          updated.add(
            peer.copyWith(
              lastSyncAt: peer.lastSyncAt ?? item.lastSyncAt,
              lastSeenAt: peer.lastSeenAt ?? item.lastSeenAt,
            ),
          );
          replaced = true;
        }
      } else {
        updated.add(item);
      }
    }
    if (!replaced) updated.add(peer);
    await _savePeers(updated);
    notifyListeners();
  }

  Future<void> _savePeers(List<LanPeer> list) => LocalStore.writeSetting(
        _peersKey,
        list.map((p) => p.toMap()).toList(),
      );

  Future<LanSyncResult> syncAll({bool quiet = false}) async {
    if (!enabled) {
      return const LanSyncResult(syncedPeers: 0, broughtChanges: 0);
    }
    if (_busy) {
      _again = true;
      return const LanSyncResult(syncedPeers: 0, broughtChanges: 0);
    }
    _busy = true;
    if (!quiet) notifyListeners();

    var synced = 0;
    var brought = 0;
    final errors = <String>[];

    try {
      await broadcastPresence();
      if (!quiet) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      final snapshot = peers;
      for (final peer in snapshot) {
        final outcome = await _syncOne(peer);
        if (outcome.error != null) {
          errors.add('${peer.displayName}: ${outcome.error}');
        } else {
          synced++;
          brought += outcome.brought;
        }
      }
      _dirty = false;
      if (synced > 0) _lastSyncAt = DateTime.now();
      _lastError = errors.isEmpty ? null : errors.first;
    } finally {
      _busy = false;
      notifyListeners();
      if (_again) {
        _again = false;
        unawaited(syncAll(quiet: true));
      }
    }
    return LanSyncResult(
      syncedPeers: synced,
      broughtChanges: brought,
      errors: errors,
    );
  }

  Future<({int brought, String? error, LanPeer? peer})> syncWithHost(
    String host, {
    int? targetPort,
  }) async {
    final cleanHost = host.trim();
    if (cleanHost.isEmpty) {
      return (brought: 0, error: 'Host address is empty', peer: null);
    }
    final usePort = targetPort ?? LanSyncProtocol.defaultPort;
    final existing = peers
        .where((p) => p.host == cleanHost && p.port == usePort)
        .firstOrNull;
    final candidate = existing ??
        LanPeer(
          deviceId: '',
          name: cleanHost,
          host: cleanHost,
          port: usePort,
        );
    _busy = true;
    notifyListeners();
    try {
      final outcome = await _syncOne(candidate);
      if (outcome.error == null) {
        _lastSyncAt = DateTime.now();
        _lastError = null;
      } else {
        _lastError = outcome.error;
      }
      return outcome;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<({int brought, String? error, LanPeer? peer})> _syncOne(
    LanPeer peer,
  ) async {
    final client = HttpClient()..connectionTimeout = _connectTimeout;
    try {
      final dataDir = (await appDataDir()).path;
      final localDehydrated = LanSyncProtocol.dehydratePayload(
        BackupService.snapshotPayload(),
        dataDir,
      );
      final bodyBytes = utf8.encode(jsonEncode(localDehydrated));
      final respBytes = await _signedRequest(
        client: client,
        method: 'POST',
        host: peer.host,
        port: peer.port,
        path: '/v1/sync',
        bodyBytes: bodyBytes,
        extraHeaders: {
          'x-streak-name': Uri.encodeComponent(deviceName),
          'x-streak-port': '${activePort ?? port}',
        },
      );
      final decoded = jsonDecode(utf8.decode(respBytes));
      if (decoded is! Map) {
        return (brought: 0, error: 'Unexpected sync response', peer: null);
      }
      final remoteDevice = '${decoded['deviceId'] ?? ''}'.trim();
      final remoteName = '${decoded['name'] ?? peer.name}'.trim();
      if (remoteDevice == LocalStore.deviceId) {
        return (brought: 0, error: 'Cannot sync a device with itself', peer: null);
      }

      final theirPayload = decoded['payload'];
      if (theirPayload is! Map) {
        return (brought: 0, error: 'Missing sync payload', peer: null);
      }
      final theirDehydrated = Map<String, Object?>.from(theirPayload);
      final clientMissing =
          LanSyncProtocol.missingMediaRefs(theirDehydrated, dataDir);
      for (final ref in clientMissing) {
        await _downloadMedia(client, peer.host, peer.port, ref, dataDir);
      }

      final hydrated = LanSyncProtocol.hydratePayload(theirDehydrated, dataDir);
      final parsed = BackupService.parse(
        jsonEncode(hydrated),
        allowEmpty: true,
      );
      final brought = await LocalStore.guardWrites(
        () => FolderSync.absorbRemote(parsed),
      );
      if (brought > 0) {
        await LocalStore.idle();
        await _reload?.call();
      }

      final needFiles = decoded['needFiles'];
      if (needFiles is List) {
        for (final item in needFiles.whereType<String>()) {
          if (!LanSyncProtocol.isValidMediaRef(item)) continue;
          await _uploadMedia(client, peer.host, peer.port, item, dataDir);
        }
      }

      final updated = LanPeer(
        deviceId: remoteDevice,
        name: remoteName,
        host: peer.host,
        port: peer.port,
        lastSeenAt: DateTime.now(),
        lastSyncAt: DateTime.now(),
      );
      await _upsertPeer(updated);
      return (brought: brought, error: null, peer: updated);
    } on SocketException catch (e) {
      return (brought: 0, error: 'Unreachable (${e.message})', peer: null);
    } on TimeoutException {
      return (brought: 0, error: 'Connection timed out', peer: null);
    } on HttpException catch (e) {
      return (brought: 0, error: e.message, peer: null);
    } catch (e) {
      return (brought: 0, error: '$e', peer: null);
    } finally {
      client.close(force: true);
    }
  }

  Future<List<int>> _signedRequest({
    required HttpClient client,
    required String method,
    required String host,
    required int port,
    required String path,
    String? query,
    List<int> bodyBytes = const [],
    Map<String, String> extraHeaders = const {},
    ContentType? contentType,
  }) async {
    final uri = Uri(
      scheme: 'http',
      host: host,
      port: port,
      path: path,
      query: query,
    );
    final req = await client.openUrl(method, uri).timeout(_requestTimeout);
    final ts = DateTime.now().millisecondsSinceEpoch;
    final nonce = LanSyncProtocol.generateNonce();
    final digest = LanSyncProtocol.bodyHash(bodyBytes);
    final sig = LanSyncProtocol.sign(
      secret: secret,
      method: method,
      path: path,
      deviceId: LocalStore.deviceId,
      timestampMs: ts,
      nonce: nonce,
      bodySha256: digest,
    );
    req.headers.contentType = contentType ?? ContentType.json;
    req.headers.set('x-streak-device', LocalStore.deviceId);
    req.headers.set('x-streak-timestamp', '$ts');
    req.headers.set('x-streak-nonce', nonce);
    req.headers.set('x-streak-auth', sig);
    for (final entry in extraHeaders.entries) {
      req.headers.set(entry.key, entry.value);
    }
    if (bodyBytes.isNotEmpty) {
      req.contentLength = bodyBytes.length;
      req.add(bodyBytes);
    }
    final resp = await req.close().timeout(_requestTimeout);
    final chunks = <int>[];
    await for (final part in resp.timeout(_requestTimeout)) {
      chunks.addAll(part);
      if (chunks.length > LanSyncProtocol.maxFileBytes) {
        throw const HttpException('Response too large');
      }
    }
    if (resp.statusCode == 401) {
      throw const HttpException('Sync code mismatch (401)');
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('HTTP ${resp.statusCode}: ${utf8.decode(chunks)}');
    }
    return chunks;
  }

  Future<void> _downloadMedia(
    HttpClient client,
    String host,
    int port,
    String ref,
    String dataDir,
  ) async {
    if (!LanSyncProtocol.isValidMediaRef(ref)) return;
    try {
      final bytes = await _signedRequest(
        client: client,
        method: 'GET',
        host: host,
        port: port,
        path: '/v1/file',
        query: 'ref=${Uri.encodeQueryComponent(ref)}',
      );
      final target = File('${LanSyncProtocol.normalizeDir(dataDir)}/$ref');
      if (!target.parent.existsSync()) target.parent.createSync(recursive: true);
      final part = File('${target.path}.part');
      await part.writeAsBytes(bytes, flush: true);
      await part.rename(target.path);
    } catch (e) {
      debugPrint('Could not download media $ref: $e');
    }
  }

  Future<void> _uploadMedia(
    HttpClient client,
    String host,
    int port,
    String ref,
    String dataDir,
  ) async {
    if (!LanSyncProtocol.isValidMediaRef(ref)) return;
    final source = File('${LanSyncProtocol.normalizeDir(dataDir)}/$ref');
    if (!source.existsSync()) return;
    try {
      final bytes = await source.readAsBytes();
      if (bytes.length > LanSyncProtocol.maxFileBytes) return;
      await _signedRequest(
        client: client,
        method: 'POST',
        host: host,
        port: port,
        path: '/v1/file',
        query: 'ref=${Uri.encodeQueryComponent(ref)}',
        bodyBytes: bytes,
        contentType: ContentType.binary,
      );
    } catch (e) {
      debugPrint('Could not upload media $ref: $e');
    }
  }

  Future<void> _handleHttp(HttpRequest request) async {
    try {
      final bodyBytes = await _readBody(request);
      if (bodyBytes == null) {
        await _sendJson(
          request.response,
          HttpStatus.requestEntityTooLarge,
          {'error': 'payload_too_large'},
        );
        return;
      }

      final path = request.uri.path;
      final deviceId = request.headers.value('x-streak-device') ?? '';
      final tsHeader = request.headers.value('x-streak-timestamp') ?? '';
      final nonce = request.headers.value('x-streak-nonce') ?? '';
      final sig = request.headers.value('x-streak-auth') ?? '';

      final authorized = LanSyncProtocol.verifyHeaders(
        secret: secret,
        method: request.method,
        path: path,
        deviceId: deviceId,
        timestampHeader: tsHeader,
        nonce: nonce,
        signature: sig,
        bodySha256: LanSyncProtocol.bodyHash(bodyBytes),
      );
      if (!authorized) {
        await _sendJson(
          request.response,
          HttpStatus.unauthorized,
          {'error': 'unauthorized'},
        );
        return;
      }

      if (request.method == 'GET' && path == '/v1/info') {
        await _sendJson(request.response, HttpStatus.ok, {
          'app': 'streak',
          'protocol': LanSyncProtocol.protocolVersion,
          'deviceId': LocalStore.deviceId,
          'name': deviceName,
          'port': activePort ?? port,
        });
        return;
      }

      if (request.method == 'POST' && path == '/v1/sync') {
        await _handleSyncPost(request, deviceId, bodyBytes);
        return;
      }

      if (request.method == 'GET' && path == '/v1/file') {
        await _handleFileGet(request);
        return;
      }

      if (request.method == 'POST' && path == '/v1/file') {
        await _handleFilePost(request, bodyBytes);
        return;
      }

      await _sendJson(
        request.response,
        HttpStatus.notFound,
        {'error': 'not_found'},
      );
    } catch (e) {
      debugPrint('LAN sync HTTP error: $e');
      try {
        await _sendJson(
          request.response,
          HttpStatus.internalServerError,
          {'error': 'internal_error'},
        );
      } catch (_) {}
    }
  }

  Future<void> _handleSyncPost(
    HttpRequest request,
    String callerDeviceId,
    List<int> bodyBytes,
  ) async {
    if (callerDeviceId.trim() == LocalStore.deviceId) {
      await _sendJson(
        request.response,
        HttpStatus.conflict,
        {'error': 'same_device'},
      );
      return;
    }
    final decoded = jsonDecode(utf8.decode(bodyBytes));
    if (decoded is! Map) {
      await _sendJson(
        request.response,
        HttpStatus.badRequest,
        {'error': 'invalid_payload'},
      );
      return;
    }

    final dataDir = (await appDataDir()).path;
    final theirDehydrated = Map<String, Object?>.from(decoded);
    final needFiles = LanSyncProtocol.missingMediaRefs(theirDehydrated, dataDir);
    final theirHydrated =
        LanSyncProtocol.hydratePayload(theirDehydrated, dataDir);
    final theirData = BackupService.parse(
      jsonEncode(theirHydrated),
      allowEmpty: true,
    );

    final brought = await LocalStore.guardWrites(
      () => FolderSync.absorbRemote(theirData),
    );
    if (brought > 0) {
      await LocalStore.idle();
      await _reload?.call();
    }

    final callerHost = request.connectionInfo?.remoteAddress.address ?? '';
    final callerPort =
        int.tryParse(request.headers.value('x-streak-port') ?? '');
    final callerNameRaw = request.headers.value('x-streak-name') ?? '';
    final callerName = callerNameRaw.isEmpty
        ? callerHost
        : Uri.decodeComponent(callerNameRaw);
    if (callerHost.isNotEmpty && callerPort != null && callerPort > 0) {
      await _upsertPeer(
        LanPeer(
          deviceId: callerDeviceId.trim(),
          name: callerName,
          host: callerHost,
          port: callerPort,
          lastSeenAt: DateTime.now(),
          lastSyncAt: DateTime.now(),
        ),
      );
    }

    final localDehydrated = LanSyncProtocol.dehydratePayload(
      BackupService.snapshotPayload(),
      dataDir,
    );
    _lastSyncAt = DateTime.now();
    _lastError = null;
    notifyListeners();

    await _sendJson(request.response, HttpStatus.ok, {
      'deviceId': LocalStore.deviceId,
      'name': deviceName,
      'payload': localDehydrated,
      'needFiles': needFiles,
    });
  }

  Future<void> _handleFileGet(HttpRequest request) async {
    final ref = request.uri.queryParameters['ref'] ?? '';
    if (!LanSyncProtocol.isValidMediaRef(ref)) {
      await _sendJson(
        request.response,
        HttpStatus.badRequest,
        {'error': 'invalid_ref'},
      );
      return;
    }
    final dataDir = (await appDataDir()).path;
    final file = File('${LanSyncProtocol.normalizeDir(dataDir)}/$ref');
    if (!file.existsSync()) {
      await _sendJson(
        request.response,
        HttpStatus.notFound,
        {'error': 'not_found'},
      );
      return;
    }
    final bytes = await file.readAsBytes();
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType.binary;
    request.response.contentLength = bytes.length;
    request.response.add(bytes);
    await request.response.close();
  }

  Future<void> _handleFilePost(HttpRequest request, List<int> bodyBytes) async {
    final ref = request.uri.queryParameters['ref'] ?? '';
    if (!LanSyncProtocol.isValidMediaRef(ref)) {
      await _sendJson(
        request.response,
        HttpStatus.badRequest,
        {'error': 'invalid_ref'},
      );
      return;
    }
    final dataDir = (await appDataDir()).path;
    final target = File('${LanSyncProtocol.normalizeDir(dataDir)}/$ref');
    if (!target.parent.existsSync()) target.parent.createSync(recursive: true);
    final part = File('${target.path}.part');
    await part.writeAsBytes(bodyBytes, flush: true);
    await part.rename(target.path);
    await _sendJson(request.response, HttpStatus.ok, {'ok': true});
  }

  Future<List<int>?> _readBody(HttpRequest request) async {
    final chunks = <int>[];
    await for (final part in request) {
      chunks.addAll(part);
      if (chunks.length > LanSyncProtocol.maxFileBytes) return null;
    }
    return chunks;
  }

  Future<void> _sendJson(
    HttpResponse response,
    int statusCode,
    Map<String, Object?> body,
  ) async {
    final bytes = utf8.encode(jsonEncode(body));
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.json;
    response.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
  }
}
