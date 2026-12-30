import CryptoKit
import Foundation

final class ResumableUploadEngine: NSObject {
  static let backgroundSessionIdentifier = "app.alextran.immich.resumable-upload"
  private static let maximumConflictsWithoutProgress = 3
  private static let maximumMissingSessionRecoveries = 3

  static let shared: ResumableUploadEngine = {
    let store: ResumableUploadTaskStoring
    do {
      store = try ResumableUploadTaskStore(appGroupIdentifier: APP_GROUP)
    } catch {
      store = ResumableUploadUnavailableTaskStore(error: error)
    }
    let configuration = URLSessionConfiguration.background(withIdentifier: backgroundSessionIdentifier)
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configAdditionalHeaders(on: configuration)
    configuration.sessionSendsLaunchEvents = true
    configuration.isDiscretionary = false
    configuration.shouldUseExtendedBackgroundIdleMode = true

    let controlConfiguration = URLSessionConfiguration.ephemeral
    controlConfiguration.httpCookieStorage = nil
    controlConfiguration.httpShouldSetCookies = false
    controlConfiguration.timeoutIntervalForRequest = 60
    configAdditionalHeaders(on: controlConfiguration)
    let controlSession = URLSession(
      configuration: controlConfiguration,
      delegate: URLSessionManager.shared.delegate,
      delegateQueue: nil
    )
    let control = URLSessionResumableUploadControlTransport(session: controlSession)
    return ResumableUploadEngine(store: store, chunkConfiguration: configuration, control: control)
  }()

  var onProgress: ((ResumableUploadTaskResult) -> Void)?
  var onComplete: ((ResumableUploadTaskResult) -> Void)?

  private let store: ResumableUploadTaskStoring
  private let slicer: ResumableUploadFileSlicer
  private let accessTokenProvider: (String) -> String?
  private let control: ResumableUploadControlTransport
  private let nativeTaskProvider: (
    URLSession,
    @escaping ([URLSessionTask]) -> Void
  ) -> Void
  private let queue = DispatchQueue(label: "app.alextran.immich.resumable-upload.engine")
  private var chunkSession: URLSession!
  private var records: [String: ResumableUploadTaskRecord]
  private var nativeTasks: [Int: URLSessionUploadTask] = [:]
  private var responseBodies: [Int: Data] = [:]
  private var oversizedResponses: Set<Int> = []
  private var waiters: [String: [(ResumableUploadTaskResult) -> Void]] = [:]
  private var activeTaskId: String?
  private var backgroundCompletionHandler: (() -> Void)?
  private var backgroundEventsFinished = false
  private var controlRequestsInFlight = 0
  private var controlOperationID: UUID?
  private var controlCancellation: (() -> Void)?
  private var reconciliationInFlight = false
  private var reconciled = false
  private var conflictsWithoutProgress = 0
  private var missingSessionRecoveries = 0
  private var transientFailures = 0
  private let retryDelays: [TimeInterval]
  private var deferredSessionEvents: [() -> Void] = []

  init(
    store: ResumableUploadTaskStoring,
    chunkConfiguration: URLSessionConfiguration,
    control: ResumableUploadControlTransport,
    slicer: ResumableUploadFileSlicer = ResumableUploadFileSlicer(),
    retryDelays: [TimeInterval] = [30, 60, 120],
    accessTokenProvider: @escaping (String) -> String? = { endpoint in
      guard let url = URL(string: endpoint) else { return nil }
      return URLSessionManager.cookieStorage.cookies(for: url)?
        .first(where: { $0.name == AuthCookie.accessToken.name })?.value
    },
    nativeTaskProvider: @escaping (
      URLSession,
      @escaping ([URLSessionTask]) -> Void
    ) -> Void = { session, completion in session.getAllTasks(completionHandler: completion) }
  ) {
    self.store = store
    self.control = control
    self.slicer = slicer
    self.retryDelays = retryDelays
    self.accessTokenProvider = accessTokenProvider
    self.nativeTaskProvider = nativeTaskProvider
    let restored = (try? store.loadAll()) ?? []
    records = Dictionary(uniqueKeysWithValues: restored.map { ($0.request.clientTaskId, $0) })
    super.init()
    for record in records.values where record.state == .completed || record.state == .failed
      || record.state == .cancelled || record.state == .unsupported
    {
      store.removeChunk(clientTaskId: record.request.clientTaskId)
      store.removeSource(clientTaskId: record.request.clientTaskId)
    }
    chunkSession = URLSession(configuration: chunkConfiguration, delegate: self, delegateQueue: nil)
    reconciliationInFlight = true
    nativeTaskProvider(chunkSession) { [weak self] tasks in
      guard let self else { return }
      self.queue.async {
        self.reconcileNativeTasks(tasks)
      }
    }
  }

