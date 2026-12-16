import Foundation
import libgit2

/// libgit2(C API)를 감싼 얇은 Swift 래퍼. 모든 함수는 블로킹이므로 메인 스레드 밖에서 호출한다.
/// 지원: clone, status, pull(fast-forward만), commit(전체 add), push. 인증은 HTTPS + PAT.
enum LeafGit {
    private static let initialized: Bool = {
        git_libgit2_init()
        return true
    }()

    // MARK: - clone

    /// - progress: 받은 객체 수·바이트, 파일 풀기 진행을 알리고, `cancel()`하면 받기를 멈춘다(`.cancelled`).
    ///   만들다 만 폴더는 호출한 쪽이 지운다.
    static func clone(url: String, to directory: URL, credentials: GitCredentials?, progress: GitProgress? = nil) throws {
        _ = initialized
        let auth = AuthContext(credentials, progress: progress)
        var options = git_clone_options()
        try check(git_clone_options_init(&options, UInt32(GIT_CLONE_OPTIONS_VERSION)))
        options.fetch_opts.callbacks.credentials = credentialCallback
        if progress != nil {
            options.fetch_opts.callbacks.transfer_progress = transferProgressCallback
            options.checkout_opts.progress_cb = checkoutProgressCallback
        }
        progress?.report(.connecting)

        var repo: OpaquePointer?
        let code = withExtendedLifetime(auth) {
            let payload = Unmanaged.passUnretained(auth).toOpaque()
            options.fetch_opts.callbacks.payload = payload
            options.checkout_opts.progress_payload = payload
            return git_clone(&repo, url, directory.path, &options)
        }
        if let repo { git_repository_free(repo) }
        try check(code, auth: auth)
        // 파일 풀기 중에는 멈출 수 없으므로 끝난 뒤 확인한다.
        if progress?.isCancelled == true { throw GitError.cancelled }
    }

    // MARK: - fetch, 원격 주소

    /// origin 에서 받아 원격 추적 브랜치를 갱신한다. prune 이면 원격에 없는 추적 브랜치를 지운다.
    static func fetch(at directory: URL, credentials: GitCredentials?, prune: Bool = false) throws {
        let repo = try open(directory)
        defer { git_repository_free(repo) }
        let auth = AuthContext(credentials)
        var remote: OpaquePointer?
        try check(git_remote_lookup(&remote, repo, "origin"), message: "origin 원격 저장소가 없습니다.")
        defer { git_remote_free(remote) }
        var options = git_fetch_options()
        try check(git_fetch_options_init(&options, UInt32(GIT_FETCH_OPTIONS_VERSION)))
        options.callbacks.credentials = credentialCallback
        if prune { options.prune = GIT_FETCH_PRUNE }
        let code = withExtendedLifetime(auth) {
            options.callbacks.payload = Unmanaged.passUnretained(auth).toOpaque()
            return git_remote_fetch(remote, nil, &options, nil)
        }
        try check(code, auth: auth)
    }

