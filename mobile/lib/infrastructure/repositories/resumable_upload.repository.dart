import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/platform/resumable_upload_api.g.dart';
import 'package:immich_mobile/services/api.service.dart';

class ResumableUploadRepository extends ResumableUploadEventApi {
  static final _sha1Pattern = RegExp(r'^[0-9a-f]{40}$');

  final ResumableUploadApi _api;
  final Map<String, Map<int, void Function(int bytes, int totalBytes)>>
  _progressCallbacks = {};
  var _nextCallbackId = 0;

  ResumableUploadRepository({ResumableUploadApi? api})
    : _api = api ?? ResumableUploadApi() {
    ResumableUploadEventApi.setUp(this);
  }

  Future<ResumableUploadResult> upload({
    required File file,
    required String originalFileName,
    required Map<String, String> fields,
    required Completer<void>? cancelToken,
    void Function(int bytes, int totalBytes)? onProgress,
    required String localId,
    String? checksum,
    required bool requiresWifi,
  }) async {
    final fileChecksum = await _resolveChecksum(file, checksum);
    final serverEndpoint = Store.get(StoreKey.serverEndpoint);
    final userId = Store.tryGet(StoreKey.currentUser)?.id;
    final deviceId = Store.get(StoreKey.deviceId);
    final clientTaskId = sha1
        .convert(
          utf8.encode(
            jsonEncode([
              serverEndpoint,
              userId,
              deviceId,
              localId,
              fileChecksum,
            ]),
          ),
        )
        .toString();

    if (cancelToken?.isCompleted ?? false) {
      return _api.cancel(clientTaskId);
    }

    final fileSize = await file.length();
    final request = ResumableUploadRequest(
      clientTaskId: clientTaskId,
      serverEndpoint: serverEndpoint,
      headers: Map<String, String>.from(ApiService.getRequestHeaders()),
      filePath: file.path,
      originalFileName: originalFileName,
      fileSize: fileSize,
      checksum: fileChecksum,
      fields: fields,
      requiresWifi: requiresWifi,
    );
    final callbackId = _registerProgress(clientTaskId, onProgress);
    final cancellation = Completer<ResumableUploadResult>();
    var finished = false;
    var cancelRequested = false;
    final cancellationSubscription = cancelToken?.future.asStream().listen((_) {
      if (finished || cancelRequested) {
        return;
      }
      cancelRequested = true;
      cancellation.complete(Future.sync(() => _api.cancel(clientTaskId)));
    });

    try {
      final upload = _api.upload(request);
      if (cancelToken == null) {
        return await upload;
      }
      return await Future.any([upload, cancellation.future]);
    } finally {
      finished = true;
      await cancellationSubscription?.cancel();
      _removeProgress(clientTaskId, callbackId);
    }
  }

  @override
  void onProgress(ResumableUploadProgress progress) {
    final callbacks = _progressCallbacks[progress.clientTaskId];
    if (callbacks == null) {
      return;
    }
    for (final callback in List.of(callbacks.values)) {
      callback(progress.offset, progress.totalBytes);
    }
  }

  @override
  void onComplete(ResumableUploadResult result) {
    _progressCallbacks.remove(result.clientTaskId);
  }

  int? _registerProgress(
    String clientTaskId,
    void Function(int bytes, int totalBytes)? onProgress,
  ) {
    if (onProgress == null) {
      return null;
    }
    final callbackId = _nextCallbackId++;
    _progressCallbacks.putIfAbsent(clientTaskId, () => {})[callbackId] =
        onProgress;
    return callbackId;
  }

  void _removeProgress(String clientTaskId, int? callbackId) {
    if (callbackId == null) {
      return;
    }
    final callbacks = _progressCallbacks[clientTaskId];
    callbacks?.remove(callbackId);
    if (callbacks?.isEmpty ?? false) {
      _progressCallbacks.remove(clientTaskId);
    }
  }

  Future<String> _resolveChecksum(File file, String? suppliedChecksum) async {
    if (suppliedChecksum != null && _sha1Pattern.hasMatch(suppliedChecksum)) {
      return suppliedChecksum;
    }

    final digestSink = AccumulatorSink<Digest>();
    final chunkSink = sha1.startChunkedConversion(digestSink);
    await for (final chunk in file.openRead()) {
      chunkSink.add(chunk);
    }
    chunkSink.close();
    return digestSink.events.single.toString();
  }
}
