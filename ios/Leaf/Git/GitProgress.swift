import Foundation

/// clone 진행 상황 전달과 취소. libgit2 콜백(작업 스레드)에서 부르므로 내부 상태는 잠금으로 보호한다.
/// - 콜백은 아주 자주(객체마다) 오므로 `interval`보다 자주 알리지 않는다. 단계가 바뀌거나 끝에 닿으면 바로 알린다.
/// - `onUpdate`는 작업 스레드에서 불린다. 화면은 받은 값을 메인 액터로 넘겨서 쓴다.
final class GitProgress: @unchecked Sendable {
    enum Phase: Sendable, Equatable {
        case connecting
        /// 객체 받는 중
        case receiving(received: Int, total: Int, bytes: Int)
        /// 받은 델타를 푸는 중
        case resolving(done: Int, total: Int)
        /// 작업 트리에 파일을 풀어 놓는 중
        case checkingOut(done: Int, total: Int)

        fileprivate var step: Int {
            switch self {
            case .connecting: 0
            case .receiving: 1
            case .resolving: 2
            case .checkingOut: 3
            }
        }

        fileprivate var isAtEnd: Bool {
            switch self {
            case .connecting: false
            case .receiving(let r, let t, _): t > 0 && r >= t
            case .resolving(let d, let t): t > 0 && d >= t
            case .checkingOut(let d, let t): t > 0 && d >= t
            }
        }

        /// 화면 표시: "객체 받는 중 1234/12963 (5.2MB)", "파일 풀어 놓는 중 300/765"
        var text: String {
            switch self {
            case .connecting: "원격에 연결하는 중…"
            case .receiving(let r, let t, let b): "객체 받는 중 \(r)/\(t) (\(GitProgress.bytes(b)))"
            case .resolving(let d, let t): "받은 객체 정리 중 \(d)/\(t)"
            case .checkingOut(let d, let t): "파일 풀어 놓는 중 \(d)/\(t)"
            }
        }

        /// 0...1, 알 수 없으면 nil
        var fraction: Double? {
            switch self {
            case .connecting: nil
            case .receiving(let r, let t, _): t > 0 ? Double(r) / Double(t) : nil
            case .resolving(let d, let t), .checkingOut(let d, let t): t > 0 ? Double(d) / Double(t) : nil
            }
        }
    }

    private let lock = NSLock()
    private var cancelled = false
    private var lastEmit: UInt64 = 0
    private var lastStep = -1
    private let interval: UInt64
    private let onUpdate: @Sendable (Phase) -> Void

    /// - interval: 알림 사이 최소 간격(초)
    init(interval: TimeInterval = 0.15, onUpdate: @escaping @Sendable (Phase) -> Void) {
        self.interval = UInt64(interval * 1_000_000_000)
        self.onUpdate = onUpdate
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }

    var isCancelled: Bool { lock.withLock { cancelled } }

    /// 콜백에서 부른다. 너무 잦은 값은 버린다.
    func report(_ phase: Phase) {
        let now = DispatchTime.now().uptimeNanoseconds
        let shouldEmit: Bool = lock.withLock {
            let due = phase.step != lastStep || phase.isAtEnd || now &- lastEmit >= interval
            if due {
                lastEmit = now
                lastStep = phase.step
            }
            return due
        }
        if shouldEmit { onUpdate(phase) }
    }

    /// 1MB 미만은 KB, 그 이상은 MB 소수 한 자리: "512KB", "5.2MB"
    static func bytes(_ count: Int) -> String {
        if count < 1_048_576 { return "\(max(0, count) / 1024)KB" }
        if count < 1_073_741_824 { return String(format: "%.1fMB", Double(count) / 1_048_576) }
        return String(format: "%.2fGB", Double(count) / 1_073_741_824)
    }
}
