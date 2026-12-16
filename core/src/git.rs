//! git 동기화 (git2/libgit2). 인증은 HTTPS + PAT 이며 토큰은 인자로만 받는다 (저장은 앱 몫).

use crate::error::{ErrorKind, LeafError, Result};
use git2::{
    build::RepoBuilder, Cred, FetchOptions, PushOptions, RemoteCallbacks, Repository, ResetType,
    Signature, StatusOptions,
};
use serde::Serialize;
use std::path::Path;

pub use crate::remote::{normalize_remote_url, provider_for_url, remote_url, set_remote_url};

/// HTTPS 인증 정보. GitHub 는 username 에 아무 값(또는 계정명), password 에 PAT.
#[derive(Debug, Clone)]
pub struct Credentials {
    pub username: String,
    pub token: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct StatusEntry {
    pub path: String,
    /// "modified" | "added" | "deleted" | "renamed" | "untracked" | "conflicted"
    pub status: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct GitStatus {
    /// 현재 브랜치 (detached 면 None)
    pub branch: Option<String>,
    pub has_remote: bool,
    /// 로컬에만 있는 커밋 수 / 원격에만 있는 커밋 수 (마지막 fetch 기준, upstream 없으면 0)
    pub ahead: u32,
    pub behind: u32,
    pub entries: Vec<StatusEntry>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum PullOutcome {
    UpToDate,
    FastForwarded,
    /// 갈라진 기록을 충돌 없이 병합하고 merge 커밋을 만들었다
    Merged,
}

/// 사용자의 전역/시스템 git 설정(url.insteadOf 로 URL 에 토큰 삽입, credential helper 등)을 읽지 않게 한다.
/// 읽으면 인자로 받은 자격 증명이 무시되거나(잘못된 토큰으로도 성공) 앱마다 동작이 달라진다.
/// 프로세스 전역 설정이라 한 번만 하고, 모든 git 함수가 시작할 때 호출한다.
fn isolate_config() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        use git2::{opts::set_search_path, ConfigLevel};
        for level in [ConfigLevel::System, ConfigLevel::Global, ConfigLevel::XDG, ConfigLevel::ProgramData] {
            // SAFETY: libgit2 전역 옵션이며 다른 git2 호출이 시작되기 전에 한 번만 설정한다.
            let _ = unsafe { set_search_path(level, "") };
        }
    });
}

fn callbacks<'a>(cred: Option<&'a Credentials>) -> RemoteCallbacks<'a> {
    let mut cb = RemoteCallbacks::new();
    let mut tried = false;
    cb.credentials(move |_url, user, _allowed| {
        // 같은 자격으로 무한 재시도하지 않도록 한 번만 시도
        if tried {
            return Err(git2::Error::new(git2::ErrorCode::Auth, git2::ErrorClass::Http, "인증 실패: 사용자명/토큰을 확인하세요"));
        }
        tried = true;
        match cred {
            Some(c) => Cred::userpass_plaintext(&c.username, &c.token),
            None => Cred::default().or_else(|_| Cred::username(user.unwrap_or("git"))),
        }
    });
    cb
}

/// 저장소 clone. `dest` 는 없거나 빈 폴더여야 한다.
pub fn clone(url: &str, dest: impl AsRef<Path>, cred: Option<&Credentials>) -> Result<()> {
    isolate_config();
    let mut fo = FetchOptions::new();
    fo.remote_callbacks(callbacks(cred));
    let repo = RepoBuilder::new().fetch_options(fo).clone(url, dest.as_ref())?;
    // 빈 원격을 clone 하면 HEAD 가 아직 없는 브랜치를 가리킨다 (원격 기본 브랜치 이름이 master 일 수도 있다). 기본은 main.
    if repo.head().is_err() {
        repo.set_head("refs/heads/main")?;
    }
    Ok(repo).map(|_| ())
}

/// clone 진행 단계 (iOS `GitProgress` 와 같은 구성). 숫자는 UniFFI 로 넘기기 쉽게 u32/u64.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "stage", rename_all = "snake_case")]
pub enum CloneProgress {
    /// 객체 받는 중
    Receiving { received_objects: u32, total_objects: u32, received_bytes: u64 },
    /// 받은 델타 해석 중
    Resolving { indexed_deltas: u32, total_deltas: u32 },
    /// 작업 트리에 파일 쓰는 중
    Checkout { done: u32, total: u32 },
}

