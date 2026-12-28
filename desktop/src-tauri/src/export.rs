//! 문서 하나를 다른 형식으로 저장: HTML · Markdown · PDF. (화면 용어는 "다른 형식으로 저장")
//!
//! 저장 위치는 **Rust 가 띄운 저장 대화상자의 결과만** 쓴다. JS 는 경로를 넘기지 않는다
//! (JS 가 넘기는 것은 볼트 상대 경로와, HTML 의 경우 렌더러가 만든 문자열뿐).
//!
//! - HTML(md 문서): 렌더러 `LeafRender.exportHTML()` 결과(완결된 단일 HTML)를 받아 쓴다.
//! - HTML(html 파일): 원본 파일을 그대로 복사한다.
//! - Markdown: core `vault::write_markdown_export` (이미지는 `<이름>_files/` 로 함께 복사).
//! - PDF: 문서를 보이지 않는 창에 띄우고, 렌더가 끝나면 인쇄 대화상자 없이 PDF 파일로 바로 쓴다 (페이지 나눔 포함).
//!   macOS: WKWebView `printOperationWithPrintInfo:` + NSPrintInfo(jobDisposition = NSPrintSaveJob, A4).
//!   Windows: WebView2 `ICoreWebView2_7::PrintToPdf`.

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

// ---------------------------------------------------------------- PDF

const PDF_LABEL_PREFIX: &str = "pdf-";
/// 렌더가 끝나기를 기다리는 최대 시간 (Mermaid·이미지가 많은 문서)
const PDF_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(120);

/// A4 (포인트, 1pt = 1/72in) 와 여백. 여백은 leaf.css `@media print` 의 `@page { margin: 16mm 15mm 18mm }` 와 맞춘다.
#[cfg_attr(not(any(target_os = "macos", windows)), allow(dead_code))]
mod page {
    pub const MM: f64 = 72.0 / 25.4;
    pub const WIDTH_MM: f64 = 210.0;
    pub const HEIGHT_MM: f64 = 297.0;
    pub const TOP_MM: f64 = 16.0;
    pub const SIDE_MM: f64 = 15.0;
    pub const BOTTOM_MM: f64 = 18.0;
}

/// 숨은 창 label → (저장 경로, 결과를 기다리는 쪽)
#[derive(Default)]
pub struct PdfJobs(std::sync::Mutex<std::collections::HashMap<String, PdfJob>>);
type PdfJob = (PathBuf, std::sync::mpsc::Sender<Res<()>>);

/// PDF 로 저장. 저장 대화상자에서 경로를 받고 파일을 만든다. 저장한 경로, 취소하면 None.
pub fn save_pdf(app: &AppHandle, path: &str, loose: bool, name: &str) -> Res<Option<String>> {
    source_file(app, path, loose)?;
    let Some(dest) = ask_save(app, "PDF로 저장", &format!("{name}.pdf"), ("PDF", &["pdf"])) else {
        return Ok(None);
    };
    let dest = with_ext(dest, "pdf");
    write_pdf(app, path, loose, &dest)?;
    Ok(Some(display(&dest)))
}

/// 문서를 보이지 않는 창에 렌더해서 `dest` 에 PDF 로 쓴다. 끝날 때까지 기다린다 (메인 스레드에서 부르지 말 것).
/// 창 안의 bridge.js(`?print`)가 렌더(`LeafRender.preparePrint()`)가 끝나면 `/__print-ready` 를 요청하고,
/// 그때 `print_ready` 가 PDF 를 쓴다.
pub fn write_pdf(app: &AppHandle, path: &str, loose: bool, dest: &Path) -> Res<()> {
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
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let label = format!("{PDF_LABEL_PREFIX}{}", SEQ.fetch_add(1, std::sync::atomic::Ordering::SeqCst));
    let (tx, rx) = std::sync::mpsc::channel();
    app.state::<PdfJobs>().0.lock().unwrap_or_else(|e| e.into_inner()).insert(label.clone(), (dest.to_path_buf(), tx));
    // 화면 크기는 A4 본문 폭에 가깝게 (Mermaid 등이 잰 크기가 인쇄 폭과 비슷하도록)
    let built = WebviewWindowBuilder::new(app, &label, WebviewUrl::CustomProtocol(url))
        .title("Leaf PDF")
        .inner_size(800.0, 1100.0)
        .visible(false)
        .focused(false)
        .skip_taskbar(true)
        .build();
    let result = match built {
        Ok(_) => match rx.recv_timeout(PDF_TIMEOUT) {
            Ok(r) => r,
            Err(_) => Err(LeafError::new(ErrorKind::Io, "PDF를 만들지 못했습니다 (시간 초과)")),
        },
        Err(e) => Err(io_err(e)),
    };
    app.state::<PdfJobs>().0.lock().unwrap_or_else(|e| e.into_inner()).remove(&label);
    if let Some(w) = app.get_webview_window(&label) {
        let _ = w.destroy();
    }
    result?;
    match std::fs::metadata(dest) {
        Ok(m) if m.len() > 0 => Ok(()),
        _ => Err(LeafError::new(ErrorKind::Io, "PDF 파일이 만들어지지 않았습니다")),
    }
}

