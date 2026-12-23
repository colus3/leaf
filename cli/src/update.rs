//! `leaf update` 와 새 버전 알림.
//!
//! - Release 는 공개 저장소 `colus3/leaf` 의 GitHub Release 에서 받는다 (로그인 없음).
//!   파일: `leaf-<ver>-linux-x86_64.tar.gz`, `leaf-<ver>-linux-aarch64.tar.gz`, `leaf-<ver>-apple-silicon.tar.gz`,
//!   `leaf-<ver>-windows-x86_64.zip`, `SHA256SUMS.txt`. 안은 `leaf-<ver>-<플랫폼>/leaf` (Windows 는 `leaf.exe`).
//! - 교체: 실행 중인 바이너리와 같은 폴더에 임시 파일을 쓰고 실행해 본 뒤 rename 으로 바꾼다 (원자적).
//!   Windows 는 실행 중인 exe 를 덮어쓸 수 없지만 이름은 바꿀 수 있으므로 `leaf.exe` → `leaf.exe.old` 로 비키고
//!   새 파일을 `leaf.exe` 로 둔다. `.old` 는 다음 실행 때 지운다 (`cleanup_old`).
//! - 알림: 다른 명령 뒤에 하루 한 번, 1.5초 안에 최신 버전을 확인하고 결과를 `<설정 폴더>/update-check.json` 에 둔다.
//!   stdout·stderr 가 터미널일 때만, stderr 로만 쓴다. `LEAF_NO_UPDATE_CHECK=1` 이면 끈다.

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::{IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

const API: &str = "https://api.github.com/repos/colus3/leaf/releases";
const SUMS: &str = "SHA256SUMS.txt";
const CURRENT: &str = env!("CARGO_PKG_VERSION");
const CHECK_INTERVAL_SECS: u64 = 24 * 60 * 60;

// ---------------------------------------------------------------- HTTP

fn agent(timeout: Duration) -> ureq::Agent {
    use ureq::tls::{RootCerts, TlsConfig, TlsProvider};
    // core 의 DefaultHttp 와 같은 TLS 설정 (OS 신뢰 저장소, 정적 OpenSSL/Security.framework)
    let tls = TlsConfig::builder().provider(TlsProvider::NativeTls).root_certs(RootCerts::PlatformVerifier).build();
    let config = ureq::Agent::config_builder()
        .http_status_as_error(false)
        .tls_config(tls)
        .timeout_global(Some(timeout))
        .user_agent(concat!("leaf-cli/", env!("CARGO_PKG_VERSION")))
        .build();
    ureq::Agent::new_with_config(config)
}

/// GitHub 토큰 (선택). 없어도 공개 Release 는 받는다. 있으면 API 요청 한도가 늘고, 비공개 저장소 Release 도 받는다.
fn github_token() -> Option<String> {
    ["LEAF_GITHUB_TOKEN", "GITHUB_TOKEN"].iter().find_map(|k| std::env::var(k).ok().filter(|v| !v.trim().is_empty()))
}

fn get(agent: &ureq::Agent, url: &str, accept: &str, limit: u64) -> Result<Vec<u8>, String> {
    let mut req = agent.get(url).header("Accept", accept);
    // 토큰은 api.github.com 에만 보낸다. 파일 저장소로 리다이렉트될 때 ureq 는 Authorization 을 떼어 낸다.
    if let Some(t) = github_token().filter(|_| url.starts_with("https://api.github.com/")) {
        req = req.header("Authorization", &format!("Bearer {t}"));
    }
    let mut resp = req.call().map_err(|e| format!("{}: {e}", host_of(url)))?;
    let status = resp.status().as_u16();
    if status == 403 || status == 429 {
        return Err("GitHub API 요청 한도를 넘었습니다. 잠시 뒤 다시 시도하세요".into());
    }
    if status == 404 {
        return Err(format!("찾을 수 없음 (404): {url}"));
    }
    if status != 200 {
        return Err(format!("HTTP {status}: {url}"));
    }
    resp.body_mut().with_config().limit(limit).read_to_vec().map_err(|e| format!("받기 실패: {e}"))
}

fn host_of(url: &str) -> &str {
    url.split("://").nth(1).and_then(|r| r.split('/').next()).unwrap_or(url)
}

#[derive(Debug, Deserialize)]
struct Release {
    tag_name: String,
    #[serde(default)]
    assets: Vec<Asset>,
}

#[derive(Debug, Deserialize)]
struct Asset {
    name: String,
    browser_download_url: String,
    /// API 주소 (`Accept: application/octet-stream` 이면 파일). 토큰이 있을 때 쓴다.
    #[serde(default)]
    url: String,
    #[serde(default)]
    size: u64,
}

impl Asset {
    fn download_url(&self) -> &str {
        if github_token().is_some() && !self.url.is_empty() { &self.url } else { &self.browser_download_url }
    }
}

/// tag 가 None 이면 최신 Release. `0.3.0` 처럼 v 없이 줘도 된다.
fn fetch_release(agent: &ureq::Agent, tag: Option<&str>) -> Result<Release, String> {
    let url = match tag {
        None => format!("{API}/latest"),
        Some(t) => format!("{API}/tags/{}", normalize_tag(t)),
    };
    let body = get(agent, &url, "application/vnd.github+json", 4 * 1024 * 1024).map_err(|e| match tag {
        Some(t) if e.contains("404") => format!("Release {} 가 없습니다", normalize_tag(t)),
        _ => e,
    })?;
    serde_json::from_slice(&body).map_err(|e| format!("Release 정보를 읽지 못함: {e}"))
}

// ---------------------------------------------------------------- 순수 함수 (테스트)

pub fn normalize_tag(t: &str) -> String {
    if t.starts_with('v') { t.to_string() } else { format!("v{t}") }
}

/// `v1.2.3`, `1.2.3-beta` → (1,2,3). 숫자 세 개가 아니면 None.
pub fn parse_version(v: &str) -> Option<(u64, u64, u64)> {
    let v = v.trim().trim_start_matches('v');
    let core = v.split(['-', '+']).next()?;
    let mut it = core.split('.').map(|p| p.parse::<u64>().ok());
    let r = (it.next()??, it.next()??, it.next()??);
    it.next().is_none().then_some(r)
}

pub fn is_newer(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some(a), Some(b)) => a > b,
        _ => false,
    }
}