/// 진행 상황을 알리며 clone 한다. `on_progress` 가 false 를 돌려주면 취소하고 `ErrorKind::Denied` 를 낸다
/// (취소하면 libgit2 가 만들던 폴더를 지운다). Checkout 단계는 libgit2 가 중단을 지원하지 않아 반환값을 무시하고 끝까지 쓴다.
/// 콜백은 아주 자주 불리므로 화면 갱신 빈도는 호출하는 쪽에서 조절한다.
pub fn clone_with_progress(
    url: &str,
    dest: impl AsRef<Path>,
    cred: Option<&Credentials>,
    on_progress: &mut dyn FnMut(CloneProgress) -> bool,
) -> Result<()> {
    isolate_config();
    let cb_cell = std::cell::RefCell::new(on_progress);
    let cancelled = std::cell::Cell::new(false);
    let mut rc = callbacks(cred);
    rc.transfer_progress(|p| {
        let ev = if p.total_objects() > 0 && p.received_objects() == p.total_objects() && p.total_deltas() > 0 {
            CloneProgress::Resolving { indexed_deltas: p.indexed_deltas() as u32, total_deltas: p.total_deltas() as u32 }
        } else {
            CloneProgress::Receiving {
                received_objects: p.received_objects() as u32,
                total_objects: p.total_objects() as u32,
                received_bytes: p.received_bytes() as u64,
            }
        };
        let go = (cb_cell.borrow_mut())(ev);
        if !go {
            cancelled.set(true);
        }
        go
    });
    let mut fo = FetchOptions::new();
    fo.remote_callbacks(rc);
    let mut co = git2::build::CheckoutBuilder::new();
    co.progress(|_path, done, total| {
        let _ = (cb_cell.borrow_mut())(CloneProgress::Checkout { done: done as u32, total: total as u32 });
    });
    let result = RepoBuilder::new().fetch_options(fo).with_checkout(co).clone(url, dest.as_ref());
    let repo = match result {
        Ok(r) => r,
        Err(_) if cancelled.get() => return Err(LeafError::new(ErrorKind::Denied, "clone 을 취소했습니다")),
        Err(e) => return Err(e.into()),
    };
    if repo.head().is_err() {
        repo.set_head("refs/heads/main")?;
    }
    Ok(())
}

/// origin 에서 fetch 만 한다 (병합 없음, 원격 추적 브랜치만 갱신). 원격 주소를 바꾼 뒤 접근 확인용.
/// 인증 실패는 `Auth`, 연결 실패는 `Network`, 저장소 없음(404)은 `Git`. 빈 원격도 성공이다.
pub fn fetch(dir: impl AsRef<Path>, cred: Option<&Credentials>) -> Result<()> {
    isolate_config();
    let repo = Repository::open(dir)?;
    let mut remote = repo.find_remote("origin")?;
    let mut fo = FetchOptions::new();
    fo.remote_callbacks(callbacks(cred));
    remote.fetch(&[] as &[&str], Some(&mut fo), None)?;
    Ok(())
}

/// `check_remote` 결과
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct RemoteCheck {
    /// 빈 저장소 (원격 HEAD 가 브랜치를 가리키지 않음. 보통 커밋이 하나도 없는 새 저장소)
    pub empty: bool,
    /// 원격 기본 브랜치 이름 (예: "main"). 빈 저장소나 알 수 없으면 None.
    pub default_branch: Option<String>,
}

/// 저장소 없이 원격 접근을 확인한다 (`git ls-remote` 와 같음). 에러 분류는 `fetch` 와 같다.
pub fn check_remote(url: &str, cred: Option<&Credentials>) -> Result<RemoteCheck> {
    isolate_config();
    let mut remote = git2::Remote::create_detached(url)?;
    let conn = remote.connect_auth(git2::Direction::Fetch, Some(callbacks(cred)), None)?;
    // `conn.list()` 는 쓰지 않는다: 빈 저장소에서 git2 0.20 이 null 포인터로 slice 를 만들어 abort 한다.
    // 기본 브랜치(원격 HEAD)가 없으면 빈 저장소로 본다.
    let default_branch = conn
        .default_branch()
        .ok()
        .and_then(|b| b.as_str().and_then(|s| s.strip_prefix("refs/heads/")).map(String::from));
    let empty = default_branch.is_none();
    Ok(RemoteCheck { empty, default_branch })
}

