//! Leaf 데스크톱 앱: Tauri command와 leaf:// 스킴 등록.
//! 비즈니스 로직은 `leaf-core`를 호출하고, 여기서는 연결과 git 서비스 연결 보관(설정 파일 + OS 키체인, connect.rs)만 한다.

mod connect;
mod export;
mod external;
mod open;
mod recent;
mod scheme;
mod vault;
mod watch;

use connect::ConnState;
use recent::RecentState;
use leaf_core::{git, Backlink, Credentials, FileNode, MoveResult, GitStatus, LeafError, PullOutcome, RemoteRepo, SearchHit, ServiceKind, WikiLink};
use tauri::{async_runtime::spawn_blocking, AppHandle, Manager, State};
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

/// LEAF_VAULT 환경 변수로 지정한 시작 볼트 (개발용).
/// 실행 인자의 경로(폴더·파일)는 `open.rs` 가 받아 `take_open_request` 로 넘긴다.
#[tauri::command]
fn initial_vault() -> Option<String> {
    std::env::var("LEAF_VAULT").ok().filter(|v| !v.is_empty())
}

// ---------------------------------------------------------------- 바깥에서 열기 (open.rs)

/// 끌어다 놓기·Dock·"다음으로 열기"·실행 인자로 들어온 경로를 가져가 할 일을 받는다. 없으면 None.
/// 볼트 밖 Office 등은 여기서 기본 앱으로 연다 (`open` 이 끝날 때까지 기다리므로 백그라운드에서).
#[tauri::command]
async fn take_open_request(app: AppHandle) -> Res<Option<open::OpenAction>> {
    blocking(move || open::take_request(&app)).await
}

/// 볼트 밖 단독 보기 문서 안의 링크를 따라간다 (그 파일 폴더 안쪽만).
#[tauri::command]
async fn loose_follow(app: AppHandle, rel: String) -> Res<open::OpenAction> {
    blocking(move || open::follow(&app, &rel)).await
}

/// 단독 보기를 끝낸다 (그 파일을 더는 제공하지 않는다).
#[tauri::command]
fn loose_close(app: AppHandle) {
    open::close_loose(&app)
}

#[tauri::command]
fn open_vault(app: tauri::AppHandle, state: State<VaultState>, watch: State<WatchState>, recent: State<RecentState>, path: String) -> Res<VaultInfo> {
    let info = state.open(&path)?;
    recent.touch(&info.root, false);
    watch.start(app, std::path::PathBuf::from(&info.root));
    Ok(info)
}

/// 볼트 목록 (최근에 연 순서). 원격·연결은 저장소에서 읽는다.
#[tauri::command]
fn vault_list(recent: State<RecentState>, conns: State<ConnState>) -> Vec<recent::VaultEntry> {
    recent.entries(&conns)
}

/// 목록에서만 지운다. 폴더와 파일은 그대로 둔다.
#[tauri::command]
fn vault_forget(recent: State<RecentState>, path: String) {
    recent.remove(&path)
}

/// 마지막으로 연 볼트 (앱 시작 때)
#[tauri::command]
fn last_vault(recent: State<RecentState>) -> Option<String> {
    recent.last()
}

/// 복제할 폴더 상태: "missing" | "empty" | "exists"
#[tauri::command]
fn path_state(path: String) -> Res<&'static str> {
    recent::path_state(&path)
}

#[derive(serde::Serialize)]
struct Created {
    /// 만든 항목의 볼트 상대 경로
    path: String,
    /// 만든 뒤 새로 스캔한 트리
    tree: Vec<FileNode>,
}

fn created(state: &VaultState, path: String) -> Res<Created> {
    with_vault(state, |v| {
        v.refresh()?;
        Ok(Created { path, tree: v.tree().to_vec() })
    })
}

/// 폴더 `dir`("" = 볼트 맨 위)에 새 markdown 문서를 만든다. 이름 규칙(.md 붙이기)·중복 검사·내용(`# 제목`)은 core.
#[tauri::command]
fn create_document(state: State<VaultState>, dir: String, name: String) -> Res<Created> {
    let path = leaf_core::vault::create_document(root_of(&state)?, &dir, &name)?;
    created(&state, path)
}

/// 폴더 `parent`("" = 볼트 맨 위)에 빈 폴더를 만든다 (core).
#[tauri::command]
fn create_folder(state: State<VaultState>, parent: String, name: String) -> Res<Created> {
    let path = leaf_core::vault::create_folder(root_of(&state)?, &parent, &name)?;
    created(&state, path)
}