/// 이 OS·아키텍처의 Release 파일 이름
pub fn asset_name(version: &str) -> Result<String, String> {
    let v = version.trim_start_matches('v');
    let plat = match (std::env::consts::OS, std::env::consts::ARCH) {
        ("linux", "x86_64") => "linux-x86_64",
        ("linux", "aarch64") => "linux-aarch64",
        ("macos", "aarch64") => "apple-silicon",
        ("windows", "x86_64") => return Ok(format!("leaf-{v}-windows-x86_64.zip")),
        (os, arch) => {
            return Err(format!("{os}/{arch} 용 Release 빌드가 없습니다 (Linux x86_64·aarch64, Apple Silicon Mac, Windows x86_64 만 있음)"))
        }
    };
    Ok(format!("leaf-{v}-{plat}.tar.gz"))
}

/// 이 OS 의 실행 파일 이름
const EXE_NAME: &str = if cfg!(windows) { "leaf.exe" } else { "leaf" };

/// Release 파일(이름으로 형식 판단)에서 실행 파일을 꺼낸다
pub fn extract_binary(asset_name: &str, data: &[u8]) -> Result<Vec<u8>, String> {
    if asset_name.ends_with(".zip") {
        extract_from_zip(data, EXE_NAME)
    } else {
        extract_leaf(data)
    }
}

