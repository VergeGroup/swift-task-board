import TaskGraph

extension TaskBoard {
  /// Process-local resources owned by one task ID, independent of graph history.
  ///
  /// A submission has a handle from synchronous acceptance through its final reply.
  /// Persistent work keeps a runtime through its final outcome write.
  enum TaskRuntime: Sendable {
    /// The graph cannot supply the key until the submission commits.
    case queued(key: TaskKey, handle: TaskHandle)
    /// A later board command has reserved cancellation. Apply the queued mode
    /// in FIFO order, but never start a worker for this submission.
    case cancellationScheduled(key: TaskKey?, handle: TaskHandle)
    /// The graph owns the work. A stopped attempt also returns here.
    case waiting(TaskHandle)
    /// Keep the runner identity through the final write, even after graph removal.
    case running(worker: Task<Void, Never>, runner: RunnerID, handle: TaskHandle?)

    var handle: TaskHandle? {
      switch self {
      case .queued(_, let handle), .cancellationScheduled(_, let handle), .waiting(let handle): handle
      case .running(_, _, let handle): handle
      }
    }

    var worker: Task<Void, Never>? {
      guard case .running(let worker, _, _) = self else { return nil }
      return worker
    }

    var queuedKey: TaskKey? {
      switch self {
      case .queued(let key, _): key
      case .cancellationScheduled(let key, _): key
      case .waiting, .running: nil
      }
    }

    var isCancelled: Bool {
      if case .cancellationScheduled = self { return true }
      return handle?.isCancelled() == true
    }

    /// A cancellation by the caller withdraws the mode as well as the work.
    var shouldAdmit: Bool {
      switch self {
      case .queued(_, let handle): !handle.isCancelled()
      case .cancellationScheduled: true
      case .waiting, .running: false
      }
    }

    mutating func markCommitted() {
      // A scheduled cancellation stays visible until its command removes the node.
      switch self {
      case .queued(_, let handle): self = .waiting(handle)
      case .cancellationScheduled(_, let handle): self = .cancellationScheduled(key: nil, handle: handle)
      case .waiting, .running: break
      }
    }

    /// Block a claim between unlocking and delivering cancellation. Preserve
    /// an earlier withdrawal by the caller if both cancellations race.
    mutating func scheduleCancellation() {
      guard worker == nil, let handle, !handle.isCancelled() else { return }
      self = .cancellationScheduled(key: queuedKey, handle: handle)
    }
  }

  /// Type-erased access to the Swift task awaiting a submission's result.
  struct TaskHandle: Sendable {
    let isCancelled: @Sendable () -> Bool
    let cancel: @Sendable () -> Void
    let allowsManualCompletion: Bool
    let reply: TaskReply

    func invalidate() {
      cancel()
      reply.finish(.failure(CancellationError()))
    }
  }
}