    /// 새 원격 주소를 origin 으로 바꾸기 전에 확인한다: 주소에서 브랜치를 받아 보고(작업 트리·ref 는 건드리지 않음),
    /// 지금 HEAD 와 공통 조상이 있는지 본다. 받지 못하면 오류(인증·네트워크 등)를 던진다.
    static func probeRemote(at directory: URL, url: String, credentials: GitCredentials?) throws -> RemoteProbe {
        let repo = try open(directory)
        defer { git_repository_free(repo) }
        let auth = AuthContext(credentials)
        var remote: OpaquePointer?
        try check(git_remote_create_anonymous(&remote, repo, url), message: "원격 주소를 알아볼 수 없습니다.")
        defer { git_remote_free(remote) }
        var options = git_fetch_options()
        try check(git_fetch_options_init(&options, UInt32(GIT_FETCH_OPTIONS_VERSION)))
        options.callbacks.credentials = credentialCallback

        let refspec = strdup("+refs/heads/*:refs/leaf-probe/*")
        defer { free(refspec) }
        var specs: [UnsafeMutablePointer<CChar>?] = [refspec]
        let code = specs.withUnsafeMutableBufferPointer { buffer in
            var array = git_strarray(strings: buffer.baseAddress, count: 1)
            return withExtendedLifetime(auth) {
                options.callbacks.payload = Unmanaged.passUnretained(auth).toOpaque()
                // download 는 객체만 받고 ref 는 쓰지 않는다.
                return git_remote_download(remote, &array, &options)
            }
        }
        try check(code, auth: auth)

        var heads: UnsafeMutablePointer<UnsafePointer<git_remote_head>?>?
        var count = 0
        try check(git_remote_ls(&heads, &count, remote))
        var branchOIDs: [git_oid] = []
        var defaultBranch: String?
        for index in 0..<count {
            guard let head = heads?[index]?.pointee, let namePointer = head.name else { continue }
            let name = String(cString: namePointer)
            if name == "HEAD", let target = head.symref_target {
                defaultBranch = String(cString: target).replacingOccurrences(of: "refs/heads/", with: "")
            }
            if name.hasPrefix("refs/heads/") { branchOIDs.append(head.oid) }
        }
        git_remote_disconnect(remote)

        var probe = RemoteProbe(branchCount: branchOIDs.count, defaultBranch: defaultBranch, sharesHistory: nil)
        var headRef: OpaquePointer?
        guard git_repository_head(&headRef, repo) == 0, let headRef else { return probe } // 로컬 커밋 없음
        defer { git_reference_free(headRef) }
        guard var local = git_reference_target(headRef)?.pointee, !branchOIDs.isEmpty else { return probe }
        var shares = false
        for var oid in branchOIDs {
            var base = git_oid()
            if git_merge_base(&base, repo, &local, &oid) == 0 { shares = true; break }
        }
        probe.sharesHistory = shares
        return probe
    }

    /// origin 주소를 바꾼다. origin 이 없으면 만든다.
    static func setRemoteURL(at directory: URL, url: String) throws {
        let repo = try open(directory)
        defer { git_repository_free(repo) }
        var remote: OpaquePointer?
        if git_remote_lookup(&remote, repo, "origin") == 0 {
            git_remote_free(remote)
            try check(git_remote_set_url(repo, "origin", url), message: "원격 주소를 바꾸지 못했습니다.")
        } else {
            try check(git_remote_create(&remote, repo, "origin", url), message: "원격을 만들지 못했습니다.")
            git_remote_free(remote)
        }
    }

    /// push 하지 않은 커밋 수. 원격 추적 브랜치가 없으면(첫 push 전) 모든 커밋. 커밋이 없으면 0.
    static func unpushedCount(at directory: URL) throws -> Int {
        let status = try status(at: directory)
        if let ahead = status.ahead { return ahead }
        return (try? commitCount(at: directory)) ?? 0
    }

    /// 테스트용: 빈 bare 저장소를 만든다.
    static func initBare(at directory: URL) throws {
        _ = initialized
        var repo: OpaquePointer?
        try check(git_repository_init(&repo, directory.path, 1))
        git_repository_free(repo)
    }

    // MARK: - status

    static func isRepository(at directory: URL) -> Bool {
        _ = initialized
        var repo: OpaquePointer?
        guard git_repository_open(&repo, directory.path) == 0, let repo else { return false }
        git_repository_free(repo)
        return true
    }

    /// origin 원격 주소만 가볍게 읽는다. 저장소가 아니거나 origin이 없으면 nil.
    static func remoteURL(at directory: URL) -> String? {
        guard let repo = try? open(directory) else { return nil }
        defer { git_repository_free(repo) }
        return remoteURL(repo)
    }

    // MARK: - 저장소별 연결 (`.git/config` 의 `leaf.connection`, core `git::repo_connection` 과 같은 키)

    /// 저장소에 기억해 둔 연결 id. 없거나 저장소가 아니면 nil.
    static func repoConnection(at directory: URL) -> String? {
        guard let repo = try? open(directory) else { return nil }
        defer { git_repository_free(repo) }
        var config: OpaquePointer?
        guard git_repository_config(&config, repo) == 0, let config else { return nil }
        defer { git_config_free(config) }
        var buf = git_buf()
        defer { git_buf_dispose(&buf) }
        guard git_config_get_string_buf(&buf, config, "leaf.connection") == 0, let ptr = buf.ptr else { return nil }
        let value = String(cString: ptr)
        return value.isEmpty ? nil : value
    }