/// zip 에서 마지막 이름이 `file` 인 항목을 꺼낸다. 저장(0)·deflate(8)만, ZIP64·암호화는 지원하지 않는다
/// (Release zip 은 7z 로 만든 일반 zip). 외부 크레이트 없이 central directory 를 읽는다. 무결성은 SHA-256 으로 이미 확인했다.
pub fn extract_from_zip(zip: &[u8], file: &str) -> Result<Vec<u8>, String> {
    let bad = || "zip 파일이 깨졌습니다".to_string();
    let u16_at = |o: usize| zip.get(o..o + 2).map(|b| u16::from_le_bytes([b[0], b[1]]) as usize).ok_or_else(bad);
    let u32_at = |o: usize| zip.get(o..o + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize).ok_or_else(bad);
    // End of central directory: 끝에서 22 + 주석(최대 65535) 바이트 안
    let min = zip.len().saturating_sub(22 + 65535);
    let eocd = (min..=zip.len().saturating_sub(22)).rev().find(|&i| zip[i..].starts_with(b"PK\x05\x06")).ok_or_else(bad)?;
    let count = u16_at(eocd + 10)?;
    let mut p = u32_at(eocd + 16)?;
    for _ in 0..count {
        if !zip.get(p..).is_some_and(|r| r.starts_with(b"PK\x01\x02")) {
            return Err(bad());
        }
        let (flags, method) = (u16_at(p + 8)?, u16_at(p + 10)?);
        let (csize, usize_) = (u32_at(p + 20)?, u32_at(p + 24)?);
        let (nlen, elen, clen) = (u16_at(p + 28)?, u16_at(p + 30)?, u16_at(p + 32)?);
        let local = u32_at(p + 42)?;
        let name = String::from_utf8_lossy(zip.get(p + 46..p + 46 + nlen).ok_or_else(bad)?).to_string();
        p += 46 + nlen + elen + clen;
        if name.ends_with('/') || name.rsplit(['/', '\\']).next() != Some(file) {
            continue;
        }
        if flags & 1 != 0 {
            return Err("암호화된 zip 은 지원하지 않습니다".into());
        }
        if csize == 0xFFFF_FFFF || usize_ == 0xFFFF_FFFF {
            return Err("ZIP64 는 지원하지 않습니다".into());
        }
        if !zip.get(local..).is_some_and(|r| r.starts_with(b"PK\x03\x04")) {
            return Err(bad());
        }
        let start = local + 30 + u16_at(local + 26)? + u16_at(local + 28)?;
        let raw = zip.get(start..start + csize).ok_or_else(bad)?;
        return match method {
            0 => Ok(raw.to_vec()),
            8 => {
                let mut out = Vec::with_capacity(usize_);
                flate2::read::DeflateDecoder::new(raw).take(usize_ as u64).read_to_end(&mut out).map_err(|e| format!("압축 해제 실패: {e}"))?;
                if out.len() != usize_ {
                    return Err(bad());
                }
                Ok(out)
            }
            m => Err(format!("지원하지 않는 zip 압축 방식: {m}")),
        };
    }
    Err(format!("받은 파일 안에 {file} 이 없습니다"))
}

/// `sha256sum` 형식(`<hex>  <이름>` 또는 `<hex> *<이름>`)에서 이름의 해시
pub fn sha_from_sums(sums: &str, name: &str) -> Option<String> {
    sums.lines().find_map(|l| {
        let mut parts = l.split_whitespace();
        let hash = parts.next()?;
        let file = parts.next()?.trim_start_matches('*').trim_start_matches("./");
        (file == name && hash.len() == 64).then(|| hash.to_ascii_lowercase())
    })
}

pub fn sha256_hex(data: &[u8]) -> String {
    Sha256::digest(data).iter().map(|b| format!("{b:02x}")).collect()
}

/// tar.gz 에서 `leaf` 실행 파일(경로의 마지막 이름이 `leaf` 인 일반 파일)을 꺼낸다
pub fn extract_leaf(targz: &[u8]) -> Result<Vec<u8>, String> {
    let mut ar = tar::Archive::new(flate2::read::GzDecoder::new(targz));
    for entry in ar.entries().map_err(|e| format!("압축 해제 실패: {e}"))? {
        let mut entry = entry.map_err(|e| format!("압축 해제 실패: {e}"))?;
        if !entry.header().entry_type().is_file() {
            continue;
        }
        let is_leaf = entry.path().ok().and_then(|p| p.file_name().map(|n| n == "leaf")).unwrap_or(false);
        if is_leaf {
            let mut buf = Vec::new();
            entry.read_to_end(&mut buf).map_err(|e| format!("압축 해제 실패: {e}"))?;
            return Ok(buf);
        }
    }
    Err("받은 파일 안에 leaf 실행 파일이 없습니다".into())
}

/// 이 OS 의 실행 파일 형식인가 (Linux ELF, macOS Mach-O 64 / universal, Windows PE)
pub fn looks_executable(data: &[u8]) -> bool {
    let m = data.get(..4).unwrap_or(&[]);
    if cfg!(windows) {
        m.starts_with(b"MZ")
    } else if cfg!(target_os = "macos") {
        matches!(m, [0xcf, 0xfa, 0xed, 0xfe] | [0xca, 0xfe, 0xba, 0xbe])
    } else {
        m == b"\x7fELF"
    }
}

#[derive(Debug)]
pub enum ReplaceError {
    /// 폴더에 쓸 권한이 없음
    NoPermission(PathBuf),
    Other(String),
}

