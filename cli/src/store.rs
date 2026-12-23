//! CLI 의 연결 저장소.
//! - 연결 정보(비밀 아님)와 등록한 저장소: `<설정 폴더>/connections.json`
//! - 토큰(`TokenSet` JSON): OS 보안 저장소 (macOS Keychain, Windows 자격 증명 관리자, Linux secret-service).
//!   보안 저장소를 쓸 수 없으면(헤드리스 Linux 등) `<설정 폴더>/tokens.json` (권한 600) 에 둔다.
//! - 설정 폴더: `LEAF_CONFIG_DIR`, 아니면 Windows `%APPDATA%\leaf`, 그 밖 `$XDG_CONFIG_HOME/leaf` 또는 `~/.config/leaf`.
//! - `LEAF_TOKEN_STORE=file` 이면 보안 저장소를 쓰지 않고 파일만 쓴다 (테스트·CI).

use leaf_core::{Connection, TokenSet};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

const KEYRING_SERVICE: &str = "leaf";

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct Store {
    #[serde(default)]
    pub connections: Vec<Connection>,
    /// `leaf repo add` 로 등록한 로컬 저장소
    #[serde(default)]
    pub repos: Vec<RepoEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RepoEntry {
    /// 절대경로
    pub path: String,
    pub url: String,
    /// 쓰는 연결 id (없으면 자격 증명 없이)
    pub connection: Option<String>,
}

pub fn config_dir() -> PathBuf {
    if let Some(d) = std::env::var_os("LEAF_CONFIG_DIR").filter(|d| !d.is_empty()) {
        return PathBuf::from(d);
    }
    if cfg!(windows) {
        if let Some(d) = std::env::var_os("APPDATA") {
            return PathBuf::from(d).join("leaf");
        }
    }
    if let Some(d) = std::env::var_os("XDG_CONFIG_HOME").filter(|d| !d.is_empty()) {
        return PathBuf::from(d).join("leaf");
    }
    let home = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")).map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    home.join(".config").join("leaf")
}

/// `std::fs::canonicalize` 와 같지만 Windows 에서 `\\?\C:\...` 대신 보통 경로 `C:\...` 를 돌려준다
/// (사용자에게 보여 주거나 설정에 저장하는 경로용. `dunce` 와 같은 규칙을 외부 크레이트 없이).
/// `\\?\` 를 떼면 의미가 달라지는 경로(260자 초과, 예약 이름, 끝의 점·공백 등)는 그대로 둔다.
pub fn canonicalize(p: &Path) -> std::io::Result<PathBuf> {
    let c = std::fs::canonicalize(p)?;
    Ok(simplify_verbatim(c))
}

fn simplify_verbatim(p: PathBuf) -> PathBuf {
    if cfg!(windows) {
        if let Some(plain) = strip_verbatim(&p.to_string_lossy()) {
            return PathBuf::from(plain);
        }
    }
    p
}

/// `\\?\C:\...` → `C:\...`, `\\?\UNC\서버\공유` → `\\서버\공유`. 떼면 안 되는 경로는 None.
fn strip_verbatim(s: &str) -> Option<String> {
    let rest = s.strip_prefix(r"\\?\")?;
    let reserved = |seg: &str| {
        let stem = seg.split('.').next().unwrap_or("").trim_end().to_ascii_uppercase();
        matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$")
            || (stem.len() == 4 && (stem.starts_with("COM") || stem.starts_with("LPT")) && stem.as_bytes()[3].is_ascii_digit())
    };
    // 첫 세그먼트(드라이브 `C:` 또는 UNC 앞의 빈 값)는 빼고 검사
    let safe = |path: &str| {
        path.len() < 260
            && !path.contains('/')
            && path.split('\\').skip(1).all(|seg| !seg.ends_with('.') && !seg.ends_with(' ') && !reserved(seg))
    };
    let b = rest.as_bytes();
    if b.len() >= 3 && b[0].is_ascii_alphabetic() && b[1] == b':' && b[2] == b'\\' {
        return safe(rest).then(|| rest.to_string());
    }
    let unc = rest.strip_prefix(r"UNC\")?;
    let plain = format!(r"\\{unc}");
    safe(&plain[1..]).then_some(plain)
}

fn store_path() -> PathBuf {
    config_dir().join("connections.json")
}

fn tokens_path() -> PathBuf {
    config_dir().join("tokens.json")
}

impl Store {
    /// 없으면 빈 저장소. 깨진 파일은 에러 (덮어쓰지 않도록).
    pub fn load() -> Result<Self, String> {
        let p = store_path();
        match std::fs::read_to_string(&p) {
            Ok(s) => serde_json::from_str(&s).map_err(|e| format!("{} 를 읽지 못함: {e}", p.display())),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Err(e) => Err(format!("{} 를 읽지 못함: {e}", p.display())),
        }
    }

    pub fn save(&self) -> Result<(), String> {
        let s = serde_json::to_string_pretty(self).map_err(|e| e.to_string())?;
        write_private(&store_path(), &s)
    }

    pub fn find(&self, id: &str) -> Option<&Connection> {
        self.connections.iter().find(|c| c.id == id)
    }

    /// id, 또는 유일하게 맞는 login·host 로 연결을 찾는다
    pub fn lookup(&self, key: &str) -> Result<&Connection, String> {
        let key_l = key.to_lowercase();
        if let Some(c) = self.find(&key_l) {
            return Ok(c);
        }
        let hits: Vec<&Connection> = self.connections.iter().filter(|c| c.login.to_lowercase() == key_l || c.host == key_l || c.service.as_str() == key_l).collect();
        match hits.as_slice() {
            [c] => Ok(c),
            [] => Err(format!("연결을 찾을 수 없음: {key} (leaf connections 로 확인)")),
            _ => Err(format!("{key} 에 맞는 연결이 여럿: {}", hits.iter().map(|c| c.id.as_str()).collect::<Vec<_>>().join(", "))),
        }
    }

    /// 같은 id 가 있으면 바꾸고 없으면 추가
    pub fn upsert(&mut self, conn: Connection) {
        match self.connections.iter_mut().find(|c| c.id == conn.id) {
            Some(c) => *c = conn,
            None => self.connections.push(conn),
        }
    }
}

/// 파일을 소유자만 읽고 쓰게(600) 만든다. 폴더는 700.
fn write_private(path: &Path, content: &str) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| format!("{} 를 만들지 못함: {e}", dir.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
        }
    }
    let tmp = path.with_extension("tmp");
    {
        use std::io::Write;
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp).map_err(|e| format!("{} 를 쓰지 못함: {e}", tmp.display()))?;
        f.write_all(content.as_bytes()).map_err(|e| e.to_string())?;
    }
    std::fs::rename(&tmp, path).map_err(|e| format!("{} 를 쓰지 못함: {e}", path.display()))
}