/// fetch 후 병합한다. 규칙은 core/README.md "pull 병합 규칙" 참고.
/// - 최신이면 UpToDate, 원격만 앞서면 FastForwarded, 갈라졌고 충돌이 없으면 merge 커밋을 만들고 Merged.
/// - 충돌이 있으면 `Conflict` 에러(files = 충돌 파일). 병합은 메모리에서만 하므로 작업 트리/인덱스/HEAD 는 그대로다.
/// - 커밋 안 된 로컬 변경이 pull 로 바뀔 파일과 겹치면 `LocalChanges` 에러(files = 겹치는 파일), 아무것도 바꾸지 않는다.
pub fn pull(dir: impl AsRef<Path>, cred: Option<&Credentials>) -> Result<PullOutcome> {
    pull_inner(dir.as_ref(), cred).map(|(o, _)| o)
}

/// 두 번째 값: 원격에 현재 브랜치가 있는가 (없으면 첫 push 가 필요한 빈 원격).
fn pull_inner(dir: &Path, cred: Option<&Credentials>) -> Result<(PullOutcome, bool)> {
    isolate_config();
    let repo = Repository::open(dir)?;
    // 첫 커밋 전(unborn)에는 HEAD 가 가리키는 브랜치 이름만 있다
    let unborn_branch = match repo.head() {
        Ok(_) => None,
        Err(e) if e.code() == git2::ErrorCode::UnbornBranch => repo
            .find_reference("HEAD")?
            .symbolic_target()
            .and_then(|t| t.strip_prefix("refs/heads/"))
            .map(String::from),
        Err(e) => return Err(e.into()),
    };
    let head = repo.head().ok();
    let branch = match (&head, &unborn_branch) {
        (Some(h), _) => h
            .shorthand()
            .filter(|_| h.is_branch())
            .ok_or_else(|| LeafError::new(ErrorKind::Git, "브랜치가 아닌 상태(detached HEAD)에서는 pull 할 수 없음"))?
            .to_string(),
        (None, Some(b)) => b.clone(),
        _ => return Err(LeafError::new(ErrorKind::Git, "HEAD 를 해석할 수 없음")),
    };

    let mut remote = repo.find_remote("origin")?;
    let mut fo = FetchOptions::new();
    fo.remote_callbacks(callbacks(cred));
    if let Err(e) = remote.fetch(&[&branch], Some(&mut fo), None) {
        // 빈 저장소이거나 원격에 이 브랜치가 아직 없음: 받을 것이 없다
        let m = e.message().to_lowercase();
        if m.contains("couldn't find remote ref") || m.contains("not found") && !m.contains("404") {
            return Ok((PullOutcome::UpToDate, false));
        }
        return Err(e.into());
    }
    if repo.find_reference("FETCH_HEAD").ok().and_then(|r| r.target()).is_none() {
        return Ok((PullOutcome::UpToDate, false));
    }
    if head.is_none() {
        // 로컬에 커밋이 없고 원격에는 있음: 원격 브랜치를 그대로 체크아웃
        let theirs = repo.find_reference("FETCH_HEAD")?.peel_to_commit()?;
        let empty = repo.find_tree(repo.treebuilder(None)?.write()?)?;
        check_local_changes(&repo, &empty, &theirs.tree()?)?;
        repo.reference(&format!("refs/heads/{branch}"), theirs.id(), false, "leaf: first pull")?;
        repo.checkout_head(Some(git2::build::CheckoutBuilder::new().safe())).map_err(local_changes_error)?;
        return Ok((PullOutcome::FastForwarded, true));
    }
    let head = head.unwrap();
    pull_merge(&repo, head, &branch).map(|o| (o, true))
}

