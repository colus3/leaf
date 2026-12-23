//! 앱 안에서 보여 줄 수 없는 파일(xlsx, pptx, hwp …)을 OS 기본 앱으로 연다.
//!
//! JS에 `opener:allow-open-path` 권한을 넓게 주지 않고, 볼트 상대 경로만 받아 여기서 검사한 뒤 연다.
//! 볼트 밖(`..`, 절대 경로)은 core `abs_path`가 거절하고, `.git` 안쪽은 여기서 거절한다.

use crate::scheme::{kind_of, Kind};
use crate::vault::VaultState;
use leaf_core::{ErrorKind, LeafError};
use serde::Serialize;
use std::path::{Path, PathBuf};

type Res<T> = Result<T, LeafError>;

#[derive(Serialize)]
pub struct ExternalInfo {
    /// 기본 앱으로 열어야 하는 파일인가 (앱 안에서 렌더링하지 않음)
    pub external: bool,
    /// 파일 종류: "excel" | "powerpoint" | "word" | "other"
    pub family: &'static str,
    /// 안내 문구에 쓸 앱 이름 ("Excel" 등). 그 앱이 있는지 모르면 None ("기본 앱")
    pub app: Option<&'static str>,
}

/// 확장자로 본 Office 종류
fn family_of(path: &Path) -> &'static str {
    let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "xlsx" | "xls" | "xlsm" | "xlsb" | "xltx" | "xltm" => "excel",
        "pptx" | "ppt" | "pptm" | "ppsx" | "potx" => "powerpoint",
        "docx" | "doc" | "docm" | "dotx" | "rtf" => "word",
        _ => "other",
    }
}

/// 안내 문구의 앱 이름. macOS는 Office가 설치돼 있을 때만 이름을 쓴다 (없으면 Numbers·Keynote 등이 열릴 수 있다).
fn app_name(family: &str) -> Option<&'static str> {
    let (name, _bundle) = match family {
        "excel" => ("Excel", "Microsoft Excel.app"),
        "powerpoint" => ("PowerPoint", "Microsoft PowerPoint.app"),
        "word" => ("Word", "Microsoft Word.app"),
        _ => return None,
    };
    #[cfg(target_os = "macos")]
    {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        let installed = [PathBuf::from("/Applications"), home.join("Applications")].iter().any(|d| d.join(_bundle).exists());
        if !installed {
            return None;
        }
    }
    Some(name)
}

/// 볼트 상대 경로 → 실제 경로. `.git` 안쪽은 거절한다.
fn checked_path(state: &VaultState, rel: &str) -> Res<PathBuf> {
    if rel.split(['/', '\\']).any(|s| s.eq_ignore_ascii_case(".git")) {
        return Err(LeafError::new(ErrorKind::InvalidPath, format!("열 수 없는 경로: {rel}")));
    }
    let guard = state.lock();
    let vault = guard.as_ref().ok_or_else(|| LeafError::new(ErrorKind::InvalidPath, "열린 볼트가 없습니다"))?;
    let abs = vault.abs_path(rel)?;
    // 심볼릭 링크로 볼트 밖을 가리키는 경우도 막는다
    let root = dunce::canonicalize(vault.root())?;
    let real = dunce::canonicalize(&abs).map_err(|_| LeafError::new(ErrorKind::InvalidPath, format!("파일이 없습니다: {rel}")))?;
    if !real.starts_with(&root) {
        return Err(LeafError::new(ErrorKind::InvalidPath, format!("볼트 밖 경로: {rel}")));
    }
    Ok(abs)
}

pub fn info(state: &VaultState, rel: &str) -> Res<ExternalInfo> {
    let abs = checked_path(state, rel)?;
    let family = family_of(&abs);
    Ok(ExternalInfo {
        external: !abs.is_dir() && matches!(kind_of(&abs), Kind::External),
        family,
        app: app_name(family),
    })
}

/// OS 기본 앱으로 연다 (macOS `open`, Windows ShellExecute). 연결된 앱이 없으면 이유를 돌려준다.
pub fn open(state: &VaultState, rel: &str) -> Res<()> {
    let abs = checked_path(state, rel)?;
    open_path(&abs)
}

/// 파일 관리자(Finder, 탐색기)에서 이 파일을 선택해 보여 준다.
pub fn reveal(state: &VaultState, rel: &str) -> Res<()> {
    let abs = checked_path(state, rel)?;
    tauri_plugin_opener::reveal_item_in_dir(&abs).map_err(|e| LeafError::new(ErrorKind::Io, e.to_string()))
}

#[cfg(target_os = "macos")]
pub(crate) fn open_path(abs: &Path) -> Res<()> {
    // opener 플러그인은 `open`을 분리 실행해 실패(연결된 앱 없음)를 알 수 없다. 끝날 때까지 기다려 결과를 본다.
    let out = std::process::Command::new("/usr/bin/open")
        .arg(abs)
        .output()
        .map_err(|e| LeafError::new(ErrorKind::Io, format!("open 실행 실패: {e}")))?;
    if out.status.success() {
        return Ok(());
    }
    let detail = String::from_utf8_lossy(&out.stderr).trim().to_string();
    let msg = if detail.contains("No application knows how to open") || detail.contains("kLSApplicationNotFoundErr") {
        "이 파일을 열 수 있는 앱이 없습니다.".to_string()
    } else if detail.is_empty() {
        "기본 앱으로 열지 못했습니다.".to_string()
    } else {
        format!("기본 앱으로 열지 못했습니다: {detail}")
    };
    Err(LeafError::new(ErrorKind::Io, msg))
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn open_path(abs: &Path) -> Res<()> {
    // Windows: ShellExecuteW 결과(연결된 앱 없음 등)가 그대로 오류로 온다.
    tauri_plugin_opener::open_path(abs, None::<&str>)
        .map_err(|e| LeafError::new(ErrorKind::Io, format!("기본 앱으로 열지 못했습니다: {e}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn office_family() {
        assert_eq!(family_of(Path::new("a/표.XLSX")), "excel");
        assert_eq!(family_of(Path::new("발표.ppt")), "powerpoint");
        assert_eq!(family_of(Path::new("x.docx")), "word");
        assert_eq!(family_of(Path::new("x.hwp")), "other");
    }

    #[test]
    fn kinds() {
        let dir = std::env::temp_dir().join(format!("leaf-ext-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let bin = dir.join("a.xlsx");
        std::fs::write(&bin, b"PK\x03\x04\x00\x00binary").unwrap();
        let hwp = dir.join("b.hwp");
        std::fs::write(&hwp, [0xD0, 0xCF, 0x11, 0xE0, 0, 1]).unwrap();
        let ini = dir.join("c.ini");
        std::fs::write(&ini, "a = 1\n한글\n").unwrap();
        let noext = dir.join("Makefile");
        std::fs::write(&noext, "all:\n\techo hi\n").unwrap();
        assert!(matches!(kind_of(&bin), Kind::External));
        assert!(matches!(kind_of(&hwp), Kind::External));
        assert!(matches!(kind_of(&ini), Kind::Code(None)));
        assert!(matches!(kind_of(&noext), Kind::Code(None)));
        assert!(matches!(kind_of(Path::new("x.csv")), Kind::Code(Some(_))));
        assert!(matches!(kind_of(Path::new("x.pdf")), Kind::Inline));
        std::fs::remove_dir_all(&dir).ok();
    }
}
