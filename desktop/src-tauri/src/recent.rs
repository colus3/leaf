//! 볼트 목록: 앱이 열었거나 복제한 볼트 경로를 앱 설정 폴더의 `vaults.json` 에 기억한다.
//! 순서는 마지막으로 연 순서(최근이 앞). 목록에서 지워도 폴더는 지우지 않는다.
//! 원격·연결 정보는 저장하지 않고, 목록을 그릴 때 저장소에서 읽는다 (core `git::remote_url`, 연결 고르기).

use crate::connect::ConnState;
use leaf_core::{git, ErrorKind, LeafError};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

#[derive(Serialize, Deserialize, Clone)]
struct Entry {
    path: String,
    /// 앱이 복제한 볼트인가
    #[serde(default)]
    cloned: bool,
    /// 마지막으로 연 시각 (unix 초)
    #[serde(default)]
    opened_at: i64,
}

#[derive(Default)]
pub struct RecentState {
    list: Mutex<Vec<Entry>>,
    file: Mutex<Option<PathBuf>>,
}

/// 볼트 목록 한 줄 (화면 표시용)
#[derive(Serialize)]
pub struct VaultEntry {
    pub path: String,
    pub name: String,
    pub cloned: bool,
    pub opened_at: i64,
    /// 폴더가 아직 있는가 (지워졌거나 옮겨졌으면 false)
    pub exists: bool,
    /// 원격 표시: `호스트/소유자/저장소` (origin 이 없으면 None = 로컬 폴더)
    pub remote: Option<String>,
    /// 원격이 SSH 주소인가
    pub ssh: bool,
    /// 원격에 쓸 연결의 이름 (`login · 서비스`). 원격이 있는데 None 이면 "계정 없음".
    pub account: Option<String>,
}

fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

/// 같은 폴더를 한 번만 담도록 경로를 맞춘다 (끝의 구분자 제거, 가능하면 실제 경로).
fn normalize(path: &str) -> String {
    let p = Path::new(path);
    dunce::canonicalize(p)
        .map(|c| c.to_string_lossy().into_owned())
        .unwrap_or_else(|_| path.trim_end_matches(['/', '\\']).to_string())
}

impl RecentState {
    pub fn load(&self, file: PathBuf) {
        let list = std::fs::read_to_string(&file)
            .ok()
            .and_then(|s| serde_json::from_str::<Vec<Entry>>(&s).ok())
            .unwrap_or_default();
        *self.list.lock().unwrap_or_else(|e| e.into_inner()) = list;
        *self.file.lock().unwrap_or_else(|e| e.into_inner()) = Some(file);
    }

    fn save(&self, list: &[Entry]) {
        let Some(file) = self.file.lock().unwrap_or_else(|e| e.into_inner()).clone() else { return };
        if let Some(dir) = file.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Ok(json) = serde_json::to_string_pretty(list) {
            let tmp = file.with_extension("json.tmp");
            if std::fs::write(&tmp, json).is_ok() {
                let _ = std::fs::rename(&tmp, &file);
            }
        }
    }

    fn update(&self, f: impl FnOnce(&mut Vec<Entry>)) {
        let mut list = self.list.lock().unwrap_or_else(|e| e.into_inner());
        f(&mut list);
        list.sort_by(|a, b| b.opened_at.cmp(&a.opened_at));
        self.save(&list);
    }

    /// 볼트를 열었다: 목록 맨 앞으로. `cloned` 는 한 번 true 면 유지한다.
    pub fn touch(&self, path: &str, cloned: bool) {
        let path = normalize(path);
        self.update(|list| {
            // 맨 앞에 넣는다: 같은 초에 연 것끼리도 방금 연 것이 앞에 오도록 (정렬은 안정 정렬)
            let mut entry = match list.iter().position(|e| e.path == path) {
                Some(i) => list.remove(i),
                None => Entry { path, cloned: false, opened_at: 0 },
            };
            entry.opened_at = now();
            entry.cloned |= cloned;
            list.insert(0, entry);
        });
    }

    /// 목록에서만 지운다 (폴더는 그대로).
    pub fn remove(&self, path: &str) {
        let norm = normalize(path);
        self.update(|list| list.retain(|e| e.path != path && e.path != norm));
    }

    /// 마지막으로 연 볼트 (있는 폴더 중 가장 최근)
    pub fn last(&self) -> Option<String> {
        self.list.lock().unwrap_or_else(|e| e.into_inner()).iter().find(|e| Path::new(&e.path).is_dir()).map(|e| e.path.clone())
    }