// ---------------------------------------------------------------- 토큰

fn file_only() -> bool {
    std::env::var("LEAF_TOKEN_STORE").map(|v| v == "file").unwrap_or(false)
}

fn load_token_file() -> BTreeMap<String, TokenSet> {
    std::fs::read_to_string(tokens_path()).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
}

fn save_token_file(map: &BTreeMap<String, TokenSet>) -> Result<(), String> {
    if map.is_empty() {
        let _ = std::fs::remove_file(tokens_path());
        return Ok(());
    }
    write_private(&tokens_path(), &serde_json::to_string_pretty(map).map_err(|e| e.to_string())?)
}

fn keyring_entry(id: &str) -> Option<keyring::Entry> {
    if file_only() {
        return None;
    }
    keyring::Entry::new(KEYRING_SERVICE, id).ok()
}

/// 토큰 저장. 보안 저장소에 실패하면 파일로 대신하고 그 사실을 알린다.
pub fn save_token(id: &str, tokens: &TokenSet) -> Result<(), String> {
    let json = serde_json::to_string(tokens).map_err(|e| e.to_string())?;
    if let Some(entry) = keyring_entry(id) {
        match entry.set_password(&json) {
            Ok(()) => {
                // 예전에 파일에 저장된 값이 있으면 지운다
                let mut map = load_token_file();
                if map.remove(id).is_some() {
                    save_token_file(&map)?;
                }
                return Ok(());
            }
            Err(e) => eprintln!("참고: OS 보안 저장소를 쓸 수 없어 {} (권한 600)에 저장함 ({e})", tokens_path().display()),
        }
    }
    let mut map = load_token_file();
    map.insert(id.to_string(), tokens.clone());
    save_token_file(&map)
}

pub fn load_token(id: &str) -> Option<TokenSet> {
    if let Some(entry) = keyring_entry(id) {
        if let Ok(s) = entry.get_password() {
            if let Ok(t) = serde_json::from_str(&s) {
                return Some(t);
            }
        }
    }
    load_token_file().remove(id)
}

pub fn delete_token(id: &str) {
    if let Some(entry) = keyring_entry(id) {
        let _ = entry.delete_credential();
    }
    let mut map = load_token_file();
    if map.remove(id).is_some() {
        let _ = save_token_file(&map);
    }
}

#[cfg(test)]
mod tests {
    use super::strip_verbatim as s;

    #[test]
    fn windows_verbatim_경로_떼기() {
        assert_eq!(s(r"\\?\C:\Users\me\wiki").as_deref(), Some(r"C:\Users\me\wiki"));
        assert_eq!(s(r"\\?\D:\").as_deref(), Some(r"D:\"));
        assert_eq!(s(r"\\?\UNC\nas\share\wiki").as_deref(), Some(r"\\nas\share\wiki"));
        assert_eq!(s(r"C:\Users\me"), None);
        assert_eq!(s(r"\\?\C:\a\NUL.txt"), None);
        assert_eq!(s(r"\\?\C:\a\com1"), None);
        assert_eq!(s(r"\\?\C:\a\끝점."), None);
        assert_eq!(s(&format!(r"\\?\C:\{}", "a".repeat(300))), None);
        assert_eq!(s(r"\\?\Volume{{x}}\a"), None);
        assert_eq!(s(r"\\?\C:\a\console\b").as_deref(), Some(r"C:\a\console\b"));
    }
}
