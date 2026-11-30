// Leaf 데스크톱 UI. 문서는 격리된 iframe(leaf:// 스킴)에서 렌더링하고,
// 스캔·검색·git은 Tauri command(core)를 호출한다.
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { ask, open as pickFolder } from "@tauri-apps/plugin-dialog";
import { openUrl } from "@tauri-apps/plugin-opener";
import "../../design/tokens/tokens.css";
import "./style.css";

// ---------------------------------------------------------------- 타입 (core 직렬화 형태)

type FileKind = "markdown" | "html" | "pdf" | "image" | "other" | "directory";
interface FileNode { name: string; path: string; kind: FileKind; children: FileNode[] | null }
interface VaultInfo { root: string; name: string; home: string | null }
interface SearchHit { path: string; line: number; snippet: string; name_match: boolean; title?: string | null }
interface Backlink { source: string; line: number; snippet: string }
interface StatusEntry { path: string; status: string }
interface ProviderInfo { kind: "github" | "generic"; host: string; owner: string | null; repo: string | null; token_url: string | null; username_hint: string | null; https_url: string }
interface RemoteInfo { url: string; ssh: boolean; provider: ProviderInfo }
interface GitStatus { branch: string | null; has_remote: boolean; ahead: number; behind: number; entries: StatusEntry[] }

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

// ---------------------------------------------------------------- leaf:// URL
// 계약: <origin>/app, /vault, /wikilink (scheme.rs 참고). Windows WebView2는 http://leaf.localhost 가 된다.

const ORIGIN = navigator.userAgent.includes("Windows") ? "http://leaf.localhost" : "leaf://localhost";
const LAST_VAULT_KEY = "leaf.lastVault";
const USERNAME_KEY = "leaf.gitUser";
const AUTHOR_KEY = "leaf.gitAuthor"; // "이름\n이메일"
const TREE_TITLES_KEY = "leaf.treeTitles";

function docURL(path: string, hash = "", bust = false): string {
  const enc = path.split("/").map(encodeURIComponent).join("/");
  return `${ORIGIN}/vault/${enc}${bust ? `?_=${Date.now()}` : ""}${hash}`;
}

// ---------------------------------------------------------------- 상태

const state = {
  vault: null as VaultInfo | null,
  tree: [] as FileNode[],
  current: null as { path: string; hash: string } | null,
  back: [] as { path: string; hash: string }[],
  forward: [] as { path: string; hash: string }[],
  editing: false,
  dirty: false,
  expanded: new Set<string>(),
  git: null as GitStatus | null,
  gitBusy: "",
  remote: null as RemoteInfo | null,
  titles: new Map<string, string>(),
  treeTitles: localStorage.getItem(TREE_TITLES_KEY) !== "0", // 트리에 파일명 대신 문서 제목을 표시
  externalChange: false, // 편집 중인 파일이 바깥에서 바뀜
  selfWriteAt: 0,
  newDoc: null as { path: string; content: string } | null, // 방금 만든 문서 (아무것도 안 쓰고 취소하면 지운다)
};

const el = {
  tree: $("tree"), results: $("results"), search: $<HTMLInputElement>("search"),
  viewer: $<HTMLIFrameElement>("viewer"), editor: $<HTMLTextAreaElement>("editor"),
  empty: $("empty"), title: $("doc-title"), dirtyDot: $("dirty-dot"),
  btnBack: $<HTMLButtonElement>("btn-back"), btnForward: $<HTMLButtonElement>("btn-forward"),
  btnEdit: $<HTMLButtonElement>("btn-edit"), btnSave: $<HTMLButtonElement>("btn-save"), btnCancel: $<HTMLButtonElement>("btn-cancel"),
  btnHome: $<HTMLButtonElement>("btn-home"), vaultName: $("vault-name"),
  gitLine: $("git-line"), gitText: $("git-text"),
  btnTitles: $<HTMLButtonElement>("btn-titles"), banner: $("banner"),
  blHead: $("backlinks-head"), blList: $("backlinks-list"), bl: $("backlinks"),
};

function errMsg(e: unknown): string {
  if (typeof e === "string") return e;
  if (e && typeof e === "object" && "message" in e) return String((e as { message: unknown }).message);
  return String(e);
}

let toastTimer = 0;
function toast(text: string, error = false) {
  const t = $("toast");
  t.textContent = text;
  t.className = error ? "error" : "";
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => (t.hidden = true), error ? 6000 : 2500);
}

const baseName = (p: string) => p.split("/").pop() ?? p;
const displayName = (n: FileNode) => (n.kind === "markdown" ? n.name.replace(/\.(md|markdown)$/i, "") : n.name);
/** 트리용 표시 이름: md는 문서 제목(설정으로 파일명 전환), log.md는 "변경 기록". */
function treeLabel(n: FileNode): string {
  if (isLogPath(n.path)) return "변경 기록";
  if (n.kind === "markdown" && state.treeTitles) return state.titles.get(n.path) ?? displayName(n);
  return displayName(n);
}
const isLogPath = (p: string) => p === "log.md" || p === "wiki/log.md";
const logPath = () => ["log.md", "wiki/log.md"].find((p) => findNode(state.tree, p));
const isMarkdown = (p: string) => /\.(md|markdown)$/i.test(p);

// ---------------------------------------------------------------- 볼트 열기

async function openVault(path: string) {
  try {
    const info = await invoke<VaultInfo>("open_vault", { path });
    state.vault = info;
    state.tree = await invoke<FileNode[]>("vault_tree");
    await loadTitles();
    state.back = []; state.forward = []; state.current = null; state.editing = false;
    state.expanded.clear();
    localStorage.setItem(LAST_VAULT_KEY, path);
    el.vaultName.textContent = info.name;
    el.btnHome.disabled = !info.home;
    el.viewer.hidden = true; el.empty.hidden = true;
    renderTree();
    Object.assign(auto, { paused: false, offline: false, fail: "", failToasted: false, lastSync: 0 });
    setupAutoTimers();
    void refreshGit().then(() => { if (autoSettings().pull) void runAuto("pull"); });
    if (info.home) await navigate(info.home, "", { push: false });
    else showEmpty("열 문서가 없습니다. 왼쪽 트리에서 고르세요.");
  } catch (e) {
    toast(errMsg(e), true);
    localStorage.removeItem(LAST_VAULT_KEY);
    showEmpty("폴더를 열어 문서를 읽으세요.");
  }
}

async function loadTitles() {
  try {
    state.titles = new Map(Object.entries(await invoke<Record<string, string>>("vault_titles")));
  } catch { state.titles = new Map(); }
}

function showEmpty(message: string) {
  el.viewer.hidden = true; el.editor.hidden = true; el.empty.hidden = false;
  $("empty-msg").textContent = message;
  $("btn-open-empty").hidden = !!state.vault; $("btn-clone-empty").hidden = !!state.vault;
  el.title.textContent = ""; el.bl.hidden = true;
  updateToolbar();
}

async function chooseFolder() {
  const picked = await pickFolder({ directory: true, multiple: false });
  if (typeof picked === "string") await openVault(picked);
}

