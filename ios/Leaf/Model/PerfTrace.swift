#if DEBUG
import Foundation
import os

/// 개발용 성능 측정 로그. 문서 탭 → 본문 표시 구간을 나눠 시간을 잰다 (DEBUG 빌드 전용).
/// 확인: `xcrun simctl spawn booted log stream --predicate 'subsystem == "com.donghwan.leaf"'`
@MainActor
enum PerfTrace {
    private static let logger = Logger(subsystem: "com.donghwan.leaf", category: "perf")
    private static var start: CFAbsoluteTime?
    private static var label = ""
    private static var hangTimer: Timer?
    private static var lastTick = CFAbsoluteTimeGetCurrent()

    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: "LeafPerf") }

    static func begin(_ name: String) {
        guard isEnabled else { return }
        startHangDetector()
        start = CFAbsoluteTimeGetCurrent()
        label = name
        logger.notice("[perf] ▶︎ \(name, privacy: .public)")
    }

    static func mark(_ step: String) {
        guard isEnabled, let start else { return }
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        logger.notice("[perf]   +\(String(format: "%7.1f", ms), privacy: .public)ms \(step, privacy: .public)  (\(label, privacy: .public))")
    }

    static func measure<T>(_ step: String, _ body: () throws -> T) rethrows -> T {
        guard isEnabled else { return try body() }
        let t = CFAbsoluteTimeGetCurrent()
        let result = try body()
        let ms = (CFAbsoluteTimeGetCurrent() - t) * 1000
        logger.notice("[perf]   \(step, privacy: .public) took \(String(format: "%.1f", ms), privacy: .public)ms")
        return result
    }

    static func note(_ text: String) {
        guard isEnabled else { return }
        logger.notice("[perf]   \(text, privacy: .public)")
    }

    /// 메인 스레드가 50ms 넘게 멈추면 기록한다.
    private static func startHangDetector() {
        guard hangTimer == nil else { return }
        lastTick = CFAbsoluteTimeGetCurrent()
        let timer = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = CFAbsoluteTimeGetCurrent()
                let gap = (now - lastTick) * 1000
                if gap > 50 { logger.notice("[perf]   ⚠︎ main thread blocked \(String(format: "%.0f", gap), privacy: .public)ms") }
                lastTick = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hangTimer = timer
    }
}
#endif
