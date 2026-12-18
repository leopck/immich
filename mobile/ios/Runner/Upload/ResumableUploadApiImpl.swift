import Flutter
import Foundation

final class ResumableUploadApiImpl: ResumableUploadApi {
  static let shared = ResumableUploadApiImpl()

  private let engine: ResumableUploadEngine
  private var eventApis: [ObjectIdentifier: ResumableUploadEventApi] = [:]

  init(engine: ResumableUploadEngine = .shared) {
    self.engine = engine
    engine.onProgress = { [weak self] result in
      guard let progress = self?.progress(result) else { return }
      DispatchQueue.main.async {
        self?.eventApis.values.forEach { $0.onProgress(progress: progress) { _ in } }
      }
    }
    engine.onComplete = { [weak self] result in
      guard let result = self?.result(result) else { return }
      DispatchQueue.main.async {
        self?.eventApis.values.forEach { $0.onComplete(result: result) { _ in } }
      }
    }
  }

  func attach(to messenger: FlutterBinaryMessenger) {
    eventApis[ObjectIdentifier(messenger)] = ResumableUploadEventApi(binaryMessenger: messenger)
  }

  func detach(from messenger: FlutterBinaryMessenger) {
    eventApis.removeValue(forKey: ObjectIdentifier(messenger))
  }

  func upload(
    request: ResumableUploadRequest,
    completion: @escaping (Result<ResumableUploadResult, Error>) -> Void
  ) {
    let request = ResumableUploadTaskRequest(
      clientTaskId: request.clientTaskId,
      serverEndpoint: request.serverEndpoint,
      headers: request.headers,
      filePath: request.filePath,
      originalFileName: request.originalFileName,
      fileSize: request.fileSize,
      checksum: request.checksum,
      fields: request.fields,
      requiresWifi: request.requiresWifi
    )
    engine.upload(request) { result in
      self.complete(.success(self.result(result)), into: completion)
    }
  }

  func getUploads(completion: @escaping (Result<[ResumableUploadResult], Error>) -> Void) {
    engine.getUploads { results in
      self.complete(.success(results.map(self.result)), into: completion)
    }
  }

  func cancel(
    clientTaskId: String,
    completion: @escaping (Result<ResumableUploadResult, Error>) -> Void
  ) {
    engine.cancel(clientTaskId: clientTaskId) { result in
      self.complete(.success(self.result(result)), into: completion)
    }
  }

  private func result(_ result: ResumableUploadTaskResult) -> ResumableUploadResult {
    ResumableUploadResult(
      clientTaskId: result.clientTaskId,
      state: state(result.state),
      offset: result.offset,
      totalBytes: result.totalBytes,
      assetId: result.assetId,
      errorMessage: result.errorMessage
    )
  }

  private func progress(_ result: ResumableUploadTaskResult) -> ResumableUploadProgress {
    ResumableUploadProgress(
      clientTaskId: result.clientTaskId,
      offset: result.offset,
      totalBytes: result.totalBytes
    )
  }

  private func state(_ state: ResumableUploadTaskState) -> ResumableUploadState {
    switch state {
    case .queued: .queued
    case .running: .running
    case .paused: .paused
    case .completed: .completed
    case .failed: .failed
    case .cancelled: .cancelled
    case .unsupported: .unsupported
    }
  }

  private func complete<T>(
    _ result: Result<T, Error>,
    into completion: @escaping (Result<T, Error>) -> Void
  ) {
    if Thread.isMainThread {
      completion(result)
    } else {
      DispatchQueue.main.async {
        completion(result)
      }
    }
  }
}