    /// 저장소에 쓸 연결 id 를 기억한다 (nil 이면 지움). 저장소 로컬 `.git/config` 에만 쓴다.
    static func setRepoConnection(at directory: URL, id: String?) throws {
        let repo = try open(directory)
        defer { git_repository_free(repo) }
        var config: OpaquePointer?
        try check(git_repository_config(&config, repo))
        defer { git_config_free(config) }
        var local: OpaquePointer?
        try check(git_config_open_level(&local, config, GIT_CONFIG_LEVEL_LOCAL))
        defer { git_config_free(local) }
        if let id, !id.isEmpty {
            try check(git_config_set_string(local, "leaf.connection", id))
        } else {
            _ = git_config_delete_entry(local, "leaf.connection") // 없으면 오류라서 무시
        }
    }

    static func status(at directory: URL) throws -> GitStatus {
        let repo = try open(directory)
        defer { git_repository_free(repo) }

        var status = GitStatus(branch: "(detached)", changes: [], ahead: nil, behind: nil, remoteURL: nil)
        status.remoteURL = remoteURL(repo)

        var head: OpaquePointer?
        if git_repository_head(&head, repo) == 0, let head {
            defer { git_reference_free(head) }
            if let name = git_reference_shorthand(head) { status.branch = String(cString: name) }
            if git_reference_is_branch(head) != 0,
               let local = git_reference_target(head),
               let upstream = upstreamOID(repo, branch: status.branch) {
                var localOID = local.pointee
                var upstreamOID = upstream
                var ahead = 0, behind = 0
                if git_graph_ahead_behind(&ahead, &behind, repo, &localOID, &upstreamOID) == 0 {
                    status.ahead = ahead
                    status.behind = behind
                }
            }
        } else {
            status.branch = "(커밋 없음)"
        }

        var options = git_status_options()
        try check(git_status_options_init(&options, UInt32(GIT_STATUS_OPTIONS_VERSION)))
        options.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR
        options.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED.rawValue
            | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS.rawValue
            | GIT_STATUS_OPT_EXCLUDE_SUBMODULES.rawValue

        var list: OpaquePointer?
        try check(git_status_list_new(&list, repo, &options))
        defer { git_status_list_free(list) }

        let count = git_status_list_entrycount(list)
        for index in 0..<count {
            guard let entry = git_status_byindex(list, index)?.pointee else { continue }
            let flags = entry.status.rawValue
            let delta = entry.index_to_workdir ?? entry.head_to_index
            guard let delta else { continue }
            let path = delta.pointee.new_file.path ?? delta.pointee.old_file.path
            guard let path else { continue }
            // 추적하지 않는 부산물 파일은 커밋하지 않으므로 변경으로 세지 않는다.
            if flags & ~GIT_STATUS_WT_NEW.rawValue == 0, JunkFiles.isUnstageable(path: String(cString: path)) { continue }

            let kind: GitFileChange.Kind
            if flags & GIT_STATUS_CONFLICTED.rawValue != 0 {
                kind = .conflicted
            } else if flags & (GIT_STATUS_WT_DELETED.rawValue | GIT_STATUS_INDEX_DELETED.rawValue) != 0 {
                kind = .deleted
            } else if flags & (GIT_STATUS_WT_NEW.rawValue | GIT_STATUS_INDEX_NEW.rawValue) != 0 {
                kind = .added
            } else {
                kind = .modified
            }
            status.changes.append(GitFileChange(path: String(cString: path), kind: kind))
        }
        status.changes.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return status
    }

    // MARK: - pull (fetch + fast-forward)