  func upload(
    _ request: ResumableUploadTaskRequest,
    completion: @escaping (ResumableUploadTaskResult) -> Void
  ) {
    queue.async {
      let id = request.clientTaskId
      var record = self.records[id] ?? ResumableUploadTaskRecord(request: request)
      let active = self.records[id] != nil && (record.state == .queued || record.state == .running)
      func reject(_ message: String) {
        completion(ResumableUploadTaskResult(
          clientTaskId: id,
          state: .failed,
          offset: record.offset,
          totalBytes: request.fileSize,
          assetId: nil,
          errorMessage: message
        ))
      }
      let changed = !record.request.hasSameContent(as: request)
      if active && changed {
        reject("The client task ID is already associated with different upload content")
        return
      }
      guard let token = self.accessTokenProvider(request.serverEndpoint), !token.isEmpty else {
        if active { self.failAccountMismatch(id) }
        reject("The upload account is not authenticated")
        return
      }
      let hash = Self.tokenHash(token)
      let switched = record.accessTokenHash.map { $0 != hash } ?? false
      if switched && active {
        self.failAccountMismatch(id)
        reject("The upload account no longer matches the signed-in account")
        return
      }
      if changed || switched {
        self.store.removeChunk(clientTaskId: id)
        self.store.removeSource(clientTaskId: id)
        record = ResumableUploadTaskRecord(request: request)
      }
      do {
        record.request = try self.durableRequest(request)
      } catch {
        reject(error.localizedDescription)
        return
      }
      record.accessTokenHash = hash
      if !active {
        if record.state == .completed && record.sessionId == nil {
          record.sessionId = record.assetId
        }
        record.state = .queued
        record.errorMessage = nil
        record.taskIdentifier = nil
        record.needsReconciliation = true
      }
      self.waiters[id, default: []].append(completion)
      guard self.save(record) else { return }
      self.emitProgress(record.result)
      self.pump()
    }
  }

  func cancel(
    clientTaskId: String,
    completion: @escaping (ResumableUploadTaskResult) -> Void
  ) {
    queue.async {
      guard var record = self.records[clientTaskId] else {
        completion(ResumableUploadTaskResult(
          clientTaskId: clientTaskId,
          state: .cancelled,
          offset: 0,
          totalBytes: 0,
          assetId: nil,
          errorMessage: "Upload not found"
        ))
        return
      }
      guard record.state != .completed && record.state != .unsupported else {
        completion(record.result)
        return
      }
      guard record.state != .cancelled else {
        completion(record.result)
        return
      }

      self.waiters[clientTaskId, default: []].append(completion)
      let hadNativeTask = record.taskIdentifier != nil
      record.state = .cancelled
      record.errorMessage = nil
      record.needsReconciliation = true
      if let taskIdentifier = record.taskIdentifier {
        self.nativeTasks[taskIdentifier]?.cancel()
      }
      record.taskIdentifier = nil
      guard self.save(record) else { return }
      self.store.removeChunk(clientTaskId: clientTaskId)
      self.store.removeSource(clientTaskId: clientTaskId)
      self.completeWaitersOnce(for: record)
      self.onComplete?(record.result)
      if self.activeTaskId == clientTaskId, !hadNativeTask {
        self.cancelControlRequest()
        self.clearActive(clientTaskId)
      } else if self.activeTaskId != clientTaskId {
        self.pump()
      }
    }
  }