fn pull_merge(repo: &Repository, head: git2::Reference, branch: &str) -> Result<PullOutcome> {
    let fetch_head = repo.find_reference("FETCH_HEAD")?;
    let their_annotated = repo.reference_to_annotated_commit(&fetch_head)?;
    let (analysis, _) = repo.merge_analysis(&[&their_annotated])?;
    if analysis.is_up_to_date() {
        return Ok(PullOutcome::UpToDate);
    }
    let theirs = repo.find_commit(their_annotated.id())?;
    let ours = head.peel_to_commit()?;
    let mut checkout = git2::build::CheckoutBuilder::new();
    checkout.safe();

    if analysis.is_fast_forward() {
        check_local_changes(&repo, &ours.tree()?, &theirs.tree()?)?;
        repo.checkout_tree(theirs.as_object(), Some(&mut checkout)).map_err(local_changes_error)?;
        repo.head()?.set_target(theirs.id(), "leaf: fast-forward")?;
        return Ok(PullOutcome::FastForwarded);
    }

    // 갈라짐: 메모리에서 병합해 보고 충돌이 없을 때만 작업 트리에 반영한다
    let mut merged = repo.merge_commits(&ours, &theirs, None)?;
    if merged.has_conflicts() {
        let mut files: Vec<String> = merged
            .conflicts()?
            .filter_map(|c| c.ok())
            .filter_map(|c| c.our.or(c.their).or(c.ancestor))
            .map(|e| String::from_utf8_lossy(&e.path).into_owned())
            .collect();
        files.sort();
        files.dedup();
        return Err(LeafError::new(ErrorKind::Conflict, format!("병합 충돌 {}개 파일", files.len())).with_files(files));
    }
    let tree = repo.find_tree(merged.write_tree_to(&repo)?)?;
    check_local_changes(&repo, &ours.tree()?, &tree)?;
    repo.checkout_tree(tree.as_object(), Some(&mut checkout)).map_err(local_changes_error)?;
    let sig = repo.signature().or_else(|_| Signature::now("Leaf", "leaf@localhost"))?;
    let msg = format!("Merge remote-tracking branch 'origin/{branch}'");
    repo.commit(Some("HEAD"), &sig, &sig, &msg, &tree, &[&ours, &theirs])?;
    Ok(PullOutcome::Merged)
}

/// from → to 로 바뀌는 파일 중 커밋 안 된 로컬 변경(수정/untracked 포함)과 겹치는 것이 있으면 에러.
fn check_local_changes(repo: &Repository, from: &git2::Tree, to: &git2::Tree) -> Result<()> {
    let diff = repo.diff_tree_to_tree(Some(from), Some(to), None)?;
    let mut changed = std::collections::HashSet::new();
    for d in diff.deltas() {
        for f in [d.old_file(), d.new_file()] {
            if let Some(p) = f.path() {
                changed.insert(p.to_string_lossy().into_owned());
            }
        }
    }
    let mut opts = StatusOptions::new();
    opts.include_untracked(true).recurse_untracked_dirs(true);
    let mut files: Vec<String> = repo
        .statuses(Some(&mut opts))?
        .iter()
        .filter_map(|e| e.path().map(String::from))
        .filter(|p| changed.contains(p))
        .collect();
    if files.is_empty() {
        return Ok(());
    }
    files.sort();
    Err(LeafError::new(ErrorKind::LocalChanges, format!("저장하지 않은 로컬 변경 {}개가 pull 과 겹침", files.len())).with_files(files))
}

fn local_changes_error(e: git2::Error) -> LeafError {
    LeafError::new(ErrorKind::LocalChanges, format!("로컬 변경과 겹침: {}", e.message()))
}

pub fn status(dir: impl AsRef<Path>) -> Result<GitStatus> {
    isolate_config();
    let repo = Repository::open(dir)?;
    let mut opts = StatusOptions::new();
    opts.include_untracked(true).recurse_untracked_dirs(true);
    let statuses = repo.statuses(Some(&mut opts))?;
    let entries = statuses
        .iter()
        .filter_map(|e| {
            let path = e.path()?.to_string();
            let s = e.status();
            // 커밋하지 않을 임시·잠금 파일은 변경 개수에 넣지 않는다
            if s.is_wt_new() && !s.is_index_new() && crate::vault::is_temp_file(&path) {
                return None;
            }
            let status = if s.is_conflicted() {
                "conflicted"
            } else if s.is_wt_new() && !s.is_index_new() {
                "untracked"
            } else if s.is_index_new() {
                "added"
            } else if s.is_wt_deleted() || s.is_index_deleted() {
                "deleted"
            } else if s.is_wt_renamed() || s.is_index_renamed() {
                "renamed"
            } else {
                "modified"
            };
            Some(StatusEntry { path, status: status.to_string() })
        })
        .collect();

    let (mut branch, mut ahead, mut behind) = (None, 0, 0);
    if let Ok(head) = repo.head() {
        if head.is_branch() {
            branch = head.shorthand().map(String::from);
            if let (Some(local), Some(name)) = (head.target(), head.name()) {
                if let Ok(up) = repo.branch_upstream_name(name).map_err(|_| ()).and_then(|n| {
                    repo.find_reference(n.as_str().unwrap_or("")).map_err(|_| ())
                }) {
                    if let Some(upstream) = up.target() {
                        if let Ok((a, b)) = repo.graph_ahead_behind(local, upstream) {
                            ahead = a as u32;
                            behind = b as u32;
                        }
                    }
                }
            }
        }
    }
    let has_remote = repo.find_remote("origin").is_ok();
    Ok(GitStatus { branch, has_remote, ahead, behind, entries })
}

