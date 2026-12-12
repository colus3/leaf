//! 새 문서·새 폴더 만들기와 이름 규칙.
//! 규칙은 `core/README.md` 의 "새 문서" (iOS 도 같은 규칙을 Swift 로 따른다).

use super::moves::{actual_rel, clean_segments};
use super::norm_key;
use crate::error::{ErrorKind, LeafError, Result};
use std::collections::HashSet;
use std::fs;
use std::io::{ErrorKind as IoKind, Write};
use std::path::{Path, PathBuf};
use unicode_normalization::UnicodeNormalization;

/// 파일 이름 최대 길이 (UTF-8 바이트, 대부분의 파일시스템 한도)
const MAX_NAME_BYTES: usize = 255;
/// 제안 이름 기본값
const NEW_DOCUMENT: &str = "새 문서";
const NEW_FOLDER: &str = "새 폴더";

fn invalid(msg: String) -> LeafError {
    LeafError::new(ErrorKind::InvalidPath, msg)
}

/// Windows 예약 이름 (대소문자 무시, 첫 `.` 앞부분 기준: `con.md`, `NUL.tar.gz` 도 예약)
fn is_windows_reserved(name: &str) -> bool {
    let base = name.split('.').next().unwrap_or(name).trim_end_matches(' ').to_uppercase();
    match base.as_str() {
        "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$" => true,
        _ => {
            let (head, tail) = base.split_at(base.len().min(3));
            (head == "COM" || head == "LPT") && matches!(tail, "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9" | "¹" | "²" | "³")
        }
    }
}

/// 앞뒤 공백을 자르고 NFC 로 바꾼 뒤 문서·폴더 이름 공통 규칙을 검사한다.
fn clean_name(raw: &str) -> Result<String> {
    let name: String = raw.trim().nfc().collect();
    if name.is_empty() {
        return Err(invalid("이름이 비어 있음".into()));
    }
    if name.contains(['/', '\\']) {
        return Err(invalid(format!("이름에 / 나 \\ 를 쓸 수 없음: {name}")));
    }
    if name.chars().any(char::is_control) {
        return Err(invalid("이름에 제어 문자를 쓸 수 없음".into()));
    }
    if name.starts_with('.') {
        return Err(invalid(format!("이름은 . 으로 시작할 수 없음: {name}")));
    }
    if let Some(c) = name.chars().find(|c| ":*?\"<>|".contains(*c)) {
        return Err(invalid(format!("이름에 {c} 를 쓸 수 없음: {name}")));
    }
    if name.ends_with(['.', ' ']) {
        return Err(invalid(format!("이름은 점이나 공백으로 끝날 수 없음: {name}")));
    }
    if is_windows_reserved(&name) {
        return Err(invalid(format!("Windows 예약 이름이라 쓸 수 없음: {name}")));
    }
    Ok(name)
}

fn check_len(name: &str) -> Result<()> {
    if name.len() > MAX_NAME_BYTES {
        return Err(invalid(format!("이름이 너무 김: {}바이트 (최대 {MAX_NAME_BYTES})", name.len())));
    }
    Ok(())
}

/// 대소문자 무시하고 `.md`·`.markdown` 으로 끝나는지
fn has_md_ext(name: &str) -> bool {
    let l = name.to_lowercase();
    l.ends_with(".md") || l.ends_with(".markdown")
}

/// 문서 이름 → 실제 파일 이름 (NFC, `.md` 붙임). 규칙에 맞지 않으면 `InvalidPath`.
/// 새 문서는 항상 markdown 이다: `.md`·`.markdown` 으로 끝나면 그대로, 아니면 `.md` 를 붙인다 (`a.txt` → `a.txt.md`).
/// 앱이 입력 중에 미리 검사할 때도 쓴다.
pub fn document_file_name(name: &str) -> Result<String> {
    let name = clean_name(name)?;
    let file = if has_md_ext(&name) { name } else { format!("{name}.md") };
    check_len(&file)?;
    Ok(file)
}

/// 폴더 이름 → 실제 폴더 이름 (NFC). 규칙에 맞지 않으면 `InvalidPath`.
pub fn folder_name(name: &str) -> Result<String> {
    let name = clean_name(name)?;
    check_len(&name)?;
    Ok(name)
}

