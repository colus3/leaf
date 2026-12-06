import Foundation

/// git 작업 중 발생하는 오류. `message`는 사용자에게 그대로 보여준다.
struct GitError: Error, LocalizedError, Sendable {
    enum Kind: Sendable {
        case generic
        case authentication
        /// DNS 실패, 연결 거부, 타임아웃, TLS, 오프라인
        case network
        case conflict
        case nothingToCommit
        /// push가 원격에 거절됨 (원격이 앞서 있음)
        case rejected
        /// 원격에 현재 브랜치가 아직 없음 (빈 저장소의 첫 push)
        case noUpstream
        /// 커밋 안 된 로컬 변경이 pull로 바뀔 파일과 겹침
        case localChanges
        /// 사용자가 취소함 (clone)
        case cancelled
    }

    let kind: Kind
    let message: String
    /// 충돌 또는 겹치는 파일의 상대경로 (없으면 빈 배열)
    let files: [String]

    var errorDescription: String? { message }

    static let cancelled = GitError("취소했습니다.", kind: .cancelled)

    init(_ message: String, kind: Kind = .generic, files: [String] = []) {
        self.message = message
        self.kind = kind
        self.files = files
    }
}

/// HTTPS 인증 정보 (PAT). 비어 있으면 인증 없이 시도한다 (공개 저장소).
struct GitCredentials: Sendable, Equatable, Codable {
    var username: String
    var token: String

    var isEmpty: Bool { token.isEmpty }
}

/// 커밋에 쓰는 작성자 정보
struct GitIdentity: Sendable, Equatable {
    var name: String
    var email: String
}

struct GitFileChange: Identifiable, Sendable, Hashable {
    enum Kind: Sendable {
        case added, modified, deleted, conflicted

        var label: String {
            switch self {
            case .added: "추가"
            case .modified: "수정"
            case .deleted: "삭제"
            case .conflicted: "충돌"
            }
        }
    }

    let path: String
    let kind: Kind
    var id: String { path }
}

struct GitStatus: Sendable, Equatable {
    var branch: String
    var changes: [GitFileChange]
    /// 원격 추적 브랜치가 없으면 nil
    var ahead: Int?
    var behind: Int?
    var remoteURL: String?

    var isClean: Bool { changes.isEmpty }
}

enum GitPullResult: Sendable, Equatable {
    case upToDate
    case fastForwarded(files: Int)
    /// 갈라진 이력을 병합 커밋으로 합침
    case merged(files: Int)
}

/// `LeafGit.sync` 결과. 변경도 원격 변화도 없으면 전부 0/false.
struct GitSyncOutcome: Sendable, Equatable {
    var committed = false
    var commitMessage: String?
    /// 원격에서 받아 반영된 파일 수
    var receivedFiles = 0
    /// 올린 커밋 수 (merge 커밋 포함)
    var pushedCommits = 0
    var merged = false
}

/// 새 원격 주소를 확인한 결과 (`LeafGit.probeRemote`)
struct RemoteProbe: Sendable, Equatable {
    /// 원격의 브랜치 수 (0 이면 빈 저장소)
    var branchCount: Int
    var defaultBranch: String?
    /// 지금 기록과 공통 조상이 있는가. 로컬 커밋이 없거나 원격이 비었으면 nil (판단할 것이 없음)
    var sharesHistory: Bool?
}
