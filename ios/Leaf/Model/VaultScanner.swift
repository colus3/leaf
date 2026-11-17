import Foundation

/// 볼트 폴더를 재귀적으로 훑어 트리와 링크 인덱스를 만든다. 메인 스레드 밖에서 실행된다.
struct VaultSnapshot: Sendable {
    var tree: [FileNode] = []
    var files: [FileNode] = []
    /// 위키링크 해석용: 소문자 키 → 파일 URL
    var linkIndex: [String: URL] = [:]
}

enum VaultScanner {
    /// 트리에서 제외할 폴더 (숨김 파일은 별도로 제외됨)
    private static let ignoredDirectories: Set<String> = ["node_modules"]

    static func scan(root: URL) -> VaultSnapshot {
        var snapshot = VaultSnapshot()
        snapshot.tree = children(of: root, files: &snapshot.files)

        // 짧은 경로가 우선하도록 정렬 후 인덱싱 (같은 이름이면 루트에 가까운 파일이 이김)
        let sorted = snapshot.files.sorted { $0.url.pathComponents.count < $1.url.pathComponents.count }
        let rootPath = root.standardizedFileURL.path
        for file in sorted {
            for key in linkKeys(for: file.url, rootPath: rootPath) where snapshot.linkIndex[key] == nil {
                snapshot.linkIndex[key] = file.url
            }
        }
        return snapshot
    }

    /// 파일 하나에 대한 위키링크 키들: 상대경로/파일명, markdown은 확장자 없는 형태도 포함
    static func linkKeys(for url: URL, rootPath: String) -> [String] {
        let relative = relativePath(of: url, rootPath: rootPath).lowercased()
        let name = url.lastPathComponent.lowercased()
        var keys = [relative, name]
        if DocumentKind(url: url) == .markdown {
            keys.append((relative as NSString).deletingPathExtension)
            keys.append((name as NSString).deletingPathExtension)
        }
        return keys
    }

    static func relativePath(of url: URL, rootPath: String) -> String {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return url.lastPathComponent }
        return String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func children(of directory: URL, files: inout [FileNode]) -> [FileNode] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var nodes: [FileNode] = []
        for url in urls {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                guard !ignoredDirectories.contains(url.lastPathComponent) else { continue }
                let sub = children(of: url, files: &files)
                nodes.append(FileNode(url: url, name: url.lastPathComponent, isDirectory: true, children: sub))
            } else {
                let node = FileNode(url: url, name: url.lastPathComponent, isDirectory: false, children: nil)
                nodes.append(node)
                files.append(node)
            }
        }
        return nodes.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}