/// `index.add_all` 과 같지만 아직 인덱스에 없는 임시·잠금 파일(`vault::is_temp_file`)은 새로 담지 않는다.
/// 이미 추적 중인 파일은 그대로 갱신한다. 사용자의 .gitignore 는 건드리지 않는다.
fn add_all_skip_temp<S: AsRef<str>>(index: &mut git2::Index, specs: &[S]) -> Result<()> {
    let tracked: std::collections::HashSet<Vec<u8>> = index.iter().map(|e| e.path).collect();
    let mut skip = |path: &Path, _spec: &[u8]| -> i32 {
        let p = path.to_string_lossy();
        if crate::vault::is_temp_file(&p) && !tracked.contains(p.as_bytes()) {
            1 // 건너뜀
        } else {
            0 // 추가
        }
    };
    let specs: Vec<&str> = specs.iter().map(|s| s.as_ref()).collect();
    index.add_all(specs.iter(), git2::IndexAddOption::DEFAULT, Some(&mut skip))?;
    Ok(())
}

/// 전체 변경을 add 하고 커밋한다. 임시·잠금 파일(`vault::is_temp_file`)은 이미 추적 중이 아니면 담지 않는다. 반환값은 커밋 id (hex).
/// author 가 None 이면 git config(user.name/email), 그것도 없으면 "Leaf <leaf@localhost>".
pub fn commit_all(dir: impl AsRef<Path>, message: &str, author: Option<(&str, &str)>) -> Result<String> {
    isolate_config();
    let repo = Repository::open(dir)?;
    let mut index = repo.index()?;
    add_all_skip_temp(&mut index, &["*"])?;
    index.update_all(["*"].iter(), None)?; // 삭제 반영
    index.write()?;
    let tree_id = index.write_tree()?;
    let tree = repo.find_tree(tree_id)?;

    let parent = repo.head().ok().and_then(|h| h.peel_to_commit().ok());
    if let Some(p) = &parent {
        if p.tree_id() == tree_id {
            return Err(LeafError::new(ErrorKind::NothingToCommit, "커밋할 변경이 없음"));
        }
    }
    let sig = match author {
        Some((n, e)) => Signature::now(n, e)?,
        None => repo.signature().or_else(|_| Signature::now("Leaf", "leaf@localhost"))?,
    };
    let parents: Vec<&git2::Commit> = parent.iter().collect();
    let id = repo.commit(Some("HEAD"), &sig, &sig, message, &tree, &parents)?;
    Ok(id.to_string())
}

/// 주어진 경로(볼트 상대, `/` 구분. 폴더면 그 아래 전부)의 변경만 커밋한다. 반환값은 커밋 id (hex).
/// - 인덱스를 HEAD 로 되돌린 뒤 경로에 맞는 변경(추가·수정·삭제)만 담는다. 다른 파일의 변경은 작업 트리에 그대로 남는다.
/// - 경로에 맞는 변경이 없으면 `NothingToCommit`. paths 가 비면 `commit_all` 과 같다.
/// - author 규칙은 `commit_all` 과 같다.
pub fn commit_paths(dir: impl AsRef<Path>, message: &str, paths: &[String], author: Option<(&str, &str)>) -> Result<String> {
    if paths.is_empty() {
        return commit_all(dir, message, author);
    }
    isolate_config();
    let repo = Repository::open(dir)?;
    let parent = repo.head().ok().and_then(|h| h.peel_to_commit().ok());
    let mut index = repo.index()?;
    match &parent {
        Some(p) => index.read_tree(&p.tree()?)?,
        None => index.clear()?,
    }
    // 폴더 경로는 그 아래 전부와 맞도록 `dir/*` 도 넣는다. 경로의 glob 문자는 그대로 둔다(git pathspec 과 같음).
    let mut specs: Vec<String> = Vec::new();
    for p in paths {
        let p = p.trim_matches('/');
        if p.is_empty() || p == "." {
            specs.push("*".into());
        } else {
            specs.push(p.to_string());
            specs.push(format!("{p}/*"));
        }
    }
    add_all_skip_temp(&mut index, &specs)?;
    index.update_all(specs.iter(), None)?; // 삭제 반영
    let tree_id = index.write_tree()?;
    if parent.as_ref().map(|p| p.tree_id() == tree_id).unwrap_or(index.is_empty()) {
        // 인덱스에 쓴 내용은 HEAD 와 같으므로 디스크에 써도 되지만, 건드리지 않는다
        return Err(LeafError::new(ErrorKind::NothingToCommit, "주어진 경로에 커밋할 변경이 없음"));
    }
    index.write()?;
    let tree = repo.find_tree(tree_id)?;
    let sig = match author {
        Some((n, e)) => Signature::now(n, e)?,
        None => repo.signature().or_else(|_| Signature::now("Leaf", "leaf@localhost"))?,
    };
    let parents: Vec<&git2::Commit> = parent.iter().collect();
    let id = repo.commit(Some("HEAD"), &sig, &sig, message, &tree, &parents)?;
    Ok(id.to_string())
}

