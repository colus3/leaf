//! `leaf://` 커스텀 스킴 처리 (렌더러 계약, CLAUDE.md 참고).
//!
//! Tauri의 커스텀 스킴은 Windows(WebView2)에서 `http://leaf.localhost/…`가 되어 host를 쓸 수 없다.
//! 그래서 계약의 host(app, vault, wikilink)를 경로 prefix로 옮겨 라우팅한다.
//!
//! - `<origin>/app/<경로>`      번들된 shared/renderer/web 파일
//! - `<origin>/vault/<상대경로>`  볼트 파일 (md·텍스트는 HTML 껍데기, `?raw`면 원본)
//! - `<origin>/wikilink/<이름>`   이름으로 파일을 찾아 원본을 제공 (이미지 임베드 등)
//!
//! - `<origin>/loose/<이름>`     볼트 밖 단독 보기 파일 하나(open.rs가 기억한 것)와 그 폴더 안의 이미지·CSS·JS·글꼴만
//!
//! `<origin>`은 macOS에서 `leaf://localhost`, Windows에서 `http://leaf.localhost`다.
//! iOS 구현과의 호환을 위해 `leaf://app/…`처럼 host가 계약 이름인 요청도 받아 준다.

use crate::vault::VaultState;
use percent_encoding::percent_decode_str;
use std::path::{Path, PathBuf};
use tauri::http::{header, Request, Response, StatusCode};
use tauri::{AppHandle, Manager, Runtime, UriSchemeContext};

/// 문서 안에서 링크 클릭을 부모(앱 UI)로 넘기는 스크립트. 껍데기와 HTML 문서에 주입한다.
const BRIDGE_JS: &str = include_str!("bridge.js");

pub fn handle<R: Runtime>(ctx: UriSchemeContext<'_, R>, req: Request<Vec<u8>>) -> Response<Vec<u8>> {
    let app = ctx.app_handle();
    let uri = req.uri();
    let host = uri.host().unwrap_or("");
    let path = percent_decode_str(uri.path()).decode_utf8_lossy().into_owned();
    let query = uri.query().unwrap_or("");

    // origin: 껍데기 안에서 만드는 URL(leaf.css 등)이 같은 출처를 가리키게 한다.
    let origin = match uri.scheme_str() {
        Some(s) => format!("{s}://{}", uri.authority().map(|a| a.as_str()).unwrap_or("localhost")),
        None => "leaf://localhost".to_string(),
    };

    // host가 계약 이름이면 prefix로 바꿔서 같은 경로로 처리한다.
    let route = match host {
        "app" | "vault" | "wikilink" => format!("/{host}{path}"),
        _ => path,
    };
    let route = route.as_str();

    if route == "/__bridge.js" {
        return ok(BRIDGE_JS.as_bytes().to_vec(), "text/javascript; charset=utf-8");
    }
    // PDF 내보내기 인쇄 창의 신호 (export.rs). 인쇄 창(label `print-…`)이 보낸 것만 처리한다.
    if route == "/__print-ready" {
        return ok(crate::export::print_ready(app, ctx.webview_label()).as_bytes().to_vec(), "text/plain; charset=utf-8");
    }
    if route == "/__print-done" {
        crate::export::print_done(app, ctx.webview_label());
        return ok(Vec::new(), "text/plain; charset=utf-8");
    }
    if let Some(rest) = route.strip_prefix("/app/") {
        return serve_app(app, rest);
    }
    let state = app.state::<VaultState>();
    if let Some(rest) = route.strip_prefix("/vault/") {
        let Some(file) = state.abs_path(rest) else { return not_found(route) };
        let raw = query.split('&').any(|q| q == "raw");
        // `?preview`: 편집 중 나란히 보기의 미리보기. 껍데기에 LEAF.preview = true 를 넣는다 (스크립트 실행 안 함).
        let preview = query.split('&').any(|q| q == "preview");
        return if raw { serve_raw(&file) } else { serve_document(app, &file, &origin, preview) };
    }
    if let Some(rest) = route.strip_prefix("/loose/") {
        return serve_loose(app, rest, &origin);
    }
    if let Some(rest) = route.strip_prefix("/wikilink/") {
        let Some(rel) = state.resolve_wikilink(rest) else { return not_found(route) };
        let Some(file) = state.abs_path(&rel) else { return not_found(route) };
        return serve_raw(&file);
    }
    not_found(route)
}

