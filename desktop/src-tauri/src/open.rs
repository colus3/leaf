//! 바깥에서 들어온 파일·폴더 열기: 창에 끌어다 놓기, Dock 아이콘에 놓기·"다음으로 열기"(macOS `RunEvent::Opened`),
//! 실행 인자(Windows "연결 프로그램", 탐색기에서 아이콘에 놓기, 두 번째 실행은 single-instance가 넘겨 준다).
//!
//! 경로는 항상 Rust가 OS 이벤트에서 받아 `pending` 에 쌓고 프런트에 `open-request` 를 알린다.
//! 프런트는 `take_open_request` 로 가져가며, 무엇을 할지(볼트 열기, 문서 열기, 단독 보기, 기본 앱)는 여기서 정한다.
//! 앱이 꺼진 상태에서 열린 경우에도 경로가 `pending` 에 남아 있으므로 프런트가 시작할 때 가져간다.
//!
//! 볼트 밖 파일의 단독 보기(읽기 전용)는 `loose` 에 기억한 파일 **하나**만 `<origin>/loose/<파일 이름>` 으로 제공한다.
//! 같은 폴더(와 그 아래)의 이미지·CSS·JS·글꼴만 함께 제공해서 md의 상대 이미지와 HTML의 자원이 보이게 한다 (scheme.rs).

use crate::recent::RecentState;
use crate::scheme::{kind_of, Kind};
use crate::vault::VaultState;
use leaf_core::{ErrorKind, LeafError};
use serde::Serialize;
use std::path::{Component, Path, PathBuf};
use std::sync::Mutex;
use tauri::{AppHandle, Emitter, Manager, Runtime};

type Res<T> = Result<T, LeafError>;

/// URL 경로 한 조각으로 쓸 때 퍼센트 인코딩할 문자 (영숫자와 `-._~` 는 그대로)
const SEGMENT: &percent_encoding::AsciiSet = &percent_encoding::NON_ALPHANUMERIC.remove(b'-').remove(b'.').remove(b'_').remove(b'~');

#[derive(Default)]
pub struct OpenState {
    /// 아직 프런트가 가져가지 않은 경로 (가장 최근 요청만 남긴다)
    pending: Mutex<Vec<PathBuf>>,
    /// 단독 보기 중인 볼트 밖 파일 (절대 경로, canonical)
    loose: Mutex<Option<PathBuf>>,
}

/// 프런트가 할 일
#[derive(Serialize, Debug, PartialEq)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum OpenAction {
    /// 이 폴더를 볼트로 연다 (git 저장소가 아니어도 "폴더 열기"와 같다)
    Vault { root: String },
    /// 볼트 `root` 의 문서 `path`(볼트 상대, "/" 구분)를 연다. 지금 볼트가 아니면 바꾼다.
    Document { root: String, path: String },
    /// 볼트 밖 파일을 읽기 전용으로 보여 준다. `url_path` 는 `<origin>` 뒤에 붙일 경로 (`/loose/<이름>`)
    Loose { name: String, file: String, dir: String, url_path: String, markdown: bool },
    /// 앱 안에서 보여 줄 수 없는 볼트 밖 파일 (Office 등) — 이미 기본 앱으로 열었다
    External { name: String },
}

impl OpenState {
    /// OS에서 받은 경로를 맡겨 두고 프런트에 알린다. 창도 앞으로 가져온다.
    pub fn push<R: Runtime>(&self, app: &AppHandle<R>, paths: Vec<PathBuf>) {
        let paths: Vec<PathBuf> = paths.into_iter().filter(|p| p.exists()).collect();
        if paths.is_empty() {
            return;
        }
        *self.pending.lock().unwrap_or_else(|e| e.into_inner()) = paths;
        if let Some(w) = app.get_webview_window("main") {
            let _ = w.unminimize();
            let _ = w.set_focus();
        }
        let _ = app.emit("open-request", ());
    }

    fn take(&self) -> Vec<PathBuf> {
        std::mem::take(&mut *self.pending.lock().unwrap_or_else(|e| e.into_inner()))
    }

