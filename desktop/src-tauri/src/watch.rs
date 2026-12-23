//! 볼트 파일 감시. 외부에서 파일이 바뀌면(편집기, git pull 등) 프런트에 `vault-changed` 이벤트를 보낸다.

use notify::{recommended_watcher, RecommendedWatcher, RecursiveMode, Watcher};
use serde::Serialize;
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};
use std::sync::mpsc;
use std::sync::Mutex;
use std::time::Duration;
use tauri::{AppHandle, Emitter};

#[derive(Default)]
pub struct WatchState(Mutex<Option<RecommendedWatcher>>);

#[derive(Serialize, Clone)]
struct Changed {
    /// 변경된 파일의 볼트 상대 경로 ("/" 구분, .git 내부 제외)
    paths: Vec<String>,
    /// .git 안쪽이 바뀌었는가 (커밋, fetch 등 → git 상태 갱신)
    git: bool,
}

impl WatchState {
    /// 새 볼트 루트를 감시한다. 이전 감시는 멈춘다.
    pub fn start(&self, app: AppHandle, root: PathBuf) {
        let (tx, rx) = mpsc::channel::<notify::Event>();
        let watcher = recommended_watcher(move |res: notify::Result<notify::Event>| {
            if let Ok(ev) = res {
                let _ = tx.send(ev);
            }
        });
        let Ok(mut watcher) = watcher else { return };
        if watcher.watch(&root, RecursiveMode::Recursive).is_err() {
            return;
        }
        *self.0.lock().unwrap() = Some(watcher); // 이전 watcher가 drop되면 채널이 닫혀 스레드가 끝난다

        // 이벤트 경로는 실제 경로로 올 수 있다 (macOS /tmp → /private/tmp, 심볼릭 링크). 두 루트 모두와 비교한다.
        let real_root = dunce::canonicalize(&root).unwrap_or_else(|_| root.clone());
        std::thread::spawn(move || {
            while let Ok(first) = rx.recv() {
                // 짧은 시간 동안 모아서 한 번에 알린다 (저장·pull은 이벤트가 연달아 온다)
                let mut events = vec![first];
                while let Ok(ev) = rx.recv_timeout(Duration::from_millis(300)) {
                    events.push(ev);
                }
                let mut paths = BTreeSet::new();
                let mut git = false;
                for p in events.iter().flat_map(|e| e.paths.iter()) {
                    match rel(&root, p).or_else(|| rel(&real_root, p)) {
                        Some(r) if r == ".git" || r.starts_with(".git/") => git = true,
                        Some(r) if !r.split('/').any(|s| s.starts_with('.')) => {
                            paths.insert(r);
                        }
                        _ => {}
                    }
                }
                if !paths.is_empty() || git {
                    let _ = app.emit("vault-changed", Changed { paths: paths.into_iter().collect(), git });
                }
            }
        });
    }
}

fn rel(root: &Path, p: &Path) -> Option<String> {
    // 볼트 상대 경로는 OS와 상관없이 "/" 로 잇는다 (core·프런트와 같은 기준)
    p.strip_prefix(root).ok().map(|r| r.to_string_lossy().replace('\\', "/"))
}
