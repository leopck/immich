import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/resumable_upload_api.g.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:logging/logging.dart';
import 'package:mocktail/mocktail.dart';

class _MockHttpClient extends Mock implements http.Client {}

class _MockResumableUploadRepository extends Mock
    implements ResumableUploadRepository {}

class _FakeBaseRequest extends Fake implements http.BaseRequest {}

// keeps the FileDownloader singleton off the disk and off the platform channels
class _NoStorage extends Fake implements PersistentStorage {
  @override
  Future<void> initialize() async {}
}

void main() {
  late _MockHttpClient client;
  late UploadRepository sut;
  late _MockResumableUploadRepository resumable;
  late File file;

  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    FileDownloader(persistentStorage: _NoStorage());
    final db = Drift(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    );
    await StoreService.init(storeRepository: StoreRepository(db));
    await Store.put(StoreKey.serverEndpoint, 'http://demo.immich.app/api');
    registerFallbackValue(_FakeBaseRequest());
    registerFallbackValue(File('fallback'));
    registerFallbackValue(<String, String>{});
    file = File('${Directory.systemTemp.createTempSync().path}/photo.jpg')
      ..writeAsStringSync('bytes');
  });

  setUp(() {
    client = _MockHttpClient();
    resumable = _MockResumableUploadRepository();
    sut = UploadRepository(resumableUploadRepository: resumable);
    when(
      () => resumable.upload(
        file: any(named: 'file'),
        originalFileName: any(named: 'originalFileName'),
        fields: any(named: 'fields'),
        cancelToken: any(named: 'cancelToken'),
        onProgress: any(named: 'onProgress'),
        localId: any(named: 'localId'),
        checksum: any(named: 'checksum'),
        requiresWifi: any(named: 'requiresWifi'),
      ),
    ).thenAnswer(
      (_) async => ResumableUploadResult(
        clientTaskId: 'task',
        state: ResumableUploadState.completed,
        offset: 1,
        totalBytes: 1,
        assetId: 'native-asset',
      ),
    );
  });

  // consumes the body like a real client would, so a reused request would blow up on the second send
  void stubSend(FutureOr<http.StreamedResponse> Function(int attempt) answer) {
    var attempt = 0;
    when(() => client.send(any())).thenAnswer((invocation) async {
      final request = invocation.positionalArguments.single as http.BaseRequest;
      await request.finalize().drain<void>();
      return answer(++attempt);
    });
  }

  http.StreamedResponse response(int status, String body) =>
      http.StreamedResponse(Stream.value(utf8.encode(body)), status);

  Future<UploadResult> upload() => sut.uploadFile(
    file: file,
    originalFileName: 'photo.jpg',
    fields: const {'isFavorite': 'false'},
    cancelToken: null,
    logContext: 'a1',
    httpClient: client,
  );

  test('resends once when the first send dies before a response', () async {
    stubSend((attempt) {
      if (attempt == 1) {
        throw http.ClientException('Broken pipe');
      }
      return response(201, '{"id":"remote-1"}');
    });

    final result = await upload();

    expect(result.isSuccess, isTrue);
    expect(result.remoteAssetId, 'remote-1');
    verify(() => client.send(any())).called(2);
  });

  test('does not resend a file after the account endpoint changes', () async {
    final endpoint = Store.get(StoreKey.serverEndpoint);
    addTearDown(() => Store.put(StoreKey.serverEndpoint, endpoint));
    stubSend((_) async {
      await Store.put(StoreKey.serverEndpoint, 'https://other.example/api');
      throw http.ClientException('Broken pipe');
    });

    final result = await upload();

    expect(result.isCancelled, isTrue);
    verify(() => client.send(any())).called(1);
  });

  test('a second transport failure is an error, no third send', () async {
    stubSend((_) => throw http.ClientException('Connection reset'));

    final result = await upload();

    expect(result.isSuccess, isFalse);
    expect(result.isCancelled, isFalse);
    verify(() => client.send(any())).called(2);
  });

  test('a cancelled upload is not resent', () async {
    stubSend((_) => throw http.RequestAbortedException());

    final result = await upload();

    expect(result.isCancelled, isTrue);
    verify(() => client.send(any())).called(1);
  });

  test('a cancel during the resend still counts as cancelled', () async {
    stubSend((attempt) {
      if (attempt == 1) {
        throw http.ClientException('Broken pipe');
      }
      throw http.RequestAbortedException();
    });

    final result = await upload();

    expect(result.isCancelled, isTrue);
    verify(() => client.send(any())).called(2);
  });

  test('a server error response is not resent', () async {
    stubSend((_) => response(500, '{"message":"boom"}'));

    final result = await upload();

    expect(result.statusCode, 500);
    expect(result.errorMessage, 'boom');
    verify(() => client.send(any())).called(1);
  });

  test(
    'a transport failure is logged as the error, not in the message',
    () async {
      final error = http.ClientException(
        'Failed to connect to /203.0.113.9:2283',
      );
      stubSend((_) => throw error);
      final level = Logger.root.level;
      addTearDown(() => Logger.root.level = level);
      Logger.root.level = Level.ALL;
      final records = <LogRecord>[];
      final subscription = sut.logger.onRecord.listen(records.add);

      final result = await upload();
      await subscription.cancel();

      expect(records.map((r) => r.error), [error, error]);
      expect(
        records.map((r) => r.message),
        everyElement(isNot(contains('203.0.113.9'))),
      );
      expect(result.error, error);
    },
  );

  group('large file routing', () {
    late File largeFile;

    setUp(() {
      largeFile = File(
        '${Directory.systemTemp.createTempSync().path}/large.mov',
      );
      final randomAccess = largeFile.openSync(mode: FileMode.write);
      randomAccess.truncateSync(50 * 1024 * 1024 + 1);
      randomAccess.closeSync();
    });

    tearDown(() {
      largeFile.parent.deleteSync(recursive: true);
    });

    Future<UploadResult> uploadLarge() => sut.uploadFile(
      file: largeFile,
      originalFileName: 'large.mov',
      fields: const {'deviceAssetId': 'large-1'},
      cancelToken: null,
      logContext: 'large-1',
      localId: 'large-1',
      checksum: '0123456789012345678901234567890123456789',
      httpClient: client,
    );

    test(
      'files above the native threshold bypass multipart on success',
      () async {
        final result = await uploadLarge();

        expect(result.isSuccess, isTrue);
        expect(result.remoteAssetId, 'native-asset');
        verifyNever(() => client.send(any()));
      },
    );

    test('an older server falls back to multipart', () async {
      when(
        () => resumable.upload(
          file: any(named: 'file'),
          originalFileName: any(named: 'originalFileName'),
          fields: any(named: 'fields'),
          cancelToken: any(named: 'cancelToken'),
          onProgress: any(named: 'onProgress'),
          localId: any(named: 'localId'),
          checksum: any(named: 'checksum'),
          requiresWifi: any(named: 'requiresWifi'),
        ),
      ).thenAnswer(
        (_) async => ResumableUploadResult(
          clientTaskId: 'task',
          state: ResumableUploadState.unsupported,
          offset: 0,
          totalBytes: 1,
        ),
      );
      stubSend((_) => response(201, '{"id":"legacy-asset"}'));

      final result = await uploadLarge();

      expect(result.remoteAssetId, 'legacy-asset');
      verify(() => client.send(any())).called(1);
    });

    test('native network failure never falls back to multipart', () async {
      when(
        () => resumable.upload(
          file: any(named: 'file'),
          originalFileName: any(named: 'originalFileName'),
          fields: any(named: 'fields'),
          cancelToken: any(named: 'cancelToken'),
          onProgress: any(named: 'onProgress'),
          localId: any(named: 'localId'),
          checksum: any(named: 'checksum'),
          requiresWifi: any(named: 'requiresWifi'),
        ),
      ).thenAnswer(
        (_) async => ResumableUploadResult(
          clientTaskId: 'task',
          state: ResumableUploadState.failed,
          offset: 1024,
          totalBytes: 50 * 1024 * 1024 + 1,
          errorMessage: 'connection reset',
        ),
      );

      final result = await uploadLarge();

      expect(result.isSuccess, isFalse);
      expect(result.errorMessage, 'connection reset');
      verifyNever(() => client.send(any()));
    });
  });
}