    /// 목록의 볼트 경로 (최근 순)
    pub fn paths(&self) -> Vec<String> {
        self.list.lock().unwrap_or_else(|e| e.into_inner()).iter().map(|e| e.path.clone()).collect()
    }

    pub fn entries(&self, conns: &ConnState) -> Vec<VaultEntry> {
        let list = self.list.lock().unwrap_or_else(|e| e.into_inner()).clone();
        list.into_iter().map(|e| describe(e, conns)).collect()
    }
}

fn describe(e: Entry, conns: &ConnState) -> VaultEntry {
    let root = Path::new(&e.path);
    let exists = root.is_dir();
    let url = if exists { git::remote_url(root) } else { None };
    let (remote, ssh, account) = match &url {
        Some(url) => {
            let p = git::provider_for_url(url);
            let shown = match (&p.owner, &p.repo) {
                (Some(o), Some(r)) => format!("{}/{o}/{r}", p.host),
                _ => {
                    // GitHub 이 아닌 호스트: https 주소에서 스킴과 .git 만 뗀다
                    let s = p.https_url.trim_start_matches("https://").trim_start_matches("http://");
                    s.trim_end_matches('/').trim_end_matches(".git").to_string()
                }
            };
            let ssh = !url.trim().to_lowercase().starts_with("http");
            let account = conns.for_repo(root).map(|c| format!("{} · {}", c.login, c.host));
            (Some(if shown.is_empty() { url.clone() } else { shown }), ssh, account)
        }
        None => (None, false, None),
    };
    VaultEntry {
        name: root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| e.path.clone()),
        path: e.path,
        cloned: e.cloned,
        opened_at: e.opened_at,
        exists,
        remote,
        ssh,
        account,
    }
}

/// 복제할 폴더 상태: "missing"(없음), "empty"(빈 폴더 — 그대로 복제 가능), "exists"(파일이 있음)
pub fn path_state(path: &str) -> Result<&'static str, LeafError> {
    let p = Path::new(path);
    if !p.exists() {
        return Ok("missing");
    }
    if !p.is_dir() {
        return Ok("exists");
    }
    let mut it = std::fs::read_dir(p).map_err(|e| LeafError::new(ErrorKind::Io, e.to_string()))?;
    Ok(if it.next().is_none() { "empty" } else { "exists" })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn touch_remove_last_and_path_state() {
        let tmp = std::env::temp_dir().join(format!("leaf-recent-{}", std::process::id()));
        let a = tmp.join("a");
        let b = tmp.join("b");
        std::fs::create_dir_all(&a).unwrap();
        std::fs::create_dir_all(&b).unwrap();
        let file = tmp.join("vaults.json");
        let r = RecentState::default();
        r.load(file.clone());
        r.touch(a.to_str().unwrap(), true);
        // 같은 초 안에서도 순서가 정해지도록 시각을 직접 앞당긴다
        r.update(|l| l[0].opened_at -= 10);
        r.touch(&format!("{}/", b.to_str().unwrap()), false);
        let list = r.list.lock().unwrap().clone();
        assert_eq!(list.len(), 2);
        // 끝의 구분자를 떼고 실제 경로로 (Windows `\\?\` 접두어 없이), 최근 것이 앞
        assert_eq!(Path::new(&list[0].path), dunce::canonicalize(&b).unwrap(), "최근 것이 앞: {}", list[0].path);
        assert!(!list[0].path.starts_with(r"\\?\"), "{}", list[0].path);
        assert_eq!(r.last().as_deref(), Some(list[0].path.as_str()));
        // 다시 열어도 cloned 는 유지
        r.touch(a.to_str().unwrap(), false);
        let again = RecentState::default();
        again.load(file);
        let l2 = again.list.lock().unwrap().clone();
        assert!(Path::new(&l2[0].path).ends_with("a") && l2[0].cloned);
        again.remove(a.to_str().unwrap());
        assert_eq!(again.list.lock().unwrap().len(), 1);
        assert!(a.exists(), "목록에서 지워도 폴더는 그대로");

        assert_eq!(path_state(tmp.join("none").to_str().unwrap()).unwrap(), "missing");
        assert_eq!(path_state(a.to_str().unwrap()).unwrap(), "empty");
        assert_eq!(path_state(tmp.to_str().unwrap()).unwrap(), "exists");
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
