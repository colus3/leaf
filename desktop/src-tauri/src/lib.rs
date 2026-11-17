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

#[tauri::command]
fn search(state: State<VaultState>, query: String, limit: usize) -> Res<Vec<SearchHit>> {
    with_vault(&state, |v| Ok(v.search(&query, limit)))
}

#[tauri::command]
fn backlinks(state: State<VaultState>, path: String) -> Res<Vec<Backlink>> {
    with_vault(&state, |v| Ok(v.backlinks(&path)))
}

#[tauri::command]
fn outgoing_links(state: State<VaultState>, path: String) -> Res<Vec<WikiLink>> {
    with_vault(&state, |v| v.outgoing_links(&path))
}

// ---------------------------------------------------------------- PAT (OS 키체인)

const KEYRING_SERVICE: &str = "app.leaf.desktop";
const KEYRING_ACCOUNT: &str = "git-pat";

fn keyring_entry() -> Res<keyring::Entry> {
    keyring::Entry::new(KEYRING_SERVICE, KEYRING_ACCOUNT)
        .map_err(|e| LeafError::new(leaf_core::ErrorKind::Auth, format!("키체인 오류: {e}")))
}

#[tauri::command]
fn git_save_token(token: String) -> Res<()> {
    let entry = keyring_entry()?;
    if token.is_empty() {
        let _ = entry.delete_credential();
        return Ok(());
    }
    entry
        .set_password(&token)
        .map_err(|e| LeafError::new(leaf_core::ErrorKind::Auth, format!("키체인 저장 실패: {e}")))
}

#[tauri::command]
fn git_has_token() -> bool {
    keyring_entry().and_then(|e| e.get_password().map_err(|e| LeafError::new(leaf_core::ErrorKind::Auth, e.to_string()))).is_ok()
}

fn credentials(username: &str) -> Option<Credentials> {
    let token = keyring_entry().ok()?.get_password().ok()?;
    Some(Credentials {
        username: if username.is_empty() { "git".into() } else { username.into() },
        token,
    })
}

// ---------------------------------------------------------------- git

async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Res<T> + Send + 'static) -> Res<T> {
    spawn_blocking(f)
        .await
        .map_err(|e| LeafError::new(leaf_core::ErrorKind::Git, e.to_string()))?
}

#[tauri::command]
fn git_status(state: State<VaultState>) -> Res<GitStatus> {
    git::status(root_of(&state)?)
}

#[tauri::command]
async fn git_clone(url: String, dest: String, username: String) -> Res<()> {
    blocking(move || git::clone(&url, &dest, credentials(&username).as_ref())).await
}

#[tauri::command]
async fn git_pull(state: State<'_, VaultState>, username: String) -> Res<PullOutcome> {
    let root = root_of(&state)?;
    let outcome = blocking(move || git::pull(&root, credentials(&username).as_ref())).await?;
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
    blocking(move || git::push(&root, credentials(&username).as_ref())).await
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
            git_save_token, git_has_token, git_status, git_clone, git_pull, git_commit, git_push, git_discard,
        ])
        .run(tauri::generate_context!())
        .expect("Leaf 실행 중 오류");
}