impl ReplaceError {
    fn message(&self) -> String {
        match self {
            ReplaceError::NoPermission(dir) => {
                let exe = std::env::current_exe().ok().and_then(|p| crate::store::canonicalize(&p).ok());
                let cmd = exe.map(|p| p.display().to_string()).unwrap_or_else(|| "leaf".into());
                if cfg!(windows) {
                    format!("{} 에 쓸 권한이 없습니다. 관리자 권한으로 연 터미널에서 다시 실행하세요:\n  \"{cmd}\" update", dir.display())
                } else {
                    format!("{} 에 쓸 권한이 없습니다. 관리자 권한으로 다시 실행하세요:\n  sudo {cmd} update", dir.display())
                }
            }
            ReplaceError::Other(m) => m.clone(),
        }
    }
}

fn temp_path(target: &Path) -> Result<PathBuf, ReplaceError> {
    let dir = target.parent().ok_or_else(|| ReplaceError::Other(format!("폴더를 알 수 없음: {}", target.display())))?;
    // Windows 는 확장자가 .exe 여야 실행해 볼 수 있다
    let ext = if cfg!(windows) { ".exe" } else { "" };
    Ok(dir.join(format!(".leaf-update-{}{ext}", std::process::id())))
}

/// Windows 에서 비켜 둔 예전 실행 파일 이름 (`leaf.exe.old`)
fn old_path(target: &Path) -> PathBuf {
    let mut s = target.as_os_str().to_os_string();
    s.push(".old");
    PathBuf::from(s)
}

/// target 자리에 tmp 를 둔다. Unix 는 rename 한 번(원자적).
/// Windows 는 실행 중인 exe 를 덮어쓸 수 없어 target 을 `.old` 로 비킨 뒤 rename 하고, 실패하면 되돌린다.
fn swap_into_place(tmp: &Path, target: &Path) -> std::io::Result<()> {
    if !cfg!(windows) {
        return std::fs::rename(tmp, target);
    }
    let mut old = old_path(target);
    if old.exists() && std::fs::remove_file(&old).is_err() {
        // 예전 .old 가 아직 실행 중이면 지울 수 없다 → 다른 이름으로
        old = PathBuf::from(format!("{}-{}", old.display(), std::process::id()));
    }
    let moved = match std::fs::rename(target, &old) {
        Ok(()) => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(e) => return Err(e),
    };
    std::fs::rename(tmp, target).inspect_err(|_| {
        if moved {
            let _ = std::fs::rename(&old, target);
        }
    })
}

/// Windows: 지난 업데이트가 남긴 `leaf.exe.old*` 를 지운다 (실행 중이면 지워지지 않으므로 다음에 다시). 그 밖 OS 는 아무것도 안 한다.
pub fn cleanup_old() {
    if !cfg!(windows) {
        return;
    }
    let Some(exe) = std::env::current_exe().ok() else { return };
    let (Some(dir), Some(name)) = (exe.parent(), exe.file_name().and_then(|n| n.to_str())) else { return };
    let prefix = format!("{name}.old");
    if let Ok(entries) = std::fs::read_dir(dir) {
        for e in entries.flatten() {
            if e.file_name().to_str().is_some_and(|n| n.starts_with(&prefix)) {
                let _ = std::fs::remove_file(e.path());
            }
        }
    }
}