/// 현재 브랜치를 origin 으로 push. 원격이 앞서 있으면 거부 에러.
pub fn push(dir: impl AsRef<Path>, cred: Option<&Credentials>) -> Result<()> {
    isolate_config();
    let repo = Repository::open(dir)?;
    let head = repo.head()?;
    let refname = head.name().ok_or_else(|| LeafError::new(ErrorKind::Git, "HEAD 이름 없음"))?.to_string();
    let mut remote = repo.find_remote("origin")?;
    let rejected = std::cell::RefCell::new(None::<String>);
    let mut cb = callbacks(cred);
    cb.push_update_reference(|r, status| {
        if let Some(s) = status {
            *rejected.borrow_mut() = Some(format!("{r}: {s}"));
        }
        Ok(())
    });
    let mut po = PushOptions::new();
    po.remote_callbacks(cb);
    let pushed = remote.push(&[format!("{refname}:{refname}")], Some(&mut po));
    drop(po);
    if let Err(e) = pushed {
        let m = e.message().to_lowercase();
        if m.contains("non-fast") || m.contains("not present locally") || m.contains("fast-forward") || m.contains("fastforward") || m.contains("rejected") {
            return Err(LeafError::new(ErrorKind::Rejected, format!("push 거절됨: {}", e.message())));
        }
        return Err(e.into());
    }
    if let Some(msg) = rejected.into_inner() {
        return Err(LeafError::new(ErrorKind::Rejected, format!("push 거절됨: {msg}")));
    }
    // 첫 push 이면 upstream 을 설정한다 (status 의 ahead/behind 가 동작하도록). 실패해도 push 자체는 성공이다.
    if let Some(name) = refname.strip_prefix("refs/heads/") {
        if let Ok(mut b) = repo.find_branch(name, git2::BranchType::Local) {
            if b.upstream().is_err() {
                let _ = b.set_upstream(Some(&format!("origin/{name}")));
            }
        }
    }
    Ok(())
}

/// 로컬 변경을 모두 버리고 HEAD 로 되돌린다 (앱의 "변경 취소"용).
pub fn discard_changes(dir: impl AsRef<Path>) -> Result<()> {
    isolate_config();
    let repo = Repository::open(dir)?;
    let obj = repo.head()?.peel(git2::ObjectType::Commit)?;
    repo.reset(&obj, ResetType::Hard, None)?;
    Ok(())
}

/// `sync` 결과.
#[derive(Debug, Clone, Serialize)]
pub struct SyncOutcome {
    /// 로컬 변경을 새로 커밋했는가
    pub committed: bool,
    pub commit_id: Option<String>,
    /// 원격에서 받아 로컬 작업 트리에 반영된 파일 수 (내가 커밋한 파일은 제외)
    pub received_files: u32,
    /// 원격으로 보낸 커밋 수 (merge 커밋 포함)
    pub pushed_commits: u32,
    /// 병합 커밋이 만들어졌는가
    pub merged: bool,
}