    static func pull(at directory: URL, credentials: GitCredentials?, identity: GitIdentity) throws -> GitPullResult {
        let repo = try open(directory)
        defer { git_repository_free(repo) }
        let auth = AuthContext(credentials)

        // 1) fetch origin
        var remote: OpaquePointer?
        try check(git_remote_lookup(&remote, repo, "origin"), message: "origin 원격 저장소가 없습니다.")
        defer { git_remote_free(remote) }

        var fetchOptions = git_fetch_options()
        try check(git_fetch_options_init(&fetchOptions, UInt32(GIT_FETCH_OPTIONS_VERSION)))
        fetchOptions.callbacks.credentials = credentialCallback
        let fetchCode = withExtendedLifetime(auth) {
            fetchOptions.callbacks.payload = Unmanaged.passUnretained(auth).toOpaque()
            return git_remote_fetch(remote, nil, &fetchOptions, nil)
        }
        try check(fetchCode, auth: auth)

        // 2) 현재 브랜치의 원격 추적 브랜치와 비교
        var head: OpaquePointer?
        try check(git_repository_head(&head, repo), message: "현재 브랜치에 커밋이 없습니다.")
        defer { git_reference_free(head) }
        guard git_reference_is_branch(head) != 0, let name = git_reference_shorthand(head),
              var ours = git_reference_target(head)?.pointee else {
            throw GitError("브랜치가 아닌 상태(detached HEAD)에서는 pull할 수 없습니다.")
        }
        let branch = String(cString: name)
        guard var theirs = upstreamOID(repo, branch: branch) else {
            throw GitError("원격에 ‘\(branch)’ 브랜치가 없습니다.", kind: .noUpstream)
        }

        var annotated: OpaquePointer?
        try check(git_annotated_commit_lookup(&annotated, repo, &theirs))
        defer { git_annotated_commit_free(annotated) }

        var analysis = GIT_MERGE_ANALYSIS_NONE
        var preference = GIT_MERGE_PREFERENCE_NONE
        var heads: [OpaquePointer?] = [annotated]
        try check(heads.withUnsafeMutableBufferPointer {
            git_merge_analysis(&analysis, &preference, repo, $0.baseAddress, 1)
        })

        let flags = analysis.rawValue
        if flags & GIT_MERGE_ANALYSIS_UP_TO_DATE.rawValue != 0 { return .upToDate }
        let isFastForward = flags & GIT_MERGE_ANALYSIS_FASTFORWARD.rawValue != 0

        var oursCommit: OpaquePointer?
        var theirsCommit: OpaquePointer?
        try check(git_commit_lookup(&oursCommit, repo, &ours))
        defer { git_commit_free(oursCommit) }
        try check(git_commit_lookup(&theirsCommit, repo, &theirs))
        defer { git_commit_free(theirsCommit) }

        // 3) 목표 트리 결정. 갈라졌으면 메모리에서 먼저 병합하고, 충돌이면 아무것도 바꾸지 않고 끝낸다.
        var targetTree: OpaquePointer?
        if isFastForward {
            try check(git_commit_tree(&targetTree, theirsCommit))
        } else {
            var mergeOptions = git_merge_options()
            try check(git_merge_options_init(&mergeOptions, UInt32(GIT_MERGE_OPTIONS_VERSION)))
            var merged: OpaquePointer?
            try check(git_merge_commits(&merged, repo, oursCommit, theirsCommit, &mergeOptions))
            defer { git_index_free(merged) }
            if git_index_has_conflicts(merged) != 0 {
                throw GitError(
                    "원격과 갈라져 병합했지만 충돌이 있습니다. 직접 해결해야 합니다.",
                    kind: .conflict,
                    files: conflictPaths(merged)
                )
            }
            var treeOID = git_oid()
            try check(git_index_write_tree_to(&treeOID, merged, repo))
            try check(git_tree_lookup(&targetTree, repo, &treeOID))
        }
        defer { git_tree_free(targetTree) }

        // 4) 커밋 안 된 로컬 변경이 (HEAD 트리 → 목표 트리) 변경 경로와 겹치면 아무것도 바꾸지 않는다.
        var headTree: OpaquePointer?
        try check(git_commit_tree(&headTree, oursCommit))
        defer { git_tree_free(headTree) }
        let changedPaths = try diffPaths(repo, from: headTree, to: targetTree)
        let dirty = Set(try status(at: directory).changes.map(\.path))
        let overlap = changedPaths.intersection(dirty).sorted()
        if !overlap.isEmpty {
            throw GitError(
                "저장하지 않은 변경과 겹칩니다. 먼저 커밋하세요.",
                kind: .localChanges,
                files: overlap
            )
        }

        // 5) 작업 트리 반영(SAFE checkout) 후 ref 이동 또는 병합 커밋 생성
        var checkout = git_checkout_options()
        try check(git_checkout_options_init(&checkout, UInt32(GIT_CHECKOUT_OPTIONS_VERSION)))
        checkout.checkout_strategy = GIT_CHECKOUT_SAFE.rawValue
        try check(git_checkout_tree(repo, targetTree, &checkout), message: "작업 트리를 갱신하지 못했습니다.")

        if isFastForward {
            var newRef: OpaquePointer?
            try check(git_reference_set_target(&newRef, head, &theirs, "pull: fast-forward"))
            git_reference_free(newRef)
            return .fastForwarded(files: changedPaths.count)
        }

        var signature: UnsafeMutablePointer<git_signature>?
        try check(git_signature_now(&signature, identity.name, identity.email))
        defer { git_signature_free(signature) }
        var commitOID = git_oid()
        var parents: [OpaquePointer?] = [oursCommit, theirsCommit]
        let message = "Merge remote-tracking branch 'origin/\(branch)'"
        let code = parents.withUnsafeMutableBufferPointer { buffer in
            git_commit_create(&commitOID, repo, "HEAD", signature, signature, nil, message, targetTree,
                              buffer.count, buffer.baseAddress)
        }
        try check(code)
        return .merged(files: changedPaths.count)
    }