/// 볼트 밖 단독 보기. 기억한 파일 자체는 렌더링(md·텍스트 껍데기, HTML 브리지)하고,
/// 같은 폴더 아래의 자원(이미지 등)만 원본으로 준다. 다른 파일은 404.
fn serve_loose<R: Runtime>(app: &AppHandle<R>, rest: &str, origin: &str) -> Response<Vec<u8>> {
    let Some(file) = app.state::<crate::open::OpenState>().loose() else { return not_found(rest) };
    let name = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    if rest == name {
        let ctx = ShellCtx { wikilink_base: format!("{origin}/loose/"), vault: false, preview: false };
        return match kind_of(&file) {
            Kind::Markdown => shell(app, &file, origin, "markdown", None, &ctx),
            Kind::Code(lang) => shell(app, &file, origin, "code", lang, &ctx),
            Kind::Html => serve_html(&file, origin),
            Kind::Inline => serve_raw(&file),
            Kind::External => not_found(rest),
        };
    }
    match crate::open::loose_asset_path(&file, rest) {
        Some(asset) if crate::open::is_loose_asset(&asset) && asset.is_file() => serve_raw(&asset),
        _ => not_found(rest),
    }
}

fn web_root<R: Runtime>(app: &AppHandle<R>) -> Option<PathBuf> {
    // 개발 빌드는 저장소의 원본을 바로 읽어서 렌더러 수정이 재빌드 없이 반영되게 한다.
    if cfg!(debug_assertions) {
        return Some(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../shared/renderer/web"));
    }
    app.path().resource_dir().ok().map(|d| d.join("web"))
}

fn serve_app<R: Runtime>(app: &AppHandle<R>, rest: &str) -> Response<Vec<u8>> {
    let Some(root) = web_root(app) else { return not_found(rest) };
    let Ok(root) = dunce::canonicalize(&root) else { return not_found(rest) };
    let Ok(file) = dunce::canonicalize(root.join(rest)) else { return not_found(rest) };
    if !file.starts_with(&root) {
        return not_found(rest);
    }
    serve_raw(&file)
}

/// 볼트 파일을 앱이 어떻게 보여 주는가. **앱 안에서 렌더링할지, OS 기본 앱으로 열지는 여기서만 정한다.**
pub(crate) enum Kind {
    Markdown,
    Code(Option<String>),
    Html,
    /// 웹뷰가 그대로 보여 주는 파일 (PDF, 이미지)
    Inline,
    /// 앱 안에서 보여 줄 수 없는 파일 (Office, 한글, iWork, 압축, 동영상 등) → OS 기본 앱으로 연다
    External,
}

pub(crate) fn kind_of(file: &Path) -> Kind {
    let ext = file.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "md" | "markdown" => Kind::Markdown,
        "html" | "htm" | "xhtml" => Kind::Html,
        "txt" | "log" => Kind::Code(None),
        "json" | "yaml" | "yml" | "toml" | "xml" | "csv" | "js" | "mjs" | "ts" | "tsx" | "jsx" | "css" | "py"
        | "rs" | "go" | "java" | "kt" | "swift" | "c" | "h" | "cpp" | "sh" | "sql" | "rb" => {
            let lang = match ext.as_str() {
                "yml" => "yaml",
                "mjs" => "javascript",
                "sh" => "bash",
                other => other,
            };
            Kind::Code(Some(lang.to_string()))
        }
        // core FileKind::Pdf·Image 와 같은 목록
        "pdf" | "png" | "jpg" | "jpeg" | "gif" | "svg" | "webp" | "bmp" | "ico" | "avif" => Kind::Inline,
        // 모르는 확장자(확장자 없음, .ini, .gitignore 등)는 내용으로 정한다: 텍스트면 앱 안에서, 아니면 기본 앱.
        _ if looks_like_text(file) => Kind::Code(None),
        _ => Kind::External,
    }
}

