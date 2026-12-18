import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:immich_mobile/data/db/main/database.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/domain/services/store.service.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/infrastructure/repositories/resumable_upload.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/settings.repository.dart';
import 'package:immich_mobile/infrastructure/repositories/store.repository.dart';
import 'package:immich_mobile/platform/resumable_upload_api.g.dart';
import 'package:mocktail/mocktail.dart';

import '../fixtures/user.stub.dart';

const _validChecksum = 'aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d';

class _MockResumableUploadApi extends Mock implements ResumableUploadApi {}

class _MockFile extends Mock implements File {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Drift db;
  late StoreService store;
  late _MockResumableUploadApi api;
  late _MockFile file;
  late ResumableUploadRepository repository;

  setUpAll(() async {
    db = Drift(
      DatabaseConnection(
        NativeDatabase.memory(),
        closeStreamsSynchronously: true,
      ),
    );
    store = await StoreService.init(
      storeRepository: StoreRepository(db),
      listenUpdates: false,
    );
    await SettingsRepository.ensureInitialized(db);
    await Store.put(StoreKey.serverEndpoint, 'https://example.com/api');
    await Store.put(StoreKey.currentUser, UserStub.admin);
    await SettingsRepository.instance.write(SettingsKey.networkCustomHeaders, {
      'X-Custom-Header': 'custom-value',
    });
    registerFallbackValue(
      ResumableUploadRequest(
        clientTaskId: 'fallback',
        serverEndpoint: 'https://example.com/api',
        headers: const {},
        filePath: '/tmp/fallback',
        originalFileName: 'fallback.jpg',
        fileSize: 1,
        checksum: _validChecksum,
        fields: const {},
        requiresWifi: false,
      ),
    );
  });

  tearDownAll(() async {
    await SettingsRepository.reset();
    await store.dispose();
    await db.close();
  });

  setUp(() {
    api = _MockResumableUploadApi();
    file = _MockFile();
    when(() => file.path).thenReturn('/tmp/photo.jpg');
    when(() => file.length()).thenAnswer((_) async => 5);
    when(() => api.upload(any())).thenAnswer((invocation) async {
      final request =
          invocation.positionalArguments.single as ResumableUploadRequest;
      return _result(
        request.clientTaskId,
        offset: request.fileSize,
        totalBytes: request.fileSize,
      );
    });
    repository = ResumableUploadRepository(api: api);
  });

  Future<ResumableUploadResult> upload({
    String localId = 'local-1:asset',
    String? checksum = _validChecksum,
    Completer<void>? cancelToken,
    void Function(int bytes, int totalBytes)? onProgress,
  }) {
    return repository.upload(
      file: file,
      originalFileName: 'photo.jpg',
      fields: const {
        'isFavorite': 'false',
        'metadata': '[{"key":"mobile-app","value":{"iCloudId":"cloud-1"}}]',
      },
      cancelToken: cancelToken,
      onProgress: onProgress,
      localId: localId,
      checksum: checksum,
      requiresWifi: true,
    );
  }

  test(
    'streams chunks for SHA-1 and maps the complete native request without whole-file reads',
    () async {
      when(() => file.openRead()).thenAnswer(
        (_) => Stream.fromIterable(const [
          [104, 101],
          [108, 108, 111],
        ]),
      );
      late ResumableUploadRequest captured;
      when(() => api.upload(any())).thenAnswer((invocation) async {
        captured =
            invocation.positionalArguments.single as ResumableUploadRequest;
        return _result(captured.clientTaskId, offset: 5, totalBytes: 5);
      });

      await upload(checksum: null);

      final expectedTaskId = sha1
          .convert(
            utf8.encode(
              jsonEncode([
                'https://example.com/api',
                'admin',
                'local-1:asset',
                _validChecksum,
              ]),
            ),
          )
          .toString();
      expect(captured.clientTaskId, expectedTaskId);
      expect(captured.serverEndpoint, 'https://example.com/api');
      expect(captured.headers, {'X-Custom-Header': 'custom-value'});
      expect(captured.filePath, '/tmp/photo.jpg');
      expect(captured.originalFileName, 'photo.jpg');
      expect(captured.fileSize, 5);
      expect(captured.checksum, _validChecksum);
      expect(captured.fields, {
        'iCloudId': 'cloud-1',
        'isFavorite': 'false',
      });
      expect(captured.requiresWifi, isTrue);
      verifyNever(() => file.readAsBytes());
    },
  );

  test('does not send an asset to a server selected during hashing', () async {
    when(() => file.openRead()).thenAnswer((_) async* {
      await Store.put(StoreKey.serverEndpoint, 'https://other.example/api');
      yield [104, 101, 108, 108, 111];
    });
    addTearDown(() => Store.put(StoreKey.serverEndpoint, 'https://example.com/api'));

    await expectLater(upload(checksum: null), throwsStateError);
    verifyNever(() => api.upload(any()));
  });

  test(
    'reuses an exact lowercase SHA-1 without reading file contents',
    () async {
      await upload();

      final request =
          verify(() => api.upload(captureAny())).captured.single
              as ResumableUploadRequest;
      expect(request.checksum, _validChecksum);
      verifyNever(() => file.openRead());
      verifyNever(() => file.readAsBytes());
    },
  );

  test('reuses the native sync base64 hash with the same task identity as hex', () async {
    final cached = await upload(checksum: 'qvTGHdzF6KLavt4PO0gs2a6pQ00=');
    final fromHex = await upload();

    expect(cached.clientTaskId, fromHex.clientTaskId);
    verifyNever(() => file.openRead());
  });

