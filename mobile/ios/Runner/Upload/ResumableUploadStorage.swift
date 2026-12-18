import CryptoKit
import Foundation

struct ResumableUploadTaskRequest: Codable, Equatable {
  let clientTaskId: String
  var serverEndpoint: String
  var headers: [String: String]
  var filePath: String
  var originalFileName: String
  var fileSize: Int64
  var checksum: String
  var fields: [String: String]
  var requiresWifi: Bool

  func hasSameContent(as other: ResumableUploadTaskRequest) -> Bool {
    clientTaskId == other.clientTaskId
      && serverEndpoint == other.serverEndpoint
      && originalFileName == other.originalFileName
      && fileSize == other.fileSize
      && checksum == other.checksum
      && fields == other.fields
  }
}

enum ResumableUploadTaskState: String, Codable {
  case queued
  case running
  case paused
  case completed
  case failed
  case cancelled
  case unsupported
}

struct ResumableUploadTaskResult: Equatable {
  let clientTaskId: String
  let state: ResumableUploadTaskState
  let offset: Int64
  let totalBytes: Int64
  let assetId: String?
  let errorMessage: String?
}

struct ResumableUploadTaskRecord: Codable {
  static let defaultChunkSize: Int64 = 50 * 1024 * 1024

  var request: ResumableUploadTaskRequest
  var sessionId: String?
  var accessTokenHash: String?
  var chunkSize: Int64
  var offset: Int64
  var state: ResumableUploadTaskState
  var assetId: String?
  var errorMessage: String?
  var needsReconciliation: Bool
  var hasCreatedSession: Bool
  var taskIdentifier: Int?
  var updatedAt: Date

  init(request: ResumableUploadTaskRequest) {
    self.request = request
    sessionId = nil
    accessTokenHash = nil
    chunkSize = Self.defaultChunkSize
    offset = 0
    state = .queued
    assetId = nil
    errorMessage = nil
    needsReconciliation = true
    hasCreatedSession = false
    taskIdentifier = nil
    updatedAt = Date()
  }

  var result: ResumableUploadTaskResult {
    ResumableUploadTaskResult(
      clientTaskId: request.clientTaskId,
      state: state,
      offset: offset,
      totalBytes: request.fileSize,
      assetId: assetId,
      errorMessage: errorMessage
    )
  }
}

protocol ResumableUploadTaskStoring {
  func loadAll() throws -> [ResumableUploadTaskRecord]
  func save(_ record: ResumableUploadTaskRecord) throws
  func chunkURL(clientTaskId: String) -> URL
  func removeChunk(clientTaskId: String)
  func sourceURL(clientTaskId: String) -> URL
  func removeSource(clientTaskId: String)
}

struct ResumableUploadUnavailableTaskStore: ResumableUploadTaskStoring {
  let error: Error
  let rootDirectory: URL

  init(error: Error, fileManager: FileManager = .default) {
    self.error = error
    rootDirectory = fileManager.temporaryDirectory
      .appendingPathComponent("immich-resumable-upload-unavailable", isDirectory: true)
  }

  func loadAll() throws -> [ResumableUploadTaskRecord] {
    throw error
  }

  func save(_ record: ResumableUploadTaskRecord) throws {
    throw error
  }

  func chunkURL(clientTaskId: String) -> URL {
    rootDirectory.appendingPathComponent("\(clientTaskId.hashValue).chunk")
  }

  func sourceURL(clientTaskId: String) -> URL {
    rootDirectory.appendingPathComponent("\(clientTaskId.hashValue).source")
  }

  func removeSource(clientTaskId: String) {
    try? FileManager.default.removeItem(at: sourceURL(clientTaskId: clientTaskId))
  }

  func removeChunk(clientTaskId: String) {
    try? FileManager.default.removeItem(at: chunkURL(clientTaskId: clientTaskId))
  }
}

struct ResumableUploadTaskStore {
  let rootDirectory: URL
  private let fileManager: FileManager