/// 앞부분이 NUL 없는 UTF-8이면 텍스트로 본다. (xlsx·pptx·docx·hwpx는 zip, xls·doc·hwp는 OLE라 바이너리)
fn looks_like_text(file: &Path) -> bool {
    use std::io::Read;
    let Ok(f) = std::fs::File::open(file) else { return false };
    let mut buf = Vec::with_capacity(8192);
    if f.take(8192).read_to_end(&mut buf).is_err() {
        return false;
    }
    if buf.contains(&0) {
        return false;
    }
    match std::str::from_utf8(&buf) {
        Ok(_) => true,
        // 8KB 경계에서 잘린 멀티바이트 문자는 텍스트로 인정한다
        Err(e) => e.error_len().is_none(),
    }
}

/// md·텍스트는 렌더링 껍데기로 감싸고, HTML은 브리지만 주입해서, 나머지는 그대로 보낸다.
fn serve_document<R: Runtime>(app: &AppHandle<R>, file: &Path, origin: &str, preview: bool) -> Response<Vec<u8>> {
    let ctx = ShellCtx { preview, ..ShellCtx::vault(origin) };
    match kind_of(file) {
        Kind::Markdown => shell(app, file, origin, "markdown", None, &ctx),
        Kind::Code(lang) => shell(app, file, origin, "code", lang, &ctx),
        Kind::Html => serve_html(file, origin),
        // External 은 UI가 기본 앱으로 열고 iframe에 싣지 않는다. 직접 요청되면 원본을 준다.
        Kind::Inline | Kind::External => serve_raw(file),
    }
}

fn serve_html(file: &Path, origin: &str) -> Response<Vec<u8>> {
    match std::fs::read(file) {
        Ok(bytes) => {
            let html = String::from_utf8_lossy(&bytes).into_owned();
            ok(inject_bridge(&html, origin).into_bytes(), "text/html; charset=utf-8")
        }
        Err(_) => not_found(&file.to_string_lossy()),
    }
}

/// 껍데기가 볼트 문서인가, 볼트 밖 단독 보기인가
struct ShellCtx {
    /// 위키링크·임베드 URL 접두어. 단독 보기는 그 파일 폴더 기준(`/loose/`)으로 찾는다.
    wikilink_base: String,
    /// 볼트의 파일 목록·별칭을 넣는가 (없는 위키링크 표시). 단독 보기는 넣지 않는다.
    vault: bool,
    /// 편집 중 미리보기 (`?preview`). 렌더러가 문서 안 스크립트를 실행하지 않고, 앱이 `LeafRender.update`로 다시 그린다.
    preview: bool,
}

impl ShellCtx {
    fn vault(origin: &str) -> Self {
        ShellCtx { wikilink_base: format!("{origin}/wikilink/"), vault: true, preview: false }
    }
}

