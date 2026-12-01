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

  func integerHeader(_ name: String) -> Int64? {
    headers[name.lowercased()].flatMap { Int64($0) }
  }

  var errorMessage: String {
    if
      let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let message = object["message"] as? String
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
  func perform(
    _ request: URLRequest,
    completion: @escaping (Result<ResumableUploadHTTPResponse, Error>) -> Void
  )
}

final class URLSessionResumableUploadControlTransport: ResumableUploadControlTransport {
  private let session: URLSession

  init(session: URLSession) {
    self.session = session
  }

  func perform(
    _ request: URLRequest,
    completion: @escaping (Result<ResumableUploadHTTPResponse, Error>) -> Void
  ) {
    session.dataTask(with: request) { data, response, error in
      if let error {
        completion(.failure(error))
        return
      }
      guard let response = response as? HTTPURLResponse else {
        completion(.failure(URLError(.badServerResponse)))
        return
      }
      completion(.success(ResumableUploadHTTPResponse(response, body: data)))
    }.resume()
  }
}

struct ResumableUploadSessionResponse: Decodable {
  let sessionId: String?
  let chunkSize: Int64?
  let offset: Int64?
  let status: String
  let assetId: String?
}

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
    var request = try request(path: ["assets", "upload-session"], method: "POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var body: [String: Any] = [
      "filename": taskRequest.originalFileName,
      "fileSize": taskRequest.fileSize,
      "checksum": taskRequest.checksum,
    ]
    for (key, value) in taskRequest.fields {
      switch key {
      case "filename", "fileSize", "checksum":
        continue
      case "isFavorite":
        body[key] = value == "true"
      case "duration":
        if let duration = Int64(value) {
          body[key] = duration
        } else {
          body[key] = value
        }
      case "metadata":
        let object = try JSONSerialization.jsonObject(with: Data(value.utf8))
        guard object is [Any] else { throw ResumableUploadRequestError.invalidMetadata }
        body[key] = object
      default:
        body[key] = value
      }
    }
    return (request, try JSONSerialization.data(withJSONObject: body))
  }

  func currentByChecksum() throws -> URLRequest {
    let url = try endpoint(path: ["assets", "upload-session"])
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      throw ResumableUploadRequestError.invalidEndpoint
    }
    components.queryItems = [URLQueryItem(name: "checksum", value: taskRequest.checksum)]
    guard let currentURL = components.url else { throw ResumableUploadRequestError.invalidEndpoint }
    return try request(url: currentURL, method: "GET")
  }

  func inspect(sessionId: String) throws -> URLRequest {
    try request(path: ["assets", "upload-session", sessionId], method: "HEAD")
  }

  func append(sessionId: String, offset: Int64, length: Int64) throws -> URLRequest {
    var request = try request(path: ["assets", "upload-session", sessionId], method: "PATCH")
    request.setValue("application/offset+octet-stream", forHTTPHeaderField: "Content-Type")
    request.setValue(String(offset), forHTTPHeaderField: "Upload-Offset")
    request.setValue(String(length), forHTTPHeaderField: "Content-Length")
    return request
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
