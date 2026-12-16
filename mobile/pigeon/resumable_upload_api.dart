import 'package:pigeon/pigeon.dart';

@ConfigurePigeon(
  PigeonOptions(
    dartOut: 'lib/platform/resumable_upload_api.g.dart',
    swiftOut: 'ios/Runner/Upload/ResumableUpload.g.swift',
    swiftOptions: SwiftOptions(includeErrorClass: false),
    kotlinOut:
        'android/app/src/main/kotlin/app/alextran/immich/upload/ResumableUpload.g.kt',
    kotlinOptions: KotlinOptions(
      package: 'app.alextran.immich.upload',
      includeErrorClass: true,
    ),
    dartOptions: DartOptions(),
    dartPackageName: 'immich_mobile',
  ),
)
enum ResumableUploadState {
  queued,
  running,
  paused,
  completed,
  failed,
  cancelled,
  unsupported,
}

class ResumableUploadRequest {
  final String clientTaskId;
  final String serverEndpoint;
  final Map<String, String> headers;
  final String filePath;
  final String originalFileName;
  final int fileSize;
  final String checksum;
  final Map<String, String> fields;
  final bool requiresWifi;

  const ResumableUploadRequest({
    required this.clientTaskId,
    required this.serverEndpoint,
    required this.headers,
    required this.filePath,
    required this.originalFileName,
    required this.fileSize,
    required this.checksum,
    required this.fields,
    required this.requiresWifi,
  });
}

class ResumableUploadResult {
  final String clientTaskId;
  final ResumableUploadState state;
  final int offset;
  final int totalBytes;
  final String? assetId;
  final String? errorMessage;

  const ResumableUploadResult({
    required this.clientTaskId,
    required this.state,
    required this.offset,
    required this.totalBytes,
    this.assetId,
    this.errorMessage,
  });
}

class ResumableUploadProgress {
  final String clientTaskId;
  final int offset;
  final int totalBytes;

  const ResumableUploadProgress({
    required this.clientTaskId,
    required this.offset,
    required this.totalBytes,
  });
}

@HostApi()
abstract class ResumableUploadApi {
  @async
  ResumableUploadResult upload(ResumableUploadRequest request);

  @async
  List<ResumableUploadResult> getUploads();

  @async
  ResumableUploadResult cancel(String clientTaskId);
}

@FlutterApi()
abstract class ResumableUploadEventApi {
  void onProgress(ResumableUploadProgress progress);

  void onComplete(ResumableUploadResult result);
}
