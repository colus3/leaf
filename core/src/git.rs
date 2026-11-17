//! git 동기화 (git2/libgit2). 인증은 HTTPS + PAT 이며 토큰은 인자로만 받는다 (저장은 앱 몫).

use crate::error::{ErrorKind, LeafError, Result};
use git2::{
    build::RepoBuilder, Cred, FetchOptions, PushOptions, RemoteCallbacks, Repository, ResetType,
    Signature, StatusOptions,
};
use serde::Serialize;
use std::path::Path;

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
}

fn callbacks<'a>(cred: Option<&'a Credentials>) -> RemoteCallbacks<'a> {
    let mut cb = RemoteCallbacks::new();
    let mut tried = false;
    cb.credentials(move |_url, user, _allowed| {
        // 같은 자격으로 무한 재시도하지 않도록 한 번만 시도
        if tried {
            return Err(git2::Error::from_str("인증 실패: 사용자명/토큰을 확인하세요"));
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
    let mut fo = FetchOptions::new();
    fo.remote_callbacks(callbacks(cred));
    RepoBuilder::new().fetch_options(fo).clone(url, dest.as_ref())?;
    Ok(())
}

/// fetch 후 fast-forward. 로컬/원격이 갈라졌으면 `Conflict` 에러 (워킹트리는 건드리지 않음).
pub fn pull(dir: impl AsRef<Path>, cred: Option<&Credentials>) -> Result<PullOutcome> {
    let repo = Repository::open(dir)?;
    let head = repo.head()?;
    let branch = head
        .shorthand()
        .filter(|_| head.is_branch())
        .ok_or_else(|| LeafError::new(ErrorKind::Git, "브랜치가 아닌 상태(detached HEAD)에서는 pull 할 수 없음"))?
        .to_string();

    let mut remote = repo.find_remote("origin")?;
    let mut fo = FetchOptions::new();
    fo.remote_callbacks(callbacks(cred));
    remote.fetch(&[&branch], Some(&mut fo), None)?;

    let fetch_head = repo.find_reference("FETCH_HEAD")?;
    let fetch_commit = repo.reference_to_annotated_commit(&fetch_head)?;
    let (analysis, _) = repo.merge_analysis(&[&fetch_commit])?;

    if analysis.is_up_to_date() {
        Ok(PullOutcome::UpToDate)
    } else if analysis.is_fast_forward() {
        let target = repo.find_object(fetch_commit.id(), None)?;
        // 로컬 변경과 충돌하면 safe checkout 이 실패한다
        repo.checkout_tree(&target, Some(git2::build::CheckoutBuilder::new().safe()))
            .map_err(|e| LeafError::new(ErrorKind::Conflict, format!("로컬 변경과 충돌: {}", e.message())))?;
        let mut r = repo.head()?;
        r.set_target(fetch_commit.id(), "leaf: fast-forward")?;
        Ok(PullOutcome::FastForwarded)
    } else {
        Err(LeafError::new(ErrorKind::Conflict, "로컬과 원격 기록이 갈라져 fast-forward 할 수 없음 (수동 병합 필요)"))
    }
}

pub fn status(dir: impl AsRef<Path>) -> Result<GitStatus> {
    let repo = Repository::open(dir)?;
    let mut opts = StatusOptions::new();
    opts.include_untracked(true).recurse_untracked_dirs(true);
    let statuses = repo.statuses(Some(&mut opts))?;
    let entries = statuses
        .iter()
        .filter_map(|e| {
            let path = e.path()?.to_string();
            let s = e.status();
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

/// 전체 변경을 add 하고 커밋한다. 반환값은 커밋 id (hex).
/// author 가 None 이면 git config(user.name/email), 그것도 없으면 "Leaf <leaf@localhost>".
pub fn commit_all(dir: impl AsRef<Path>, message: &str, author: Option<(&str, &str)>) -> Result<String> {
    let repo = Repository::open(dir)?;
    let mut index = repo.index()?;
    index.add_all(["*"].iter(), git2::IndexAddOption::DEFAULT, None)?;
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

/// 현재 브랜치를 origin 으로 push. 원격이 앞서 있으면 거부 에러.
pub fn push(dir: impl AsRef<Path>, cred: Option<&Credentials>) -> Result<()> {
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
    remote.push(&[format!("{refname}:{refname}")], Some(&mut po))?;
    drop(po);
    if let Some(msg) = rejected.into_inner() {
        return Err(LeafError::new(ErrorKind::Conflict, format!("push 거부됨: {msg}")));
    }
    Ok(())
}

/// 로컬 변경을 모두 버리고 HEAD 로 되돌린다 (앱의 "변경 취소"용).
pub fn discard_changes(dir: impl AsRef<Path>) -> Result<()> {
    let repo = Repository::open(dir)?;
    let obj = repo.head()?.peel(git2::ObjectType::Commit)?;
    repo.reset(&obj, ResetType::Hard, None)?;
    Ok(())
}
