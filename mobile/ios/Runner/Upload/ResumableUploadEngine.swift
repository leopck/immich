import Foundation

final class ResumableUploadEngine: NSObject {
  static let backgroundSessionIdentifier = "app.alextran.immich.resumable-upload"

  static let shared: ResumableUploadEngine = {
    let store: ResumableUploadTaskStoring
    do {
      store = try ResumableUploadTaskStore(appGroupIdentifier: APP_GROUP)
    } catch {
      store = ResumableUploadUnavailableTaskStore(error: error)
    }
    let configuration = URLSessionConfiguration.background(withIdentifier: backgroundSessionIdentifier)
    configuration.httpCookieStorage = URLSessionManager.cookieStorage
    configuration.httpShouldSetCookies = true
    configAdditionalHeaders(on: configuration)
    configuration.sessionSendsLaunchEvents = true
    configuration.isDiscretionary = false
    configuration.shouldUseExtendedBackgroundIdleMode = true

    let controlConfiguration = URLSessionConfiguration.ephemeral
    controlConfiguration.httpCookieStorage = URLSessionManager.cookieStorage
    controlConfiguration.httpShouldSetCookies = true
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
  private var reconciliationInFlight = false
  private var reconciled = false
  private var deferredSessionEvents: [() -> Void] = []

  init(
    store: ResumableUploadTaskStoring,
    chunkConfiguration: URLSessionConfiguration,
    control: ResumableUploadControlTransport,
    slicer: ResumableUploadFileSlicer = ResumableUploadFileSlicer(),
    nativeTaskProvider: @escaping (
      URLSession,
      @escaping ([URLSessionTask]) -> Void
    ) -> Void = { session, completion in session.getAllTasks(completionHandler: completion) }
  ) {
    self.store = store
    self.control = control
    self.slicer = slicer
    self.nativeTaskProvider = nativeTaskProvider
    let restored = (try? store.loadAll()) ?? []
    records = Dictionary(uniqueKeysWithValues: restored.map { ($0.request.clientTaskId, $0) })
    super.init()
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
      if var record = self.records[id] {
        guard record.request.hasSameContent(as: request) else {
          let result = ResumableUploadTaskResult(
            clientTaskId: id,
            state: .failed,
            offset: record.offset,
            totalBytes: request.fileSize,
            assetId: nil,
            errorMessage: "The client task ID is already associated with different upload content"
          )
          completion(result)
          self.onComplete?(result)
          return
        }

        record.request.filePath = request.filePath
        record.request.headers = request.headers
        record.request.requiresWifi = request.requiresWifi
        self.waiters[id, default: []].append(completion)
        if record.state == .completed || record.state == .unsupported {
          guard self.save(record) else { return }
          self.completeWaitersOnce(for: record)
          self.onComplete?(record.result)
          return
        }

        if record.state == .queued || record.state == .running {
          self.pump()
          return
        }
        record.state = .queued
        record.errorMessage = nil
        record.taskIdentifier = nil
        record.needsReconciliation = true
        guard self.save(record) else { return }
      } else {
        let record = ResumableUploadTaskRecord(request: request)
        self.waiters[id, default: []].append(completion)
        guard self.save(record) else { return }
      }
      self.emitProgress(self.records[id]?.result)
      self.pump()
    }
  }

