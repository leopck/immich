import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/platform/network_api.g.dart';
import 'package:immich_mobile/platform/resumable_upload_api.g.dart';
import 'package:integration_test/integration_test.dart';

class _UploadEvents implements ResumableUploadEventApi {
  final List<ResumableUploadProgress> progress = [];
  final List<ResumableUploadResult> completions = [];

  @override
  void onComplete(ResumableUploadResult result) => completions.add(result);

  @override
  void onProgress(ResumableUploadProgress event) => progress.add(event);
}

class _SessionServer {
  _SessionServer(this.server);

  final HttpServer server;
  final List<Map<String, String>> creations = [];
  final List<int> appendOffsets = [];
  final BytesBuilder stored = BytesBuilder(copy: false);
  int chunkSize = 1024;
  int nextConflict = 0;
  int conflicts = 0;
  String endpoint = '';
  String sessionId = '00000000-0000-4000-8000-000000000001';

  static Future<_SessionServer> start() async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = _SessionServer(httpServer);
    httpServer.listen((request) => unawaited(server._route(request)));
    server.endpoint =
        'http://${httpServer.address.address}:${httpServer.port}/api';
    return server;
  }

  Future<void> _route(HttpRequest request) async {
    if (!request.cookies.any((cookie) => cookie.name == 'immich_access_token' && cookie.value == 'integration')) {
      request.response.statusCode = HttpStatus.unauthorized;
      return request.response.close();
    }
    if (request.method == 'POST' && request.uri.path == '/api/uploads') {
      await request.drain<void>();
      creations.add({
        'assetData': request.headers.value('X-Immich-Asset-Data') ?? '',
        'reprDigest': request.headers.value('Repr-Digest') ?? '',
        'version': request.headers.value('Upload-Draft-Interop-Version') ?? '',
        'contentLength': request.contentLength.toString(),
        'uploadComplete': request.headers.value('Upload-Complete') ?? '',
        'uploadLength': request.headers.value('Upload-Length') ?? '',
      });
      request.response.statusCode = HttpStatus.created;
      request.response.headers
        ..set('Location', '/api/uploads/$sessionId')
        ..set('Upload-Complete', '?0')
        ..set('Upload-Limit', 'min-size=1, max-append-size=$chunkSize, max-age=259200');
      return request.response.close();
    }
    if (request.method == 'HEAD' &&
        request.uri.path == '/api/uploads/$sessionId') {
      request.response.statusCode = HttpStatus.noContent;
      request.response.headers
        ..set('Upload-Offset', stored.length)
        ..set('Upload-Length', 2500)
        ..set('Upload-Complete', stored.length == 2500 ? '?1' : '?0')
        ..set('Upload-Limit', 'min-size=1, max-append-size=$chunkSize, max-age=259200')
        ..set('Cache-Control', 'no-store');
      return request.response.close();
    }
    if (request.method == 'PATCH' &&
        request.uri.path == '/api/uploads/$sessionId') {
      final offset = int.parse(request.headers.value('Upload-Offset')!);
      final isComplete = request.headers.value('Upload-Complete') == '?1';
      appendOffsets.add(offset);
      final chunk = await request.fold<BytesBuilder>(
        BytesBuilder(copy: false),
        (bytes, part) => bytes..add(part),
      );
      if (request.headers.contentType?.mimeType != 'application/partial-upload' ||
          request.contentLength != chunk.length ||
          chunk.length > chunkSize ||
          isComplete != (offset + chunk.length == 2500)) {
        request.response.statusCode = HttpStatus.badRequest;
        return request.response.close();
      }
      if (conflicts < nextConflict) {
        conflicts++;
        request.response.statusCode = HttpStatus.conflict;
        request.response.headers.set('Upload-Offset', stored.length);
        return request.response.close();
      }
      if (offset != stored.length) {
        request.response.statusCode = HttpStatus.conflict;
        request.response.headers.set('Upload-Offset', stored.length);
        return request.response.close();
      }
      stored.add(chunk.takeBytes());
      if (!isComplete || stored.length < 2500) {
        request.response.statusCode = HttpStatus.noContent;
        request.response.headers
          ..set('Upload-Offset', stored.length)
          ..set('Upload-Complete', '?0');
        return request.response.close();
      }
      request.response.headers.set('Upload-Complete', '?1');
      return _json(request, HttpStatus.ok, {
        'id': 'integration-asset',
        'status': 'created',
      });
    }
    request.response.statusCode = HttpStatus.notFound;
    return request.response.close();
  }

  Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, Object?> body,
  ) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    return request.response.close();
  }

  Future<void> close() => server.close(force: true);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late ResumableUploadApi api;
  late _SessionServer server;
  late _UploadEvents events;
  late Directory directory;
  late File file;
  late String checksum;

  setUp(() async {
    api = ResumableUploadApi();
    events = _UploadEvents();
    ResumableUploadEventApi.setUp(events);
    server = await _SessionServer.start();
    await NetworkApi().setRequestHeaders(const {}, [server.endpoint], 'integration');
    directory = Directory.systemTemp.createTempSync();
    file = File('${directory.path}/large.mov');
    final output = file.openSync(mode: FileMode.write);
    final bytes = List<int>.generate(1024, (index) => index % 251);
    output.writeFromSync(bytes);
    output.writeFromSync(bytes);
    output.writeFromSync(bytes.sublist(0, 452));
    output.closeSync();
    checksum = (await sha1.bind(file.openRead()).first).toString();
  });

  tearDown(() async {
    ResumableUploadEventApi.setUp(null);
    await server.close();
    await NetworkApi().clearCookies();
    directory.deleteSync(recursive: true);
  });

  ResumableUploadRequest request(String id) => ResumableUploadRequest(
    clientTaskId: '${server.server.port}-$id',
    serverEndpoint: server.endpoint,
    headers: const {},
    filePath: file.path,
    originalFileName: 'large.mov',
    fileSize: 2500,
    checksum: checksum,
    fields: {
      'fileCreatedAt': DateTime.utc(2025).toIso8601String(),
      'fileModifiedAt': DateTime.utc(2025).toIso8601String(),
      'isFavorite': 'false',
      'duration': '1250',
      'iCloudId': 'cloud-1',
    },
    requiresWifi: false,
  );

  testWidgets('streams all chunks and reports cumulative native progress', (
    tester,
  ) async {
    final result = await api.upload(request('multi-chunk'));

    expect(result.state, ResumableUploadState.completed);
    expect(result.assetId, 'integration-asset');
    expect(result.offset, 2500);
    expect(server.appendOffsets, [0, 1024, 2048]);
    expect(server.creations, hasLength(1));
    expect(server.creations.single['uploadComplete'], '?0');
    expect(server.creations.single['uploadLength'], '2500');
    expect(server.creations.single['assetData'], contains('original-file-name="large.mov"'));
    expect(server.creations.single['assetData'], contains('is-favorite=?0'));
    expect(server.creations.single['assetData'], contains('i-cloud-id="cloud-1"'));
    expect(server.creations.single['version'], '11');
    expect(server.creations.single['contentLength'], '0');
    final bytes = file.readAsBytesSync();
    expect(server.creations.single['reprDigest'], 'sha=:${base64Encode(sha1.convert(bytes).bytes)}:');
    expect(server.stored.toBytes(), orderedEquals(bytes));
    expect(
      events.progress.map((event) => event.offset),
      containsAll([1024, 2048, 2500]),
    );
    expect(events.progress.last.offset, 2500);
    expect(
      events.completions.map((event) => event.clientTaskId),
      contains(result.clientTaskId),
    );
  });

  testWidgets('joining a duplicate task creates one native session', (
    tester,
  ) async {
    final results = await Future.wait([
      api.upload(request('joined')),
      api.upload(request('joined')),
    ]);

    expect(results.map((result) => result.state), [
      ResumableUploadState.completed,
      ResumableUploadState.completed,
    ]);
    expect(results.map((result) => result.assetId), [
      'integration-asset',
      'integration-asset',
    ]);
    expect(server.appendOffsets, [0, 1024, 2048]);
    expect(server.creations, hasLength(1));
  });

  testWidgets('offset conflict reconciles before appending again', (
    tester,
  ) async {
    server.nextConflict = 1;

    final result = await api.upload(request('conflict'));

    expect(result.state, ResumableUploadState.completed);
    expect(server.conflicts, 1);
    expect(server.appendOffsets, [0, 0, 1024, 2048]);
    expect(result.offset, 2500);
  });
}