/// 같은 폴더에 임시 파일을 만들 수 있는지 (받기 전에 권한부터 확인)
pub fn check_writable(target: &Path) -> Result<(), ReplaceError> {
    let tmp = temp_path(target)?;
    match std::fs::OpenOptions::new().write(true).create_new(true).open(&tmp) {
        Ok(_) => {
            let _ = std::fs::remove_file(&tmp);
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => Err(ReplaceError::NoPermission(tmp.parent().unwrap().to_path_buf())),
        Err(e) => Err(ReplaceError::Other(format!("{}: {e}", tmp.display()))),
    }
}

/// target 을 data 로 원자적으로 바꾼다: 같은 폴더의 임시 파일(0755)에 쓰고 fsync → 실행 확인 → rename.
/// verify 가 true 면 새 파일을 `--version` 으로 한 번 실행해 실행 가능한지 본다 (다른 아키텍처·깨진 파일 방지).
pub fn replace_binary(target: &Path, data: &[u8], verify: bool) -> Result<(), ReplaceError> {
    let tmp = temp_path(target)?;
    let _ = std::fs::remove_file(&tmp);
    let res = (|| {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o755);
        }
        let mut f = opts.open(&tmp).map_err(|e| match e.kind() {
            std::io::ErrorKind::PermissionDenied => ReplaceError::NoPermission(tmp.parent().unwrap().to_path_buf()),
            _ => ReplaceError::Other(format!("{}: {e}", tmp.display())),
        })?;
        f.write_all(data).and_then(|_| f.sync_all()).map_err(|e| ReplaceError::Other(format!("{}: {e}", tmp.display())))?;
        drop(f);
        #[cfg(unix)]
        {
            // umask 와 상관없이 0755
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o755));
        }
        if verify {
            let out = std::process::Command::new(&tmp)
                .arg("--version")
                .env("LEAF_NO_UPDATE_CHECK", "1")
                .stdin(std::process::Stdio::null())
                .output()
                .map_err(|e| ReplaceError::Other(format!("받은 바이너리를 실행할 수 없습니다: {e}")))?;
            // 예전 버전(0.3.0)은 --version 이 없어 도움말과 함께 1 로 끝난다. 0 또는 1 이고 "leaf" 를 말하면 통과.
            // (실행 형식이 아니면 셸이 대신 실행해 126/127 로 끝난다)
            let said = String::from_utf8_lossy(&out.stdout).contains("leaf") || String::from_utf8_lossy(&out.stderr).contains("leaf");
            if !matches!(out.status.code(), Some(0 | 1)) || !said {
                return Err(ReplaceError::Other(format!("받은 바이너리가 이 컴퓨터에서 실행되지 않습니다 ({})", out.status)));
            }
        }
        swap_into_place(&tmp, target).map_err(|e| match e.kind() {
            std::io::ErrorKind::PermissionDenied => ReplaceError::NoPermission(tmp.parent().unwrap().to_path_buf()),
            _ => ReplaceError::Other(format!("{} 교체 실패: {e}", target.display())),
        })
    })();
    if res.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    res
}

// ---------------------------------------------------------------- leaf update

pub fn command(args: &[String]) -> Result<(), String> {
    let mut check_only = false;
    let mut force = false;
    let mut tag: Option<String> = None;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        match a.as_str() {
            "--check" => check_only = true,
            "--force" => force = true,
            "--version" => tag = Some(it.next().ok_or("--version 뒤에 태그가 필요합니다 (예: v0.3.0)")?.clone()),
            "-h" | "--help" => {
                println!("{}", crate::help::UPDATE);
                return Ok(());
            }
            other => return Err(format!("알 수 없는 인자: {other}\n{}", crate::help::UPDATE)),
        }
    }

    let http = agent(Duration::from_secs(60));
    let release = fetch_release(&http, tag.as_deref())?;
    let target_ver = release.tag_name.trim_start_matches('v').to_string();
    if tag.is_none() {
        save_cache(&Cache { checked_at: now(), latest: Some(release.tag_name.clone()) });
    }

    if check_only {
        if is_newer(&target_ver, CURRENT) {
            println!("새 버전 {} 이 있습니다 (지금 {CURRENT}). 업데이트: leaf update", release.tag_name);
        } else if tag.is_some() {
            println!("{} 이 있습니다 (지금 {CURRENT}). 설치: leaf update --version {}", release.tag_name, release.tag_name);
        } else {
            println!("최신 버전입니다 ({CURRENT})");
        }
        return Ok(());
    }
    if tag.is_none() && !force && !is_newer(&target_ver, CURRENT) {
        println!("최신 버전입니다 ({CURRENT})");
        return Ok(());
    }

    let exe = std::env::current_exe().and_then(|p| crate::store::canonicalize(&p)).map_err(|e| format!("실행 파일 위치를 알 수 없음: {e}"))?;
    let exe_s = exe.to_string_lossy().replace('\\', "/");
    if !force && (exe_s.contains("/target/debug/") || exe_s.contains("/target/release/") || exe_s.contains("/.cargo/bin/")) {
        return Err(format!("{} 는 cargo 로 빌드·설치한 바이너리입니다. 소스에서 다시 빌드하거나 --force 로 덮어쓰세요", exe.display()));
    }
    check_writable(&exe).map_err(|e| e.message())?;

    let name = asset_name(&target_ver)?;
    let asset = release.assets.iter().find(|a| a.name == name).ok_or_else(|| format!("{} 에 {name} 가 없습니다", release.tag_name))?;
    let sums = release.assets.iter().find(|a| a.name == SUMS).ok_or_else(|| format!("{} 에 {SUMS} 가 없어 검증할 수 없습니다", release.tag_name))?;

    eprintln!("받는 중: {name} ({:.1} MB)", asset.size as f64 / 1_048_576.0);
    let sums_text = get(&http, sums.download_url(), "application/octet-stream", 1024 * 1024)?;
    let sums_text = String::from_utf8_lossy(&sums_text);
    let expected = sha_from_sums(&sums_text, &name).ok_or_else(|| format!("{SUMS} 에 {name} 의 해시가 없습니다"))?;
    let data = get(&http, asset.download_url(), "application/octet-stream", 512 * 1024 * 1024)?;
    let actual = sha256_hex(&data);
    if actual != expected {
        return Err(format!("SHA-256 이 맞지 않습니다. 설치하지 않았습니다.\n  기대: {expected}\n  실제: {actual}"));
    }
    let bin = extract_binary(&name, &data)?;
    if !looks_executable(&bin) {
        return Err("받은 leaf 가 이 OS 의 실행 파일 형식이 아닙니다".into());
    }
    replace_binary(&exe, &bin, true).map_err(|e| e.message())?;
    println!("leaf {CURRENT} → {target_ver} 업데이트 완료 ({})", exe.display());
    Ok(())
}

