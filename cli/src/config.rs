//! CLI 설정: `<설정 폴더>/config.json` (기본 볼트, 커밋 작성자).
//! 설정 폴더 규칙은 `store::config_dir` 와 같다.

use crate::store::config_dir;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Debug, Default, Serialize, Deserialize)]
pub struct Config {
    /// 기본 볼트 (절대경로). `-C`, `LEAF_VAULT` 가 없을 때 쓴다.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub vault: Option<String>,
    /// 커밋 작성자 이름·이메일. 없으면 저장소 `.git/config` 의 user.name/email, 그것도 없으면 "Leaf <leaf@localhost>".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author_email: Option<String>,
}

fn path() -> PathBuf {
    config_dir().join("config.json")
}

impl Config {
    /// 없거나 깨졌으면 기본값 (설정 때문에 명령이 막히지 않게). 깨진 파일은 `save` 전까지 그대로 둔다.
    pub fn load() -> Self {
        std::fs::read_to_string(path()).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
    }

    pub fn save(&self) -> Result<(), String> {
        let p = path();
        if let Some(d) = p.parent() {
            std::fs::create_dir_all(d).map_err(|e| format!("{}: {e}", d.display()))?;
        }
        let json = serde_json::to_string_pretty(self).map_err(|e| e.to_string())?;
        let tmp = p.with_extension("json.tmp");
        std::fs::write(&tmp, json + "\n").map_err(|e| format!("{}: {e}", tmp.display()))?;
        std::fs::rename(&tmp, &p).map_err(|e| format!("{}: {e}", p.display()))
    }

    pub fn author(&self) -> Option<(String, String)> {
        // 환경변수가 설정보다 먼저 (CI·스크립트)
        let env = |k: &str| std::env::var(k).ok().filter(|v| !v.trim().is_empty());
        if let (Some(n), Some(e)) = (env("LEAF_AUTHOR_NAME"), env("LEAF_AUTHOR_EMAIL")) {
            return Some((n, e));
        }
        match (&self.author_name, &self.author_email) {
            (Some(n), Some(e)) if !n.trim().is_empty() && !e.trim().is_empty() => Some((n.clone(), e.clone())),
            _ => None,
        }
    }
}

/// 볼트 경로: `-C` > `LEAF_VAULT` > 설정의 기본 볼트 > 현재 폴더.
pub fn resolve_vault(flag: Option<&str>) -> String {
    if let Some(f) = flag {
        return f.to_string();
    }
    if let Some(v) = std::env::var("LEAF_VAULT").ok().filter(|v| !v.is_empty()) {
        return v;
    }
    Config::load().vault.unwrap_or_else(|| ".".into())
}

/// `leaf config [vault [경로|--unset]] [author [이름 이메일|--unset]]`
pub fn command(args: &[String]) -> Result<(), String> {
    let mut cfg = Config::load();
    match args.first().map(String::as_str) {
        None => {
            println!("설정 파일: {}", path().display());
            println!("vault   {}", cfg.vault.as_deref().unwrap_or("(없음: 현재 폴더)"));
            match cfg.author() {
                Some((n, e)) => println!("author  {n} <{e}>"),
                None => println!("author  (없음: 저장소 설정 또는 Leaf <leaf@localhost>)"),
            }
            if let Ok(v) = std::env::var("LEAF_VAULT") {
                println!("참고: LEAF_VAULT={v} 가 설정의 vault 보다 먼저 쓰인다");
            }
            Ok(())
        }
        Some("vault") => match args.get(1).map(String::as_str) {
            None => {
                println!("{}", cfg.vault.as_deref().unwrap_or("(없음)"));
                Ok(())
            }
            Some("--unset") => {
                cfg.vault = None;
                cfg.save()?;
                println!("기본 볼트를 지웠습니다");
                Ok(())
            }
            Some(p) => {
                let abs = absolute(Path::new(p))?;
                if !abs.is_dir() {
                    return Err(format!("폴더가 아닙니다: {}", abs.display()));
                }
                cfg.vault = Some(abs.to_string_lossy().into_owned());
                cfg.save()?;
                println!("기본 볼트: {}", abs.display());
                Ok(())
            }
        },
        Some("author") => match args.get(1).map(String::as_str) {
            None => {
                match cfg.author() {
                    Some((n, e)) => println!("{n} <{e}>"),
                    None => println!("(없음)"),
                }
                Ok(())
            }
            Some("--unset") => {
                cfg.author_name = None;
                cfg.author_email = None;
                cfg.save()?;
                println!("커밋 작성자를 지웠습니다");
                Ok(())
            }
            Some(name) => {
                let email = args.get(2).filter(|e| e.contains('@')).ok_or("사용법: leaf config author <이름> <이메일>")?;
                cfg.author_name = Some(name.to_string());
                cfg.author_email = Some(email.to_string());
                cfg.save()?;
                println!("커밋 작성자: {name} <{email}>");
                Ok(())
            }
        },
        Some(other) => Err(format!("알 수 없는 설정: {other}\n{}", crate::help::CONFIG)),
    }
}

fn absolute(p: &Path) -> Result<PathBuf, String> {
    // `~` 는 셸이 펼치지만 따옴표로 감싼 경우를 위해 한 번 더
    let home = std::env::var_os("HOME").or_else(|| std::env::var_os("USERPROFILE")).filter(|h| !h.is_empty());
    let expanded = match (p.to_str().and_then(|s| s.strip_prefix("~/").or_else(|| s.strip_prefix("~\\"))), home) {
        (Some(rest), Some(h)) => PathBuf::from(h).join(rest),
        _ => p.to_path_buf(),
    };
    crate::store::canonicalize(&expanded).map_err(|e| format!("{}: {e}", expanded.display()))
}