    /// 단독 보기 중인 파일
    pub fn loose(&self) -> Option<PathBuf> {
        self.loose.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn set_loose(&self, file: Option<PathBuf>) {
        *self.loose.lock().unwrap_or_else(|e| e.into_inner()) = file;
    }
}

/// 실행 인자에서 열 경로를 고른다 (`-` 로 시작하는 옵션, macOS `-psn_…` 제외). 상대 경로는 `cwd` 기준.
pub fn paths_from_args(args: impl IntoIterator<Item = String>, cwd: &Path) -> Vec<PathBuf> {
    args.into_iter()
        .skip(1)
        .filter(|a| !a.starts_with('-') && !a.is_empty())
        .map(|a| {
            let p = PathBuf::from(&a);
            if p.is_absolute() { p } else { cwd.join(p) }
        })
        .filter(|p| p.exists())
        .collect()
}

/// 여러 개면 첫 번째만: 폴더가 있으면 첫 폴더, 없으면 첫 파일.
fn pick(paths: &[PathBuf]) -> Option<&PathBuf> {
    paths.iter().find(|p| p.is_dir()).or_else(|| paths.first())
}

/// `file` 이 `root` 안에 있으면 볼트 상대 경로 ("/" 구분). `.git` 안쪽은 볼트 문서로 보지 않는다.
fn rel_in(root: &Path, file: &Path) -> Option<String> {
    let root = dunce::canonicalize(root).ok()?;
    let rest = file.strip_prefix(&root).ok()?;
    let mut parts = Vec::new();
    for c in rest.components() {
        match c {
            Component::Normal(s) => parts.push(s.to_string_lossy().into_owned()),
            _ => return None,
        }
    }
    if parts.is_empty() || parts.iter().any(|s| s.eq_ignore_ascii_case(".git")) {
        return None;
    }
    Some(parts.join("/"))
}

/// 기본 앱으로 열면 프로그램이 실행되는 파일은 거절한다 (볼트 밖 파일을 기본 앱으로 열 때).
fn is_executable(file: &Path) -> bool {
    let ext = file.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    matches!(
        ext.as_str(),
        "app" | "exe" | "com" | "bat" | "cmd" | "msi" | "msix" | "ps1" | "vbs" | "vbe" | "js" | "jse" | "wsf" | "wsh" | "scr" | "pif"
            | "lnk" | "reg" | "cpl" | "hta" | "jar" | "command" | "tool" | "sh" | "zsh" | "bash" | "csh" | "scpt" | "applescript"
            | "workflow" | "pkg" | "mpkg" | "dmg" | "terminal" | "url" | "webloc" | "inetloc" | "fileloc"
    )
}

/// 경로 하나를 어떻게 열지 정한다. 볼트 밖 Office 등은 여기서 기본 앱으로 연다.
fn classify(open: &OpenState, vault: &VaultState, recent: &RecentState, path: &Path) -> Res<OpenAction> {
    let real = dunce::canonicalize(path).map_err(|_| LeafError::new(ErrorKind::InvalidPath, format!("찾을 수 없습니다: {}", path.display())))?;
    if real.is_dir() {
        return Ok(OpenAction::Vault { root: real.to_string_lossy().into_owned() });
    }
    // 1) 열린 볼트 안
    let current = vault.lock().as_ref().map(|v| v.root().to_path_buf());
    if let Some(root) = current {
        if let Some(rel) = rel_in(&root, &real) {
            return Ok(OpenAction::Document { root: root.to_string_lossy().into_owned(), path: rel });
        }
    }
    // 2) 최근 볼트 중 하나 (겹치면 가장 깊은 볼트)
    let mut best: Option<(usize, String, String)> = None;
    for root in recent.paths() {
        let r = Path::new(&root);
        if !r.is_dir() {
            continue;
        }
        if let Some(rel) = rel_in(r, &real) {
            let depth = r.components().count();
            if best.as_ref().is_none_or(|(d, _, _)| depth > *d) {
                best = Some((depth, root, rel));
            }
        }
    }
    if let Some((_, root, path)) = best {
        return Ok(OpenAction::Document { root, path });
    }
    // 3) 어느 볼트에도 없음
    let name = real.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    match kind_of(&real) {
        Kind::External => {
            if is_executable(&real) {
                return Err(LeafError::new(ErrorKind::InvalidPath, format!("{name}: 프로그램 파일은 열지 않습니다.")));
            }
            crate::external::open_path(&real)?;
            Ok(OpenAction::External { name })
        }
        kind => {
            let markdown = matches!(kind, Kind::Markdown);
            let dir = real.parent().map(|d| d.to_string_lossy().into_owned()).unwrap_or_default();
            let url_path = format!("/loose/{}", percent_encoding::utf8_percent_encode(&name, SEGMENT));
            open.set_loose(Some(real.clone()));
            Ok(OpenAction::Loose { name, file: real.to_string_lossy().into_owned(), dir, url_path, markdown })
        }
    }
}

/// 맡겨 둔 경로를 가져가 할 일을 돌려준다. 없으면 None.
pub fn take_request(app: &AppHandle) -> Res<Option<OpenAction>> {
    let paths = app.state::<OpenState>().take();
    let Some(path) = pick(&paths) else { return Ok(None) };
    classify(&app.state::<OpenState>(), &app.state::<VaultState>(), &app.state::<RecentState>(), path).map(Some)
}

/// 단독 보기 문서 안의 링크(`/loose/` 뒤 상대 경로)를 따라간다. 그 파일의 폴더 안쪽만 허용한다.
/// 확장자가 없으면 `.md` 를 붙여 본다 (`[[문서]]`).
pub fn follow(app: &AppHandle, rel: &str) -> Res<OpenAction> {
    let open = app.state::<OpenState>();
    let deny = || LeafError::new(ErrorKind::InvalidPath, format!("볼트 밖 파일에서는 그 폴더 바깥을 열 수 없습니다: {rel}"));
    let file = open.loose().ok_or_else(deny)?;
    let mut target = loose_asset_path(&file, rel).ok_or_else(deny)?;
    if !target.exists() {
        // `[[문서]]`·`[[문서.v2]]` 처럼 확장자를 생략한 위키링크
        target = loose_asset_path(&file, &format!("{rel}.md")).ok_or_else(deny)?;
    }
    if !target.exists() {
        return Err(LeafError::new(ErrorKind::InvalidPath, format!("문서를 찾을 수 없습니다: {rel}")));
    }
    classify(&open, &app.state::<VaultState>(), &app.state::<RecentState>(), &target)
}

/// 단독 보기를 끝낸다 (볼트 문서로 돌아가면 프런트가 부른다).
pub fn close_loose(app: &AppHandle) {
    app.state::<OpenState>().set_loose(None);
}

/// 단독 보기 파일의 폴더 기준 상대 경로 → 실제 경로. `..`·절대 경로·심볼릭 링크로 폴더 밖을 가리키면 None.
pub fn loose_asset_path(file: &Path, rel: &str) -> Option<PathBuf> {
    let dir = file.parent()?;
    let mut out = dir.to_path_buf();
    for c in Path::new(rel.trim_start_matches('/')).components() {
        match c {
            Component::Normal(s) => out.push(s),
            Component::CurDir => {}
            _ => return None,
        }
    }
    if out == dir {
        return None;
    }
    // 아직 없는 파일(확장자 붙이기 전)은 canonicalize 할 수 없으므로 있는 경우만 검사한다
    if let Ok(real) = dunce::canonicalize(&out) {
        if !real.starts_with(dir) || real.components().any(|c| c.as_os_str().eq_ignore_ascii_case(".git")) {
            return None;
        }
        return Some(real);
    }
    Some(out)
}

/// 단독 보기에서 문서와 함께 제공해도 되는 자원 (이미지·PDF·CSS·JS·글꼴)
pub fn is_loose_asset(file: &Path) -> bool {
    let ext = file.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    matches!(
        ext.as_str(),
        "pdf" | "png" | "jpg" | "jpeg" | "gif" | "svg" | "webp" | "bmp" | "ico" | "avif" | "css" | "js" | "mjs" | "woff" | "woff2" | "ttf" | "otf"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("leaf-open-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        dunce::canonicalize(&d).unwrap()
    }

    #[test]
    fn classify_rules() {
        let base = tmp("classify");
        let vault_dir = base.join("vault");
        let other = base.join("other");
        let outside = base.join("outside");
        for d in [&vault_dir, &other.join("sub"), &outside, &vault_dir.join(".git")] {
            std::fs::create_dir_all(d).unwrap();
        }
        std::fs::write(vault_dir.join("a.md"), "# A").unwrap();
        std::fs::write(vault_dir.join(".git/config"), "x").unwrap();
        std::fs::write(other.join("sub/b.md"), "# B").unwrap();
        std::fs::write(outside.join("c.md"), "# C").unwrap();
        std::fs::write(outside.join("d.xlsx"), b"PK\x03\x04\x00bin").unwrap();
        std::fs::write(outside.join("run.exe"), b"MZ\x00\x01").unwrap();

        let open = OpenState::default();
        let vault = VaultState::default();
        vault.open(vault_dir.to_str().unwrap()).unwrap();
        let recent = RecentState::default();
        recent.load(base.join("vaults.json"));
        recent.touch(other.to_str().unwrap(), false);

        // 폴더 → 볼트
        assert!(matches!(classify(&open, &vault, &recent, &outside).unwrap(), OpenAction::Vault { .. }));
        // 열린 볼트 안
        assert_eq!(
            classify(&open, &vault, &recent, &vault_dir.join("a.md")).unwrap(),
            OpenAction::Document { root: vault_dir.to_string_lossy().into_owned(), path: "a.md".into() }
        );
        // 최근 볼트 안
        assert_eq!(
            classify(&open, &vault, &recent, &other.join("sub/b.md")).unwrap(),
            OpenAction::Document { root: other.to_string_lossy().into_owned(), path: "sub/b.md".into() }
        );
        // 볼트 밖 md → 단독 보기
        match classify(&open, &vault, &recent, &outside.join("c.md")).unwrap() {
            OpenAction::Loose { name, url_path, markdown, .. } => {
                assert_eq!(name, "c.md");
                assert_eq!(url_path, "/loose/c.md");
                assert!(markdown);
            }
            a => panic!("{a:?}"),
        }
        assert_eq!(open.loose().unwrap(), outside.join("c.md"));
        // .git 안쪽은 볼트 문서로 보지 않는다 (단독 보기)
        assert!(matches!(classify(&open, &vault, &recent, &vault_dir.join(".git/config")).unwrap(), OpenAction::Loose { .. }));
        // 프로그램 파일은 기본 앱으로 열지 않는다
        assert!(classify(&open, &vault, &recent, &outside.join("run.exe")).is_err());
        // 폴더 우선
        let dropped = [outside.join("c.md"), other.clone()];
        assert_eq!(pick(&dropped).unwrap(), &other);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn loose_assets_stay_in_folder() {
        let base = tmp("assets");
        std::fs::create_dir_all(base.join("doc/img")).unwrap();
        std::fs::write(base.join("doc/a.md"), "x").unwrap();
        std::fs::write(base.join("doc/img/p.png"), "x").unwrap();
        std::fs::write(base.join("secret.png"), "x").unwrap();
        let file = base.join("doc/a.md");
        assert_eq!(loose_asset_path(&file, "img/p.png").unwrap(), base.join("doc/img/p.png"));
        assert!(loose_asset_path(&file, "../secret.png").is_none());
        assert!(loose_asset_path(&file, "/etc/passwd").map_or(true, |p| p.starts_with(base.join("doc"))));
        assert!(is_loose_asset(Path::new("x.PNG")) && !is_loose_asset(Path::new("x.md")) && !is_loose_asset(Path::new("x.txt")));
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(base.join("secret.png"), base.join("doc/link.png")).unwrap();
            assert!(loose_asset_path(&file, "link.png").is_none(), "심볼릭 링크로 폴더 밖");
        }
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn args() {
        let base = tmp("args");
        std::fs::write(base.join("a.md"), "x").unwrap();
        let got = paths_from_args(["leaf".into(), "-psn_0_1".into(), "a.md".into(), "없음.md".into()], &base);
        assert_eq!(got, vec![base.join("a.md")]);
        let _ = std::fs::remove_dir_all(&base);
    }
}