// ---------------------------------------------------------------- 트리

function renderTree() {
  el.tree.textContent = "";
  const entries = new Map<string, string>(state.git?.entries.map((e) => [e.path, e.status]) ?? []);
  // 홈과 변경 기록은 트리 맨 위에 고정한다.
  if (state.vault?.home) el.tree.append(row(0, "홈", state.vault.home, false, undefined, entries.get(state.vault.home)));
  const log = logPath();
  if (log) el.tree.append(row(0, "변경 기록", log, false, undefined, entries.get(log)));
  el.tree.lastElementChild?.classList.add("pin-end");
  const walk = (nodes: FileNode[], depth: number) => {
    for (const n of nodes) {
      const isDir = n.kind === "directory";
      const open = state.expanded.has(n.path);
      const node = row(depth, treeLabel(n), n.path, isDir, isDir ? open : undefined, entries.get(n.path), n.kind);
      el.tree.append(node);
      if (isDir && open && n.children) walk(n.children, depth + 1);
    }
  };
  walk(state.tree, 0);
}

function row(depth: number, label: string, path: string, isDir: boolean, open?: boolean, gitStatus?: string, kind?: FileKind): HTMLElement {
  const r = document.createElement("div");
  r.className = "row" + (!isDir && state.current?.path === path ? " active" : "");
  r.style.paddingLeft = `${8 + depth * 16}px`;
  const chev = document.createElement("span");
  chev.className = "chev" + (open ? " open" : "");
  chev.textContent = isDir ? "›" : "";
  const text = document.createElement("span");
  text.className = "label"; text.textContent = label;
  r.append(chev, text);
  if (kind && kind !== "markdown" && kind !== "directory") {
    const k = document.createElement("span");
    k.className = "kind"; k.textContent = kind === "other" ? "" : kind.toUpperCase();
    r.append(k);
  }
  if (gitStatus) { const d = document.createElement("span"); d.className = `dot ${gitStatus}`; r.append(d); }
  r.addEventListener("click", () => {
    if (isDir) {
      if (state.expanded.has(path)) state.expanded.delete(path); else state.expanded.add(path);
      renderTree();
    } else void navigate(path);
  });
  return r;
}

function expandTo(path: string) {
  const parts = path.split("/"); parts.pop();
  let acc = "";
  for (const p of parts) { acc = acc ? `${acc}/${p}` : p; state.expanded.add(acc); }
}

// ---------------------------------------------------------------- 문서 이동

async function navigate(path: string, hash = "", opts: { push?: boolean } = {}) {
  if (!(await confirmDiscard())) return;
  if (opts.push !== false && state.current && findNode(state.tree, state.current.path)) { state.back.push(state.current); state.forward = []; }
  await show(path, hash);
}

async function show(path: string, hash: string, bust = false) {
  state.current = { path, hash };
  state.editing = false; state.dirty = false; setExternalChange(false);
  el.empty.hidden = true; el.editor.hidden = true; el.viewer.hidden = false;
  el.viewer.src = docURL(path, hash, bust);
  const node = findNode(state.tree, path);
  el.title.textContent = node ? displayName(node) : baseName(path);
  if (isMarkdown(path)) {
    void invoke<string | null>("doc_title", { path }).then((t) => {
      if (t && state.current?.path === path) el.title.textContent = t;
    });
  }
  expandTo(path);
  renderTree();
  updateToolbar();
  // 백링크는 볼트의 모든 문서를 읽으므로(볼트 잠금을 쥔다) 문서가 먼저 뜬 뒤에 구한다.
  // 동시에 돌면 leaf:// 문서 응답이 잠금을 기다려 화면 전환이 늦어진다.
  el.bl.hidden = true;
  backlinksFor = path;
  clearTimeout(backlinksTimer);
  backlinksTimer = window.setTimeout(startBacklinks, 1000); // load 이벤트가 안 오는 경우 대비
}

let backlinksFor: string | null = null;
let backlinksTimer = 0;
function startBacklinks() {
  clearTimeout(backlinksTimer);
  const path = backlinksFor;
  backlinksFor = null;
  if (path && state.current?.path === path) void loadBacklinks(path);
}
el.viewer.addEventListener("load", startBacklinks);

function findNode(nodes: FileNode[], path: string): FileNode | undefined {
  for (const n of nodes) {
    if (n.path === path) return n;
    if (n.children) { const f = findNode(n.children, path); if (f) return f; }
  }
}

function updateToolbar() {
  el.btnBack.disabled = state.back.length === 0 || state.editing;
  el.btnForward.disabled = state.forward.length === 0 || state.editing;
  const canEdit = !!state.current && isMarkdown(state.current.path);
  el.btnEdit.hidden = !canEdit || state.editing;
  el.btnSave.hidden = !state.editing; el.btnCancel.hidden = !state.editing;
  el.dirtyDot.hidden = !(state.editing && state.dirty);
}

async function goBack() {
  const prev = state.back.pop();
  if (!prev || !(await confirmDiscard())) { if (prev) state.back.push(prev); return; }
  if (state.current) state.forward.push(state.current);
  await show(prev.path, prev.hash);
}

async function goForward() {
  const next = state.forward.pop();
  if (!next || !(await confirmDiscard())) { if (next) state.forward.push(next); return; }
  if (state.current) state.back.push(state.current);
  await show(next.path, next.hash);
}

// ---------------------------------------------------------------- 링크 가로채기
// 문서(iframe) 안의 bridge.js가 postMessage로 클릭한 링크를 보낸다.

window.addEventListener("message", (ev) => {
  if (ev.source !== el.viewer.contentWindow) return;
  const data = ev.data as { leaf?: string; href?: string; raw?: string } | null;
  if (data?.leaf === "link" && data.href) void handleLink(data.href, data.raw ?? "");
});

async function handleLink(href: string, raw: string) {
  let url: URL;
  try { url = new URL(href); } catch { return; }
  if (/^(https?:|mailto:)/.test(url.protocol) && url.host !== "leaf.localhost") {
    await openUrl(href); // 외부 링크는 시스템 브라우저
    return;
  }
  if (url.protocol !== "leaf:" && url.host !== "leaf.localhost") return;
  // leaf://app|vault|wikilink/… 와 <origin>/app|vault|wikilink/… 둘 다 받는다.
  let path = decodeURIComponent(url.pathname);
  if (["app", "vault", "wikilink"].includes(url.host)) path = `/${url.host}${path}`;
  const hash = url.hash;
  if (path.startsWith("/wikilink/")) {
    const name = path.slice("/wikilink/".length);
    const target = await invoke<string | null>("resolve_wikilink", { name });
    if (target) await navigate(target, hash);
    else await offerCreate(name);
  } else {
    // 상대 markdown 링크: core가 해석한다 (확장자 생략, 볼트 루트 기준 /x.md 등 포함).
    const from = state.current?.path ?? "";
    const target = raw ? await invoke<string | null>("resolve_relative_link", { from, href: raw }) : null;
    if (target) await navigate(target, hash);
    else if (path.startsWith("/vault/")) await navigate(path.slice("/vault/".length), hash);
    else toast(`문서를 찾을 수 없습니다: ${raw || path}`, true);
  }
}