    private static func conflictPaths(_ index: OpaquePointer?) -> [String] {
        var iterator: OpaquePointer?
        guard git_index_conflict_iterator_new(&iterator, index) == 0 else { return [] }
        defer { git_index_conflict_iterator_free(iterator) }
        var paths = Set<String>()
        var ancestor: UnsafePointer<git_index_entry>?
        var our: UnsafePointer<git_index_entry>?
        var their: UnsafePointer<git_index_entry>?
        while git_index_conflict_next(&ancestor, &our, &their, iterator) == 0 {
            for entry in [ancestor, our, their] {
                if let path = entry?.pointee.path { paths.insert(String(cString: path)) }
            }
        }
        return paths.sorted()
    }

    private static func diffPaths(_ repo: OpaquePointer, from: OpaquePointer?, to: OpaquePointer?) throws -> Set<String> {
        var diff: OpaquePointer?
        try check(git_diff_tree_to_tree(&diff, repo, from, to, nil))
        defer { git_diff_free(diff) }
        var paths = Set<String>()
        for index in 0..<git_diff_num_deltas(diff) {
            guard let delta = git_diff_get_delta(diff, index)?.pointee else { continue }
            if let path = delta.new_file.path { paths.insert(String(cString: path)) }
            if let path = delta.old_file.path { paths.insert(String(cString: path)) }
        }
        return paths
    }

    // MARK: - commit (전체 add)

    @discardableResult
    static func commitAll(at directory: URL, message: String, identity: GitIdentity) throws -> String {
        let repo = try open(directory)
        defer { git_repository_free(repo) }

        var index: OpaquePointer?
        try check(git_repository_index(&index, repo))
        defer { git_index_free(index) }
        // OS·Office 부산물(`~$*`, `.~lock.*#`, .DS_Store, Thumbs.db)은 새로 올리지 않는다. 이미 추적 중이면 그대로 둔다.
        try check(git_index_add_all(index, nil, 0, skipJunkCallback, UnsafeMutableRawPointer(index)))
        try check(git_index_update_all(index, nil, nil, nil))
        try check(git_index_write(index))

        var treeOID = git_oid()
        try check(git_index_write_tree(&treeOID, index))
        var tree: OpaquePointer?
        try check(git_tree_lookup(&tree, repo, &treeOID))
        defer { git_tree_free(tree) }

        // 부모 커밋 (첫 커밋이면 없음)
        var parent: OpaquePointer?
        var hasParent = false
        var headRef: OpaquePointer?
        if git_repository_head(&headRef, repo) == 0, let headRef {
            defer { git_reference_free(headRef) }
            if let oid = git_reference_target(headRef) {
                var parentOID = oid.pointee
                if git_commit_lookup(&parent, repo, &parentOID) == 0 { hasParent = true }
            }
        }
        defer { if hasParent { git_commit_free(parent) } }

        // 변경이 없으면 커밋하지 않는다.
        if hasParent, let parentTree = commitTreeOID(parent), git_oid_equal(&treeOID, [parentTree]) != 0 {
            throw GitError("커밋할 변경사항이 없습니다.", kind: .nothingToCommit)
        }

        var signature: UnsafeMutablePointer<git_signature>?
        try check(git_signature_now(&signature, identity.name, identity.email))
        defer { git_signature_free(signature) }

        var commitOID = git_oid()
        var parents: [OpaquePointer?] = hasParent ? [parent] : []
        let code = parents.withUnsafeMutableBufferPointer { buffer in
            git_commit_create(
                &commitOID, repo, "HEAD", signature, signature, nil, message, tree,
                buffer.count, buffer.baseAddress
            )
        }
        try check(code)
        return oidString(commitOID)
    }