  private func durableRequest(_ request: ResumableUploadTaskRequest) throws -> ResumableUploadTaskRequest {
    var prepared = request
    let destination = store.sourceURL(clientTaskId: request.clientTaskId)
    prepared.filePath = destination.path
    if FileManager.default.fileExists(atPath: destination.path) {
      if (try? slicer.validate(prepared)) != nil {
        return prepared
      }
      try FileManager.default.removeItem(at: destination)
    }

    try slicer.validate(request)
    do {
      do {
        try FileManager.default.linkItem(atPath: request.filePath, toPath: destination.path)
      } catch {
        try FileManager.default.copyItem(atPath: request.filePath, toPath: destination.path)
      }
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: destination.path
      )
      return prepared
    } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
  }

  func handleEventsForBackgroundURLSession(
    identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    queue.async {
      guard identifier == Self.backgroundSessionIdentifier else { return }
      self.backgroundCompletionHandler?()
      self.backgroundCompletionHandler = completionHandler
      self.reconcileAfterRelaunch()
    }
  }

  private static func configAdditionalHeaders(on configuration: URLSessionConfiguration) {
    configuration.httpAdditionalHeaders = ["User-Agent": URLSessionManager.userAgent]
  }

  private func reconcileAfterRelaunch() {
    guard !reconciliationInFlight else {
      finishBackgroundEventsIfPossible()
      return
    }
    reconciliationInFlight = true
    reconciled = false
    nativeTaskProvider(chunkSession) { [weak self] tasks in
      guard let self else { return }
      self.queue.async {
        self.reconcileNativeTasks(tasks)
      }
    }
  }

  private func reconcileNativeTasks(_ tasks: [URLSessionTask]) {
    activeTaskId = nil
    nativeTasks.removeAll()
    for (id, var record) in records where record.state == .running {
      record.needsReconciliation = true
      records[id] = record
    }

    let uploadTasks = tasks.compactMap { $0 as? URLSessionUploadTask }
    for task in uploadTasks {
      guard let id = clientTaskId(for: task), var record = records[id] else {
        task.cancel()
        continue
      }
      guard activeTaskId == nil, record.state == .running || record.state == .queued else {
        task.cancel()
        continue
      }
      activeTaskId = id
      nativeTasks[task.taskIdentifier] = task
      record.taskIdentifier = task.taskIdentifier
      record.state = .running
      record.needsReconciliation = true
      records[id] = record
    }

    for (id, var record) in records {
      if record.state == .running, activeTaskId != id {
        record.state = .queued
        record.taskIdentifier = nil
        record.needsReconciliation = true
        guard save(record) else { continue }
      } else if record.state == .queued {
        record.taskIdentifier = nil
        record.needsReconciliation = true
        records[id] = record
      }
    }
    reconciled = true
    let events = deferredSessionEvents
    deferredSessionEvents.removeAll()
    for event in events {
      event()
    }
    pump()
    reconciliationInFlight = false
    finishBackgroundEventsIfPossible()
  }

  private func clientTaskId(for task: URLSessionTask) -> String? {
    if let match = records.first(where: { $0.value.taskIdentifier == task.taskIdentifier }) {
      return match.key
    }
    guard let description = task.taskDescription, records[description] != nil else { return nil }
    return description
  }

  private func pump() {
    guard reconciled, activeTaskId == nil else { return }
    guard var record = records.values.filter({ $0.state == .queued }).sorted(by: { lhs, rhs in
      if lhs.updatedAt == rhs.updatedAt {
        return lhs.request.clientTaskId < rhs.request.clientTaskId
      }
      return lhs.updatedAt < rhs.updatedAt
    }).first else {
      return
    }
    activeTaskId = record.request.clientTaskId
    conflictsWithoutProgress = 0
    missingSessionRecoveries = 0
    transientFailures = 0
    record.state = .running
    record.errorMessage = nil
    guard save(record) else { return }
    advance(record.request.clientTaskId)
  }

  private func advance(_ id: String) {
    guard activeTaskId == id, let record = records[id], record.state == .running else { return }
    guard matchingToken(record) != nil else {
      failAccountMismatch(id)
      return
    }
    if record.offset < 0 || record.offset > record.request.fileSize {
      finish(id, state: .failed, errorMessage: "The persisted upload offset is invalid")
    } else if record.needsReconciliation {
      if record.sessionId != nil {
        inspect(id)
      } else {
        createOrRecover(id)
      }
    } else if record.offset == record.request.fileSize, let assetId = record.assetId {
      finish(id, state: .completed, assetId: assetId)
    } else if record.offset == record.request.fileSize {
      createOrRecover(id)
    } else {
      scheduleChunk(id)
    }
  }

  private func createOrRecover(_ id: String) {
    guard let record = currentRunningRecord(id) else { return }
    do {
      let (creation, body) = try ResumableUploadRequestFactory(taskRequest: record.request).creation()
      var request = creation
      guard authenticate(&request, for: record) else { return }
      perform(request, body: body) { [weak self] result in
        self?.handleCreation(id, result: result)
      }
    } catch {
      finish(id, state: .failed, errorMessage: error.localizedDescription)
    }
  }
  private func inspect(_ id: String) {
    guard let record = currentRunningRecord(id), let sessionId = record.sessionId else {
      createOrRecover(id)
      return
    }
    do {
      var request = try ResumableUploadRequestFactory(taskRequest: record.request).inspect(sessionId: sessionId)
      guard authenticate(&request, for: record) else { return }
      perform(request) { [weak self] result in
        self?.handleInspection(id, result: result)
      }
    } catch {
      finish(id, state: .failed, errorMessage: error.localizedDescription)
    }
  }

  private func perform(
    _ request: URLRequest,
    body: Data? = nil,
    completion: @escaping (Result<ResumableUploadHTTPResponse, Error>) -> Void
  ) {
    var request = request
    request.httpBody = body
    let endBackgroundActivity = beginBackgroundActivity()
    let operationID = UUID()
    controlOperationID = operationID
    controlRequestsInFlight += 1
    controlCancellation = control.perform(request) { [weak self] result in
      guard let self else { return }
      self.queue.async {
        defer { endBackgroundActivity() }
        self.controlRequestsInFlight -= 1
        guard self.controlOperationID == operationID else {
          self.finishBackgroundEventsIfPossible()
          return
        }
        self.controlOperationID = nil
        self.controlCancellation = nil
        completion(result)
        self.finishBackgroundEventsIfPossible()
      }
    }
  }

  private func beginBackgroundActivity() -> () -> Void {
    let finished = DispatchSemaphore(value: 0)
    ProcessInfo.processInfo.performExpiringActivity(withReason: "Resumable upload control request") { expired in
      if expired {
        finished.signal()
      } else {
        finished.wait()
      }
    }
    return { finished.signal() }
  }

  private func cancelControlRequest() {
    controlCancellation?()
    controlCancellation = nil
    controlOperationID = nil
  }

  private func handleCreation(
    _ id: String,
    result: Result<ResumableUploadHTTPResponse, Error>
  ) {
    guard let response = controlResponse(id, result: result) else { return }
    if response.statusCode == 404 {
      finish(id, state: .unsupported, errorMessage: "The server does not support resumable uploads")
      return
    }
    guard var record = currentRunningRecord(id) else { return }
    guard response.isSuccess else {
      handleHTTPFailure(id, response: response)
      return
    }
    if response.statusCode == 201 {
      guard let uploadId = ResumableUploadRequestFactory.extractUploadId(fromLocation: response.header("Location")) else {
        finish(id, state: .failed, errorMessage: "The server returned an invalid upload Location header")
        return
      }
      let chunkSize = ResumableUploadRequestFactory.resolveChunkSize(
        uploadLimitHeader: response.header("Upload-Limit"),
        fallback: record.chunkSize
      )
      record.sessionId = uploadId
      record.chunkSize = chunkSize
      record.offset = 0
      record.needsReconciliation = false
      record.taskIdentifier = nil
      guard save(record) else { return }
      emitProgress(record.result)
      scheduleChunk(id)
      return
    }
    do {
      let final = try JSONDecoder().decode(ResumableUploadFinalResponse.self, from: response.body)
      guard !final.id.isEmpty, final.status == "created" || final.status == "duplicate" else {
        finish(id, state: .failed, errorMessage: "The server returned an invalid upload completion response")
        return
      }
      record.offset = record.request.fileSize
      guard save(record) else { return }
      finish(id, state: .completed, assetId: final.id)
    } catch {
      finish(id, state: .paused, errorMessage: "Invalid upload response: \(error.localizedDescription)")
    }
  }

  private func handleInspection(
    _ id: String,
    result: Result<ResumableUploadHTTPResponse, Error>
  ) {
    guard let response = controlResponse(id, result: result) else { return }
    if response.statusCode == 404 || response.statusCode == 410 {
      recoverMissingSession(id)
      return
    }
    guard var record = currentRunningRecord(id) else { return }
    guard response.isSuccess else {
      handleHTTPFailure(id, response: response)
      return
    }
    guard
      let offset = response.integerHeader("Upload-Offset"),
      offset >= 0,
      offset <= record.request.fileSize
    else {
      finish(id, state: .failed, errorMessage: "The server returned an invalid Upload-Offset")
      return
    }
    if let length = response.integerHeader("Upload-Length"), length != record.request.fileSize {
      finish(id, state: .failed, errorMessage: "The server upload length no longer matches the local file")
      return
    }
    record.chunkSize = ResumableUploadRequestFactory.resolveChunkSize(
      uploadLimitHeader: response.header("Upload-Limit"),
      fallback: record.chunkSize
    )
    record.offset = offset
    record.needsReconciliation = false
    record.taskIdentifier = nil
    missingSessionRecoveries = 0
    guard save(record) else { return }
    emitProgress(record.result)
    if response.isUploadComplete, let sessionId = record.sessionId {
      finish(id, state: .completed, assetId: record.assetId ?? sessionId)
    } else if offset == record.request.fileSize {
      createOrRecover(id)
    } else {
      scheduleChunk(id)
    }
  }

  private func recoverMissingSession(_ id: String) {
    guard var record = currentRunningRecord(id) else { return }
    missingSessionRecoveries += 1
    guard missingSessionRecoveries <= Self.maximumMissingSessionRecoveries else {
      finish(id, state: .failed, errorMessage: "The server repeatedly discarded the upload session")
      return
    }
    record.sessionId = nil
    record.offset = 0
    record.assetId = nil
    record.needsReconciliation = false
    guard save(record) else { return }
    emitProgress(record.result)
    createOrRecover(id)
  }

  private func scheduleChunk(_ id: String, after delay: TimeInterval = 0) {
    guard var record = currentRunningRecord(id), let sessionId = record.sessionId else { return }
    let length = min(record.chunkSize, record.request.fileSize - record.offset)
    guard length > 0 else {
      createOrRecover(id)
      return
    }
    do {
      try slicer.validate(record.request)
      let destination = store.chunkURL(clientTaskId: id)
      try slicer.writeSlice(request: record.request, offset: record.offset, length: length, to: destination)
      var request = try ResumableUploadRequestFactory(taskRequest: record.request)
        .append(sessionId: sessionId, offset: record.offset, length: length)
      guard authenticate(&request, for: record) else { return }
      let task = chunkSession.uploadTask(with: request, fromFile: destination)
      task.taskDescription = id
      if delay > 0 {
        task.earliestBeginDate = Date(timeIntervalSinceNow: delay)
      }
      nativeTasks[task.taskIdentifier] = task
      record.taskIdentifier = task.taskIdentifier
      record.needsReconciliation = true
      guard save(record) else { return }
      emitProgress(record.result)
      task.resume()
    } catch {
      finish(id, state: .failed, errorMessage: error.localizedDescription)
    }
  }

  private func handleAppend(
    _ id: String,
    taskIdentifier: Int,
    response: ResumableUploadHTTPResponse?,
    error: Error?
  ) {
    if var record = records[id], record.state != .running {
      store.removeChunk(clientTaskId: id)
      responseBodies.removeValue(forKey: taskIdentifier)
      oversizedResponses.remove(taskIdentifier)
      record.taskIdentifier = nil
      _ = save(record)
      clearActive(id)
      return
    }
    guard currentRunningRecord(id) != nil, activeTaskId == id else { return }
    let oversizedResponse = oversizedResponses.contains(taskIdentifier)
    store.removeChunk(clientTaskId: id)
    responseBodies.removeValue(forKey: taskIdentifier)
    oversizedResponses.remove(taskIdentifier)
    if oversizedResponse {
      finish(id, state: .failed, errorMessage: "The server response exceeded the allowed size")
      return
    }
    if let error {
      retryChunk(id, errorMessage: error.localizedDescription)
      return
    }
    guard let response else {
      retryChunk(id, errorMessage: "The server returned no upload response")
      return
    }
    if response.statusCode == 404 || response.statusCode == 410 {
      recoverMissingSession(id)
      return
    }
    if response.statusCode == 409 {
      guard var record = currentRunningRecord(id) else { return }
      guard
        let offset = response.integerHeader("Upload-Offset"),
        offset >= 0,
        offset <= record.request.fileSize
      else {
        finish(id, state: .failed, errorMessage: "The server returned an invalid conflict Upload-Offset")
        return
      }
      conflictsWithoutProgress = offset > record.offset ? 0 : conflictsWithoutProgress + 1
      if offset > record.offset {
        transientFailures = 0
      }
      guard conflictsWithoutProgress < Self.maximumConflictsWithoutProgress else {
        finish(id, state: .failed, errorMessage: "The server repeatedly rejected the same upload offset")
        return
      }
      record.offset = offset
      record.taskIdentifier = nil
      record.needsReconciliation = true
      guard save(record) else { return }
      emitProgress(record.result)
      inspect(id)
      return
    }
    guard response.isSuccess else {
      if response.isTransientFailure {
        retryChunk(id, errorMessage: response.errorMessage)
      } else {
        finish(id, state: .failed, errorMessage: response.errorMessage)
      }
      return
    }
    guard var record = currentRunningRecord(id) else { return }
    record.taskIdentifier = nil
    record.needsReconciliation = false
    conflictsWithoutProgress = 0
    missingSessionRecoveries = 0
    transientFailures = 0
    if response.statusCode == 204 {
      guard
        let offset = response.integerHeader("Upload-Offset"),
        offset == record.offset + min(record.chunkSize, record.request.fileSize - record.offset)
      else {
        finish(id, state: .failed, errorMessage: "The server returned an invalid committed Upload-Offset")
        return
      }
      record.offset = offset
      guard save(record) else { return }
      emitProgress(record.result)
      if offset == record.request.fileSize {
        createOrRecover(id)
      } else {
        scheduleChunk(id)
      }
      return
    }
    do {
      let final = try JSONDecoder().decode(ResumableUploadFinalResponse.self, from: response.body)
      guard !final.id.isEmpty, final.status == "created" || final.status == "duplicate" else {
        finish(id, state: .failed, errorMessage: "The server returned an invalid final asset response")
        return
      }
      record.offset = record.request.fileSize
      guard save(record) else { return }
      finish(id, state: .completed, assetId: final.id)
    } catch {
      finish(id, state: .paused, errorMessage: "The final asset response could not be decoded")
    }
  }

  private func retryChunk(_ id: String, errorMessage: String) {
    guard transientFailures < retryDelays.count else {
      finish(id, state: .paused, errorMessage: errorMessage)
      return
    }
    let delay = retryDelays[transientFailures]
    transientFailures += 1
    scheduleChunk(id, after: delay)
  }

  private func controlResponse(
    _ id: String,
    result: Result<ResumableUploadHTTPResponse, Error>
  ) -> ResumableUploadHTTPResponse? {
    guard activeTaskId == id, let record = records[id] else { return nil }
    guard record.state == .running else {
      clearActive(id)
      return nil
    }
    switch result {
    case let .success(response):
      return response
    case let .failure(error):
      finish(id, state: .paused, errorMessage: error.localizedDescription)
      return nil
    }
  }

  private func handleHTTPFailure(_ id: String, response: ResumableUploadHTTPResponse) {
    finish(id, state: response.isTransientFailure ? .paused : .failed, errorMessage: response.errorMessage)
  }

  private static func tokenHash(_ token: String) -> String {
    SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  private func matchingToken(_ record: ResumableUploadTaskRecord) -> String? {
    guard let token = accessTokenProvider(record.request.serverEndpoint), !token.isEmpty,
      Self.tokenHash(token) == record.accessTokenHash else { return nil }
    return token
  }

  private func authenticate(_ request: inout URLRequest, for record: ResumableUploadTaskRecord) -> Bool {
    guard let url = request.url, let token = matchingToken(record) else {
      failAccountMismatch(record.request.clientTaskId)
      return false
    }
    let name = AuthCookie.accessToken.name
    let cookies = URLSessionManager.cookieStorage.cookies(for: url) ?? []
    var values = cookies.filter { $0.name != name }.map { "\($0.name)=\($0.value)" }
    values.append("\(name)=\(token)")
    request.httpShouldHandleCookies = false
    request.setValue(values.joined(separator: "; "), forHTTPHeaderField: "Cookie")
    return true
  }

  private func failAccountMismatch(_ id: String) {
    if activeTaskId == id, let taskIdentifier = records[id]?.taskIdentifier, nativeTasks[taskIdentifier] != nil {
      cancelControlRequest()
      nativeTasks[taskIdentifier]?.cancel()
      finish(
        id,
        state: .failed,
        errorMessage: "The upload account no longer matches the signed-in account",
        preserveActive: true
      )
      return
    }
    finish(id, state: .failed, errorMessage: "The upload account no longer matches the signed-in account")
  }

  private func currentRunningRecord(_ id: String) -> ResumableUploadTaskRecord? {
    guard activeTaskId == id, var record = records[id], record.state == .running else { return nil }
    guard matchingToken(record) != nil else {
      failAccountMismatch(id)
      return nil
    }
    if record.request.headers.isEmpty {
      record.request.headers = UserDefaults.group.dictionary(forKey: HEADERS_KEY) as? [String: String] ?? [:]
    }
    return record
  }

  private func finish(
    _ id: String,
    state: ResumableUploadTaskState,
    assetId: String? = nil,
    errorMessage: String? = nil,
    preserveActive: Bool = false
  ) {
    guard var record = records[id] else { return }
    record.state = state
    record.assetId = assetId ?? record.assetId
    record.errorMessage = errorMessage
    record.needsReconciliation = state == .paused || state == .failed
    record.taskIdentifier = nil
    if state == .completed {
      record.offset = record.request.fileSize
      record.needsReconciliation = false
      record.assetId = assetId
    }
    store.removeChunk(clientTaskId: id)
    guard save(record) else { return }
    if state == .completed || state == .failed || state == .cancelled || state == .unsupported {
      store.removeSource(clientTaskId: id)
    }
    emitProgress(record.result)
    onComplete?(record.result)
    completeWaitersOnce(for: record)
    if !preserveActive {
      clearActive(id)
    }
  }

  private func clearActive(_ id: String) {
    if let taskIdentifier = records[id]?.taskIdentifier {
      nativeTasks.removeValue(forKey: taskIdentifier)
    }
    responseBodies = responseBodies.filter { nativeTasks[$0.key] != nil }
    oversizedResponses = oversizedResponses.filter { nativeTasks[$0] != nil }
    if activeTaskId == id {
      activeTaskId = nil
    }
    pump()
  }

  private func completeWaitersOnce(for record: ResumableUploadTaskRecord) {
    let completions = waiters.removeValue(forKey: record.request.clientTaskId) ?? []
    for completion in completions {
      completion(record.result)
    }
  }

  @discardableResult
  private func save(_ record: ResumableUploadTaskRecord) -> Bool {
    var record = record
    record.updatedAt = Date()
    do {
      try store.save(record)
      records[record.request.clientTaskId] = record
      return true
    } catch {
      completePersistenceFailure(record, error: error)
      return false
    }
  }

  private func completePersistenceFailure(_ record: ResumableUploadTaskRecord, error: Error) {
    let id = record.request.clientTaskId
    let previousResult = records[id]?.result
    let hasPendingWaiters = waiters[id]?.isEmpty == false
    let nativeTask = nativeTasks.first { $0.value.taskDescription == id }?.value
    var failed = record
    failed.state = .failed
    failed.errorMessage = "Could not persist upload state: \(error.localizedDescription)"
    failed.taskIdentifier = nil
    failed.needsReconciliation = true
    records[id] = failed
    try? store.save(failed)
    store.removeSource(clientTaskId: id)
    if previousResult != failed.result || hasPendingWaiters {
      onComplete?(failed.result)
    }
    completeWaitersOnce(for: failed)

    if activeTaskId == id {
      cancelControlRequest()
    }
    if let nativeTask, activeTaskId == id {
      nativeTask.cancel()
    } else {
      nativeTask?.cancel()
      if activeTaskId == id {
        activeTaskId = nil
      }
      if nativeTask == nil {
        store.removeChunk(clientTaskId: id)
      }
      pump()
    }
    finishBackgroundEventsIfPossible()
  }

  private func emitProgress(_ result: ResumableUploadTaskResult?) {
    guard let result else { return }
    onProgress?(result)
  }

  private func finishBackgroundEventsIfPossible() {
    guard
      backgroundEventsFinished,
      reconciled,
      !reconciliationInFlight,
      deferredSessionEvents.isEmpty,
      controlRequestsInFlight == 0,
      let handler = backgroundCompletionHandler
    else {
      return
    }
    backgroundCompletionHandler = nil
    backgroundEventsFinished = false
    handler()
  }
}

