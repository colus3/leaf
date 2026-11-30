//! Leaf 데스크톱 앱: Tauri command와 leaf:// 스킴 등록.
//! 비즈니스 로직은 `leaf-core`를 호출하고, 여기서는 연결과 PAT 보관(OS 키체인)만 한다.

mod scheme;
mod vault;
mod watch;

use leaf_core::{git, Backlink, Credentials, FileNode, GitStatus, LeafError, PullOutcome, SearchHit, WikiLink};
use tauri::{async_runtime::spawn_blocking, State};
use vault::{VaultInfo, VaultState};
use watch::WatchState;

type Res<T> = Result<T, LeafError>;

fn no_vault() -> LeafError {
    LeafError::new(leaf_core::ErrorKind::InvalidPath, "열린 볼트가 없습니다")
}

fn with_vault<T>(state: &VaultState, f: impl FnOnce(&mut leaf_core::Vault) -> Res<T>) -> Res<T> {
    let mut guard = state.lock();
    f(guard.as_mut().ok_or_else(no_vault)?)
}

fn root_of(state: &VaultState) -> Res<std::path::PathBuf> {
    with_vault(state, |v| Ok(v.root().to_path_buf()))
}

// ---------------------------------------------------------------- 볼트

/// 실행 인자(첫 번째 경로) 또는 LEAF_VAULT 환경 변수로 지정한 시작 볼트. 개발·CLI 연동용.
#[tauri::command]
fn initial_vault() -> Option<String> {
    std::env::args().nth(1).filter(|a| !a.starts_with('-')).or_else(|| std::env::var("LEAF_VAULT").ok())
}

#[tauri::command]
fn open_vault(app: tauri::AppHandle, state: State<VaultState>, watch: State<WatchState>, path: String) -> Res<VaultInfo> {
    let info = state.open(&path)?;
    watch.start(app, std::path::PathBuf::from(&info.root));
    Ok(info)
}

/// 새 문서를 만든다. 이미 있으면 오류. 만든 뒤 트리를 새로 스캔해서 돌려준다.
#[tauri::command]
fn create_text(state: State<VaultState>, path: String, content: String) -> Res<Vec<FileNode>> {
    with_vault(&state, |v| {
        if v.abs_path(&path)?.exists() {
            return Err(LeafError::new(leaf_core::ErrorKind::InvalidPath, "이미 있는 문서입니다"));
        }
        v.write_text(&path, &content)?;
        v.refresh()?;
        Ok(v.tree().to_vec())
    })
}

/// 파일을 지운다 (폴더 불가). 지운 뒤 트리를 새로 스캔해서 돌려준다.
#[tauri::command]
fn delete_file(state: State<VaultState>, path: String) -> Res<Vec<FileNode>> {
    with_vault(&state, |v| {
        v.delete_file(&path)?;
        v.refresh()?;
        Ok(v.tree().to_vec())
    })
}

/// 경로 → 제목 (제목이 있는 md 전부). 모든 파일을 읽으므로 스캔 뒤 한 번만 부른다.
#[tauri::command]
async fn vault_titles(state: State<'_, VaultState>) -> Res<std::collections::HashMap<String, String>> {
    with_vault(&state, |v| Ok(v.titles()))
}

#[tauri::command]
fn refresh_vault(state: State<VaultState>) -> Res<Vec<FileNode>> {
    with_vault(&state, |v| {
        v.refresh()?;
        Ok(v.tree().to_vec())
    })
}

#[tauri::command]
fn vault_tree(state: State<VaultState>) -> Res<Vec<FileNode>> {
    with_vault(&state, |v| Ok(v.tree().to_vec()))
}

#[tauri::command]
fn home_path(state: State<VaultState>) -> Res<Option<String>> {
    with_vault(&state, |v| Ok(v.home()))
}

#[tauri::command]
fn resolve_wikilink(state: State<VaultState>, name: String) -> Option<String> {
    state.resolve_wikilink(&name)
}

/// 문서 안의 상대 링크(`[텍스트](../x.md)` 등)를 core로 해석한다.
#[tauri::command]
fn resolve_relative_link(state: State<VaultState>, from: String, href: String) -> Option<String> {
    state.lock().as_ref()?.resolve_relative_link(&from, &href)
}