    // MARK: - push

    static func push(at directory: URL, credentials: GitCredentials?) throws {
        let repo = try open(directory)
        defer { git_repository_free(repo) }
        let auth = AuthContext(credentials)

        var head: OpaquePointer?
        try check(git_repository_head(&head, repo), message: "푸시할 커밋이 없습니다.")
        defer { git_reference_free(head) }
        guard git_reference_is_branch(head) != 0, let name = git_reference_name(head) else {
            throw GitError("브랜치가 아닌 상태(detached HEAD)에서는 push할 수 없습니다.")
        }
        let refName = String(cString: name)

        var remote: OpaquePointer?
        try check(git_remote_lookup(&remote, repo, "origin"), message: "origin 원격 저장소가 없습니다.")
        defer { git_remote_free(remote) }

        var options = git_push_options()
        try check(git_push_options_init(&options, UInt32(GIT_PUSH_OPTIONS_VERSION)))
        options.callbacks.credentials = credentialCallback
        options.callbacks.push_update_reference = pushUpdateCallback

        let refspec = strdup("\(refName):\(refName)")
        defer { free(refspec) }
        var specs: [UnsafeMutablePointer<CChar>?] = [refspec]
        let code = specs.withUnsafeMutableBufferPointer { buffer in
            var array = git_strarray(strings: buffer.baseAddress, count: 1)
            return withExtendedLifetime(auth) {
                options.callbacks.payload = Unmanaged.passUnretained(auth).toOpaque()
                return git_remote_push(remote, &array, &options)
            }
        }
        if code == GIT_ENONFASTFORWARD.rawValue || auth.rejection != nil {
            throw GitError("원격에 새 변경이 있어 올리지 못했습니다. 먼저 받아 오세요. (\(auth.rejection ?? "non-fast-forward"))", kind: .rejected)
        }
        try check(code, auth: auth)
    }

    // MARK: - sync (commit → pull → push)

    /// core의 `git::sync`와 같은 순서: 변경이 있으면 commit, pull(병합), 앞선 커밋이 있으면 push.
    /// push가 거절되면 pull 후 한 번만 다시 push하고, 그래도 거절이면 `.rejected`.
    /// 충돌이면 멈추고 로컬 커밋은 남긴다.
    static func sync(at directory: URL, credentials: GitCredentials?, identity: GitIdentity, message: String?) throws -> GitSyncOutcome {
        var outcome = GitSyncOutcome()
        let before = try status(at: directory)
        if !before.changes.isEmpty {
            let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let text: String
            if !trimmed.isEmpty {
                text = trimmed
            } else if before.changes.count == 1 {
                text = "Update " + (before.changes[0].path as NSString).lastPathComponent
            } else {
                text = "Update \(before.changes.count) files"
            }
            try commitAll(at: directory, message: text, identity: identity)
            outcome.committed = true
            outcome.commitMessage = text
        }

        func absorb(_ result: GitPullResult) {
            switch result {
            case .upToDate: break
            case .fastForwarded(let n): outcome.receivedFiles += n
            case .merged(let n):
                outcome.receivedFiles += n
                outcome.merged = true
            }
        }
        var hasUpstream = true
        do {
            absorb(try pull(at: directory, credentials: credentials, identity: identity))
        } catch let error as GitError where error.kind == .noUpstream {
            hasUpstream = false // 빈 저장소의 첫 push
        }

        var toPush = hasUpstream ? (try status(at: directory).ahead ?? 0) : try commitCount(at: directory)
        guard toPush > 0 else { return outcome }
        do {
            try push(at: directory, credentials: credentials)
        } catch let error as GitError where error.kind == .rejected {
            absorb(try pull(at: directory, credentials: credentials, identity: identity))
            toPush = try status(at: directory).ahead ?? 0 // 병합 커밋이 더해졌을 수 있다
            try push(at: directory, credentials: credentials)
        }
        outcome.pushedCommits = toPush
        return outcome
    }