/// 새 문서 이름 제안 ("새 문서", "새 문서 2" …, 확장자 없이) (core)
#[tauri::command]
fn suggest_document_name(state: State<VaultState>, dir: String) -> Res<String> {
    Ok(leaf_core::vault::suggest_document_name(root_of(&state)?, &dir))
}

/// 새 폴더 이름 제안 ("새 폴더", "새 폴더 2" …) (core)
#[tauri::command]
fn suggest_folder_name(state: State<VaultState>, parent: String) -> Res<String> {
    Ok(leaf_core::vault::suggest_folder_name(root_of(&state)?, &parent))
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

/// 옮기기 미리보기 (트리 drag & drop, "이동…"). 옮기지 않고 core가 고칠 링크를 계산한다.
/// 모든 md를 읽으므로 백그라운드 스레드에서 돌린다 (볼트 잠금은 루트를 얻을 때만 쥔다).
#[tauri::command]
async fn move_preview(state: State<'_, VaultState>, from: String, to_dir: String) -> Res<MoveResult> {
    let root = root_of(&state)?;
    blocking(move || leaf_core::vault::preview_move(&root, &from, &to_dir)).await
}

#[derive(serde::Serialize)]
struct MoveView {
    #[serde(flatten)]
    result: MoveResult,
    /// 옮긴 뒤 새로 스캔한 트리
    tree: Vec<FileNode>,
}

/// 파일·폴더를 `to_dir`("" = 볼트 맨 위)로 옮긴다. `update_links` 면 다른 문서의 링크도 새 위치로 고친다(core).
/// 커밋은 하지 않는다 (기존 동기화 흐름이 한다).
#[tauri::command]
async fn move_entry(state: State<'_, VaultState>, from: String, to_dir: String, update_links: bool) -> Res<MoveView> {
    let root = root_of(&state)?;
    let result = blocking(move || leaf_core::vault::move_entry(&root, &from, &to_dir, update_links)).await?;
    with_vault(&state, |v| {
        v.refresh()?;
        Ok(MoveView { result, tree: v.tree().to_vec() })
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

/// 앱 안에서 보여 줄 수 없는 파일인가(→ 기본 앱으로 연다)와 안내용 앱 이름. 판단은 scheme.rs `kind_of` 한 곳.
#[tauri::command]
fn external_info(state: State<VaultState>, path: String) -> Res<external::ExternalInfo> {
    external::info(&state, &path)
}

/// 볼트 파일을 OS 기본 앱으로 연다 (볼트 밖·.git 거절). macOS는 `open` 이 끝날 때까지 기다리므로 백그라운드에서.
#[tauri::command]
async fn open_external(app: AppHandle, path: String) -> Res<()> {
    blocking(move || external::open(&app.state::<VaultState>(), &path)).await
}

/// 볼트 파일을 Finder(탐색기)에서 보여 준다 (볼트 밖·.git 거절).
#[tauri::command]
fn reveal_file(state: State<VaultState>, path: String) -> Res<()> {
    external::reveal(&state, &path)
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

// ---------------------------------------------------------------- 내보내기 (export.rs)
// 저장 경로는 Rust 가 띄운 저장 대화상자에서만 받는다. 대화상자는 기다리는 동안 막히므로 백그라운드에서.

/// HTML 로 내보내기. `html`: 렌더러가 만든 단일 HTML (md 문서). 없으면 원본(html 파일)을 복사한다.
/// `name`: 기본 파일 이름(확장자 없이). 저장한 경로, 취소하면 None.
#[tauri::command]
async fn export_html(app: AppHandle, path: String, loose: bool, name: String, html: Option<String>) -> Res<Option<String>> {
    blocking(move || export::save_html(&app, &path, loose, &name, html)).await
}

/// Markdown 으로 내보내기 (core `write_markdown_export`, 이미지는 `<이름>_files/`).
#[tauri::command]
async fn export_markdown(app: AppHandle, path: String, name: String) -> Res<Option<export::MarkdownSaved>> {
    blocking(move || export::save_markdown(&app, &path, &name)).await
}

/// PDF 로 저장: 저장 대화상자 → 보이지 않는 창에서 렌더 → 인쇄 대화상자 없이 PDF 파일로 쓴다 (export.rs).
#[tauri::command]
async fn export_pdf(app: AppHandle, path: String, loose: bool, name: String) -> Res<Option<String>> {
    blocking(move || export::save_pdf(&app, &path, loose, &name)).await
}

// ---------------------------------------------------------------- git 서비스 연결 (connect.rs)

#[tauri::command]
fn conn_services() -> Vec<connect::ServiceInfo> {
    connect::services()
}

#[tauri::command]
fn conn_list(conns: State<ConnState>) -> Vec<connect::ConnView> {
    conns.list().iter().map(|c| conns.view(c)).collect()
}

/// "토큰으로 연결". GitHub/GitLab 은 API 로 토큰을 확인하므로 백그라운드에서.
#[tauri::command]
async fn conn_token(app: AppHandle, service: ServiceKind, host: Option<String>, token: String, username: Option<String>) -> Res<connect::ConnView> {
    blocking(move || {
        let s = app.state::<ConnState>();
        let c = s.connect_token(service, host.as_deref(), &token, username.as_deref())?;
        Ok(s.view(&c))
    })
    .await
}

/// 브라우저 승인 시작: 코드를 받아 돌려준다. 이어서 `conn_device_wait` 를 부른다.
/// `client_id`: 사용자가 입력한 애플리케이션 ID (비우면 기본값).
#[tauri::command]
async fn conn_device_start(app: AppHandle, service: ServiceKind, host: Option<String>, client_id: Option<String>) -> Res<connect::DeviceStart> {
    blocking(move || app.state::<ConnState>().device_start(service, host.as_deref(), client_id.as_deref())).await
}

/// 승인될 때까지 백그라운드에서 폴링한다. `conn_device_cancel` 로 취소하면 `denied`.
#[tauri::command]
async fn conn_device_wait(app: AppHandle, flow_id: String) -> Res<connect::ConnView> {
    blocking(move || {
        let s = app.state::<ConnState>();
        let c = s.device_wait(&flow_id)?;
        Ok(s.view(&c))
    })
    .await
}

#[tauri::command]
fn conn_device_cancel(conns: State<ConnState>, flow_id: String) {
    conns.device_cancel(&flow_id)
}

/// 연결 해제 (로컬에서 지움). 서비스 쪽 승인 취소 화면 주소를 돌려준다.
#[tauri::command]
fn conn_remove(conns: State<ConnState>, id: String) -> Res<Option<String>> {
    conns.remove(&id)
}

#[tauri::command]
async fn conn_repos(app: AppHandle, id: String) -> Res<Vec<RemoteRepo>> {
    blocking(move || app.state::<ConnState>().repositories(&id)).await
}

/// 열린 볼트의 원격에 쓸 연결 (저장소에 기억한 연결 우선, 네트워크 없음)
#[tauri::command]
fn conn_for_vault(state: State<VaultState>, conns: State<ConnState>) -> Res<Option<connect::ConnView>> {
    let root = root_of(&state)?;
    Ok(conns.for_repo(&root).map(|c| conns.view(&c)))
}

/// 열린 볼트에 쓸 연결을 기억한다 (`.git/config` 의 `leaf.connection`). None 이면 지움.
#[tauri::command]
fn conn_set_vault(state: State<VaultState>, id: Option<String>) -> Res<()> {
    git::set_repo_connection(root_of(&state)?, id.as_deref())
}

/// 주소에 맞는 연결 (clone 대화상자 표시용)
#[tauri::command]
fn conn_for_url(conns: State<ConnState>, url: String) -> Option<connect::ConnView> {
    conns.for_url(&url).map(|c| conns.view(&c))
}

/// 예전 호스트 단위 PAT 를 토큰 연결로 옮긴다. hosts = [(호스트, 예전 사용자 이름)]. 옮긴 수.
#[tauri::command]
async fn conn_migrate_legacy(app: AppHandle, hosts: Vec<(String, String)>) -> Res<usize> {
    blocking(move || Ok(app.state::<ConnState>().migrate_hosts(&hosts))).await
}

/// 열린 볼트의 원격에 쓸 자격 증명 (연결 → 예전 PAT → 없음)
fn vault_credentials(conns: &ConnState, root: &std::path::Path, username: &str) -> Res<Option<Credentials>> {
    let Some(url) = git::remote_url(root) else { return Ok(None) };
    let preferred = git::repo_connection(root);
    let (cred, id) = conns.credentials_for(&url, preferred.as_deref(), username)?;
    // 예전 PAT 를 옮겼으면 이 저장소에 기억해 둔다
    if preferred.is_none() {
        if let Some(id) = id {
            let _ = git::set_repo_connection(root, Some(&id));
        }
    }
    Ok(cred)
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

/// origin 주소를 바꾸고 쓸 연결을 기억한다 (`leaf.connection`, None 이면 지워서 주소로 고르게 한다).
/// `verify` 면 바꾼 뒤 fetch 로 확인하고, 실패하면 원래 주소·연결로 되돌리고 그 오류를 돌려준다.
#[tauri::command]
async fn git_set_remote(app: AppHandle, state: State<'_, VaultState>, url: String, connection: Option<String>, verify: bool, username: String) -> Res<Option<RemoteInfo>> {
    let root = root_of(&state)?;
    let url = url.trim().to_string();
    if url.is_empty() {
        return Err(LeafError::new(leaf_core::ErrorKind::InvalidPath, "원격 주소를 입력하세요"));
    }
    blocking(move || {
        let old_url = git::remote_url(&root);
        let old_conn = git::repo_connection(&root);
        git::set_remote_url(&root, &url)?;
        git::set_repo_connection(&root, connection.as_deref())?;
        if verify {
            let checked = (|| {
                let (cred, _) = app.state::<ConnState>().clone_credentials(&url, connection.as_deref(), false, &username)?;
                git::fetch(&root, cred.as_ref())
            })();
            if let Err(e) = checked {
                if let Some(old) = old_url {
                    let _ = git::set_remote_url(&root, &old);
                }
                let _ = git::set_repo_connection(&root, old_conn.as_deref());
                return Err(e);
            }
        }
        Ok(())
    })
    .await?;
    git_remote(state)
}

#[tauri::command]
fn git_status(state: State<VaultState>) -> Res<GitStatus> {
    git::status(root_of(&state)?)
}

/// 진행 중인 clone 취소 표시 (한 번에 하나)
#[derive(Default)]
struct CloneCancel(std::sync::atomic::AtomicBool);

/// clone. `connection` 이 있으면 그 연결로, `anonymous` 면 자격 증명 없이, 아니면 주소에 맞는 연결(없으면 예전 PAT).
/// 진행 상황은 `clone-progress` 이벤트(core `CloneProgress`, 100ms 간격)로 보낸다. `git_clone_cancel` 로 취소하면 `denied`.
/// 연결을 썼으면 새 저장소에 기억한다.
#[tauri::command]
async fn git_clone(app: AppHandle, url: String, dest: String, connection: Option<String>, anonymous: bool, username: String) -> Res<()> {
    use std::sync::atomic::Ordering;
    use tauri::Emitter;
    app.state::<CloneCancel>().0.store(false, Ordering::SeqCst);
    blocking(move || {
        let s = app.state::<ConnState>();
        let (cred, id) = s.clone_credentials(&url, connection.as_deref(), anonymous, &username)?;
        let mut last = std::time::Instant::now() - std::time::Duration::from_secs(1);
        let mut last_stage = String::new();
        let mut on_progress = |p: leaf_core::CloneProgress| {
            // 단계가 바뀌면 바로, 같은 단계는 100ms 에 한 번만 보낸다
            let stage = match &p {
                leaf_core::CloneProgress::Receiving { .. } => "receiving",
                leaf_core::CloneProgress::Resolving { .. } => "resolving",
                leaf_core::CloneProgress::Checkout { .. } => "checkout",
            };
            if stage != last_stage || last.elapsed() >= std::time::Duration::from_millis(100) {
                last = std::time::Instant::now();
                last_stage = stage.to_string();
                let _ = app.emit("clone-progress", &p);
            }
            !app.state::<CloneCancel>().0.load(Ordering::SeqCst)
        };
        git::clone_with_progress(&url, &dest, cred.as_ref(), &mut on_progress)?;
        if let Some(id) = id {
            let _ = git::set_repo_connection(&dest, Some(&id));
        }
        app.state::<RecentState>().touch(&dest, true);
        Ok(())
    })
    .await
}

#[tauri::command]
fn git_clone_cancel(cancel: State<CloneCancel>) {
    cancel.0.store(true, std::sync::atomic::Ordering::SeqCst);
}

#[tauri::command]
async fn git_pull(app: AppHandle, state: State<'_, VaultState>, username: String) -> Res<PullOutcome> {
    let root = root_of(&state)?;
    let outcome = blocking(move || {
        let cred = vault_credentials(&app.state::<ConnState>(), &root, &username)?;
        git::pull(&root, cred.as_ref())
    })
    .await?;
    with_vault(&state, |v| v.refresh())?;
    Ok(outcome)
}

/// 자동 동기화: commit -> pull -> push (core::git::sync). 작성자가 비면 core 기본값.
#[tauri::command]
async fn git_sync(
    app: AppHandle,
    state: State<'_, VaultState>,
    username: String,
    author_name: String,
    author_email: String,
) -> Res<git::SyncOutcome> {
    let root = root_of(&state)?;
    let outcome = blocking(move || {
        let cred = vault_credentials(&app.state::<ConnState>(), &root, &username)?;
        let author = (!author_name.trim().is_empty() && !author_email.trim().is_empty())
            .then(|| (author_name.trim().to_string(), author_email.trim().to_string()));
        git::sync(
            &root,
            cred.as_ref(),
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
async fn git_push(app: AppHandle, state: State<'_, VaultState>, username: String) -> Res<()> {
    let root = root_of(&state)?;
    blocking(move || {
        let cred = vault_credentials(&app.state::<ConnState>(), &root, &username)?;
        git::push(&root, cred.as_ref())
    })
    .await
}

#[tauri::command]
fn git_discard(state: State<VaultState>) -> Res<()> {
    git::discard_changes(root_of(&state)?)?;
    with_vault(&state, |v| v.refresh())
}

pub fn run() {
    let builder = tauri::Builder::default();
    // Windows: 두 번째 실행(연결 프로그램으로 열기, 아이콘에 놓기)의 인자를 이미 떠 있는 창에 넘기고 끝낸다. 첫 플러그인이어야 한다.
    #[cfg(windows)]
    let builder = builder.plugin(tauri_plugin_single_instance::init(|app, argv, cwd| {
        let paths = open::paths_from_args(argv, std::path::Path::new(&cwd));
        app.state::<open::OpenState>().push(app, paths);
    }));
    builder
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .manage(VaultState::default())
        .manage(WatchState::default())
        .manage(ConnState::default())
        .manage(RecentState::default())
        .manage(CloneCancel::default())
        .manage(export::PdfJobs::default())
        .manage(open::OpenState::default())
        .setup(|app| {
            // 연결 목록(비밀 아님)은 앱 설정 폴더에. 토큰은 키체인 (connect.rs).
            let dir = app.path().app_config_dir()?;
            app.state::<ConnState>().load(dir.join("connections.json"));
            app.state::<RecentState>().load(dir.join("vaults.json"));
            // 실행 인자로 받은 경로 (Windows 연결 프로그램·아이콘에 놓기, 터미널에서 `Leaf <경로>`)
            let cwd = std::env::current_dir().unwrap_or_default();
            let paths = open::paths_from_args(std::env::args(), &cwd);
            app.state::<open::OpenState>().push(app.handle(), paths);
            Ok(())
        })
        // 창에 파일·폴더를 끌어다 놓기. 경로는 OS 이벤트에서 Rust가 받는다 (프런트는 오버레이만 그린다).
        // 사이드바 안의 이동은 포인터 이벤트라서 이 이벤트와 겹치지 않는다.
        .on_window_event(|window, event| {
            if let tauri::WindowEvent::DragDrop(tauri::DragDropEvent::Drop { paths, .. }) = event {
                let app = window.app_handle();
                app.state::<open::OpenState>().push(app, paths.clone());
            }
        })
        .register_uri_scheme_protocol("leaf", |ctx, req| scheme::handle(ctx, req))
        .invoke_handler(tauri::generate_handler![
            initial_vault, take_open_request, loose_follow, loose_close, open_vault, vault_list, vault_forget, last_vault, path_state, create_document, create_folder, suggest_document_name, suggest_folder_name, delete_file, move_preview, move_entry, vault_titles, refresh_vault, vault_tree, home_path, resolve_wikilink, resolve_relative_link, doc_title, read_text, write_text, external_info, open_external, reveal_file,
            export_html, export_markdown, export_pdf,
            search, backlinks, outgoing_links,
            git_sync, git_provider,
            conn_services, conn_list, conn_token, conn_device_start, conn_device_wait, conn_device_cancel, conn_remove, conn_repos, conn_for_vault, conn_set_vault, conn_for_url, conn_migrate_legacy,
            git_remote, git_set_remote, git_convert_to_https, git_status, git_clone, git_clone_cancel, git_pull, git_commit, git_push, git_discard,
        ])
        .build(tauri::generate_context!())
        .expect("Leaf 실행 중 오류")
        .run(|_app, _event| {
            // macOS: Dock 아이콘에 놓기, Finder "다음으로 열기", 더블클릭(연결된 경우). 앱이 꺼져 있었어도 시작 직후 온다.
            #[cfg(target_os = "macos")]
            if let tauri::RunEvent::Opened { urls } = _event {
                let paths = urls.iter().filter_map(|u| u.to_file_path().ok()).collect();
                _app.state::<open::OpenState>().push(_app, paths);
            }
        });
}