fn shell<R: Runtime>(app: &AppHandle<R>, file: &Path, origin: &str, mode: &str, language: Option<String>, ctx: &ShellCtx) -> Response<Vec<u8>> {
    let Ok(bytes) = std::fs::read(file) else { return not_found(&file.to_string_lossy()) };
    let source = String::from_utf8_lossy(&bytes).into_owned();
    let leaf = serde_json::json!({
        "mode": mode,
        "source": source,
        "language": language,
        "preview": ctx.preview,
        // 경로 prefix 라우팅에 맞춘 URL 접두어 (leaf.js가 읽는다)
        "appBase": format!("{origin}/app/"),
        "wikilinkBase": ctx.wikilink_base,
        // 볼트 파일 목록: 렌더러가 없는 위키링크에 a.wikilink.missing을 붙인다.
        // frontmatter aliases(볼트 전체 합집합): 별칭으로 걸린 위키링크도 "없는 링크"로 보지 않게 한다.
        "aliases": app.state::<VaultState>().lock().as_ref().filter(|_| ctx.vault).map(|v| v.aliases().into_iter().map(|(a, _)| a).collect::<Vec<_>>()),
        "pages": app.state::<VaultState>().lock().as_ref().filter(|_| ctx.vault).map(|v| v.files().iter().map(|f| f.path.clone()).collect::<Vec<_>>()),
    });
    // 문서 안의 </script>가 태그를 닫지 못하게 "<"를 이스케이프한다.
    let json = leaf.to_string().replace('<', "\\u003c");
    let title = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let app = format!("{origin}/app");
    let html = format!(
        r#"<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<title>{title}</title>
<link rel="stylesheet" href="{app}/vendor/katex/katex.min.css">
<link rel="stylesheet" href="{app}/vendor/hljs/github.css" media="print, (prefers-color-scheme: light)">
<link rel="stylesheet" href="{app}/vendor/hljs/github-dark.css" media="screen and (prefers-color-scheme: dark)">
<link rel="stylesheet" href="{app}/leaf.css">
<style>
/* macOS 오버레이 스크롤바는 iframe 안에서 위치 표시가 안 보일 수 있어, 항상 보이는 얇은 스크롤바를 쓴다. */
html::-webkit-scrollbar {{ width: 12px; height: 12px; }}
html::-webkit-scrollbar-track {{ background: transparent; }}
html::-webkit-scrollbar-thumb {{ background: rgba(128,128,128,.4); border: 3px solid transparent; background-clip: padding-box; border-radius: 6px; }}
html::-webkit-scrollbar-thumb:hover {{ background: rgba(128,128,128,.65); background-clip: padding-box; }}
</style>
</head>
<body>
<article id="leaf-doc" class="leaf-doc"></article>
<script>window.LEAF = {json};</script>
<script src="{app}/vendor/markdown-it.min.js"></script>
<script src="{app}/vendor/markdown-it-footnote.min.js"></script>
<script src="{app}/vendor/markdown-it-task-lists.min.js"></script>
<script src="{app}/vendor/katex/katex.min.js"></script>
<script src="{app}/vendor/texmath.js"></script>
<script src="{app}/vendor/hljs/highlight.min.js"></script>
<script src="{app}/leaf.js"></script>
<script src="{origin}/__bridge.js"></script>
</body>
</html>"#,
        title = escape(&title),
    );
    ok(html.into_bytes(), "text/html; charset=utf-8")
}

fn inject_bridge(html: &str, origin: &str) -> String {
    let tag = format!(r#"<script src="{origin}/__bridge.js"></script>"#);
    let lower = html.to_lowercase();
    // <head> 바로 뒤에 넣고, 없으면 맨 앞에 넣는다. (문서 스크립트보다 먼저 등록되어야 클릭을 놓치지 않는다)
    if let Some(i) = lower.find("<head") {
        if let Some(close) = lower[i..].find('>') {
            let at = i + close + 1;
            return format!("{}{}{}", &html[..at], tag, &html[at..]);
        }
    }
    format!("{tag}{html}")
}

fn serve_raw(file: &Path) -> Response<Vec<u8>> {
    match std::fs::read(file) {
        Ok(data) => {
            let mime = match file.extension().and_then(|e| e.to_str()) {
                Some("js" | "mjs") => "text/javascript; charset=utf-8".to_string(),
                _ => {
                    let m = mime_guess::from_path(file).first_or_octet_stream();
                    if m.type_() == "text" { format!("{m}; charset=utf-8") } else { m.to_string() }
                }
            };
            ok(data, &mime)
        }
        Err(_) => not_found(&file.to_string_lossy()),
    }
}

fn ok(body: Vec<u8>, mime: &str) -> Response<Vec<u8>> {
    Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, mime)
        .header(header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")
        .header(header::CACHE_CONTROL, "no-store")
        .body(body)
        .unwrap()
}

fn not_found(what: &str) -> Response<Vec<u8>> {
    Response::builder()
        .status(StatusCode::NOT_FOUND)
        .header(header::CONTENT_TYPE, "text/plain; charset=utf-8")
        .body(format!("Not found: {what}").into_bytes())
        .unwrap()
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}
