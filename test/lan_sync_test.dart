import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:streak/core/database/local_store.dart';
import 'package:streak/core/extensions/date_extensions.dart';
import 'package:streak/core/utils/app_dirs.dart';
import 'package:streak/services/lan_sync.dart';
import 'package:streak/services/lan_sync_protocol.dart';

import 'support/app_harness.dart';

class _RealHttpOverrides extends HttpOverrides {}

Future<T> _withRealHttp<T>(Future<T> Function() action) =>
    HttpOverrides.runWithHttpOverrides(action, _RealHttpOverrides());

void main() {
  useEmptyStore();

  group('LanSyncProtocol security and discovery', () {
    test('signs and verifies valid HTTP headers', () {
      const secret = 'K7M9-P4X2';
      const now = 1732790000000;
      final digest = LanSyncProtocol.bodyHash(utf8.encode('{"habits":[]}'));
      final sig = LanSyncProtocol.sign(
        secret: secret,
        method: 'POST',
        path: '/v1/sync',
        deviceId: 'laptop-1',
        timestampMs: now,
        nonce: 'abc123',
        bodySha256: digest,
      );

      expect(
        LanSyncProtocol.verifyHeaders(
          secret: 'k7m9p4x2',
          method: 'POST',
          path: '/v1/sync',
          deviceId: 'laptop-1',
          timestampHeader: '$now',
          nonce: 'abc123',
          signature: sig,
          bodySha256: digest,
          nowMs: now + 1000,
        ),
        isTrue,
      );
    });

    test('rejects tampered body, wrong secret, or stale timestamp', () {
      const secret = 'K7M9-P4X2';
      const now = 1732790000000;
      final digest = LanSyncProtocol.bodyHash(utf8.encode('{"habits":[]}'));
      final sig = LanSyncProtocol.sign(
        secret: secret,
        method: 'POST',
        path: '/v1/sync',
        deviceId: 'laptop-1',
        timestampMs: now,
        nonce: 'abc123',
        bodySha256: digest,
      );

      expect(
        LanSyncProtocol.verifyHeaders(
          secret: 'WRONG-CODE',
          method: 'POST',
          path: '/v1/sync',
          deviceId: 'laptop-1',
          timestampHeader: '$now',
          nonce: 'abc123',
          signature: sig,
          bodySha256: digest,
          nowMs: now,
        ),
        isFalse,
      );

      expect(
        LanSyncProtocol.verifyHeaders(
          secret: secret,
          method: 'POST',
          path: '/v1/sync',
          deviceId: 'laptop-1',
          timestampHeader: '$now',
          nonce: 'abc123',
          signature: sig,
          bodySha256: LanSyncProtocol.bodyHash(utf8.encode('{"habits":[1]}')),
          nowMs: now,
        ),
        isFalse,
      );

      expect(
        LanSyncProtocol.verifyHeaders(
          secret: secret,
          method: 'POST',
          path: '/v1/sync',
          deviceId: 'laptop-1',
          timestampHeader: '$now',
          nonce: 'abc123',
          signature: sig,
          bodySha256: digest,
          nowMs: now + const Duration(minutes: 10).inMilliseconds,
        ),
        isFalse,
      );
    });

    test('encodes and decodes discovery beacons only for matching secret', () {
      const now = 1732790000000;
      final bytes = LanSyncProtocol.encodeBeacon(
        secret: 'ABCD-1234',
        deviceId: 'phone-1',
        name: 'Pixel',
        port: 47832,
        timestampMs: now,
      );

      final ok = LanSyncProtocol.decodeBeacon(
        bytes,
        secret: 'abcd-1234',
        nowMs: now + 500,
      );
      expect(ok, isNotNull);
      expect(ok!.deviceId, 'phone-1');
      expect(ok.name, 'Pixel');
      expect(ok.port, 47832);

      expect(
        LanSyncProtocol.decodeBeacon(
          bytes,
          secret: 'OTHER-9999',
          nowMs: now + 500,
        ),
        isNull,
      );
    });
  });

  group('LanSyncProtocol media path rewriting', () {
    test('dehydrates and hydrates media paths preserving crop suffix', () {
      const sourceDir = r'C:\Users\kamal\Documents\Streak';
      const targetDir = '/data/user/0/com.streak.app/app_flutter';
      final payload = <String, Object?>{
        'habits': [
          {
            'id': 'h1',
            'coverPath': '$sourceDir\\covers\\123.jpg?crop=0,0,1,1',
          },
        ],
        'notes': [
          {
            'id': 'n1',
            'photos': ['$sourceDir/journey/photo.png'],
          },
        ],
      };

      final dehydrated = LanSyncProtocol.dehydratePayload(payload, sourceDir);
      final habits = dehydrated['habits']! as List<dynamic>;
      expect(
        (habits.first as Map)['coverPath'],
        'streak-sync-file:covers/123.jpg?crop=0,0,1,1',
      );
      expect(
        LanSyncProtocol.collectMediaRefs(dehydrated),
        {'covers/123.jpg', 'journey/photo.png'},
      );

      final hydrated = LanSyncProtocol.hydratePayload(dehydrated, targetDir);
      final hydratedHabits = hydrated['habits']! as List<dynamic>;
      final hydratedNotes = hydrated['notes']! as List<dynamic>;
      expect(
        (hydratedHabits.first as Map)['coverPath'],
        '$targetDir/covers/123.jpg?crop=0,0,1,1',
      );
      expect(
        ((hydratedNotes.first as Map)['photos'] as List).first,
        '$targetDir/journey/photo.png',
      );
    });

    test('rejects invalid or traversal media refs', () {
      expect(LanSyncProtocol.isValidMediaRef('covers/pic.jpg'), isTrue);
      expect(LanSyncProtocol.isValidMediaRef('journey/pic.png'), isTrue);
      expect(LanSyncProtocol.isValidMediaRef('../secrets.txt'), isFalse);
      expect(LanSyncProtocol.isValidMediaRef('covers/../a.jpg'), isFalse);
      expect(LanSyncProtocol.isValidMediaRef('unknown/a.jpg'), isFalse);
    });
  });

  group('LanSyncService HTTP sync', () {
    HttpOverrides? savedOverrides;

    setUp(() {
      savedOverrides = HttpOverrides.current;
      HttpOverrides.global = _RealHttpOverrides();
    });

    tearDown(() async {
      await LanSyncService.instance.stopForTest();
      HttpOverrides.global = savedOverrides;
    });

    test('syncs habits, completions, and media files with a peer', () => _withRealHttp(() async {
        await LocalStore.writeSetting('lanSyncEnabled', true);
      await LocalStore.writeSetting('lanSyncSecret', 'SYNC-2026');

      final dataDir = (await appDataDir()).path;
      final localCover = File('$dataDir/covers/local.png');
      localCover.parent.createSync(recursive: true);
      localCover.writeAsBytesSync([1, 2, 3, 4]);

      final localHabit = testHabit(
        id: 'run',
        name: 'Run',
        done: [DateTime(2026, 3, 2)],
      ).copyWith(coverPath: localCover.path);
      await LocalStore.writeHabit(localHabit);

      final uploadedFiles = <String, List<int>>{};
      final peerServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => peerServer.close(force: true));

      peerServer.listen((request) async {
        final chunks = <int>[];
        await for (final part in request) {
          chunks.addAll(part);
        }
        final ok = LanSyncProtocol.verifyHeaders(
          secret: 'SYNC-2026',
          method: request.method,
          path: request.uri.path,
          deviceId: request.headers.value('x-streak-device') ?? '',
          timestampHeader: request.headers.value('x-streak-timestamp') ?? '',
          nonce: request.headers.value('x-streak-nonce') ?? '',
          signature: request.headers.value('x-streak-auth') ?? '',
          bodySha256: LanSyncProtocol.bodyHash(chunks),
        );
        if (!ok) {
          request.response.statusCode = HttpStatus.unauthorized;
          await request.response.close();
          return;
        }

        if (request.method == 'POST' && request.uri.path == '/v1/sync') {
          final incoming = jsonDecode(utf8.decode(chunks)) as Map;
          final incomingHabits = incoming['habits'] as List;
          expect(
            (incomingHabits.first as Map)['coverPath'],
            'streak-sync-file:covers/local.png',
          );

          final peerHabit = testHabit(
            id: 'read',
            name: 'Read',
            done: [DateTime(2026, 3, 3)],
          ).toMap();
          peerHabit['coverPath'] = 'streak-sync-file:covers/remote.png';

          final resp = jsonEncode({
            'deviceId': 'laptop-peer',
            'name': 'ThinkPad',
            'payload': {
              'app': 'streak',
              'version': 2,
              'exportedAt': DateTime.now().toIso8601String(),
              'device': 'laptop-peer',
              'habits': [peerHabit],
              'changes': {'read': DateTime.now().millisecondsSinceEpoch},
            },
            'needFiles': ['covers/local.png'],
          });
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write(resp);
          await request.response.close();
          return;
        }

        if (request.method == 'GET' && request.uri.path == '/v1/file') {
          final ref = request.uri.queryParameters['ref'] ?? '';
          expect(ref, 'covers/remote.png');
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.binary
            ..add([9, 8, 7, 6]);
          await request.response.close();
          return;
        }

        if (request.method == 'POST' && request.uri.path == '/v1/file') {
          final ref = request.uri.queryParameters['ref'] ?? '';
          uploadedFiles[ref] = chunks;
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.json
            ..write('{"ok":true}');
          await request.response.close();
          return;
        }

        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });

      final outcome = await LanSyncService.instance.syncWithHost(
        '127.0.0.1',
        targetPort: peerServer.port,
      );

      expect(outcome.error, isNull);
      expect(outcome.brought, 1);
      final synced = LocalStore.readHabits()['read'];
      expect(synced, isNotNull);
      expect(synced!.name, 'Read');
      expect(synced.coverPath, '$dataDir/covers/remote.png');
      expect(File('$dataDir/covers/remote.png').readAsBytesSync(), [9, 8, 7, 6]);
      expect(uploadedFiles['covers/local.png'], [1, 2, 3, 4]);
        expect(
          synced.completions.keys,
          contains(DateTime(2026, 3, 3).dayKey),
        );
      }));

    test('server rejects unauthenticated requests with 401', () => _withRealHttp(() async {
        await LocalStore.writeSetting('lanSyncEnabled', true);
        await LocalStore.writeSetting('lanSyncSecret', 'PAIR-1234');
        final port = await LanSyncService.instance.startServerForTest();

        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final req = await client.get('127.0.0.1', port, '/v1/info');
        final resp = await req.close();
        await resp.drain<void>();

        expect(resp.statusCode, HttpStatus.unauthorized);
      }));
  });
}