/** 없는 위키링크: 링크한 문서와 같은 폴더에 새 md를 만들고 편집 모드로 연다. */
async function offerCreate(name: string) {
  const clean = name.replace(/\.md$/i, "").replace(/[\\:*?"<>|]/g, "").trim();
  if (/[\\:*?"<>|]/.test(name)) { toast("문서 이름에 사용할 수 없는 문자가 있습니다.", true); return; }
  if (!clean || clean.split("/").some((seg) => seg === ".." || seg === ".")) {
    toast(`문서를 찾을 수 없습니다: ${name}`, true);
    return;
  }
  if (!(await ask(`${clean}.md 문서가 아직 없습니다. 현재 문서와 같은 폴더에 만듭니다.`, { title: "새 문서를 만들까요?", okLabel: "만들기", cancelLabel: "취소" }))) return;
  const dir = state.current?.path.includes("/") ? state.current.path.replace(/\/[^/]*$/, "/") : "";
  const path = `${dir}${clean}.md`;
  try {
    if (!(await confirmDiscard())) return;
    const content = `# ${baseName(clean)}\n\n`;
    state.tree = await invoke<FileNode[]>("create_text", { path, content });
    await loadTitles();
    await navigate(path);
    await startEdit();
    state.newDoc = { path, content };
    refreshGit();
  } catch (e) { toast(errMsg(e), true); }
}

// ---------------------------------------------------------------- 편집

async function startEdit() {
  if (!state.current || !isMarkdown(state.current.path)) return;
  try {
    el.editor.value = await invoke<string>("read_text", { path: state.current.path });
  } catch (e) { toast(errMsg(e), true); return; }
  state.editing = true; state.dirty = false;
  el.viewer.hidden = true; el.editor.hidden = false;
  updateToolbar();
  el.editor.focus();
}

async function saveEdit() {
  if (!state.current) return;
  if (state.externalChange && !(await ask("다른 곳의 변경을 덮어씁니다. 저장할까요?", { title: "저장", okLabel: "덮어쓰기", cancelLabel: "취소", kind: "warning" }))) return;
  try {
    state.selfWriteAt = Date.now();
    await invoke("write_text", { path: state.current.path, content: el.editor.value });
    state.dirty = false; state.newDoc = null;
    await loadTitles();
    await show(state.current.path, state.current.hash, true);
    refreshGit();
    toast("저장했습니다");
    schedulePush();
  } catch (e) { toast(errMsg(e), true); }
}

/** 방금 만든 문서를 내용 변경 없이 떠나면 파일을 지운다. 지웠으면 true. */
async function cleanupNewDoc(): Promise<boolean> {
  const nd = state.newDoc;
  if (!nd) return false;
  state.newDoc = null;
  if (el.editor.value.trim() !== nd.content.trim()) return false;
  try {
    state.tree = await invoke<FileNode[]>("delete_file", { path: nd.path });
    await loadTitles();
    renderTree();
    refreshGit();
    return true;
  } catch { return false; }
}

async function cancelEdit() {
  const path = state.current?.path;
  if (!(await confirmDiscard())) return;
  if (state.current?.path === path && !findNode(state.tree, path ?? "")) {
    // 새 문서가 지워졌으면 이전 문서로 돌아간다.
    const prev = state.back.pop();
    if (prev) await show(prev.path, prev.hash);
    else if (state.vault?.home) await show(state.vault.home, "");
    else showEmpty("문서를 선택하세요");
    return;
  }
  updateToolbar();
}

async function confirmDiscard(): Promise<boolean> {
  if (!state.editing || !state.dirty) {
    if (state.editing) { await cleanupNewDoc(); cancelEditSilently(); }
    return true;
  }
  const ok = await ask("저장하지 않은 변경이 있습니다. 버릴까요?", { title: "Leaf", kind: "warning" });
  if (ok) cancelEditSilently();
  return ok;
}

function cancelEditSilently() {
  state.editing = false; state.dirty = false;
  el.editor.hidden = true; el.viewer.hidden = false;
  updateToolbar();
}

el.editor.addEventListener("input", () => { state.dirty = true; updateToolbar(); });
el.editor.addEventListener("keydown", (e) => {
  if (e.key === "Tab") { // 탭 문자 대신 공백 2칸
    e.preventDefault();
    document.execCommand("insertText", false, "  ");
  }
});

// ---------------------------------------------------------------- 외부 변경 감지

function setExternalChange(on: boolean, deleted = false) {
  state.externalChange = on;
  el.banner.hidden = !on;
  if (!on) return;
  $("banner-text").textContent = deleted
    ? "이 문서가 삭제되었습니다."
    : "다른 곳에서 이 문서가 변경되었습니다." + (state.dirty ? " 저장하지 않은 내용이 있습니다." : "");
  $("banner-keep").hidden = !state.dirty || deleted;
  $("banner-reload").hidden = deleted;
  $("banner-close").hidden = !deleted;
}
$("banner-close").addEventListener("click", () => { setExternalChange(false); cancelEditSilently(); });

$("banner-reload").addEventListener("click", async () => {
  if (!state.current) return;
  if (state.dirty && !(await ask("저장하지 않은 수정 내용이 사라집니다.", { title: "다시 불러오기", okLabel: "다시 불러오기", cancelLabel: "취소", kind: "warning" }))) return;
  try {
    el.editor.value = await invoke<string>("read_text", { path: state.current.path });
    state.dirty = false;
    setExternalChange(false);
    updateToolbar();
  } catch (e) { toast(errMsg(e), true); }
});
$("banner-keep").addEventListener("click", () => setExternalChange(false));

let changeTimer = 0;
const pending = { paths: new Set<string>(), git: false };

void listen<{ paths: string[]; git: boolean }>("vault-changed", (ev) => {
  ev.payload.paths.forEach((p) => pending.paths.add(p));
  pending.git ||= ev.payload.git;
  clearTimeout(changeTimer);
  changeTimer = window.setTimeout(applyExternalChanges, 200);
});

async function applyExternalChanges() {
  const paths = new Set(pending.paths);
  pending.paths.clear(); pending.git = false;
  if (!state.vault) return;
  if (paths.size) {
    try { state.tree = await invoke<FileNode[]>("refresh_vault"); } catch { return; }
    await loadTitles();
    const homeNow = await invoke<string | null>("home_path").catch(() => null);
    state.vault.home = homeNow; el.btnHome.disabled = !homeNow;
  }
  await refreshGit(); // 트리 다시 그리기 포함
  const cur = state.current;
  if (!cur || !paths.has(cur.path)) return;
  // 내가 방금 저장한 것에 대한 알림은 무시한다.
  if (Date.now() - state.selfWriteAt < 1500) return;
  const gone = !findNode(state.tree, cur.path);
  if (state.editing) setExternalChange(true, gone);
  else if (gone) { toast("이 문서가 삭제되었습니다.", true); if (state.vault?.home && state.vault.home !== cur.path) await show(state.vault.home, "", true); else showEmpty("문서를 선택하세요"); }
  else { await show(cur.path, cur.hash, true); toast("문서를 새로 불러왔습니다."); }
}

// ---------------------------------------------------------------- 백링크

async function loadBacklinks(path: string) {
  try {
    const list = await invoke<Backlink[]>("backlinks", { path });
    if (state.current?.path !== path) return;
    el.bl.hidden = list.length === 0;
    el.blHead.textContent = `백링크 ${list.length}`;
    el.blList.textContent = "";
    el.blList.hidden = true;
    for (const b of list) {
      const item = document.createElement("div");
      item.className = "bl";
      item.innerHTML = '<div class="t"></div><div class="s"></div>';
      item.querySelector(".t")!.textContent = b.source.replace(/\.md$/i, "");
      item.querySelector(".s")!.textContent = b.snippet;
      item.addEventListener("click", () => void navigate(b.source));
      el.blList.append(item);
    }
  } catch { el.bl.hidden = true; }
}
el.blHead.addEventListener("click", () => (el.blList.hidden = !el.blList.hidden));

// ---------------------------------------------------------------- 검색

let searchTimer = 0;
let hits: SearchHit[] = [];
let selHit = 0;

el.search.addEventListener("input", () => {
  clearTimeout(searchTimer);
  searchTimer = window.setTimeout(runSearch, 150);
});

async function runSearch() {
  const q = el.search.value.trim();
  el.results.hidden = !q; el.tree.hidden = !!q;
  if (!q || !state.vault) return;
  hits = await invoke<SearchHit[]>("search", { query: q, limit: 50 }).catch(() => []);
  selHit = 0;
  renderHits();
}

function renderHits() {
  el.results.textContent = "";
  if (!hits.length) { el.results.innerHTML = '<div class="muted">찾는 문서가 없습니다</div>'; return; }
  hits.forEach((h, i) => {
    const d = document.createElement("div");
    d.className = "hit" + (i === selHit ? " sel" : "");
    d.innerHTML = '<div class="t"></div><div class="s"></div><div class="p"></div>';
    d.querySelector(".t")!.textContent = h.title || baseName(h.path).replace(/\.md$/i, "");
    if (!h.name_match) highlight(d.querySelector(".s")!, h.snippet, el.search.value.trim());
    d.querySelector(".p")!.textContent = h.path;
    d.addEventListener("click", () => openHit(h));
    el.results.append(d);
  });
}

/// 일치 구간(대소문자 무시)을 <mark>로 감싸 넣는다.
function highlight(target: Element, text: string, query: string) {
  const lower = text.toLowerCase(), q = query.toLowerCase();
  let pos = 0;
  while (q) {
    const i = lower.indexOf(q, pos);
    if (i < 0) break;
    target.append(text.slice(pos, i));
    const m = document.createElement("mark");
    m.textContent = text.slice(i, i + q.length);
    target.append(m);
    pos = i + q.length;
  }
  target.append(text.slice(pos));
}

function openHit(h: SearchHit) {
  el.search.value = ""; el.results.hidden = true; el.tree.hidden = false;
  void navigate(h.path);
}

el.search.addEventListener("keydown", (e) => {
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault();
    if (!hits.length) return;
    selHit = (selHit + (e.key === "ArrowDown" ? 1 : hits.length - 1)) % hits.length;
    renderHits();
  } else if (e.key === "Enter" && hits[selHit]) openHit(hits[selHit]);
  else if (e.key === "Escape") { el.search.value = ""; void runSearch(); el.search.blur(); }
});

// ---------------------------------------------------------------- git

async function refreshGit() {
  if (!state.vault) return;
  try {
    state.git = await invoke<GitStatus>("git_status");
  } catch { state.git = null; }
  await refreshRemote();
  if (auto.paused && state.git && !state.git.entries.some((e) => e.status === "conflicted")) {
    auto.paused = false; // 충돌을 모두 해결하면 자동 동기화를 다시 시작한다
    void runAuto("pull");
  }
  renderGitLine();
  renderTree();
}

function renderGitLine() {
  const g = state.git;
  el.gitLine.hidden = !g;
  if (!g) return;
  let cls = "ok", text = "동기화됨";
  if (state.remote?.ssh) { el.gitLine.className = "gray"; el.gitText.textContent = "SSH 원격 (동기화 꺼짐)"; return; }
  const conflicts = g.entries.filter((e) => e.status === "conflicted").length;
  if (state.gitBusy) { cls = "sync"; text = state.gitBusy; }
  else if (auto.running) { cls = "sync"; text = "동기화 중…"; }
  else if (conflicts || auto.paused) { cls = "err"; text = `충돌 ${conflicts || ""}`.trim(); }
  else if (auto.offline) { cls = "gray"; text = "오프라인"; }
  else if (auto.fail) { cls = "warn"; text = auto.fail === "auth" ? "올리지 못함 · 인증 필요" : "올리지 못함 · 원격에 새 변경이 있음"; }
  else if (g.entries.length) { cls = "dirty"; text = `변경 ${g.entries.length}개`; }
  else if (g.behind) { cls = "sync"; text = `↓ ${g.behind}`; }
  else if (g.ahead) { cls = "sync"; text = `↑ ${g.ahead}`; }
  else if (!g.has_remote) text = "원격 없음";
  else if (auto.lastSync) text = `최신 · ${agoText()}`;
  el.gitLine.className = cls;
  el.gitText.textContent = text + (g.entries.length && (g.ahead || g.behind) ? ` · ↑${g.ahead} ↓${g.behind}` : "");
}

/** 변경 종류에 따른 커밋 메시지 기본값 (영문 고정, ui-guide). */
function defaultCommitMessage(entries: StatusEntry[]): string {
  if (!entries.length) return "";
  const verb = (st: string) => (st === "added" || st === "untracked" ? "Add" : st === "deleted" ? "Remove" : "Update");
  const verbs = new Set(entries.map((e) => verb(e.status)));
  const v = verbs.size === 1 ? [...verbs][0] : "Update";
  return entries.length === 1 ? `${v} ${baseName(entries[0].path)}` : `${v} ${entries.length} files`;
}

const GITHUB_TOKEN_URL = "https://github.com/settings/personal-access-tokens/new";

const userKey = (host: string) => `${USERNAME_KEY}.${host}`;
function gitUser(host: string): string { return localStorage.getItem(userKey(host)) ?? localStorage.getItem(USERNAME_KEY) ?? ""; }
const hostOfRemote = () => state.remote?.provider.host ?? "";
const isGithub = (p: ProviderInfo | null | undefined) => p?.kind === "github";

async function refreshRemote() {
  try { state.remote = await invoke<RemoteInfo | null>("git_remote"); } catch { state.remote = null; }
  renderSshBanner();
}

function dialog(build: (box: HTMLElement, close: () => void) => void) {
  const overlay = document.createElement("div");
  overlay.className = "overlay";
  const box = document.createElement("div");
  box.className = "dialog";
  overlay.append(box);
  overlay.addEventListener("mousedown", (e) => { if (e.target === overlay) overlay.remove(); });
  document.body.append(overlay);
  build(box, () => overlay.remove());
}

// ---- SSH 원격: 읽기·편집은 되지만 동기화는 https로 바꿔야 한다 (ui-guide 4)

let sshDismissed = false;

function renderSshBanner() {
  const b = $("ssh-banner");
  const r = state.remote;
  b.hidden = !(r?.ssh && !sshDismissed);
  if (b.hidden || !r) return;
  const convertible = r.provider.https_url.toLowerCase().startsWith("http");
  $("ssh-text").textContent = convertible
    ? `이 폴더는 SSH 주소(${r.url})로 연결되어 있습니다. 읽기와 편집은 그대로 쓸 수 있지만, Leaf에서 동기화하려면 https 주소로 바꿔야 합니다.`
    : "이 SSH 주소는 https 주소로 바꿀 수 없습니다. 터미널에서 원격 주소를 직접 바꿔 주세요.";
  $("ssh-convert").hidden = !convertible;
}

async function convertToHttps() {
  const r = state.remote;
  if (!r) return;
  const ok = await ask(
    `원격 주소가 ${r.url}에서 ${r.provider.https_url}로 바뀝니다. 이 폴더의 .git/config가 수정되므로 터미널의 git도 앞으로 https로 동작하고, 터미널에서는 토큰(또는 자격 증명 도우미)으로 인증해야 합니다.`,
    { title: "https 주소로 전환할까요?", okLabel: "전환", cancelLabel: "취소" },
  );
  if (!ok) return;
  try {
    await invoke("git_convert_to_https");
    await refreshRemote();
    toast("https 주소로 전환했습니다.");
    // 저장된 토큰이 없으면 바로 인증 입력을 연다.
    if (!(await invoke<boolean>("git_has_token", { host: hostOfRemote() }))) openGitDialog();
  } catch (e) { toast(errMsg(e), true); }
}

// ---- 인증 입력 조각 (clone 대화상자와 동기화 대화상자가 공유)

function githubGuideHTML(): string {
  return `<div class="card">
    <strong>GitHub 인증</strong>
    <div>GitHub 비밀번호는 쓸 수 없고, 개인 액세스 토큰(PAT)이 필요합니다.</div>
    <div><button type="button" class="open-token">토큰 만들기 ↗</button></div>
    <div class="muted" style="padding:0">토큰을 만들 때 이렇게 설정하세요<br>
      · Repository access: 이 저장소 하나만 선택 (Only select repositories)<br>
      · Permissions: Contents → Read and write<br>
      · Expiration: 만료일 설정 (예: 90일)</div>
  </div>`;
}

/** 인증 실패 안내 (ui-guide 5). 호스트가 GitHub일 때만 링크와 확인 목록을 붙인다. */
function authFailureHTML(github: boolean): string {
  return `<strong>인증에 실패했습니다</strong>
    <div>사용자 이름과 토큰을 확인하세요. 토큰이 만료되었거나, 이 저장소에 대한 권한이 없을 수 있습니다.</div>` + (github ? `
    <div><button type="button" class="open-token">토큰 만들기 ↗</button></div>
    <div class="muted" style="padding:0">· 토큰이 만료되지 않았나요?<br>· 토큰에 이 저장소가 포함되어 있나요?<br>· Contents 권한이 Read and write인가요? (push에 필요)</div>` : "");
}

function wireTokenLinks(root: HTMLElement) {
  root.querySelectorAll(".open-token").forEach((b) => b.addEventListener("click", () => void openUrl(GITHUB_TOKEN_URL)));
}

// ---- 자동 동기화 (볼트별 설정). 자동 동작은 상태 줄만 바꾸고, 첫 실패에만 토스트한다 (ui-guide).

interface AutoSync { pull: boolean; push: boolean; pushDelay: number; periodic: boolean; interval: number }
const AUTO_DEFAULT: AutoSync = { pull: true, push: false, pushDelay: 30, periodic: true, interval: 5 };
const autoKey = () => `leaf.autosync.${state.vault?.root ?? ""}`;

function autoSettings(): AutoSync {
  try { return { ...AUTO_DEFAULT, ...JSON.parse(localStorage.getItem(autoKey()) ?? "{}") }; } catch { return { ...AUTO_DEFAULT }; }
}
function saveAutoSettings(a: AutoSync) {
  try { localStorage.setItem(autoKey(), JSON.stringify(a)); } catch { /* 저장 실패는 무시 */ }
  setupAutoTimers();
}

const auto = {
  paused: false,           // 충돌로 자동 동작 정지
  offline: false,
  fail: "" as "" | "auth" | "rejected",  // 사용자가 해결하기 전까지 자동 재시도하지 않는다
  failToasted: false,
  running: false,
  lastSync: 0,
  lastFocusRun: 0,
  pushTimer: 0,
  periodTimer: 0,
};

function authorArgs() {
  const [authorName = "", authorEmail = ""] = (localStorage.getItem(AUTHOR_KEY) ?? "\n").split("\n");
  return { authorName, authorEmail };
}

async function runAuto(kind: "pull" | "sync") {
  if (!state.vault || !state.remote || state.remote.ssh || auto.paused || auto.running || state.gitBusy || auto.fail) return;
  const host = hostOfRemote();
  const username = gitUser(host) || state.remote.provider.owner || "git";
  auto.running = true; renderGitLine();
  try {
    if (kind === "pull") await invoke("git_pull", { username });
    else await invoke("git_sync", { username, ...authorArgs() });
    auto.lastSync = Date.now(); auto.offline = false;
  } catch (e) {
    handleAutoError(e);
  } finally {
    auto.running = false;
    try { state.tree = await invoke<FileNode[]>("refresh_vault"); await loadTitles(); } catch { /* 무시 */ }
    await refreshGit();
  }
}

function handleAutoError(e: unknown) {
  const kind = e && typeof e === "object" ? (e as { kind?: string }).kind : "";
  if (kind === "network") { auto.offline = true; return; }
  if (kind === "conflict" && (e as { files?: string[] }).files?.length) {
    auto.paused = true;
    toast("충돌이 발생해 자동 동기화를 멈췄습니다. 왼쪽 아래 상태 줄에서 확인하세요.", true);
    return;
  }
  if (kind === "auth" || kind === "rejected" || kind === "conflict") {
    auto.fail = kind === "auth" ? "auth" : "rejected";
    if (!auto.failToasted) { auto.failToasted = true; toast("자동 동기화에 실패했습니다. 상태를 확인하세요.", true); }
  }
  // local_changes 등은 조용히 둔다 (상태 줄에 받을 변경이 보인다)
}

function setupAutoTimers() {
  clearInterval(auto.periodTimer);
  const a = autoSettings();
  if (state.vault && a.periodic) auto.periodTimer = window.setInterval(() => void runAuto("pull"), a.interval * 60_000);
}

function schedulePush() {
  const a = autoSettings();
  clearTimeout(auto.pushTimer);
  if (!a.push) return;
  auto.pushTimer = window.setTimeout(() => {
    if (state.editing && state.dirty) return; // 편집 중에는 세지 않는다. 다음 저장 뒤부터 다시 센다.
    void runAuto("sync");
  }, a.pushDelay * 1000);
}

/** 사용자가 직접 한 동기화가 성공하면 자동 동작의 실패 상태를 푼다. */
function autoReset() {
  auto.fail = ""; auto.offline = false; auto.failToasted = false; auto.lastSync = Date.now();
}

function agoText(): string {
  const min = Math.floor((Date.now() - auto.lastSync) / 60_000);
  return min < 1 ? "방금" : `${min}분 전`;
}

window.addEventListener("focus", () => {
  if (Date.now() - auto.lastFocusRun < 30_000 || !state.vault || !autoSettings().pull) return;
  auto.lastFocusRun = Date.now();
  void runAuto("pull");
});
setInterval(() => { if (auto.lastSync) renderGitLine(); }, 30_000);

function openGitDialog() {
  if (!state.git) return;
  if (state.remote?.ssh) { sshDismissed = false; renderSshBanner(); void convertToHttps(); return; }
  const host = hostOfRemote();
  const github = isGithub(state.remote?.provider);
  dialog((box, close) => {
    const g = state.git!;
    box.innerHTML = `
      <h3>동기화 <span class="muted" style="padding:0"></span></h3>
      <ul></ul>
      <label>커밋 메시지<input id="g-msg"></label>
      <label>커밋 작성자 이름<input id="g-author" placeholder="비우면 Leaf"></label>
      <label>커밋 작성자 이메일<input id="g-email" placeholder="비우면 leaf@localhost"></label>
      <label>사용자 이름 (HTTPS)<input id="g-user"></label>
      <label>개인 액세스 토큰 (PAT)<input id="g-token" type="password" placeholder="비워 두면 저장된 토큰 사용"></label>
      <div class="muted" style="padding:0">토큰은 이 기기의 보안 저장소(Keychain 등)에만 저장되고, 문서나 git 설정에 기록되지 않습니다.</div>
      <details class="auto-settings"><summary>자동 동기화</summary>
        <label class="check"><input type="checkbox" id="a-pull"> 열 때와 돌아올 때 자동으로 받기</label>
        <label class="check"><input type="checkbox" id="a-push"> 저장 후 자동으로 올리기
          <select id="a-delay"><option value="10">10초</option><option value="30">30초</option><option value="60">1분</option><option value="300">5분</option></select></label>
        <label class="check"><input type="checkbox" id="a-periodic"> 주기적으로 받기
          <select id="a-interval"><option value="5">5분</option><option value="15">15분</option><option value="30">30분</option></select></label>
        <div class="muted" style="padding:0">커밋 메시지는 자동으로 Update … 형식으로 만들어집니다.</div>
      </details>
      <div class="err" id="g-err"></div>
      <div class="auth-fail" id="g-auth" hidden></div>
      <div class="buttons" id="g-extra" hidden></div>
      <div class="buttons">
        <button id="g-pull">가져오기(pull)</button>
        <button id="g-commit">커밋</button>
        <button id="g-push" class="primary">보내기(push)</button>
        <button id="g-close">닫기</button>
      </div>`;
    box.querySelector("h3 span")!.textContent = g.branch ? `· ${g.branch}` : "";
    const ul = box.querySelector("ul")!;
    for (const e of g.entries) {
      const li = document.createElement("li");
      li.innerHTML = `<span class="dot ${e.status}"></span><span></span>`;
      li.lastElementChild!.textContent = e.path;
      ul.append(li);
    }
    if (!g.entries.length) ul.innerHTML = '<li class="muted" style="padding:0">변경된 파일이 없습니다</li>';
    const msg = box.querySelector<HTMLInputElement>("#g-msg")!;
    msg.value = defaultCommitMessage(g.entries);
    msg.placeholder = "커밋 메시지";
    msg.select();
    const commitBtn = box.querySelector<HTMLButtonElement>("#g-commit")!;
    commitBtn.disabled = !g.entries.length;
    msg.addEventListener("input", () => (commitBtn.disabled = !msg.value.trim() || !g.entries.length));
    const user = box.querySelector<HTMLInputElement>("#g-user")!;
    user.value = gitUser(host) || state.remote?.provider.owner || "";
    const token = box.querySelector<HTMLInputElement>("#g-token")!;
    const author = box.querySelector<HTMLInputElement>("#g-author")!;
    const email = box.querySelector<HTMLInputElement>("#g-email")!;
    [author.value, email.value] = (localStorage.getItem(AUTHOR_KEY) ?? "\n").split("\n");
    const err = box.querySelector<HTMLElement>("#g-err")!;
    const authBox = box.querySelector<HTMLElement>("#g-auth")!;
    const buttons = box.querySelectorAll<HTMLButtonElement>(".buttons:not(#g-extra) button");
    const extra = box.querySelector<HTMLElement>("#g-extra")!;

    const run = async (busy: string, fn: () => Promise<string | void>) => {
      err.textContent = ""; extra.hidden = true; extra.textContent = ""; authBox.hidden = true;
      buttons.forEach((b) => (b.disabled = true));
      state.gitBusy = busy; renderGitLine();
      try {
        localStorage.setItem(userKey(host), user.value || "git");
        if (token.value) { await invoke("git_save_token", { host, token: token.value }); token.value = ""; }
        const done = await fn();
        autoReset();
        if (done) toast(done);
        state.tree = await invoke<FileNode[]>("refresh_vault");
        state.gitBusy = "";
        await refreshGit();
        close();
        // pull로 파일이 바뀌었을 수 있으니 현재 문서를 다시 그린다.
        if (state.current && !state.editing) await show(state.current.path, state.current.hash, true);
      } catch (e) {
        state.gitBusy = ""; renderGitLine();
        buttons.forEach((b) => (b.disabled = false));
        const kind = e && typeof e === "object" ? (e as { kind?: string }).kind : "";
        if (kind === "auth") {
          // 인증 실패 안내 + [토큰 다시 입력]
          authBox.innerHTML = authFailureHTML(github);
          authBox.hidden = false;
          wireTokenLinks(authBox);
          const b = document.createElement("button");
          b.textContent = "토큰 다시 입력"; b.className = "primary";
          b.addEventListener("click", () => token.focus());
          extra.append(b); extra.hidden = false;
        } else {
          err.textContent = describeGitError(e);
          if (kind === "network") {
            const b = document.createElement("button");
            b.textContent = "다시 시도";
            b.addEventListener("click", () => void run(busy, fn));
            extra.append(b); extra.hidden = false;
          }
        }
      }
    };
    box.querySelector("#g-pull")!.addEventListener("click", () => run("가져오는 중…", async () => {
      const r = await invoke<string>("git_pull", { username: user.value || "git" });
      if (r === "up_to_date") return "이미 최신입니다.";
      return r === "merged" ? "원격 변경을 병합했습니다." : "원격 변경을 가져왔습니다.";
    }));
    box.querySelector("#g-commit")!.addEventListener("click", () => run("커밋 중…", async () => {
      localStorage.setItem(AUTHOR_KEY, `${author.value}\n${email.value}`);
      await invoke("git_commit", { message: msg.value.trim(), authorName: author.value, authorEmail: email.value });
      return "커밋했습니다. 보내기(push)를 누르면 원격에 반영됩니다.";
    }));
    box.querySelector("#g-push")!.addEventListener("click", () => run("보내는 중…", async () => {
      await invoke("git_push", { username: user.value || "git" });
      return "보냈습니다";
    }));
    box.querySelector("#g-close")!.addEventListener("click", close);

    // 자동 동기화 설정 (볼트별, 바꾸면 바로 저장)
    const cfg = autoSettings();
    const aPull = box.querySelector<HTMLInputElement>("#a-pull")!;
    const aPush = box.querySelector<HTMLInputElement>("#a-push")!;
    const aDelay = box.querySelector<HTMLSelectElement>("#a-delay")!;
    const aPer = box.querySelector<HTMLInputElement>("#a-periodic")!;
    const aInt = box.querySelector<HTMLSelectElement>("#a-interval")!;
    aPull.checked = cfg.pull; aPush.checked = cfg.push; aDelay.value = String(cfg.pushDelay);
    aPer.checked = cfg.periodic; aInt.value = String(cfg.interval);
    const store = () => saveAutoSettings({ pull: aPull.checked, push: aPush.checked, pushDelay: Number(aDelay.value), periodic: aPer.checked, interval: Number(aInt.value) });
    [aPull, aDelay, aPer, aInt].forEach((c) => c.addEventListener("change", store));
    aPush.addEventListener("change", async () => {
      if (aPush.checked && !(await ask("수정한 내용이 곧바로 원격 저장소에 올라갑니다. 문서를 쓰는 사람이 여럿이면 충돌이 생길 수 있습니다.", { title: "저장 후 자동으로 올릴까요?", okLabel: "켜기", cancelLabel: "취소" }))) {
        aPush.checked = false;
        return;
      }
      store();
    });
  });
}

function describeGitError(e: unknown): string {
  const obj = (e && typeof e === "object" ? e : {}) as { kind?: string; files?: string[] };
  const files = obj.files ?? [];
  const list = files.length ? `\n${files.join("\n")}` : "";
  const m = errMsg(e);
  switch (obj.kind) {
    case "auth": return "인증에 실패했습니다. 사용자 이름과 토큰을 확인하세요.";
    case "network": return "원격에 연결하지 못했습니다.";
    case "conflict":
      return files.length
        ? `충돌 ${files.length}개: 직접 해결해야 합니다.${list}`
        : "원격에 먼저 올라온 변경이 있습니다. 가져오기(pull)를 먼저 하세요.";
    case "rejected": return "원격에 먼저 올라온 변경이 있습니다. 가져오기(pull)를 먼저 하세요.";
    case "local_changes": return `저장하지 않은 변경과 겹칩니다. 먼저 커밋하세요.${list}`;
    case "nothing_to_commit": return "커밋할 변경이 없습니다.";
    default: return m;
  }
}

/** 붙여 넣은 주소가 SSH 형식인가 (안내 문구 선택용) */
const looksSsh = (u: string) => /^(ssh:|git\+ssh:|ssh\+git:|git:)/i.test(u) || /^[\w.-]+@[\w.-]+:/.test(u);

function openCloneDialog() {
  dialog((box, close) => {
    box.innerHTML = `
      <h3>저장소 가져오기 (clone)</h3>
      <label>저장소 주소<input id="c-url" placeholder="https://github.com/사용자/저장소.git"></label>
      <div class="muted" id="c-note" style="padding:0" hidden></div>
      <div class="err" id="c-urlerr" hidden></div>
      <div id="c-auth" hidden></div>
      <div class="err" id="c-err"></div>
      <div class="buttons"><button id="c-cancel">취소</button><button id="c-go" class="primary" disabled>저장할 폴더 선택 후 가져오기</button></div>`;
    const url = box.querySelector<HTMLInputElement>("#c-url")!;
    const note = box.querySelector<HTMLElement>("#c-note")!;
    const urlErr = box.querySelector<HTMLElement>("#c-urlerr")!;
    const authBox = box.querySelector<HTMLElement>("#c-auth")!;
    const err = box.querySelector<HTMLElement>("#c-err")!;
    const go = box.querySelector<HTMLButtonElement>("#c-go")!;
    let info: ProviderInfo | null = null;
    let hasSaved = false;
    let user: HTMLInputElement | null = null;
    let token: HTMLInputElement | null = null;

    const updateGo = () => {
      if (!info || !info.host) { go.disabled = true; return; }
      // GitHub는 사용자 이름과 토큰이 필요하다 (저장된 토큰이 있으면 토큰 입력은 생략 가능). 그 밖의 호스트는 비워도 된다.
      go.disabled = isGithub(info) ? !(user?.value.trim() && (token?.value || hasSaved)) : false;
    };

    // 정규화: 입력이 멈추거나 포커스를 잃으면 core로 주소를 분석한다.
    const analyze = async () => {
      const raw = url.value.trim();
      note.hidden = true; urlErr.hidden = true; authBox.hidden = true; info = null; user = token = null;
      if (!raw) { updateGo(); return; }
      const p = await invoke<ProviderInfo>("git_provider", { url: raw });
      if (url.value.trim() !== raw) return; // 그 사이 입력이 바뀜
      if (!p.host) {
        urlErr.textContent = "저장소 주소를 알아볼 수 없습니다. 예: https://github.com/사용자/저장소.git";
        urlErr.hidden = false; updateGo(); return;
      }
      info = p;
      if (p.https_url !== raw) {
        if (looksSsh(raw)) { note.textContent = "SSH 주소를 https 주소로 바꿨습니다. 토큰으로 인증합니다."; note.hidden = false; }
        else if (isGithub(p) && !/\.git$/i.test(raw.replace(/\/+$/, ""))) { note.textContent = "브라우저 주소를 저장소 주소로 바꿨습니다."; note.hidden = false; }
        url.value = p.https_url;
      }
      await renderAuth(false);
    };

    const renderAuth = async (forceOpen: boolean, authFailed = false) => {
      if (!info) return;
      hasSaved = await invoke<boolean>("git_has_token", { host: info.host });
      const github = isGithub(info);
      const savedUser = gitUser(info.host);
      const collapsed = github && hasSaved && !forceOpen;
      authBox.innerHTML = (authFailed ? `<div class="auth-fail">${authFailureHTML(github)}</div>` : "") + (github
        ? (collapsed
          ? `<div class="card">저장된 토큰을 사용합니다. <button type="button" id="c-change">바꾸기</button></div>`
          : githubGuideHTML())
        : `<div class="muted" style="padding:0">${info.host} 계정의 사용자 이름과 액세스 토큰을 입력하세요.</div>`) + `
        <div id="c-fields" ${collapsed ? "hidden" : ""} style="display:${collapsed ? "none" : "flex"};flex-direction:column;gap:8px">
          <label>사용자 이름<input id="c-user" placeholder="${github ? "GitHub 사용자 이름" : ""}"></label>
          ${github ? '<div class="muted" style="padding:0">토큰을 쓸 때 GitHub가 요구합니다. 다른 사람의 저장소라면 본인 GitHub 사용자 이름을 넣으세요.</div>' : ""}
          <label>${github ? "토큰" : "토큰 또는 비밀번호"}<input id="c-token" type="password"></label>
          <div class="muted" style="padding:0">토큰은 이 기기의 보안 저장소에만 저장되고, 문서나 git 설정에 기록되지 않습니다.</div>
        </div>`;
      authBox.hidden = false;
      wireTokenLinks(authBox);
      user = authBox.querySelector<HTMLInputElement>("#c-user")!;
      token = authBox.querySelector<HTMLInputElement>("#c-token")!;
      user.value = savedUser || (github ? info.owner ?? "" : info.username_hint ?? "");
      user.addEventListener("input", updateGo); token.addEventListener("input", updateGo);
      authBox.querySelector("#c-change")?.addEventListener("click", () => void renderAuth(true));
      updateGo();
    };

    let timer = 0;
    url.addEventListener("input", () => { clearTimeout(timer); timer = window.setTimeout(() => void analyze(), 400); go.disabled = true; });
    url.addEventListener("blur", () => { clearTimeout(timer); void analyze(); });
    box.querySelector("#c-cancel")!.addEventListener("click", close);
    go.addEventListener("click", async () => {
      if (!info) return;
      const repo = url.value.trim();
      const parent = await pickFolder({ directory: true, multiple: false, title: "저장할 위치(상위 폴더)" });
      if (typeof parent !== "string") return;
      const name = repo.replace(/\/+$/, "").replace(/\.git$/, "").split("/").pop() || "wiki";
      const sep = parent.includes("\\") ? "\\" : "/";
      const dest = `${parent}${sep}${name}`;
      go.disabled = true; err.textContent = "가져오는 중…";
      try {
        if (user?.value) localStorage.setItem(userKey(info.host), user.value);
        if (token?.value) await invoke("git_save_token", { host: info.host, token: token.value });
        await invoke("git_clone", { url: repo, dest, username: user?.value || "git" });
        close();
        await openVault(dest);
      } catch (e) {
        const kind = e && typeof e === "object" ? (e as { kind?: string }).kind : "";
        if (kind === "auth") { err.textContent = ""; await renderAuth(true, true); }
        else err.textContent = describeGitError(e);
        updateGo();
      }
    });
    url.focus();
  });
}

// ---------------------------------------------------------------- 이벤트 연결

$("btn-open").addEventListener("click", () => void chooseFolder());
$("btn-open-empty").addEventListener("click", () => void chooseFolder());
$("btn-clone-empty").addEventListener("click", openCloneDialog);
$("btn-clone").addEventListener("click", openCloneDialog);
el.btnHome.addEventListener("click", () => state.vault?.home && void navigate(state.vault.home));
el.btnBack.addEventListener("click", () => void goBack());
el.btnForward.addEventListener("click", () => void goForward());
el.btnEdit.addEventListener("click", () => void startEdit());
el.btnSave.addEventListener("click", () => void saveEdit());
el.btnCancel.addEventListener("click", () => void cancelEdit());
el.gitLine.addEventListener("click", openGitDialog);
$("ssh-convert").addEventListener("click", () => void convertToHttps());
$("ssh-later").addEventListener("click", () => { sshDismissed = true; renderSshBanner(); });
el.btnTitles.addEventListener("click", () => {
  state.treeTitles = !state.treeTitles;
  localStorage.setItem(TREE_TITLES_KEY, state.treeTitles ? "1" : "0");
  el.btnTitles.textContent = state.treeTitles ? "제목" : "파일명";
  renderTree();
});
el.btnTitles.textContent = state.treeTitles ? "제목" : "파일명";

window.addEventListener("keydown", (e) => {
  const mod = e.metaKey || e.ctrlKey;
  if (!mod) return;
  if (e.key === "k") { e.preventDefault(); el.search.focus(); el.search.select(); }
  else if (e.key === "s" && state.editing) { e.preventDefault(); void saveEdit(); }
  else if (e.key === "e" && !state.editing) { e.preventDefault(); void startEdit(); }
  else if (e.key === "[") { e.preventDefault(); void goBack(); }
  else if (e.key === "]") { e.preventDefault(); void goForward(); }
});

// 사이드바 폭 조절: pointer capture로 드래그하고, 드래그 중에는 iframe이 이벤트를 먹지 못하게 한다.
{
  const SIDEBAR_WIDTH_KEY = "leaf.sidebarWidth";
  const sidebar = $("sidebar");
  const handle = $("sidebar-resizer");
  const css = (name: string, fallback: number) =>
    parseFloat(getComputedStyle(document.documentElement).getPropertyValue(name)) || fallback;
  const defaultWidth = () => css("--leaf-sidebar-width", 260);
  // 최소/최대는 토큰을 따르되, 좁은 창에서는 본문이 최소 320px은 남게 한다.
  const clamp = (w: number) => {
    const min = css("--leaf-sidebar-min", 200);
    const max = Math.max(min, Math.min(css("--leaf-sidebar-max", 400), window.innerWidth - 320));
    return Math.round(Math.min(max, Math.max(min, w)));
  };
  const apply = (w: number) => (sidebar.style.width = `${clamp(w)}px`);
  const save = () => { try { localStorage.setItem(SIDEBAR_WIDTH_KEY, String(parseInt(sidebar.style.width))); } catch { /* 저장 실패는 무시 */ } };

  const saved = Number(localStorage.getItem(SIDEBAR_WIDTH_KEY));
  apply(saved > 0 ? saved : defaultWidth());

  let raf = 0;
  handle.addEventListener("pointerdown", (down) => {
    if (down.button !== 0) return;
    down.preventDefault();
    handle.setPointerCapture(down.pointerId);
    document.body.classList.add("resizing");
    const left = sidebar.getBoundingClientRect().left;
    const move = (e: PointerEvent) => {
      cancelAnimationFrame(raf);
      raf = requestAnimationFrame(() => apply(e.clientX - left));
    };
    const up = () => {
      handle.removeEventListener("pointermove", move);
      handle.removeEventListener("pointerup", up);
      handle.removeEventListener("pointercancel", up);
      document.body.classList.remove("resizing");
      save();
    };
    handle.addEventListener("pointermove", move);
    handle.addEventListener("pointerup", up);
    handle.addEventListener("pointercancel", up);
  });
  handle.addEventListener("dblclick", () => { apply(defaultWidth()); save(); });
  // 창 크기가 바뀌면 현재 폭을 다시 제한 범위에 맞춘다.
  window.addEventListener("resize", () => apply(parseInt(sidebar.style.width) || defaultWidth()));
}

// 시작: 마지막으로 연 볼트를 다시 연다.
{
  void (async () => {
    const start = (await invoke<string | null>("initial_vault")) ?? localStorage.getItem(LAST_VAULT_KEY);
    if (start) await openVault(start);
    else showEmpty("폴더를 열어 문서를 읽으세요.");
  })();
}
