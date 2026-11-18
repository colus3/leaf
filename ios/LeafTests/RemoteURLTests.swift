import Foundation
import Testing
@testable import Leaf

/// core/tests/vault.rs의 `normalize_remote_url`, `provider_for_url` 케이스와 같은 입출력이다.
struct RemoteURLTests {
    @Test func githubVariantsNormalizeToHTTPS() {
        let want = "https://github.com/owner/repo.git"
        for url in [
            "git@github.com:owner/repo.git", "git@github.com:owner/repo", "ssh://git@github.com/owner/repo",
            "ssh://git@github.com:22/owner/repo.git", "github.com/owner/repo", "https://github.com/owner/repo",
            "https://github.com/owner/repo/", "https://github.com/owner/repo/tree/main",
            "https://github.com/owner/repo/blob/main/a.md?plain=1#L3",
            "http://github.com/owner/repo.git", "  https://www.github.com/owner/repo.git  ",
            "https://user:tok@github.com/owner/repo.git", "HTTPS://GitHub.com/owner/repo",
        ] {
            #expect(GitRemote.normalize(url) == want, "\(url)")
        }
    }

    @Test func otherHostsOnlyConvertSSH() {
        #expect(GitRemote.normalize("git@gitlab.com:group/sub/repo.git") == "https://gitlab.com/group/sub/repo.git")
        #expect(GitRemote.normalize("ssh://git@bitbucket.org:2222/team/repo.git") == "https://bitbucket.org/team/repo.git")
        #expect(GitRemote.normalize("https://gitlab.com/group/repo") == "https://gitlab.com/group/repo")
        #expect(GitRemote.normalize("gitlab.com/group/repo") == "gitlab.com/group/repo")
    }

    @Test func unrecognizedValuesStay() {
        for url in ["/tmp/origin.git", "./origin.git", "file:///tmp/o.git", "C:\\repo", "", "https://github.com/owner", "not a url"] {
            #expect(GitRemote.normalize(url) == url.trimmingCharacters(in: .whitespacesAndNewlines), "\(url)")
        }
    }

    @Test func providerInfo() {
        let p = GitRemote.provider(for: "git@github.com:colus3/leaf-test-vault.git")
        #expect(p.kind == .github)
        #expect(p.host == "github.com" && p.owner == "colus3" && p.repo == "leaf-test-vault")
        #expect(p.tokenURL?.absoluteString == "https://github.com/settings/personal-access-tokens/new")
        #expect(p.usernameHint == "colus3") // 앱 기본값: SSH의 git 대신 owner
        #expect(p.httpsURL == "https://github.com/colus3/leaf-test-vault.git")
        #expect(GitRemote.provider(for: "https://me@github.com/o/r").usernameHint == "me")

        let g = GitRemote.provider(for: "https://gitlab.example.com:8443/a/b/c.git")
        #expect(g.kind == .generic)
        #expect(g.host == "gitlab.example.com" && g.owner == "a/b" && g.repo == "c")
        #expect(g.tokenURL == nil)

        let none = GitRemote.provider(for: "/tmp/x.git")
        #expect(none.host.isEmpty && none.owner == nil)
    }

    @Test func changeKinds() {
        #expect(GitRemote.change(from: "git@github.com:o/r.git") == .fromSSH)
        #expect(GitRemote.change(from: "https://github.com/o/r/tree/main") == .fromBrowser)
        #expect(GitRemote.change(from: "https://github.com/o/r") == .silent)
        #expect(GitRemote.change(from: "  https://github.com/o/r.git ") == .none || GitRemote.change(from: "  https://github.com/o/r.git ") == .none)
        #expect(GitRemote.isRecognizable("github.com/o/r"))
        #expect(!GitRemote.isRecognizable("not a url"))
    }
}