/// 숨은 창의 문서가 렌더를 마쳤다 (`/__print-ready`). PDF 를 쓰기 시작한다. 결과는 `write_pdf` 가 기다린다.
pub fn print_ready<R: Runtime>(app: &AppHandle<R>, label: &str) {
    if !label.starts_with(PDF_LABEL_PREFIX) {
        return;
    }
    let Some(jobs) = app.try_state::<PdfJobs>() else { return };
    let Some((dest, tx)) = jobs.0.lock().unwrap_or_else(|e| e.into_inner()).remove(label) else { return };
    let Some(w) = app.get_webview_window(label) else {
        let _ = tx.send(Err(LeafError::new(ErrorKind::Io, "PDF 창이 없습니다")));
        return;
    };
    // 스킴 응답을 먼저 돌려준 뒤 (스킴 처리 안에서 인쇄를 돌리지 않는다)
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(50));
        let _ = std::fs::remove_file(&dest); // 덮어쓰기 (이미 있으면 결과 확인이 헷갈리지 않게)
        platform_pdf(&w, dest, tx);
    });
}

#[cfg(not(any(target_os = "macos", windows)))]
fn platform_pdf<R: Runtime>(_w: &tauri::WebviewWindow<R>, _dest: PathBuf, tx: std::sync::mpsc::Sender<Res<()>>) {
    let _ = tx.send(Err(LeafError::new(ErrorKind::Io, "이 플랫폼에서는 PDF로 저장할 수 없습니다")));
}

/// macOS: NSPrintOperation 을 패널 없이 "파일로 저장" 작업으로 돌린다.
/// `runOperation`(동기)은 WKWebView 에서 빈 페이지가 나올 수 있어, 창에 붙인 modal 실행 + 완료 delegate 를 쓴다.
#[cfg(target_os = "macos")]
fn platform_pdf<R: Runtime>(w: &tauri::WebviewWindow<R>, dest: PathBuf, tx: std::sync::mpsc::Sender<Res<()>>) {
    let fail = tx.clone();
    let r = w.with_webview(move |pv| {
        if let Err(e) = unsafe { mac::print_to_pdf(pv.inner().cast(), pv.ns_window().cast(), &dest, tx) } {
            let _ = fail.send(Err(e));
        }
    });
    if let Err(e) = r {
        // with_webview 가 실패하면 클로저(와 tx)는 버려지고 write_pdf 는 끊긴 채널로 끝난다
        eprintln!("PDF: with_webview 실패: {e}");
    }
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{page, ErrorKind, LeafError, Res};
    use objc2::rc::Retained;
    use objc2::runtime::{AnyObject, Bool, NSObject};
    use objc2::{define_class, msg_send, sel, AllocAnyThread, ClassType};
    use objc2_foundation::{NSPoint, NSRect, NSSize, NSString, NSURL};
    use std::ffi::c_void;
    use std::path::Path;
    use std::sync::mpsc::Sender;

    type Done = Sender<Res<()>>;

    define_class!(
        // 인쇄(파일 저장) 작업이 끝나면 불린다. contextInfo 로 결과 채널(Box<Done>)을 받는다.
        #[unsafe(super(NSObject))]
        #[name = "LeafPdfPrintDelegate"]
        struct PdfDelegate;

        impl PdfDelegate {
            #[unsafe(method(printOperationDidRun:success:contextInfo:))]
            fn did_run(&self, _op: *mut AnyObject, success: Bool, ctx: *mut c_void) {
                if ctx.is_null() {
                    return;
                }
                let tx = unsafe { Box::from_raw(ctx.cast::<Done>()) };
                let _ = tx.send(if success.as_bool() { Ok(()) } else { Err(LeafError::new(ErrorKind::Io, "PDF를 만들지 못했습니다")) });
            }
        }
    );

    extern "C" {
        // AppKit 상수 (NSPrintInfo.h)
        static NSPrintSaveJob: &'static NSString;
        static NSPrintJobSavingURL: &'static NSString;
    }

    pub unsafe fn print_to_pdf(webview: *mut AnyObject, window: *mut AnyObject, dest: &Path, tx: Done) -> Res<()> {
        if webview.is_null() || window.is_null() {
            return Err(LeafError::new(ErrorKind::Io, "PDF 창을 찾지 못했습니다"));
        }
        let mm = page::MM;
        // 공유 설정을 건드리지 않게 복사본을 쓴다
        let shared: *mut AnyObject = msg_send![objc2::class!(NSPrintInfo), sharedPrintInfo];
        let info: Retained<AnyObject> = msg_send![shared, copy];
        let _: () = msg_send![&*info, setPaperSize: NSSize::new(page::WIDTH_MM * mm, page::HEIGHT_MM * mm)];
        let _: () = msg_send![&*info, setOrientation: 0isize]; // portrait
        let _: () = msg_send![&*info, setTopMargin: page::TOP_MM * mm];
        let _: () = msg_send![&*info, setBottomMargin: page::BOTTOM_MM * mm];
        let _: () = msg_send![&*info, setLeftMargin: page::SIDE_MM * mm];
        let _: () = msg_send![&*info, setRightMargin: page::SIDE_MM * mm];
        // 가로는 폭에 맞추고(NSPrintingPaginationModeFit = 1), 세로는 자동으로 나눈다(Automatic = 0)
        let _: () = msg_send![&*info, setHorizontalPagination: 1isize];
        let _: () = msg_send![&*info, setVerticalPagination: 0isize];
        let _: () = msg_send![&*info, setHorizontallyCentered: false];
        let _: () = msg_send![&*info, setVerticallyCentered: false];
        let _: () = msg_send![&*info, setJobDisposition: NSPrintSaveJob];
        let url = NSURL::fileURLWithPath(&NSString::from_str(&dest.to_string_lossy()));
        let dict: *mut AnyObject = msg_send![&*info, dictionary];
        let _: () = msg_send![dict, setObject: &*url, forKey: NSPrintJobSavingURL];

        let op: *mut AnyObject = msg_send![webview, printOperationWithPrintInfo: &*info];
        if op.is_null() {
            return Err(LeafError::new(ErrorKind::Io, "PDF를 만들지 못했습니다 (인쇄 작업 없음)"));
        }
        let _: () = msg_send![op, setShowsPrintPanel: false];
        let _: () = msg_send![op, setShowsProgressPanel: false];
        // WKWebView 인쇄 뷰는 크기가 0 이면 빈 페이지가 나온다
        let view: *mut AnyObject = msg_send![op, view];
        if !view.is_null() {
            let bounds: NSRect = msg_send![webview, bounds];
            let frame = if bounds.size.width > 0.0 { bounds } else { NSRect::new(NSPoint::new(0.0, 0.0), NSSize::new(800.0, 1100.0)) };
            let _: () = msg_send![view, setFrame: frame];
        }
        // delegate 는 작고 앱이 살아 있는 동안 한 번만 만든다
        static DELEGATE: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
        let delegate = *DELEGATE.get_or_init(|| {
            let d: Retained<PdfDelegate> = msg_send![PdfDelegate::alloc(), init];
            Retained::into_raw(d) as usize
        }) as *mut AnyObject;
        let _ = PdfDelegate::class(); // 클래스 등록 확인
        let ctx = Box::into_raw(Box::new(tx)).cast::<c_void>();
        let _: () = msg_send![
            op,
            runOperationModalForWindow: window,
            delegate: delegate,
            didRunSelector: sel!(printOperationDidRun:success:contextInfo:),
            contextInfo: ctx
        ];
        Ok(())
    }
}

