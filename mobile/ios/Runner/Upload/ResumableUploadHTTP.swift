import Foundation

struct ResumableUploadHTTPResponse {
  let statusCode: Int
  let headers: [String: String]
  let body: Data

  init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
    self.statusCode = statusCode
    self.headers = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
    self.body = body
  }

  init(_ response: HTTPURLResponse, body: Data?) {
    var headers: [String: String] = [:]
    for (key, value) in response.allHeaderFields {
      headers[String(describing: key).lowercased()] = String(describing: value)
    }
    self.init(statusCode: response.statusCode, headers: headers, body: body ?? Data())
  }

  var isSuccess: Bool {
    (200..<300).contains(statusCode)
  }

  func header(_ name: String) -> String? {
    headers[name.lowercased()]
  }

  func integerHeader(_ name: String) -> Int64? {
    headers[name.lowercased()].flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
  }

  var isUploadComplete: Bool {
    guard let raw = headers["upload-complete"] else { return false }
    let token = raw.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
    return token == "?1"
  }

  var errorMessage: String {
    if
      let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let message = (object["message"] as? String) ?? (object["title"] as? String)
    {
      return message
    }
    let message = String(data: body, encoding: .utf8)?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let preview = String(message.prefix(512))
    return preview.isEmpty ? "HTTP \(statusCode)" : "HTTP \(statusCode): \(preview)"
  }
}

protocol ResumableUploadControlTransport {
  @discardableResult
  func perform(
    _ request: URLRequest,
    completion: @escaping (Result<ResumableUploadHTTPResponse, Error>) -> Void
  ) -> (() -> Void)?
}

final class URLSessionResumableUploadControlTransport: ResumableUploadControlTransport {
  private let session: URLSession

  init(session: URLSession) {
    self.session = session
  }

  @discardableResult
  func perform(
    _ request: URLRequest,
    completion: @escaping (Result<ResumableUploadHTTPResponse, Error>) -> Void
  ) -> (() -> Void)? {
    let task = session.dataTask(with: request) { data, response, error in
      if let error {
        completion(.failure(error))
        return
      }
      guard let response = response as? HTTPURLResponse else {
        completion(.failure(URLError(.badServerResponse)))
        return
      }
      completion(.success(ResumableUploadHTTPResponse(response, body: data)))
    }
    task.resume()
    return { task.cancel() }
  }
}

let defaultResumableUploadChunkSize: Int64 = 50 * 1024 * 1024
let rufhInteropVersion = "11"

struct ResumableUploadFinalResponse: Decodable {
  let id: String
  let status: String
}
enum ResumableUploadRequestError: LocalizedError {
  case invalidEndpoint
  case invalidChecksum
  case invalidFileSize
  case invalidMetadata

  var errorDescription: String? {
    switch self {
    case .invalidEndpoint:
      return "The Immich server endpoint is invalid"
    case .invalidChecksum:
      return "The upload checksum must be 40 lowercase hexadecimal characters"
    case .invalidFileSize:
      return "The upload must contain at least one byte"
    case .invalidMetadata:
      return "The upload metadata must be a JSON array"
    }
  }
}

struct ResumableUploadRequestFactory {
  let taskRequest: ResumableUploadTaskRequest

  func creation() throws -> (URLRequest, Data) {
    var request = try request(path: ["uploads"], method: "POST")
    request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue("0", forHTTPHeaderField: "Content-Length")
    request.setValue(rufhInteropVersion, forHTTPHeaderField: "Upload-Draft-Interop-Version")
    request.setValue("?0", forHTTPHeaderField: "Upload-Complete")
    request.setValue(String(taskRequest.fileSize), forHTTPHeaderField: "Upload-Length")
    request.setValue(try Self.sha1HexToReprDigest(taskRequest.checksum), forHTTPHeaderField: "Repr-Digest")
    request.setValue(Self.encodeAssetDataHeader(request: taskRequest), forHTTPHeaderField: "X-Immich-Asset-Data")
    return (request, Data())
  }

  func inspect(sessionId: String) throws -> URLRequest {
    var request = try request(path: ["uploads", sessionId], method: "HEAD")
    request.setValue(rufhInteropVersion, forHTTPHeaderField: "Upload-Draft-Interop-Version")
    return request
  }

  func append(sessionId: String, offset: Int64, length: Int64) throws -> URLRequest {
    let isFinal = offset + length == taskRequest.fileSize
    var request = try request(path: ["uploads", sessionId], method: "PATCH")
    request.setValue("application/partial-upload", forHTTPHeaderField: "Content-Type")
    request.setValue(String(length), forHTTPHeaderField: "Content-Length")
    request.setValue(rufhInteropVersion, forHTTPHeaderField: "Upload-Draft-Interop-Version")
    request.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
    request.setValue(String(taskRequest.fileSize), forHTTPHeaderField: "Upload-Length")
    request.setValue(isFinal ? "?1" : "?0", forHTTPHeaderField: "Upload-Complete")
    return request
  }