    // MARK: - 내부 도우미

    static func commitCount(at directory: URL) throws -> Int {
        let repo = try open(directory)
        defer { git_repository_free(repo) }
        var walker: OpaquePointer?
        try check(git_revwalk_new(&walker, repo))
        defer { git_revwalk_free(walker) }
        try check(git_revwalk_push_head(walker))
        var oid = git_oid()
        var count = 0
        while git_revwalk_next(&oid, walker) == 0 { count += 1 }
        return count
    }

    private static func open(_ directory: URL) throws -> OpaquePointer {
        _ = initialized
        var repo: OpaquePointer?
        guard git_repository_open(&repo, directory.path) == 0, let repo else {
            throw GitError("git 저장소가 아닌 폴더입니다.")
        }
        return repo
    }

    private static func remoteURL(_ repo: OpaquePointer) -> String? {
        var remote: OpaquePointer?
        guard git_remote_lookup(&remote, repo, "origin") == 0, let remote else { return nil }
        defer { git_remote_free(remote) }
        return git_remote_url(remote).map { String(cString: $0) }
    }

    private static func upstreamOID(_ repo: OpaquePointer, branch: String) -> git_oid? {
        var ref: OpaquePointer?
        guard git_reference_lookup(&ref, repo, "refs/remotes/origin/\(branch)") == 0, let ref else { return nil }
        defer { git_reference_free(ref) }
        return git_reference_target(ref)?.pointee
    }

    private static func commitTreeOID(_ commit: OpaquePointer?) -> git_oid? {
        git_commit_tree_id(commit)?.pointee
    }

    private static func oidString(_ oid: git_oid) -> String {
        var oid = oid
        var buffer = [CChar](repeating: 0, count: 41)
        git_oid_tostr(&buffer, buffer.count, &oid)
        return String(cString: buffer)
    }

    private static func lastErrorMessage() -> String {
        git_error_last().map { String(cString: $0.pointee.message) } ?? ""
    }

    /// libgit2 오류 메시지에서 사용자에게 의미 없는 잡음을 뺀다.
    /// 예: 인증 실패 뒤 libgit2가 선택 설정을 찾다가 남기는 "config value 'http.followRedirects' was not found"가
    /// 진짜 원인 대신 마지막 오류로 남는다.
    static func cleanErrorDetail(_ detail: String) -> String {
        detail
            .replacingOccurrences(of: #"config value '[^']*' was not found"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " \t\n;:,."))
    }

    /// 오류 문구 뒤에 libgit2 세부 내용을 괄호로 붙인다. 잡음뿐이면 붙이지 않는다.
    static func withDetail(_ message: String, _ detail: String) -> String {
        detail.isEmpty ? message : "\(message) (\(detail))"
    }

    private static func check(_ code: Int32, message: String? = nil, auth: AuthContext? = nil) throws {
        guard code < 0 else { return }
        if auth?.progress?.isCancelled == true { throw GitError.cancelled }
        let raw = lastErrorMessage()
        let detail = cleanErrorDetail(raw)
        let lower = raw.lowercased()
        let klass = git_error_last().map { Int32($0.pointee.klass) } ?? 0

        // core와 같은 분류: auth(401/403, 인증 실패, 토큰 만료) / network(DNS, 연결 거부, 타임아웃, TLS, 오프라인) / 그 외
        // 인증 오류 문구는 원격·연결을 아는 화면(SyncModel)에서 연결 모델에 맞게 다시 쓴다. libgit2 세부 내용은 붙이지 않는다.
        let isAuth = code == GIT_EAUTH.rawValue
            || (auth?.attempts ?? 0) > 1
            || ["401", "403", "authentication", "unauthorized", "forbidden", "credentials"].contains { lower.contains($0) }
        if isAuth {
            if auth?.hasCredentials == true {
                throw GitError("인증에 실패했습니다. 계정을 다시 연결하세요.", kind: .authentication)
            }
            throw GitError("이 저장소에 연결된 계정이 없습니다. 계정을 연결하세요.", kind: .authentication)
        }
        let networkWords = ["resolve", "timed out", "timeout", "connection refused", "could not connect", "failed to connect",
                            "offline", "network", "ssl", "tls", "certificate", "hostname", "unreachable"]
        if klass == GIT_ERROR_NET.rawValue || klass == GIT_ERROR_SSL.rawValue
            || networkWords.contains(where: { lower.contains($0) }) {
            throw GitError(withDetail("원격에 연결하지 못했습니다. 네트워크를 확인하세요.", detail), kind: .network)
        }
        if let message { throw GitError(withDetail(message, detail)) }
        throw GitError(detail.isEmpty ? "알 수 없는 git 오류" : detail)
    }
}

// MARK: - 인증 콜백

/// libgit2 콜백에 넘기는 인증 상태. 같은 정보로 무한 재시도하지 않도록 시도 횟수를 센다.
private final class AuthContext: @unchecked Sendable {
    let credentials: GitCredentials?
    var attempts = 0
    /// push 때 원격이 거절한 ref의 사유
    var rejection: String?

