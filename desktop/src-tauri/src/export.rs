//! 문서 하나 내보내기: HTML · Markdown · PDF(인쇄).
//!
//! 저장 위치는 **Rust 가 띄운 저장 대화상자의 결과만** 쓴다. JS 는 경로를 넘기지 않는다
//! (JS 가 넘기는 것은 볼트 상대 경로와, HTML 의 경우 렌더러가 만든 문자열뿐).
//!
//! - HTML(md 문서): 렌더러 `LeafRender.exportHTML()` 결과(완결된 단일 HTML)를 받아 쓴다.
//! - HTML(html 파일): 원본 파일을 그대로 복사한다.
//! - Markdown: core `vault::write_markdown_export` (이미지는 `<이름>_files/` 로 함께 복사).
//! - PDF: 문서를 별도 "인쇄" 창에 띄우고 시스템 인쇄 창을 연다 (macOS "PDF로 저장", Windows "Microsoft Print to PDF").
//!   WKWebView 는 `window.print()` 를 처리하지 않아(wry UI delegate 에 printFrame 이 없음) 그 창에서
//!   `Webview::print()`(NSPrintOperation)를 부른다. Windows(WebView2)는 그 창 안에서 `window.print()` 가 동작한다.

use crate::vault::VaultState;
use leaf_core::{ErrorKind, LeafError};
use serde::Serialize;
use std::path::{Path, PathBuf};
use tauri::{AppHandle, Manager, Runtime, WebviewUrl, WebviewWindowBuilder};
use tauri_plugin_dialog::DialogExt;

type Res<T> = Result<T, LeafError>;

fn io_err(e: impl std::fmt::Display) -> LeafError {
    LeafError::new(ErrorKind::Io, e.to_string())
}

/// 내보낼 원본: 볼트 문서이거나, 볼트 밖 단독 보기 파일
fn source_file(app: &AppHandle, path: &str, loose: bool) -> Res<PathBuf> {
    let file = if loose {
        app.state::<crate::open::OpenState>().loose()
    } else {
        app.state::<VaultState>().abs_path(path)
    };
    file.filter(|f| f.is_file())
        .ok_or_else(|| LeafError::new(ErrorKind::InvalidPath, format!("파일을 찾을 수 없습니다: {path}")))
}

/// 저장 대화상자 (기본 폴더: 다운로드). 취소하면 None.
fn ask_save(app: &AppHandle, title: &str, file_name: &str, filter: (&str, &[&str])) -> Option<PathBuf> {
    let mut d = app.dialog().file().set_title(title).set_file_name(file_name).add_filter(filter.0, filter.1);
    if let Ok(dir) = app.path().download_dir() {
        d = d.set_directory(dir);
    }
    if let Some(w) = app.get_webview_window("main") {
        d = d.set_parent(&w);
    }
    d.blocking_save_file()?.into_path().ok()
}

/// 확장자가 없으면 붙인다 (Windows 대화상자에서 확장자를 지웠을 때).
fn with_ext(p: PathBuf, ext: &str) -> PathBuf {
    match p.extension() {
        Some(_) => p,
        None => p.with_extension(ext),
    }
}

fn display(p: &Path) -> String {
    p.to_string_lossy().into_owned()
}

/// HTML 로 내보내기. `html` 이 있으면 그 문자열(렌더러가 만든 단일 HTML)을, 없으면 원본 파일(html 문서)을 그대로 쓴다.
/// 저장한 경로를 돌려준다. 취소하면 None.
pub fn save_html(app: &AppHandle, path: &str, loose: bool, name: &str, html: Option<String>) -> Res<Option<String>> {
    // html 문자열이 없을 때만 원본을 복사한다 (원본이 html 파일인지 확인)
    let copy_from = match &html {
        Some(_) => None,
        None => {
            let f = source_file(app, path, loose)?;
            let ext = f.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
            if !matches!(ext.as_str(), "html" | "htm" | "xhtml") {
                return Err(LeafError::new(ErrorKind::InvalidPath, "HTML 문서만 원본 그대로 저장할 수 있습니다"));
            }
            Some(f)
        }
    };
    let Some(dest) = ask_save(app, "HTML로 저장", &format!("{name}.html"), ("HTML", &["html", "htm"])) else {
        return Ok(None);
    };
    let dest = with_ext(dest, "html");
    match (html, copy_from) {
        (Some(text), _) => std::fs::write(&dest, text).map_err(io_err)?,
        (None, Some(src)) => {
            if dunce::canonicalize(&src).ok() != dunce::canonicalize(&dest).ok() {
                std::fs::copy(&src, &dest).map_err(io_err)?;
            }
        }
        (None, None) => unreachable!(),
    }
    Ok(Some(display(&dest)))
}

#[derive(Serialize)]
pub struct MarkdownSaved {
    /// 저장한 md 파일 경로
    pub path: String,
    /// 함께 복사한 이미지 수
    pub assets: usize,
    /// 이미지 폴더 이름 (`<이름>_files`). 이미지가 없으면 None
    pub assets_dir: Option<String>,
}

/// Markdown 으로 내보내기 (볼트 md 문서만). 위키링크·이미지 경로 처리는 core.
pub fn save_markdown(app: &AppHandle, path: &str, name: &str) -> Res<Option<MarkdownSaved>> {
    source_file(app, path, false)?;
    let Some(dest) = ask_save(app, "Markdown으로 저장", &format!("{name}.md"), ("Markdown", &["md", "markdown"])) else {
        return Ok(None);
    };
    let dest = with_ext(dest, "md");
    let out = {
        let guard = app.state::<VaultState>();
        let lock = guard.lock();
        let vault = lock.as_ref().ok_or_else(|| LeafError::new(ErrorKind::InvalidPath, "열린 볼트가 없습니다"))?;
        // 원본 문서 자신에 쓰려 하면 core 가 거절한다
        leaf_core::vault::write_markdown_export(vault, path, &dest)?
    };
    let stem = dest.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_default();
    let assets = out.assets.len();
    Ok(Some(MarkdownSaved { path: display(&dest), assets, assets_dir: (assets > 0).then(|| format!("{stem}_files")) }))
}