  test(
    'recomputes an unrecognized checksum',
    () async {
      when(() => file.openRead()).thenAnswer(
        (_) => Stream.fromIterable(const [
          [104, 101, 108, 108, 111],
        ]),
      );
      late ResumableUploadRequest captured;
      when(() => api.upload(any())).thenAnswer((invocation) async {
        captured =
            invocation.positionalArguments.single as ResumableUploadRequest;
        return _result(captured.clientTaskId);
      });

      await upload(checksum: _validChecksum.toUpperCase());

      expect(captured.checksum, _validChecksum);
      verify(() => file.openRead()).called(1);
      verifyNever(() => file.readAsBytes());
    },
  );

  test(
    'uses cumulative native offsets and ignores unrelated or completed task events',
    () async {
      final started = Completer<ResumableUploadRequest>();
      final nativeUpload = Completer<ResumableUploadResult>();
      when(() => api.upload(any())).thenAnswer((invocation) {
        final request =
            invocation.positionalArguments.single as ResumableUploadRequest;
        started.complete(request);
        return nativeUpload.future;
      });
      final progress = <({int bytes, int totalBytes})>[];

      final resultFuture = upload(
        onProgress: (bytes, totalBytes) =>
            progress.add((bytes: bytes, totalBytes: totalBytes)),
      );
      final request = await started.future;
      repository.onProgress(
        ResumableUploadProgress(
          clientTaskId: request.clientTaskId,
          offset: 2,
          totalBytes: 5,
        ),
      );
      repository.onProgress(
        ResumableUploadProgress(
          clientTaskId: request.clientTaskId,
          offset: 5,
          totalBytes: 5,
        ),
      );
      repository.onProgress(
        ResumableUploadProgress(
          clientTaskId: 'other-task',
          offset: 100,
          totalBytes: 100,
        ),
      );

      expect(progress, [(bytes: 2, totalBytes: 5), (bytes: 5, totalBytes: 5)]);
      final result = _result(request.clientTaskId, offset: 5, totalBytes: 5);
      expect(() => repository.onComplete(result), returnsNormally);
      repository.onProgress(
        ResumableUploadProgress(
          clientTaskId: request.clientTaskId,
          offset: 5,
          totalBytes: 5,
        ),
      );
      expect(progress, hasLength(2));
      nativeUpload.complete(result);
      expect(await resultFuture, same(result));
    },
  );

  test(
    'translates an already-cancelled token into one native cancellation without uploading',
    () async {
      when(() => api.cancel(any())).thenAnswer((invocation) async {
        final clientTaskId = invocation.positionalArguments.single as String;
        return _result(clientTaskId, state: ResumableUploadState.cancelled);
      });
      final cancelToken = Completer<void>()..complete();

      final result = await upload(cancelToken: cancelToken);

      expect(result.state, ResumableUploadState.cancelled);
      verify(() => api.cancel(result.clientTaskId)).called(1);
      verifyNever(() => api.upload(any()));
    },
  );

  test('cancels an active native upload exactly once', () async {
    final started = Completer<ResumableUploadRequest>();
    final nativeUpload = Completer<ResumableUploadResult>();
    when(() => api.upload(any())).thenAnswer((invocation) {
      final request =
          invocation.positionalArguments.single as ResumableUploadRequest;
      started.complete(request);
      return nativeUpload.future;
    });
    when(() => api.cancel(any())).thenAnswer((invocation) async {
      final clientTaskId = invocation.positionalArguments.single as String;
      return _result(clientTaskId, state: ResumableUploadState.cancelled);
    });
    final cancelToken = Completer<void>();

    final resultFuture = upload(cancelToken: cancelToken);
    final request = await started.future;
    cancelToken.complete();
    final result = await resultFuture;

    expect(result.state, ResumableUploadState.cancelled);
    verify(() => api.cancel(request.clientTaskId)).called(1);
    verify(() => api.upload(any())).called(1);
  });

  test(
    'uses the same native task for two joins of the same local asset and checksum',
    () async {
      final requests = <ResumableUploadRequest>[];
      final bothStarted = Completer<void>();
      when(() => api.upload(any())).thenAnswer((invocation) async {
        final request =
            invocation.positionalArguments.single as ResumableUploadRequest;
        requests.add(request);
        if (requests.length == 2) {
          bothStarted.complete();
        }
        return _result(request.clientTaskId, assetId: 'asset-1');
      });

      final first = upload();
      final second = upload();
      await bothStarted.future;
      final results = await Future.wait([first, second]);

      expect(requests, hasLength(2));
      expect(requests[1].clientTaskId, requests[0].clientTaskId);
      expect(results[0].clientTaskId, results[1].clientTaskId);
      expect(results.map((result) => result.assetId), everyElement('asset-1'));
      verify(() => api.upload(any())).called(2);
    },
  );

  test(
    'propagates native failures without converting them to unsupported',
    () async {
      const failure = SocketException('connection failed');
      when(() => api.upload(any())).thenAnswer((_) async => throw failure);

      await expectLater(upload(), throwsA(same(failure)));
    },
  );
}

ResumableUploadResult _result(
  String clientTaskId, {
  ResumableUploadState state = ResumableUploadState.completed,
  int offset = 0,
  int totalBytes = 5,
  String? assetId,
}) {
  return ResumableUploadResult(
    clientTaskId: clientTaskId,
    state: state,
    offset: offset,
    totalBytes: totalBytes,
    assetId: assetId,
  );
}
