import Foundation

/// 볼트 폴더의 외부 변경(Files 앱, 다른 앱, 다른 프로세스)을 감시한다.
/// 폴더마다 DispatchSource를 걸어 파일 추가·삭제·이름 변경을 잡고, 현재 열린 파일은 내용 변경까지 잡는다.
@MainActor
final class VaultWatcher {
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var debounce: Task<Void, Never>?
    private let maxDirectories = 400
    var onChange: (() -> Void)?

    /// 감시 대상을 갱신한다. 이미 걸린 폴더는 그대로 두고, 사라진 것만 해제한다.
    func update(directories: [URL], file: URL?) {
        var wanted: [String: URL] = [:]
        for directory in directories.prefix(maxDirectories) { wanted["d:" + directory.path] = directory }
        if let file { wanted["f:" + file.path] = file }

        for key in sources.keys where wanted[key] == nil {
            sources.removeValue(forKey: key)?.cancel()
        }
        for (key, url) in wanted where sources[key] == nil {
            add(key: key, url: url, isFile: key.hasPrefix("f:"))
        }
    }

    func stop() {
        debounce?.cancel()
        for source in sources.values { source.cancel() }
        sources.removeAll()
    }

    private func add(key: String, url: URL, isFile: Bool) {
        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: isFile ? [.write, .extend, .delete, .rename] : [.write, .delete, .rename],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.fire(key: key, isFile: isFile) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        sources[key] = source
    }

    private func fire(key: String, isFile: Bool) {
        // 파일이 교체(원자적 저장)되면 기존 fd는 옛 inode를 가리키므로 다시 건다.
        if isFile {
            sources.removeValue(forKey: key)?.cancel()
        }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.onChange?()
        }
    }
}
