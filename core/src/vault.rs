//! 볼트 스캔, 파일 읽기/쓰기, 위키링크 해석, 홈 문서.

use crate::error::{ErrorKind, LeafError, Result};
use crate::links::{self, WikiLink};
use serde::Serialize;
use std::collections::HashMap;
use std::fs;
use std::path::{Component, Path, PathBuf};

mod create;
mod export;
mod moves;
pub use create::{create_document, create_folder, document_file_name, folder_name, suggest_document_name, suggest_folder_name};
pub use export::{export_markdown, slugify, write_markdown_export, ExportAsset, ExportedMarkdown};
pub use moves::{move_entry, preview_move, ChangedFile, MoveResult, MovedPath};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum FileKind {
    Markdown,
    Html,
    Pdf,
    Image,
    Other,
    /// 폴더
    Directory,
}

impl FileKind {
    pub fn from_path(path: &str) -> FileKind {
        let ext = path.rsplit_once('.').map(|(_, e)| e.to_lowercase()).unwrap_or_default();
        match ext.as_str() {
            "md" | "markdown" => FileKind::Markdown,
            "html" | "htm" => FileKind::Html,
            "pdf" => FileKind::Pdf,
            "png" | "jpg" | "jpeg" | "gif" | "svg" | "webp" | "bmp" | "ico" | "avif" => FileKind::Image,
            _ => FileKind::Other,
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct FileNode {
    pub name: String,
    /// 볼트 루트 기준 상대경로 (`/` 구분). 루트의 자식은 이름과 같다.
    pub path: String,
    pub kind: FileKind,
    /// 폴더면 Some (비어 있어도), 파일이면 None
    pub children: Option<Vec<FileNode>>,
}

/// 트리에서 제외할 폴더 (`.`으로 시작하는 숨김 항목은 항상 제외)
const IGNORED_DIRS: &[&str] = &["node_modules"];

/// OS·편집기가 자동으로 만드는 임시·잠금 파일인지 (경로를 주면 마지막 이름만 본다).
/// 볼트 스캔에서 빼고, git `commit_all`·`commit_paths` 가 새로 스테이징하지 않으며, `status` 의 untracked 에서도 뺀다.
/// - `~$*`: Microsoft Office 잠금 파일 (`~$표.xlsx`)
/// - `.~lock.*#`: LibreOffice 잠금 파일
/// - `.DS_Store` (macOS), `Thumbs.db`·`desktop.ini` (Windows, 대소문자 무시)
pub fn is_temp_file(path: &str) -> bool {
    let name = path.rsplit(['/', '\\']).next().unwrap_or(path);
    let lower = name.to_lowercase();
    name.starts_with("~$")
        || (name.starts_with(".~lock.") && name.ends_with('#'))
        || name == ".DS_Store"
        || lower == "thumbs.db"
        || lower == "desktop.ini"
}
/// 홈 문서 후보 (iOS Workspace.homeCandidates 와 동일)
const HOME_CANDIDATES: &[&str] = &["index.md", "readme.md", "home.md", "wiki/index.md", "wiki/readme.md"];

/// 열린 볼트의 스냅샷. 파일이 바뀌면 `refresh()` 로 다시 스캔한다.
#[derive(Debug, Clone)]
pub struct Vault {
    root: PathBuf,
    tree: Vec<FileNode>,
    /// 파일만 (폴더 제외), 경로 오름차순
    files: Vec<FileNode>,
    /// 위키링크 키(소문자) → 상대경로
    link_index: HashMap<String, String>,
    /// 정규화한 전체 상대경로 → 상대경로 (상대 markdown 링크 해석용)
    path_index: HashMap<String, String>,
    /// frontmatter aliases: (별칭 원문, 문서 경로), 별칭/경로 순
    aliases: Vec<(String, String)>,
}

impl Vault {
    pub fn open(root: impl AsRef<Path>) -> Result<Vault> {
        let root = root.as_ref().to_path_buf();
        if !root.is_dir() {
            return Err(LeafError::new(ErrorKind::InvalidPath, format!("폴더가 아님: {}", root.display())));
        }
        let mut v = Vault { root, tree: vec![], files: vec![], link_index: HashMap::new(), path_index: HashMap::new(), aliases: Vec::new() };
        v.refresh()?;
        Ok(v)
    }

    /// 디스크를 다시 스캔한다 (pull, 편집 후 호출).
    pub fn refresh(&mut self) -> Result<()> {
        let mut files = Vec::new();
        self.tree = scan_dir(&self.root, "", &mut files)?;
        files.sort_by(|a, b| a.path.cmp(&b.path));
        self.files = files;
        self.aliases = collect_aliases(&self.root, &self.files);
        self.link_index = build_link_index(&self.files, &self.aliases);
        self.path_index = self.files.iter().map(|f| (norm_key(&f.path), f.path.clone())).collect();
        Ok(())
    }

    /// 모든 문서의 frontmatter 별칭 (별칭 원문, 문서 경로). 앱이 렌더러(`LEAF.aliases`)에 넘길 때 쓴다.
    pub fn aliases(&self) -> Vec<(String, String)> {
        self.aliases.clone()
    }

    pub fn root(&self) -> &Path {
        &self.root
    }
    pub fn tree(&self) -> &[FileNode] {
        &self.tree
    }
    pub fn files(&self) -> &[FileNode] {
        &self.files
    }

    /// 홈 문서의 상대경로: index.md, wiki/index.md 등 → 없으면 첫 markdown
    pub fn home(&self) -> Option<String> {
        for cand in HOME_CANDIDATES {
            if let Some(f) = self.files.iter().find(|f| f.path.to_lowercase() == *cand) {
                return Some(f.path.clone());
            }
        }
        self.files.iter().find(|f| f.kind == FileKind::Markdown).map(|f| f.path.clone())
    }

    /// `leaf://wikilink/<이름>` 해석. 대소문자 무시, 상대경로/파일명/확장자 없는 md 이름 모두 매칭.
    /// 같은 이름이면 루트에 가까운 파일이 이긴다. `#헤딩`이 붙어 있으면 무시한다.
    pub fn resolve_wikilink(&self, name: &str) -> Option<String> {
        let name = name.split('#').next().unwrap_or("");
        let key = norm_key(name.trim().trim_start_matches("./").trim_start_matches('/'));
        if key.is_empty() {
            return None;
        }
        self.link_index.get(&key).or_else(|| self.link_index.get(&format!("{key}.md"))).cloned()
    }

    /// 문서 `from` 안의 상대 markdown 링크 `[텍스트](href)` 를 파일로 해석한다.
    /// `#헤딩`/`?쿼리` 제거, 퍼센트 디코딩, `/`로 시작하면 볼트 루트 기준, 확장자 없으면 `.md` 시도.
    /// 외부 URL(`scheme:`), 순수 앵커, 볼트 밖으로 나가는 경로는 None.
    pub fn resolve_relative_link(&self, from: &str, href: &str) -> Option<String> {
        let href = href.trim().trim_start_matches('<').trim_end_matches('>');
        if href.is_empty() || href.starts_with('#') || href.contains("://") || href.starts_with("mailto:") {
            return None;
        }
        let href = href.split(['#', '?']).next().unwrap_or("");
        let decoded = links::percent_decode(href);
        if decoded.is_empty() {
            return None;
        }
        let mut parts: Vec<&str> = Vec::new();
        if !decoded.starts_with('/') {
            let dir = from.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
            parts.extend(dir.split('/').filter(|s| !s.is_empty()));
        }
        for seg in decoded.split('/') {
            match seg {
                "" | "." => {}
                ".." => {
                    parts.pop()?;
                }
                s => parts.push(s),
            }
        }
        let path = parts.join("/");
        let key = norm_key(&path);
        self.path_index.get(&key).or_else(|| self.path_index.get(&format!("{key}.md"))).cloned()
    }

    /// 상대경로를 실제 경로로 바꾼다. 볼트 밖으로 벗어나는 경로는 거부한다.
    pub fn abs_path(&self, rel: &str) -> Result<PathBuf> {
        let mut out = self.root.clone();
        for c in Path::new(rel.trim_matches('/')).components() {
            match c {
                Component::Normal(s) => out.push(s),
                Component::CurDir => {}
                _ => return Err(LeafError::new(ErrorKind::InvalidPath, format!("허용되지 않는 경로: {rel}"))),
            }
        }
        Ok(out)
    }

    /// 파일을 텍스트(UTF-8)로 읽는다.
    pub fn read_text(&self, rel: &str) -> Result<String> {
        Ok(fs::read_to_string(self.abs_path(rel)?)?)
    }

    /// 파일 원본 바이트 (이미지, PDF 등)
    pub fn read_bytes(&self, rel: &str) -> Result<Vec<u8>> {
        Ok(fs::read(self.abs_path(rel)?)?)
    }

    /// 텍스트 파일을 저장한다 (없는 상위 폴더는 만든다). 저장 후 호출자가 `refresh()` 할 것.
    pub fn write_text(&self, rel: &str, content: &str) -> Result<()> {
        let p = self.abs_path(rel)?;
        if let Some(dir) = p.parent() {
            fs::create_dir_all(dir)?;
        }
        Ok(fs::write(p, content)?)
    }

    /// 파일을 지운다 (폴더는 거부). 볼트 밖/루트 경로는 거부. 호출자가 `refresh()` 할 것.
    pub fn delete_file(&self, rel: &str) -> Result<()> {
        let p = self.abs_path(rel)?;
        if p == self.root || !p.is_file() {
            return Err(LeafError::new(ErrorKind::InvalidPath, format!("지울 수 있는 파일이 아님: {rel}")));
        }
        Ok(fs::remove_file(p)?)
    }

    /// 파일 이름 바꾸기/이동. 폴더는 만든다. 대상이 이미 있으면 거부(덮어쓰지 않음).
    /// 폴더도 옮길 수 있다. 호출자가 `refresh()` 할 것.
    pub fn rename(&self, from: &str, to: &str) -> Result<()> {
        let (src, dst) = (self.abs_path(from)?, self.abs_path(to)?);
        if src == self.root || dst == self.root || !src.exists() {
            return Err(LeafError::new(ErrorKind::InvalidPath, format!("옮길 수 없음: {from}")));
        }
        if dst.exists() {
            return Err(LeafError::new(ErrorKind::InvalidPath, format!("이미 있음: {to}")));
        }
        if let Some(dir) = dst.parent() {
            fs::create_dir_all(dir)?;
        }
        Ok(fs::rename(src, dst)?)
    }

    /// 문서가 나가는 위키링크 (markdown 만). `resolved` 에 대상 상대경로가 채워진다.
    pub fn outgoing_links(&self, rel: &str) -> Result<Vec<WikiLink>> {
        let text = self.read_text(rel)?;
        Ok(links::parse_wikilinks(&text)
            .into_iter()
            .map(|mut l| {
                l.resolved = if l.target.is_empty() { Some(rel.to_string()) } else { self.resolve_wikilink(&l.target) };
                l
            })
            .collect())
    }

    /// 경로를 `map` 으로 바꾼 가상의 볼트 (디스크는 건드리지 않는다). 이동 후 링크 해석을 미리 볼 때 쓴다.
    /// 트리(`tree`)는 비어 있다.
    fn with_moved(&self, map: &dyn Fn(&str) -> String) -> Vault {
        let mut files: Vec<FileNode> = self.files.iter().map(|f| FileNode { path: map(&f.path), ..f.clone() }).collect();
        files.sort_by(|a, b| a.path.cmp(&b.path));
        let mut aliases: Vec<(String, String)> = self.aliases.iter().map(|(a, p)| (a.clone(), map(p))).collect();
        // collect_aliases 와 같은 순서 (안정 정렬이라 한 문서 안의 순서는 유지)
        aliases.sort_by(|(_, a), (_, b)| a.matches('/').count().cmp(&b.matches('/').count()).then_with(|| a.to_lowercase().cmp(&b.to_lowercase())));
        let link_index = build_link_index(&files, &aliases);
        let path_index = files.iter().map(|f| (norm_key(&f.path), f.path.clone())).collect();
        Vault { root: self.root.clone(), tree: Vec::new(), files, link_index, path_index, aliases }
    }

    /// 이 문서를 가리키는 다른 문서들 (자기 자신 제외).
    pub fn backlinks(&self, rel: &str) -> Vec<links::Backlink> {
        links::backlinks(self, rel)
    }
}

fn scan_dir(dir: &Path, prefix: &str, files: &mut Vec<FileNode>) -> Result<Vec<FileNode>> {
    let mut nodes = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().to_string();
        // 숨김(`.`)과 임시·잠금 파일은 트리·파일 목록·검색 대상에서 뺀다
        if name.starts_with('.') || is_temp_file(&name) {
            continue;
        }
        let path = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
        // 심볼릭 링크는 가리키는 대상 기준으로 판단
        let is_dir = entry.path().is_dir();
        if is_dir {
            if IGNORED_DIRS.contains(&name.as_str()) {
                continue;
            }
            let children = scan_dir(&entry.path(), &path, files)?;
            nodes.push(FileNode { name, path, kind: FileKind::Directory, children: Some(children) });
        } else {
            let node = FileNode { kind: FileKind::from_path(&name), name, path, children: None };
            files.push(node.clone());
            nodes.push(node);
        }
    }
    // 폴더 먼저, 그다음 이름순 (대소문자 무시)
    nodes.sort_by(|a, b| {
        let (ad, bd) = (a.kind == FileKind::Directory, b.kind == FileKind::Directory);
        bd.cmp(&ad).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    Ok(nodes)
}

/// 링크 키 정규화: 유니코드 NFC + 소문자 (macOS 파일명은 NFD 일 수 있다)
fn norm_key(s: &str) -> String {
    use unicode_normalization::UnicodeNormalization;
    s.nfc().collect::<String>().to_lowercase()
}

/// 위키링크 키 규칙 (README 참고): 경로의 모든 접미사(`/` 경계)가 키가 되고,
/// markdown 은 확장자 뗀 형태도 키가 된다. 얕은 파일이 먼저, 같은 깊이면 경로 순.
fn build_link_index(files: &[FileNode], aliases: &[(String, String)]) -> HashMap<String, String> {
    let mut sorted: Vec<&FileNode> = files.iter().collect();
    sorted.sort_by(|a, b| {
        a.path.matches('/').count().cmp(&b.path.matches('/').count()).then_with(|| a.path.to_lowercase().cmp(&b.path.to_lowercase()))
    });
    let mut index = HashMap::new();
    for f in sorted {
        let segs: Vec<&str> = f.path.split('/').collect();
        for start in 0..segs.len() {
            let suffix = norm_key(&segs[start..].join("/"));
            if f.kind == FileKind::Markdown {
                index.entry(strip_ext(&suffix)).or_insert_with(|| f.path.clone());
            }
            index.entry(suffix).or_insert_with(|| f.path.clone());
        }
    }
    // 별칭은 파일 경로/이름 키보다 뒤. 별칭끼리는 aliases 순서(얕은 경로, 경로 사전순)
    for (alias, path) in aliases {
        index.entry(norm_key(alias)).or_insert_with(|| path.clone());
    }
    index
}

/// markdown 파일의 frontmatter 별칭을 모은다. 깊이가 얕은 문서가 앞, 같으면 경로 순.
fn collect_aliases(root: &Path, files: &[FileNode]) -> Vec<(String, String)> {
    let mut docs: Vec<&FileNode> = files.iter().filter(|f| f.kind == FileKind::Markdown).collect();
    docs.sort_by(|a, b| {
        a.path.matches('/').count().cmp(&b.path.matches('/').count()).then_with(|| a.path.to_lowercase().cmp(&b.path.to_lowercase()))
    });
    let mut out = Vec::new();
    for f in docs {
        let Ok(text) = fs::read_to_string(root.join(&f.path)) else { continue };
        for a in crate::title::extract_aliases(&text) {
            out.push((a, f.path.clone()));
        }
    }
    out
}

fn strip_ext(s: &str) -> String {
    match s.rsplit_once('.') {
        Some((stem, _)) => stem.to_string(),
        None => s.to_string(),
    }
}