extension ResumableUploadEngine: URLSessionDataDelegate, URLSessionTaskDelegate {
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    queue.async {
      let id = dataTask.taskIdentifier
      let existing = self.responseBodies[id] ?? Data()
      if existing.count + data.count <= 64 * 1024 {
        self.responseBodies[id] = existing + data
      } else {
        self.oversizedResponses.insert(id)
      }
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    let work = { [weak self] in
      guard let self else { return }
      guard let id = self.clientTaskId(for: task) else {
        self.nativeTasks.removeValue(forKey: task.taskIdentifier)
        self.responseBodies.removeValue(forKey: task.taskIdentifier)
        self.oversizedResponses.remove(task.taskIdentifier)
        task.cancel()
        return
      }
      self.nativeTasks.removeValue(forKey: task.taskIdentifier)
      let response = (task.response as? HTTPURLResponse).map {
        ResumableUploadHTTPResponse($0, body: self.responseBodies[task.taskIdentifier])
      }
      self.handleAppend(id, taskIdentifier: task.taskIdentifier, response: response, error: error)
    }
    queue.async {
      if self.reconciled {
        work()
      } else {
        self.deferredSessionEvents.append(work)
      }
    }
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    URLSessionManager.shared.delegate.handleChallenge(session, challenge, completionHandler)
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    URLSessionManager.shared.delegate.handleChallenge(session, challenge, completionHandler, task: task)
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    queue.async {
      self.backgroundEventsFinished = true
      self.finishBackgroundEventsIfPossible()
    }
  }
}