  func getUploads(completion: @escaping ([ResumableUploadTaskResult]) -> Void) {
    queue.async {
      let results = self.records.values.sorted { lhs, rhs in
        if lhs.updatedAt == rhs.updatedAt {
          return lhs.request.clientTaskId < rhs.request.clientTaskId
        }
        return lhs.updatedAt > rhs.updatedAt
      }.map(\.result)
      completion(results)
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
      record.state = .cancelled
      record.errorMessage = nil
      record.needsReconciliation = true
      if let taskIdentifier = record.taskIdentifier {
        self.nativeTasks[taskIdentifier]?.cancel()
      }
      record.taskIdentifier = nil
      guard self.save(record) else { return }
      self.store.removeChunk(clientTaskId: clientTaskId)
      self.completeWaitersOnce(for: record)
      self.onComplete?(record.result)
      if self.activeTaskId != clientTaskId {
        self.pump()
      }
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
    record.state = .running
    record.errorMessage = nil
    guard save(record) else { return }
    advance(record.request.clientTaskId)
  }

  private func advance(_ id: String) {
    guard activeTaskId == id, let record = records[id], record.state == .running else { return }
    if record.offset < 0 || record.offset > record.request.fileSize {
      finish(id, state: .failed, errorMessage: "The persisted upload offset is invalid")
    } else if record.offset == record.request.fileSize, let assetId = record.assetId {
      finish(id, state: .completed, assetId: assetId)
    } else if record.needsReconciliation {
      if record.sessionId != nil {
        inspect(id)
      } else if record.hasCreatedSession {
        lookupCurrent(id)
      } else {
        createOrRecover(id)
      }
    } else if record.offset == record.request.fileSize {
      createOrRecover(id)
    } else {
      scheduleChunk(id)
    }
  }

  private func createOrRecover(_ id: String) {
    guard let record = records[id] else { return }
    do {
      let (request, body) = try ResumableUploadRequestFactory(taskRequest: record.request).creation()
      perform(request, body: body) { [weak self] result in
        self?.handleCreation(id, result: result)
      }
    } catch {
      finish(id, state: .failed, errorMessage: error.localizedDescription)
    }
  }

  private func lookupCurrent(_ id: String) {
    guard let record = records[id] else { return }
    do {
      let request = try ResumableUploadRequestFactory(taskRequest: record.request).currentByChecksum()
      perform(request) { [weak self] result in
        self?.handleCurrent(id, result: result)
      }
    } catch {
      finish(id, state: .failed, errorMessage: error.localizedDescription)
    }
  }

  private func inspect(_ id: String) {
    guard let record = records[id], let sessionId = record.sessionId else {
      createOrRecover(id)
      return
    }
    do {
      let request = try ResumableUploadRequestFactory(taskRequest: record.request).inspect(sessionId: sessionId)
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
    controlRequestsInFlight += 1
    control.perform(request) { [weak self] result in
      guard let self else { return }
      self.queue.async {
        self.controlRequestsInFlight -= 1
        completion(result)
        self.finishBackgroundEventsIfPossible()
      }
    }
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
    handleSessionResponse(id, response: response)
  }

  private func handleCurrent(
    _ id: String,
    result: Result<ResumableUploadHTTPResponse, Error>
  ) {
    guard let response = controlResponse(id, result: result) else { return }
    if response.statusCode == 404 {
      guard var record = currentRunningRecord(id) else { return }
      record.hasCreatedSession = false
      record.needsReconciliation = false
      guard save(record) else { return }
      createOrRecover(id)
      return
    }
    handleSessionResponse(id, response: response)
  }

  private func handleSessionResponse(_ id: String, response: ResumableUploadHTTPResponse) {
    guard var record = currentRunningRecord(id) else { return }
    guard response.isSuccess else {
      handleHTTPFailure(id, response: response)
      return
    }
    do {
      let session = try JSONDecoder().decode(ResumableUploadSessionResponse.self, from: response.body)
      if let assetId = session.assetId, !assetId.isEmpty, session.status == "completed" || session.status == "duplicate" {
        record.offset = record.request.fileSize
        guard save(record) else { return }
        finish(id, state: .completed, assetId: assetId)
        return
      }
      guard
        session.status == "active",
        let sessionId = session.sessionId,
        !sessionId.isEmpty,
        let offset = session.offset,
        offset >= 0,
        offset <= record.request.fileSize,
        let chunkSize = session.chunkSize,
        chunkSize > 0,
        chunkSize <= 90 * 1024 * 1024
      else {
        finish(id, state: .failed, errorMessage: "The server returned an invalid upload session")
        return
      }
      guard offset < record.request.fileSize else {
        finish(id, state: .paused, errorMessage: "The server has all bytes but has not completed the asset")
        return
      }
      record.sessionId = sessionId
      record.chunkSize = chunkSize
      record.offset = offset
      record.hasCreatedSession = true
      record.needsReconciliation = false
      record.taskIdentifier = nil
      guard save(record) else { return }
      emitProgress(record.result)
      scheduleChunk(id)
    } catch {
      finish(id, state: .paused, errorMessage: "Invalid upload session response: \(error.localizedDescription)")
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
    record.offset = offset
    record.needsReconciliation = false
    record.taskIdentifier = nil
    guard save(record) else { return }
    emitProgress(record.result)
    if offset == record.request.fileSize {
      createOrRecover(id)
    } else {
      scheduleChunk(id)
    }
  }

  private func recoverMissingSession(_ id: String) {
    guard var record = currentRunningRecord(id) else { return }
    record.sessionId = nil
    record.hasCreatedSession = true
    record.needsReconciliation = false
    guard save(record) else { return }
    emitProgress(record.result)
    lookupCurrent(id)
  }

  private func scheduleChunk(_ id: String) {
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
      let request = try ResumableUploadRequestFactory(taskRequest: record.request)
        .append(sessionId: sessionId, offset: record.offset, length: length)
      let task = chunkSession.uploadTask(with: request, fromFile: destination)
      task.taskDescription = id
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
      finish(id, state: .paused, errorMessage: error.localizedDescription)
      return
    }
    guard let response else {
      finish(id, state: .paused, errorMessage: "The server returned no upload response")
      return
    }
    if response.statusCode == 404 || response.statusCode == 410 {
      recoverMissingSession(id)
      return
    }
    if response.statusCode == 409 {
      guard var record = currentRunningRecord(id) else { return }
      if let offset = response.integerHeader("Upload-Offset"), offset >= 0, offset <= record.request.fileSize {
        record.offset = offset
      }
      record.taskIdentifier = nil
      record.needsReconciliation = true
      guard save(record) else { return }
      emitProgress(record.result)
      inspect(id)
      return
    }
    guard response.isSuccess else {
      handleHTTPFailure(id, response: response)
      return
    }
    guard var record = currentRunningRecord(id) else { return }
    record.taskIdentifier = nil
    record.needsReconciliation = false
    if response.statusCode == 204 {
      guard
        let offset = response.integerHeader("Upload-Offset"),
        offset > record.offset,
        offset <= record.request.fileSize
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
    let paused = response.statusCode == 408
      || response.statusCode == 425
      || response.statusCode == 429
      || response.statusCode >= 500
    finish(id, state: paused ? .paused : .failed, errorMessage: response.errorMessage)
  }

  private func currentRunningRecord(_ id: String) -> ResumableUploadTaskRecord? {
    guard activeTaskId == id, let record = records[id], record.state == .running else { return nil }
    return record
  }

  private func finish(
    _ id: String,
    state: ResumableUploadTaskState,
    assetId: String? = nil,
    errorMessage: String? = nil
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
    completeWaitersOnce(for: record)
    onComplete?(record.result)
    emitProgress(record.result)
    clearActive(id)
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
    completeWaitersOnce(for: failed)
    if previousResult != failed.result || hasPendingWaiters {
      onComplete?(failed.result)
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