/// 문서 제목: frontmatter `title` > 첫 h1 (core). 없으면 None (호출 쪽이 파일명을 쓴다).
#[tauri::command]
fn doc_title(state: State<VaultState>, path: String) -> Option<String> {
    state.lock().as_ref()?.title(&path)
}

#[tauri::command]
fn read_text(state: State<VaultState>, path: String) -> Res<String> {
    with_vault(&state, |v| v.read_text(&path))
}

#[tauri::command]
fn write_text(state: State<VaultState>, path: String, content: String) -> Res<()> {
    with_vault(&state, |v| v.write_text(&path, &content))
}

// search·backlinks 는 볼트의 문서를 모두 읽는다. 동기 command 는 메인 스레드에서 돌아
// 그동안 창과 leaf:// 응답(문서 로드)이 멈추므로 async 로 둬서 백그라운드 스레드에서 돌린다.
#[tauri::command]
async fn search(state: State<'_, VaultState>, query: String, limit: usize) -> Res<Vec<SearchHit>> {
    with_vault(&state, |v| Ok(v.search(&query, limit)))
}

#[tauri::command]
async fn backlinks(state: State<'_, VaultState>, path: String) -> Res<Vec<Backlink>> {
    with_vault(&state, |v| Ok(v.backlinks(&path)))
}

#[tauri::command]
fn outgoing_links(state: State<VaultState>, path: String) -> Res<Vec<WikiLink>> {
    with_vault(&state, |v| v.outgoing_links(&path))
}

// ---------------------------------------------------------------- PAT (OS 키체인, 호스트별)

// tauri.conf.json의 identifier와 같게 유지한다 (키체인 항목 이름).
const KEYRING_SERVICE: &str = "com.donghwan.leaf.desktop";

fn keyring_entry(host: &str) -> Res<keyring::Entry> {
    // 호스트(github.com 등)마다 토큰 하나. 계정 이름이 곧 호스트다.
    let account = if host.is_empty() { "git-pat" } else { host };
    keyring::Entry::new(KEYRING_SERVICE, account)
        .map_err(|e| LeafError::new(leaf_core::ErrorKind::Auth, format!("키체인 오류: {e}")))
}

#[tauri::command]
fn git_save_token(host: String, token: String) -> Res<()> {
    let entry = keyring_entry(&host)?;
    if token.is_empty() {
        let _ = entry.delete_credential();
        return Ok(());
    }
    entry
        .set_password(&token)
        .map_err(|e| LeafError::new(leaf_core::ErrorKind::Auth, format!("키체인 저장 실패: {e}")))
}

#[tauri::command]
fn git_has_token(host: String) -> bool {
    keyring_entry(&host).ok().and_then(|e| e.get_password().ok()).is_some()
}

fn credentials(host: &str, username: &str) -> Option<Credentials> {
    let token = keyring_entry(host).ok()?.get_password().ok()?;
    Some(Credentials {
        username: if username.is_empty() { "git".into() } else { username.into() },
        token,
    })
}

/// 열린 볼트 origin의 호스트 (pull/push가 어느 토큰을 쓸지 정한다).
fn remote_host(root: &std::path::Path) -> String {
    git::remote_url(root).map(|u| git::provider_for_url(&u).host).unwrap_or_default()
}

// ---------------------------------------------------------------- git

async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Res<T> + Send + 'static) -> Res<T> {
    spawn_blocking(f)
        .await
        .map_err(|e| LeafError::new(leaf_core::ErrorKind::Git, e.to_string()))?
}

/// 주소를 분석해 호스팅 종류, 토큰 발급 링크, 정규화된 https 주소를 돌려준다 (core).
#[tauri::command]
fn git_provider(url: String) -> leaf_core::ProviderInfo {
    git::provider_for_url(&url)
}

#[derive(serde::Serialize)]
struct RemoteInfo {
    url: String,
    /// SSH 계열 주소인가 (Leaf는 https + 토큰만 지원)
    ssh: bool,
    provider: leaf_core::ProviderInfo,
}

#[tauri::command]
fn git_remote(state: State<VaultState>) -> Res<Option<RemoteInfo>> {
    let root = root_of(&state)?;
    Ok(git::remote_url(&root).map(|url| RemoteInfo {
        ssh: !url.trim().to_lowercase().starts_with("http"),
        provider: git::provider_for_url(&url),
        url,
    }))
}