/// 자동 동기화: (1) 로컬 변경 commit_all, (2) pull, (3) 보낼 커밋이 있으면 push.
/// - message 가 None/빈 값이면 "Update N files" (N = 변경 파일 수).
/// - pull 이 충돌이면 `Conflict`(files = 충돌 파일)로 멈춘다. 1번의 로컬 커밋은 남고 작업 트리는 바뀌지 않는다.
/// - push 가 거절되면 pull 후 한 번만 더 시도하고, 그래도 거절되면 `Rejected`.
pub fn sync(dir: impl AsRef<Path>, cred: Option<&Credentials>, author: Option<(&str, &str)>, message: Option<&str>) -> Result<SyncOutcome> {
    isolate_config();
    let dir = dir.as_ref();
    let changed = status(dir)?.entries.len();
    let mut out = SyncOutcome { committed: false, commit_id: None, received_files: 0, pushed_commits: 0, merged: false };
    if changed > 0 {
        let msg = match message.map(str::trim) {
            Some(m) if !m.is_empty() => m.to_string(),
            _ => format!("Update {changed} files"),
        };
        out.commit_id = Some(commit_all(dir, &msg, author)?);
        out.committed = true;
    }

    let repo = Repository::open(dir)?;
    let start_tree = repo.head().ok().and_then(|h| h.peel_to_commit().ok()).map(|c| c.tree()).transpose()?;
    let pull_once = |out: &mut SyncOutcome| -> Result<bool> {
        let (o, has) = pull_inner(dir, cred)?;
        if o == PullOutcome::Merged {
            out.merged = true;
        }
        Ok(has)
    };
    let mut remote_has_branch = pull_once(&mut out)?;

    for attempt in 0..2 {
        // 커밋이 아직 없으면(빈 볼트 + 빈 원격) 보낼 것이 없다
        if repo.head().is_err() {
            break;
        }
        let ahead = if remote_has_branch { ahead_of_fetched(&repo)? } else { count_commits(&repo)? };
        if ahead == 0 {
            break;
        }
        match push(dir, cred) {
            Ok(()) => {
                out.pushed_commits = ahead;
                break;
            }
            Err(e) if e.kind == ErrorKind::Rejected && attempt == 0 => remote_has_branch = pull_once(&mut out)?,
            Err(e) => return Err(e),
        }
    }

    if let Ok(now) = repo.head().and_then(|h| h.peel_to_commit()) {
        let diff = repo.diff_tree_to_tree(start_tree.as_ref(), Some(&now.tree()?), None)?;
        out.received_files = diff.deltas().len() as u32;
    }
    Ok(out)
}

/// HEAD 에서 닿는 모든 커밋 수 (원격에 브랜치가 없을 때 보낼 커밋 수).
fn count_commits(repo: &Repository) -> Result<u32> {
    let mut walk = repo.revwalk()?;
    walk.push_head()?;
    Ok(walk.count() as u32)
}

/// 마지막으로 가져온(FETCH_HEAD) 원격 커밋보다 로컬 HEAD 가 앞선 커밋 수.
fn ahead_of_fetched(repo: &Repository) -> Result<u32> {
    let head = repo.head()?.peel_to_commit()?.id();
    let theirs = repo.find_reference("FETCH_HEAD")?.peel_to_commit()?.id();
    Ok(repo.graph_ahead_behind(head, theirs)?.0 as u32)
}

/// 저장소에 기억한 연결 id (`.git/config` 의 `leaf.connection`). 없거나 저장소가 아니면 None.
/// 같은 호스트에 계정이 여럿일 때 `auth::connection_for_url` 의 `preferred` 로 넘긴다.
/// 앱이 자기 설정에 따로 기억해도 된다. 이 값은 저장소와 함께 다니므로 desktop·CLI 가 같은 저장소를 열면 공유된다.
pub fn repo_connection(dir: impl AsRef<Path>) -> Option<String> {
    isolate_config();
    let repo = Repository::open(dir).ok()?;
    let cfg = repo.config().ok()?;
    cfg.get_string("leaf.connection").ok().filter(|s| !s.is_empty())
}

/// 저장소에 쓸 연결 id 를 기억한다 (None 이면 지움). 저장소 로컬 `.git/config` 에만 쓴다.
pub fn set_repo_connection(dir: impl AsRef<Path>, connection_id: Option<&str>) -> Result<()> {
    isolate_config();
    let repo = Repository::open(dir)?;
    let mut cfg = repo.config()?.open_level(git2::ConfigLevel::Local)?;
    match connection_id {
        Some(id) => cfg.set_str("leaf.connection", id)?,
        None => {
            let _ = cfg.remove("leaf.connection"); // 없으면 에러라서 무시
        }
    }
    Ok(())
}