    /// clone 진행 알림·취소
    let progress: GitProgress?

    init(_ credentials: GitCredentials?, progress: GitProgress? = nil) {
        self.credentials = (credentials?.isEmpty ?? true) ? nil : credentials
        self.progress = progress
    }

    var hasCredentials: Bool { credentials != nil }
}

/// git_index_add_all 콜백: 0이면 추가, 양수면 건너뛴다. payload는 git_index 포인터.
/// 부산물 파일이라도 이미 인덱스에 있으면(추적 중) 그대로 갱신한다.
private let skipJunkCallback: git_index_matched_path_cb = { path, _, payload in
    guard let path, JunkFiles.isUnstageable(path: String(cString: path)) else { return 0 }
    let index = OpaquePointer(payload)
    return git_index_get_bypath(index, path, 0) == nil ? 1 : 0
}

private let credentialCallback: git_credential_acquire_cb = { out, _, usernameFromURL, _, payload in
    guard let payload else { return GIT_PASSTHROUGH.rawValue }
    let context = Unmanaged<AuthContext>.fromOpaque(payload).takeUnretainedValue()
    if context.progress?.isCancelled == true { return GIT_EUSER.rawValue }
    context.attempts += 1
    guard context.attempts == 1, let credentials = context.credentials else {
        return GIT_EAUTH.rawValue
    }
    let user = credentials.username.isEmpty
        ? (usernameFromURL.map { String(cString: $0) } ?? "git")
        : credentials.username
    return git_credential_userpass_plaintext_new(out, user, credentials.token)
}

private let pushUpdateCallback: git_push_update_reference_cb = { _, status, payload in
    if let status, let payload {
        let context = Unmanaged<AuthContext>.fromOpaque(payload).takeUnretainedValue()
        context.rejection = String(cString: status)
    }
    return 0
}

/// 객체 받기 진행. 0 이 아닌 값을 돌려주면 libgit2 가 받기를 멈춘다(취소).
private let transferProgressCallback: git_indexer_progress_cb = { stats, payload in
    guard let stats, let payload else { return 0 }
    let context = Unmanaged<AuthContext>.fromOpaque(payload).takeUnretainedValue()
    guard let progress = context.progress else { return 0 }
    if progress.isCancelled { return GIT_EUSER.rawValue }
    let s = stats.pointee
    if s.total_objects > 0, s.received_objects >= s.total_objects, s.total_deltas > 0 {
        progress.report(.resolving(done: Int(s.indexed_deltas), total: Int(s.total_deltas)))
    } else {
        progress.report(.receiving(received: Int(s.received_objects), total: Int(s.total_objects), bytes: Int(s.received_bytes)))
    }
    return 0
}

/// 작업 트리에 파일을 풀어 놓는 진행 (멈출 수는 없다)
private let checkoutProgressCallback: git_checkout_progress_cb = { _, completed, total, payload in
    guard let payload else { return }
    let context = Unmanaged<AuthContext>.fromOpaque(payload).takeUnretainedValue()
    guard total > 0 else { return }
    context.progress?.report(.checkingOut(done: completed, total: total))
}