  init(rootDirectory: URL, fileManager: FileManager = .default) throws {
    self.rootDirectory = rootDirectory
    self.fileManager = fileManager
    try fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    try? fileManager.setAttributes(
      [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
      ofItemAtPath: rootDirectory.path
    )
  }

  init(appGroupIdentifier: String, fileManager: FileManager = .default) throws {
    let parent = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
      ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    try self.init(
      rootDirectory: parent.appendingPathComponent("ResumableUploads", isDirectory: true),
      fileManager: fileManager
    )
  }

  func load(clientTaskId: String) throws -> ResumableUploadTaskRecord? {
    let url = recordURL(clientTaskId: clientTaskId)
    guard fileManager.fileExists(atPath: url.path) else { return nil }
    return try decoder.decode(ResumableUploadTaskRecord.self, from: Data(contentsOf: url))
  }

  func loadAll() throws -> [ResumableUploadTaskRecord] {
    let urls = try fileManager.contentsOfDirectory(
      at: rootDirectory,
      includingPropertiesForKeys: nil,
      options: [.skipsHiddenFiles]
    )
    return urls
      .filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasSuffix(".tmp.json") }
      .sorted { $0.lastPathComponent < $1.lastPathComponent }
      .compactMap { try? decoder.decode(ResumableUploadTaskRecord.self, from: Data(contentsOf: $0)) }
  }

  func save(_ record: ResumableUploadTaskRecord) throws {
    var stored = record
    stored.request.headers = [:]
    let url = recordURL(clientTaskId: record.request.clientTaskId)
    let data = try encoder.encode(stored)
    try data.write(to: url, options: .atomic)
    try? fileManager.setAttributes(
      [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
      ofItemAtPath: url.path
    )
  }

  func chunkURL(clientTaskId: String) -> URL {
    rootDirectory.appendingPathComponent("\(filename(clientTaskId)).chunk")
  }

  func sourceURL(clientTaskId: String) -> URL {
    rootDirectory.appendingPathComponent("\(filename(clientTaskId)).source")
  }

  func removeSource(clientTaskId: String) {
    let url = sourceURL(clientTaskId: clientTaskId)
    guard fileManager.fileExists(atPath: url.path) else { return }
    try? fileManager.removeItem(at: url)
  }

  func removeChunk(clientTaskId: String) {
    let url = chunkURL(clientTaskId: clientTaskId)
    guard fileManager.fileExists(atPath: url.path) else { return }
    try? fileManager.removeItem(at: url)
  }

  private func recordURL(clientTaskId: String) -> URL {
    rootDirectory.appendingPathComponent("\(filename(clientTaskId)).json")
  }

  private func filename(_ clientTaskId: String) -> String {
    let digest = SHA256.hash(data: Data(clientTaskId.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  private var encoder: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  private var decoder: JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }
}

extension ResumableUploadTaskStore: ResumableUploadTaskStoring {}

enum ResumableUploadFileError: LocalizedError {
  case invalidRange
  case fileChanged(expected: Int64, actual: Int64)

  var errorDescription: String? {
    switch self {
    case .invalidRange:
      return "The requested file range is invalid"
    case let .fileChanged(expected, actual):
      return "The upload file changed size: expected \(expected) bytes, found \(actual) bytes"
    }
  }
}

struct ResumableUploadFileSlicer {
  let bufferSize: Int
  private let fileManager: FileManager

  init(bufferSize: Int = 1024 * 1024, fileManager: FileManager = .default) {
    precondition(bufferSize > 0)
    self.bufferSize = bufferSize
    self.fileManager = fileManager
  }

  func validate(_ request: ResumableUploadTaskRequest) throws {
    let attributes = try fileManager.attributesOfItem(atPath: request.filePath)
    let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? -1
    guard fileSize == request.fileSize else {
      throw ResumableUploadFileError.fileChanged(expected: request.fileSize, actual: fileSize)
    }
  }

  func writeSlice(
    request: ResumableUploadTaskRequest,
    offset: Int64,
    length: Int64,
    to destination: URL
  ) throws {
    guard offset >= 0, length > 0, offset <= request.fileSize - length else {
      throw ResumableUploadFileError.invalidRange
    }
    try validate(request)

    if fileManager.fileExists(atPath: destination.path) {
      try fileManager.removeItem(at: destination)
    }
    guard fileManager.createFile(atPath: destination.path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown)
    }

    let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: request.filePath))
    let output = try FileHandle(forWritingTo: destination)
    do {
      try source.seek(toOffset: UInt64(offset))
      var remaining = length
      while remaining > 0 {
        let count = Int(min(Int64(bufferSize), remaining))
        guard let data = try source.read(upToCount: count), !data.isEmpty else {
          throw ResumableUploadFileError.fileChanged(expected: request.fileSize, actual: offset + length - remaining)
        }
        try output.write(contentsOf: data)
        remaining -= Int64(data.count)
      }
      try output.synchronize()
      try output.close()
      try source.close()
      try fileManager.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: destination.path
      )
    } catch {
      try? output.close()
      try? source.close()
      try? fileManager.removeItem(at: destination)
      throw error
    }
  }
}
