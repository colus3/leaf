import Foundation

/// git 작업 중 발생하는 오류. `message`는 사용자에게 그대로 보여준다.
struct GitError: Error, LocalizedError, Sendable {
    enum Kind: Sendable {
        case generic
        case authentication
        case conflict
        case nothingToCommit
    }

    let kind: Kind
    let message: String

    var errorDescription: String? { message }

    init(_ message: String, kind: Kind = .generic) {
        self.message = message
        self.kind = kind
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

enum GitPullResult: Sendable {
    case upToDate
    case fastForwarded
}