// ---------------------------------------------------------------- PDF (인쇄 창)

const PRINT_LABEL_PREFIX: &str = "print-";

/// 문서를 인쇄 창에 띄운다. 창 안의 bridge.js(`?print`)가 렌더가 끝나면 `/__print-ready` 를 요청하고,
/// 그때 `print_ready` 가 인쇄 창을 연다.
pub fn open_print_window(app: &AppHandle, path: &str, loose: bool, name: &str) -> Res<()> {
    let file = source_file(app, path, loose)?;
    let origin = if cfg!(windows) { "http://leaf.localhost" } else { "leaf://localhost" };
    let enc = |s: &str| s.split('/').map(|p| percent_encoding::utf8_percent_encode(p, percent_encoding::NON_ALPHANUMERIC).to_string()).collect::<Vec<_>>().join("/");
    let url = if loose {
        let fname = file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        format!("{origin}/loose/{}?print", enc(&fname))
    } else {
        format!("{origin}/vault/{}?print", enc(path))
    };
    let url: tauri::Url = url.parse().map_err(io_err)?;
    // 이전 인쇄 창이 남아 있으면 닫는다 (한 번에 하나)
    for (label, w) in app.webview_windows() {
        if label.starts_with(PRINT_LABEL_PREFIX) {
            let _ = w.destroy();
        }
    }
    let label = format!("{PRINT_LABEL_PREFIX}{}", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0));
    let mut b = WebviewWindowBuilder::new(app, &label, WebviewUrl::CustomProtocol(url))
        .title(format!("인쇄 · {name}"))
        .inner_size(820.0, 960.0)
        .min_inner_size(480.0, 400.0);
    if let Some(main) = app.get_webview_window("main") {
        if let Ok(pos) = main.outer_position() {
            let scale = main.scale_factor().unwrap_or(1.0);
            let p = pos.to_logical::<f64>(scale);
            b = b.position(p.x + 60.0, p.y + 40.0);
        }
    }
    b.build().map_err(io_err)?;
    Ok(())
}

pub fn is_print_window(label: &str) -> bool {
    label.starts_with(PRINT_LABEL_PREFIX)
}

/// 인쇄 창의 문서가 준비됐다 (`/__print-ready`). 응답 본문: "native" = 앱이 인쇄 창을 연다, "js" = 문서가 window.print() 를 부른다.
pub fn print_ready<R: Runtime>(app: &AppHandle<R>, label: &str) -> &'static str {
    if !is_print_window(label) {
        return "none";
    }
    #[cfg(target_os = "macos")]
    {
        let Some(w) = app.get_webview_window(label) else { return "none" };
        // 응답을 먼저 돌려준 뒤 연다 (스킴 처리 중에 모달을 띄우지 않는다)
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(150));
            let _ = w.set_focus();
            if w.print().is_ok() {
                watch_print_sheet(w);
            }
        });
        "native"
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = app;
        "js"
    }
}

/// 인쇄가 끝났다 (`/__print-done`, Windows: afterprint). 인쇄 창을 닫는다.
pub fn print_done<R: Runtime>(app: &AppHandle<R>, label: &str) {
    if !is_print_window(label) {
        return;
    }
    if let Some(w) = app.get_webview_window(label) {
        std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(300));
            let _ = w.close();
        });
    }
}

/// macOS: 인쇄 시트(와 이어지는 "PDF로 저장" 시트)가 모두 닫히면 창을 숨기고, 잠시 뒤 없앤다.
/// wry 의 인쇄는 완료 콜백이 없어서 창의 `attachedSheet` 를 살핀다. PDF 쓰기가 별도 스레드에서 이어질 수 있어 바로 없애지 않는다.
#[cfg(target_os = "macos")]
fn watch_print_sheet<R: Runtime>(w: tauri::WebviewWindow<R>) {
    use std::time::Duration;
    let has_sheet = |w: &tauri::WebviewWindow<R>| -> Option<bool> {
        let (tx, rx) = std::sync::mpsc::channel();
        w.with_webview(move |pv| {
            let win = pv.ns_window() as *mut objc2::runtime::AnyObject;
            let sheet: *mut objc2::runtime::AnyObject = if win.is_null() {
                std::ptr::null_mut()
            } else {
                unsafe { objc2::msg_send![win, attachedSheet] }
            };
            let _ = tx.send(!sheet.is_null());
        })
        .ok()?;
        rx.recv_timeout(Duration::from_secs(2)).ok()
    };
    let mut seen = false;
    let mut idle = 0;
    for _ in 0..(60 * 60 * 2) {
        std::thread::sleep(Duration::from_millis(500));
        let Some(open) = has_sheet(&w) else { return }; // 사용자가 창을 닫았다
        if open {
            seen = true;
            idle = 0;
        } else if seen {
            idle += 1;
            // 인쇄 시트 → PDF 저장 시트 사이의 짧은 틈은 기다린다
            if idle >= 3 {
                let _ = w.hide();
                std::thread::sleep(Duration::from_secs(30));
                let _ = w.destroy();
                return;
            }
        } else if idle > 20 {
            return; // 시트가 끝내 안 떴다: 창은 사용자가 닫는다
        } else {
            idle += 1;
        }
    }
}