  static func sha1HexToReprDigest(_ hex: String) throws -> String {
    guard hex.count == 40 else { throw ResumableUploadRequestError.invalidChecksum }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(20)
    var index = hex.startIndex
    for _ in 0..<20 {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else {
        throw ResumableUploadRequestError.invalidChecksum
      }
      bytes.append(byte)
      index = next
    }
    return "sha=:\(Data(bytes).base64EncodedString()):"
  }

  static func encodeStructuredString(_ value: String) -> String {
    let isAsciiPrintable = value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    if isAsciiPrintable {
      let escaped = value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
      return "\"\(escaped)\""
    }
    var encoded = "%\""
    for byte in Data(value.utf8) {
      if byte >= 0x20 && byte <= 0x7E && byte != 0x25 && byte != 0x22 {
        encoded.append(Character(UnicodeScalar(byte)))
      } else {
        encoded.append(String(format: "%%%02x", byte))
      }
    }
    encoded.append("\"")
    return encoded
  }

  static func encodeAssetDataHeader(request: ResumableUploadTaskRequest) -> String {
    var entries: [String] = []
    entries.append("original-file-name=\(encodeStructuredString(request.originalFileName))")
    let modifiedAt = request.fields["fileModifiedAt"]
      ?? request.fields["fileCreatedAt"]
      ?? "1970-01-01T00:00:00.000Z"
    let createdAt = request.fields["fileCreatedAt"] ?? modifiedAt
    entries.append("file-created-at=\(encodeStructuredString(createdAt))")
    entries.append("file-modified-at=\(encodeStructuredString(modifiedAt))")
    if let isFavorite = request.fields["isFavorite"]?.lowercased() {
      if isFavorite == "true" {
        entries.append("is-favorite=?1")
      } else if isFavorite == "false" {
        entries.append("is-favorite=?0")
      }
    }
    if
      let visibility = request.fields["visibility"],
      !visibility.isEmpty,
      visibility.unicodeScalars.allSatisfy({
        ($0.value >= 65 && $0.value <= 90)
          || ($0.value >= 97 && $0.value <= 122)
          || ($0.value >= 48 && $0.value <= 57)
          || $0.value == 45
          || $0.value == 95
      })
    {
      entries.append("visibility=\(visibility)")
    }
    if let livePhotoVideoId = request.fields["livePhotoVideoId"], !livePhotoVideoId.isEmpty {
      entries.append("live-photo-video-id=\(encodeStructuredString(livePhotoVideoId))")
    }
    if let iCloudId = request.fields["iCloudId"] ?? request.fields["icloudId"], !iCloudId.isEmpty {
      entries.append("i-cloud-id=\(encodeStructuredString(iCloudId))")
    }
    return entries.joined(separator: ", ")
  }

  static func resolveChunkSize(uploadLimitHeader: String?, fallback: Int64) -> Int64 {
    if let header = uploadLimitHeader {
      for part in header.split(separator: ",") {
        let trimmed = part.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("max-append-size=") {
          let raw = trimmed.dropFirst("max-append-size=".count)
          let digits = raw.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
          if let advertised = Int64(digits), advertised > 0 {
            return min(advertised, defaultResumableUploadChunkSize)
          }
        }
      }
    }
    if fallback > 0 {
      return min(fallback, defaultResumableUploadChunkSize)
    }
    return defaultResumableUploadChunkSize
  }

  static func extractUploadId(fromLocation location: String?) -> String? {
    guard var value = location?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
      return nil
    }
    while value.hasSuffix("/") {
      value.removeLast()
    }
    let segment = value.split(separator: "/").last.map(String.init) ?? ""
    guard !segment.isEmpty, segment != "uploads" else { return nil }
    return segment
  }
  private func request(path: [String], method: String) throws -> URLRequest {
    try request(url: endpoint(path: path), method: method)
  }

  private func request(url: URL, method: String) throws -> URLRequest {
    guard taskRequest.fileSize > 0 else { throw ResumableUploadRequestError.invalidFileSize }
    let validChecksum = taskRequest.checksum.unicodeScalars.allSatisfy {
      ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 102)
    }
    guard taskRequest.checksum.count == 40, validChecksum else {
      throw ResumableUploadRequestError.invalidChecksum
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 60
    request.allowsCellularAccess = !taskRequest.requiresWifi
    request.allowsExpensiveNetworkAccess = true
    request.allowsConstrainedNetworkAccess = true
    for (key, value) in taskRequest.headers {
      request.setValue(value, forHTTPHeaderField: key)
    }
    request.setValue(URLSessionManager.userAgent, forHTTPHeaderField: "User-Agent")
    return request
  }

  private func endpoint(path: [String]) throws -> URL {
    var endpoint = taskRequest.serverEndpoint
    while endpoint.hasSuffix("/") {
      endpoint.removeLast()
    }
    guard var url = URL(string: endpoint), url.scheme != nil, url.host != nil else {
      throw ResumableUploadRequestError.invalidEndpoint
    }
    for component in path {
      url.appendPathComponent(component)
    }
    return url
  }
}