/// Windows: WebView2 `PrintToPdf` (A4, 배경 포함, 머리글·바닥글 없음).
#[cfg(windows)]
fn platform_pdf<R: Runtime>(w: &tauri::WebviewWindow<R>, dest: PathBuf, tx: std::sync::mpsc::Sender<Res<()>>) {
    let fail = tx.clone();
    let r = w.with_webview(move |pv| {
        use webview2_com::Microsoft::Web::WebView2::Win32::{ICoreWebView2Environment6, ICoreWebView2_7};
        use webview2_com::PrintToPdfCompletedHandler;
        use windows::core::{Interface, HSTRING};
        let start = || -> windows::core::Result<()> {
            unsafe {
                let core = pv.controller().CoreWebView2()?;
                let wv7: ICoreWebView2_7 = core.cast()?;
                let env6: ICoreWebView2Environment6 = pv.environment().cast()?;
                let s = env6.CreatePrintSettings()?;
                let inch = |mm: f64| mm / 25.4;
                s.SetPageWidth(inch(page::WIDTH_MM))?;
                s.SetPageHeight(inch(page::HEIGHT_MM))?;
                s.SetMarginTop(inch(page::TOP_MM))?;
                s.SetMarginBottom(inch(page::BOTTOM_MM))?;
                s.SetMarginLeft(inch(page::SIDE_MM))?;
                s.SetMarginRight(inch(page::SIDE_MM))?;
                s.SetShouldPrintBackgrounds(true)?;
                s.SetShouldPrintHeaderAndFooter(false)?;
                let path = HSTRING::from(dest.to_string_lossy().as_ref());
                let done = tx.clone();
                let handler = PrintToPdfCompletedHandler::create(Box::new(move |hr, ok| {
                    let _ = done.send(match hr {
                        Ok(()) if ok => Ok(()),
                        Ok(()) => Err(LeafError::new(ErrorKind::Io, "PDF를 만들지 못했습니다")),
                        Err(e) => Err(LeafError::new(ErrorKind::Io, format!("PDF를 만들지 못했습니다: {e}"))),
                    });
                    Ok(())
                }));
                wv7.PrintToPdf(&path, &s, &handler)?;
            }
            Ok(())
        };
        if let Err(e) = start() {
            let _ = fail.send(Err(LeafError::new(ErrorKind::Io, format!("PDF를 만들지 못했습니다: {e}"))));
        }
    });
    if let Err(e) = r {
        eprintln!("PDF: with_webview 실패: {e}");
    }
}