/// 대상 폴더를 찾는다: (디스크의 실제 상대경로, 절대경로). 없거나, 파일이거나, 볼트 밖이면 `InvalidPath`.
fn target_dir(root: &Path, dir_rel: &str) -> Result<(String, PathBuf)> {
    if !root.is_dir() {
        return Err(invalid(format!("볼트 폴더가 아님: {}", root.display())));
    }
    let segs = clean_segments(dir_rel)?;
    let rel = actual_rel(root, &segs).ok_or_else(|| invalid(format!("폴더가 없음: {dir_rel}")))?;
    let abs = root.join(&rel);
    if !abs.is_dir() {
        return Err(invalid(format!("폴더가 아님: {dir_rel}")));
    }
    // 심볼릭 링크로 볼트 밖을 가리키는 폴더 차단
    if !abs.canonicalize()?.starts_with(root.canonicalize()?) {
        return Err(invalid(format!("볼트 밖 경로: {dir_rel}")));
    }
    Ok((rel, abs))
}

/// 폴더 안 항목 이름 키(NFC+소문자) 모음. 읽지 못하면 빈 모음.
fn entry_keys(dir: &Path) -> HashSet<String> {
    fs::read_dir(dir)
        .map(|it| it.filter_map(|e| e.ok()).map(|e| norm_key(&e.file_name().to_string_lossy())).collect())
        .unwrap_or_default()
}

fn join_rel(dir: &str, name: &str) -> String {
    if dir.is_empty() {
        name.to_string()
    } else {
        format!("{dir}/{name}")
    }
}

fn already_exists(rel: String) -> LeafError {
    LeafError::new(ErrorKind::AlreadyExists, format!("같은 이름이 이미 있음: {rel}")).with_files(vec![rel])
}

/// 이름 검사 + 대상 폴더 확인 + 중복 검사. (새 상대경로, 절대경로)
fn prepare(root: &Path, dir_rel: &str, file_name: &str) -> Result<(String, PathBuf)> {
    let (dir, abs_dir) = target_dir(root, dir_rel)?;
    let rel = join_rel(&dir, file_name);
    if entry_keys(&abs_dir).contains(&norm_key(file_name)) {
        return Err(already_exists(rel));
    }
    Ok((rel, abs_dir.join(file_name)))
}

/// 볼트 안 폴더 `dir_rel`(`""` = 루트)에 새 markdown 문서를 만들고 새 상대경로를 돌려준다.
/// 내용은 `# <확장자 뺀 이름>\n\n`. git 커밋은 하지 않는다. 호출자가 `Vault::refresh()` 할 것.
pub fn create_document(vault_root: impl AsRef<Path>, dir_rel: &str, name: &str) -> Result<String> {
    let file = document_file_name(name)?;
    let (rel, abs) = prepare(vault_root.as_ref(), dir_rel, &file)?;
    let title = super::strip_ext(&file);
    let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&abs).map_err(|e| {
        if e.kind() == IoKind::AlreadyExists {
            already_exists(rel.clone())
        } else {
            e.into()
        }
    })?;
    f.write_all(format!("# {title}\n\n").as_bytes())?;
    Ok(rel)
}

/// 볼트 안 폴더 `parent_rel`(`""` = 루트)에 빈 폴더를 만들고 새 상대경로를 돌려준다.
pub fn create_folder(vault_root: impl AsRef<Path>, parent_rel: &str, name: &str) -> Result<String> {
    let dir = folder_name(name)?;
    let (rel, abs) = prepare(vault_root.as_ref(), parent_rel, &dir)?;
    fs::create_dir(&abs).map_err(|e| if e.kind() == IoKind::AlreadyExists { already_exists(rel.clone()) } else { e.into() })?;
    Ok(rel)
}

/// `base`, `base 2`, `base 3` … 중 `file(후보)` 가 폴더에 없는 첫 이름
fn suggest(vault_root: &Path, dir_rel: &str, base: &str, file: impl Fn(&str) -> String) -> String {
    let keys = target_dir(vault_root, dir_rel).map(|(_, abs)| entry_keys(&abs)).unwrap_or_default();
    (1..)
        .map(|n| if n == 1 { base.to_string() } else { format!("{base} {n}") })
        .find(|cand| !keys.contains(&norm_key(&file(cand))))
        .expect("무한 반복자")
}

/// 새 문서 이름 제안: "새 문서", "새 문서 2", "새 문서 3" … 중 `<이름>.md` 가 폴더에 없는 첫 이름 (확장자 없이).
/// 폴더가 없거나 잘못된 경로면 "새 문서".
pub fn suggest_document_name(vault_root: impl AsRef<Path>, dir_rel: &str) -> String {
    suggest(vault_root.as_ref(), dir_rel, NEW_DOCUMENT, |c| format!("{c}.md"))
}

/// 새 폴더 이름 제안: "새 폴더", "새 폴더 2" … 중 폴더에 없는 첫 이름.
pub fn suggest_folder_name(vault_root: impl AsRef<Path>, parent_rel: &str) -> String {
    suggest(vault_root.as_ref(), parent_rel, NEW_FOLDER, |c| c.to_string())
}