// ---------------------------------------------------------------- 새 버전 알림

#[derive(Debug, Default, Serialize, Deserialize)]
struct Cache {
    /// 마지막 확인 시각 (unix 초). 실패해도 기록해서 하루 동안 다시 묻지 않는다.
    checked_at: u64,
    /// 마지막으로 알아낸 최신 태그
    latest: Option<String>,
}

fn cache_path() -> PathBuf {
    crate::store::config_dir().join("update-check.json")
}

fn load_cache() -> Cache {
    std::fs::read_to_string(cache_path()).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
}

fn save_cache(c: &Cache) {
    let p = cache_path();
    if let Some(d) = p.parent() {
        let _ = std::fs::create_dir_all(d);
    }
    if let Ok(json) = serde_json::to_string(c) {
        let _ = std::fs::write(p, json);
    }
}

fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// 알림을 낼 수 있는 상황인가: 끄지 않았고, 사람이 보는 터미널이고, 출력이 프로토콜·스크립트용이 아닌 명령
pub fn notice_enabled(cmd: &str) -> bool {
    let off = std::env::var("LEAF_NO_UPDATE_CHECK").map(|v| !v.is_empty() && v != "0").unwrap_or(false);
    let quiet_cmd = matches!(cmd, "mcp" | "update" | "completions" | "__complete" | "help" | "-h" | "--help" | "version" | "-V" | "--version");
    !off && !quiet_cmd && std::io::stdout().is_terminal() && std::io::stderr().is_terminal()
}