/// origin을 https 주소로 바꾼다. 바꾼 주소를 돌려준다.
#[tauri::command]
fn git_convert_to_https(state: State<VaultState>) -> Res<String> {
    let root = root_of(&state)?;
    let url = git::remote_url(&root).ok_or_else(|| LeafError::new(leaf_core::ErrorKind::Git, "origin 원격이 없습니다"))?;
    let https = git::normalize_remote_url(&url);
    if !https.to_lowercase().starts_with("http") {
        return Err(LeafError::new(leaf_core::ErrorKind::Git, "이 SSH 주소는 https 주소로 바꿀 수 없습니다"));
    }
    git::set_remote_url(&root, &https)?;
    Ok(https)
}

#[tauri::command]
fn git_status(state: State<VaultState>) -> Res<GitStatus> {
    git::status(root_of(&state)?)
}

#[tauri::command]
async fn git_clone(url: String, dest: String, username: String) -> Res<()> {
    let host = git::provider_for_url(&url).host;
    blocking(move || git::clone(&url, &dest, credentials(&host, &username).as_ref())).await
}

#[tauri::command]
async fn git_pull(state: State<'_, VaultState>, username: String) -> Res<PullOutcome> {
    let root = root_of(&state)?;
    let host = remote_host(&root);
    let outcome = blocking(move || git::pull(&root, credentials(&host, &username).as_ref())).await?;
    with_vault(&state, |v| v.refresh())?;
    Ok(outcome)
}

/// 자동 동기화: commit -> pull -> push (core::git::sync). 작성자가 비면 core 기본값.
#[tauri::command]
async fn git_sync(
    state: State<'_, VaultState>,
    username: String,
    author_name: String,
    author_email: String,
) -> Res<git::SyncOutcome> {
    let root = root_of(&state)?;
    let host = remote_host(&root);
    let outcome = blocking(move || {
        let author = (!author_name.trim().is_empty() && !author_email.trim().is_empty())
            .then(|| (author_name.trim().to_string(), author_email.trim().to_string()));
        git::sync(
            &root,
            credentials(&host, &username).as_ref(),
            author.as_ref().map(|(n, e)| (n.as_str(), e.as_str())),
            None,
        )
    })
    .await?;
    with_vault(&state, |v| v.refresh())?;
    Ok(outcome)
}

#[tauri::command]
fn git_commit(state: State<VaultState>, message: String, author_name: String, author_email: String) -> Res<String> {
    // core는 전역 git 설정을 읽지 않으므로 작성자는 앱이 넘긴다. 비어 있으면 core 기본값을 쓴다.
    let author = (!author_name.trim().is_empty() && !author_email.trim().is_empty())
        .then(|| (author_name.trim().to_string(), author_email.trim().to_string()));
    git::commit_all(root_of(&state)?, &message, author.as_ref().map(|(n, e)| (n.as_str(), e.as_str())))
}

#[tauri::command]
async fn git_push(state: State<'_, VaultState>, username: String) -> Res<()> {
    let root = root_of(&state)?;
    let host = remote_host(&root);
    blocking(move || git::push(&root, credentials(&host, &username).as_ref())).await
}

#[tauri::command]
fn git_discard(state: State<VaultState>) -> Res<()> {
    git::discard_changes(root_of(&state)?)?;
    with_vault(&state, |v| v.refresh())
}

pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .manage(VaultState::default())
        .manage(WatchState::default())
        .register_uri_scheme_protocol("leaf", |ctx, req| scheme::handle(ctx, req))
        .invoke_handler(tauri::generate_handler![
            initial_vault, open_vault, create_text, delete_file, vault_titles, refresh_vault, vault_tree, home_path, resolve_wikilink, resolve_relative_link, doc_title, read_text, write_text,
            search, backlinks, outgoing_links,
            git_sync, git_save_token, git_has_token, git_provider, git_remote, git_convert_to_https, git_status, git_clone, git_pull, git_commit, git_push, git_discard,
        ])
        .run(tauri::generate_context!())
        .expect("Leaf 실행 중 오류");
}