/// 명령이 끝난 뒤 부른다. 하루에 한 번만 네트워크로 확인(1.5초 제한)하고, 새 버전이 있으면 stderr 에 한 줄.
pub fn notice(cmd: &str) {
    if !notice_enabled(cmd) {
        return;
    }
    let mut cache = load_cache();
    let t = now();
    if t.saturating_sub(cache.checked_at) >= CHECK_INTERVAL_SECS || cache.checked_at > t {
        if let Ok(r) = fetch_release(&agent(Duration::from_millis(1500)), None) {
            cache.latest = Some(r.tag_name);
        }
        cache.checked_at = t;
        save_cache(&cache);
    }
    if let Some(latest) = cache.latest.filter(|l| is_newer(l, CURRENT)) {
        eprintln!("새 버전 {latest} 이 있습니다 (지금 {CURRENT}) → leaf update");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn 버전_비교() {
        assert_eq!(parse_version("v0.3.0"), Some((0, 3, 0)));
        assert_eq!(parse_version("1.10.2-beta.1"), Some((1, 10, 2)));
        assert_eq!(parse_version("1.2"), None);
        assert!(is_newer("v0.10.0", "0.9.9"));
        assert!(!is_newer("v0.3.0", "0.3.0"));
        assert!(!is_newer("garbage", "0.3.0"));
        assert_eq!(normalize_tag("0.3.0"), "v0.3.0");
        assert_eq!(normalize_tag("v0.3.0"), "v0.3.0");
    }

    #[test]
    fn 체크섬_파싱() {
        let h = "a".repeat(64);
        let sums = format!("{h}  leaf-0.3.0-linux-x86_64.tar.gz\n{}  Leaf_0.3.0_apple-silicon.dmg\n{} *leaf-0.3.0-apple-silicon.tar.gz\n", "b".repeat(64), "C".repeat(64));
        assert_eq!(sha_from_sums(&sums, "leaf-0.3.0-linux-x86_64.tar.gz"), Some(h));
        assert_eq!(sha_from_sums(&sums, "leaf-0.3.0-apple-silicon.tar.gz"), Some("c".repeat(64)));
        assert_eq!(sha_from_sums(&sums, "leaf-0.3.0-linux-aarch64.tar.gz"), None);
        assert_eq!(sha256_hex(b"abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    }

    fn targz(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let gz = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        let mut b = tar::Builder::new(gz);
        for (path, data) in entries {
            let mut h = tar::Header::new_gnu();
            h.set_size(data.len() as u64);
            h.set_mode(0o755);
            h.set_cksum();
            b.append_data(&mut h, path, *data).unwrap();
        }
        b.into_inner().unwrap().finish().unwrap()
    }

    #[test]
    fn tar_에서_leaf_꺼내기() {
        let t = targz(&[("leaf-1.0.0-linux-x86_64/README.txt", b"readme"), ("leaf-1.0.0-linux-x86_64/leaf", b"BIN")]);
        assert_eq!(extract_leaf(&t).unwrap(), b"BIN");
        let t = targz(&[("x/README.txt", b"readme")]);
        assert!(extract_leaf(&t).is_err());
    }

    /// 테스트용 zip 쓰기 (method 0 저장, 8 deflate)
    fn zip(entries: &[(&str, &[u8], u16)]) -> Vec<u8> {
        use std::io::Write as _;
        let (mut out, mut cd) = (Vec::new(), Vec::new());
        for (name, data, method) in entries {
            let body = if *method == 8 {
                let mut e = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
                e.write_all(data).unwrap();
                e.finish().unwrap()
            } else {
                data.to_vec()
            };
            let off = out.len() as u32;
            let common = |v: &mut Vec<u8>| {
                v.extend_from_slice(&[20, 0, 0, 0]);
                v.extend_from_slice(&method.to_le_bytes());
                v.extend_from_slice(&[0; 8]); // 시각, CRC (읽는 쪽이 보지 않는다)
                v.extend_from_slice(&(body.len() as u32).to_le_bytes());
                v.extend_from_slice(&(data.len() as u32).to_le_bytes());
                v.extend_from_slice(&(name.len() as u16).to_le_bytes());
                v.extend_from_slice(&[0, 0]);
            };
            out.extend_from_slice(b"PK\x03\x04");
            common(&mut out);
            out.extend_from_slice(name.as_bytes());
            out.extend_from_slice(&body);
            cd.extend_from_slice(b"PK\x01\x02\x14\x00");
            common(&mut cd);
            cd.extend_from_slice(&[0; 10]); // 주석 길이, 디스크, 내부·외부 속성
            cd.extend_from_slice(&off.to_le_bytes());
            cd.extend_from_slice(name.as_bytes());
        }
        let cd_off = out.len() as u32;
        out.extend_from_slice(&cd);
        out.extend_from_slice(b"PK\x05\x06\0\0\0\0");
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(cd.len() as u32).to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&[0, 0]);
        out
    }

    #[test]
    fn zip_에서_leaf_exe_꺼내기() {
        let big = b"MZ".iter().chain(b"leaf binary ".repeat(1000).iter()).copied().collect::<Vec<u8>>();
        let z = zip(&[("leaf-1.0.0-windows-x86_64/", b"", 0), ("leaf-1.0.0-windows-x86_64/README.md", b"readme", 0), ("leaf-1.0.0-windows-x86_64/leaf.exe", &big, 8)]);
        assert_eq!(extract_from_zip(&z, "leaf.exe").unwrap(), big);
        let z = zip(&[("x\\leaf.exe", b"MZstored", 0)]);
        assert_eq!(extract_from_zip(&z, "leaf.exe").unwrap(), b"MZstored");
        assert!(extract_from_zip(&z, "nope.exe").unwrap_err().contains("nope.exe"));
        assert!(extract_from_zip(b"not a zip", "leaf.exe").is_err());
        assert!(extract_from_zip(&z[..z.len() - 5], "leaf.exe").is_err());
        // 이름으로 형식을 고른다
        assert_eq!(extract_binary("leaf-1.0.0-linux-x86_64.tar.gz", &targz(&[("d/leaf", b"BIN")])).unwrap(), b"BIN");
    }

    #[test]
    fn 플랫폼별_파일_이름() {
        let n = asset_name("v1.2.3");
        match (std::env::consts::OS, std::env::consts::ARCH) {
            ("windows", "x86_64") => assert_eq!(n.unwrap(), "leaf-1.2.3-windows-x86_64.zip"),
            ("macos", "aarch64") => assert_eq!(n.unwrap(), "leaf-1.2.3-apple-silicon.tar.gz"),
            ("linux", "x86_64") => assert_eq!(n.unwrap(), "leaf-1.2.3-linux-x86_64.tar.gz"),
            _ => {}
        }
    }

    #[test]
    fn 교체_후_임시_파일_없음() {
        // Windows 경로(.old 로 비키기)도 같은 결과여야 한다. 검증 실행 없이 내용만 본다.
        let tmp = tempfile::tempdir().unwrap();
        let target = tmp.path().join(EXE_NAME);
        std::fs::write(&target, b"old").unwrap();
        replace_binary(&target, b"new", false).unwrap();
        assert_eq!(std::fs::read(&target).unwrap(), b"new");
        let names: Vec<_> = std::fs::read_dir(tmp.path()).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
        let want_old = format!("{EXE_NAME}.old");
        assert!(names.iter().all(|n| n == EXE_NAME || (cfg!(windows) && *n == want_old)), "{names:?}");
        // 대상이 아직 없을 때도 된다
        let fresh = tmp.path().join("sub");
        std::fs::create_dir(&fresh).unwrap();
        replace_binary(&fresh.join(EXE_NAME), b"x", false).unwrap();
        assert_eq!(std::fs::read(fresh.join(EXE_NAME)).unwrap(), b"x");
    }

    #[cfg(unix)]
    #[test]
    fn 원자적_교체() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = tempfile::tempdir().unwrap();
        let target = tmp.path().join("leaf");
        std::fs::write(&target, b"old").unwrap();
        // 교체 전에 열어 둔 핸들은 예전 내용을 계속 본다 (rename 이므로 실행 중인 바이너리도 안전)
        let mut held = std::fs::File::open(&target).unwrap();
        replace_binary(&target, b"#!/bin/sh\necho leaf 9.9.9\n", true).unwrap();
        assert_eq!(std::fs::read(&target).unwrap(), b"#!/bin/sh\necho leaf 9.9.9\n");
        assert_eq!(std::fs::metadata(&target).unwrap().permissions().mode() & 0o777, 0o755);
        let mut old = String::new();
        held.read_to_string(&mut old).unwrap();
        assert_eq!(old, "old");
        // 임시 파일이 남지 않는다
        let names: Vec<_> = std::fs::read_dir(tmp.path()).unwrap().map(|e| e.unwrap().file_name()).collect();
        assert_eq!(names, vec![std::ffi::OsString::from("leaf")]);

        // 실행할 수 없는 파일이면 바꾸지 않는다
        assert!(replace_binary(&target, b"\x7fELF garbage", true).is_err());
        assert_eq!(std::fs::read(&target).unwrap(), b"#!/bin/sh\necho leaf 9.9.9\n");
        assert_eq!(std::fs::read_dir(tmp.path()).unwrap().count(), 1);
    }

    #[cfg(unix)]
    #[test]
    fn 쓰기_권한_없음() {
        use std::os::unix::fs::PermissionsExt;
        if unsafe_is_root() {
            return; // root 는 권한을 무시한다
        }
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("bin");
        std::fs::create_dir(&dir).unwrap();
        let target = dir.join("leaf");
        std::fs::write(&target, b"old").unwrap();
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o555)).unwrap();
        let r = check_writable(&target);
        let r2 = replace_binary(&target, b"new", false);
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert!(matches!(r, Err(ReplaceError::NoPermission(_))), "{r:?}");
        assert!(matches!(r2, Err(ReplaceError::NoPermission(_))), "{r2:?}");
        assert!(r.unwrap_err().message().contains("sudo"));
        assert_eq!(std::fs::read(&target).unwrap(), b"old");
    }

    fn unsafe_is_root() -> bool {
        std::process::Command::new("id").arg("-u").output().map(|o| String::from_utf8_lossy(&o.stdout).trim() == "0").unwrap_or(false)
    }
}
