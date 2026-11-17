// Leaf 데스크톱 UI. 문서는 격리된 iframe(leaf:// 스킴)에서 렌더링하고,
// 스캔·검색·git은 Tauri command(core)를 호출한다.
import { invoke } from "@tauri-apps/api/core";
import { open as pickFolder } from "@tauri-apps/plugin-dialog";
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
interface GitStatus { branch: string | null; has_remote: boolean; ahead: number; behind: number; entries: StatusEntry[] }

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;

// ---------------------------------------------------------------- leaf:// URL
// 계약: <origin>/app, /vault, /wikilink (scheme.rs 참고). Windows WebView2는 http://leaf.localhost 가 된다.

const ORIGIN = navigator.userAgent.includes("Windows") ? "http://leaf.localhost" : "leaf://localhost";
const LAST_VAULT_KEY = "leaf.lastVault";
const USERNAME_KEY = "leaf.gitUser";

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
};

const el = {
  tree: $("tree"), results: $("results"), search: $<HTMLInputElement>("search"),
  viewer: $<HTMLIFrameElement>("viewer"), editor: $<HTMLTextAreaElement>("editor"),
  empty: $("empty"), title: $("doc-title"), dirtyDot: $("dirty-dot"),
  btnBack: $<HTMLButtonElement>("btn-back"), btnForward: $<HTMLButtonElement>("btn-forward"),
  btnEdit: $<HTMLButtonElement>("btn-edit"), btnSave: $<HTMLButtonElement>("btn-save"), btnCancel: $<HTMLButtonElement>("btn-cancel"),
  btnHome: $<HTMLButtonElement>("btn-home"), vaultName: $("vault-name"),
  gitLine: $("git-line"), gitText: $("git-text"),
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
const isMarkdown = (p: string) => /\.(md|markdown)$/i.test(p);

// ---------------------------------------------------------------- 볼트 열기

async function openVault(path: string) {
  try {
    const info = await invoke<VaultInfo>("open_vault", { path });
    state.vault = info;
    state.tree = await invoke<FileNode[]>("vault_tree");
    state.back = []; state.forward = []; state.current = null; state.editing = false;
    state.expanded.clear();
    localStorage.setItem(LAST_VAULT_KEY, path);
    el.vaultName.textContent = info.name;
    el.btnHome.disabled = !info.home;
    el.viewer.hidden = true; el.empty.hidden = true;
    renderTree();
    refreshGit();
    if (info.home) await navigate(info.home, "", { push: false });
    else showEmpty("열 문서가 없습니다. 왼쪽 트리에서 고르세요.");
  } catch (e) {
    toast(errMsg(e), true);
    localStorage.removeItem(LAST_VAULT_KEY);
    showEmpty("폴더를 열어 문서를 읽으세요.");
  }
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
  if (state.vault?.home) el.tree.append(row(0, "홈", state.vault.home, false, undefined, entries.get(state.vault.home)));
  const walk = (nodes: FileNode[], depth: number) => {
    for (const n of nodes) {
      const isDir = n.kind === "directory";
      const open = state.expanded.has(n.path);
      const node = row(depth, displayName(n), n.path, isDir, isDir ? open : undefined, entries.get(n.path), n.kind);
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
  if (opts.push !== false && state.current) { state.back.push(state.current); state.forward = []; }
  await show(path, hash);
}

async function show(path: string, hash: string, bust = false) {
  state.current = { path, hash };
  state.editing = false; state.dirty = false;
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
  void loadBacklinks(path);
}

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
    else toast(`문서를 찾을 수 없습니다: ${name}`, true);
  } else {
    // 상대 markdown 링크: core가 해석한다 (확장자 생략, 볼트 루트 기준 /x.md 등 포함).
    const from = state.current?.path ?? "";
    const target = raw ? await invoke<string | null>("resolve_relative_link", { from, href: raw }) : null;
    if (target) await navigate(target, hash);
    else if (path.startsWith("/vault/")) await navigate(path.slice("/vault/".length), hash);
    else toast(`문서를 찾을 수 없습니다: ${raw || path}`, true);
  }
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
  try {
    await invoke("write_text", { path: state.current.path, content: el.editor.value });
    state.dirty = false;
    await show(state.current.path, state.current.hash, true);
    refreshGit();
    toast("저장했습니다");
  } catch (e) { toast(errMsg(e), true); }
}

async function cancelEdit() {
  if (!(await confirmDiscard())) return;
  state.editing = false; state.dirty = false;
  el.editor.hidden = true; el.viewer.hidden = false;
  updateToolbar();
}

async function confirmDiscard(): Promise<boolean> {
  if (!state.editing || !state.dirty) { if (state.editing) cancelEditSilently(); return true; }
  const ok = window.confirm("저장하지 않은 변경이 있습니다. 버릴까요?");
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
  renderGitLine();
  renderTree();
}

function renderGitLine() {
  const g = state.git;
  el.gitLine.hidden = !g;
  if (!g) return;
  let cls = "ok", text = "동기화됨";
  if (state.gitBusy) { cls = "sync"; text = state.gitBusy; }
  else if (g.entries.some((e) => e.status === "conflicted")) { cls = "err"; text = "충돌"; }
  else if (g.entries.length) { cls = "dirty"; text = `변경 ${g.entries.length}개`; }
  else if (g.behind) { cls = "sync"; text = `↓ ${g.behind}`; }
  else if (g.ahead) { cls = "sync"; text = `↑ ${g.ahead}`; }
  else if (!g.has_remote) text = "원격 없음";
  el.gitLine.className = cls;
  el.gitText.textContent = text + (g.entries.length && (g.ahead || g.behind) ? ` · ↑${g.ahead} ↓${g.behind}` : "");
}

function gitUser(): string { return localStorage.getItem(USERNAME_KEY) ?? "git"; }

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

function openGitDialog() {
  if (!state.git) return;
  dialog((box, close) => {
    const g = state.git!;
    box.innerHTML = `
      <h3>동기화 <span class="muted" style="padding:0"></span></h3>
      <ul></ul>
      <label>커밋 메시지<input id="g-msg"></label>
      <label>사용자명 (HTTPS)<input id="g-user"></label>
      <label>개인 액세스 토큰 (PAT, OS 키체인에 저장)<input id="g-token" type="password" placeholder="비워 두면 저장된 토큰 사용"></label>
      <div class="err" id="g-err"></div>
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
    msg.value = `Update ${g.entries.length} files`;
    const user = box.querySelector<HTMLInputElement>("#g-user")!;
    user.value = gitUser();
    const token = box.querySelector<HTMLInputElement>("#g-token")!;
    const err = box.querySelector<HTMLElement>("#g-err")!;
    const buttons = box.querySelectorAll<HTMLButtonElement>(".buttons button");

    const run = async (busy: string, fn: () => Promise<string | void>) => {
      err.textContent = "";
      buttons.forEach((b) => (b.disabled = true));
      state.gitBusy = busy; renderGitLine();
      try {
        localStorage.setItem(USERNAME_KEY, user.value || "git");
        if (token.value) { await invoke("git_save_token", { token: token.value }); token.value = ""; }
        const done = await fn();
        if (done) toast(done);
        state.tree = await invoke<FileNode[]>("refresh_vault");
        state.gitBusy = "";
        await refreshGit();
        close();
        // pull로 파일이 바뀌었을 수 있으니 현재 문서를 다시 그린다.
        if (state.current && !state.editing) await show(state.current.path, state.current.hash, true);
      } catch (e) {
        state.gitBusy = ""; renderGitLine();
        err.textContent = describeGitError(e);
        buttons.forEach((b) => (b.disabled = false));
      }
    };
    box.querySelector("#g-pull")!.addEventListener("click", () => run("가져오는 중…", async () => {
      const r = await invoke<string>("git_pull", { username: user.value || "git" });
      return r === "up_to_date" ? "이미 최신입니다" : "가져왔습니다";
    }));
    box.querySelector("#g-commit")!.addEventListener("click", () => run("커밋 중…", async () => {
      await invoke("git_commit", { message: msg.value || "Update" });
      return "커밋했습니다";
    }));
    box.querySelector("#g-push")!.addEventListener("click", () => run("보내는 중…", async () => {
      await invoke("git_push", { username: user.value || "git" });
      return "보냈습니다";
    }));
    box.querySelector("#g-close")!.addEventListener("click", close);
  });
}

function describeGitError(e: unknown): string {
  const kind = e && typeof e === "object" && "kind" in e ? String((e as { kind: unknown }).kind) : "";
  const m = errMsg(e);
  switch (kind) {
    case "auth": return `인증에 실패했습니다. 사용자명과 토큰을 확인하세요. (${m})`;
    case "conflict": return "원격에 먼저 올라온 변경이 있어 합칠 수 없습니다. 터미널에서 해결한 뒤 다시 시도하세요.";
    case "nothing_to_commit": return "커밋할 변경이 없습니다.";
    default: return m;
  }
}

function openCloneDialog() {
  dialog((box, close) => {
    box.innerHTML = `
      <h3>저장소 가져오기 (clone)</h3>
      <label>저장소 URL (https)<input id="c-url" placeholder="https://github.com/user/wiki.git"></label>
      <label>사용자명<input id="c-user"></label>
      <label>개인 액세스 토큰 (비공개 저장소만)<input id="c-token" type="password"></label>
      <div class="err" id="c-err"></div>
      <div class="buttons"><button id="c-cancel">취소</button><button id="c-go" class="primary">저장할 폴더 선택 후 가져오기</button></div>`;
    const url = box.querySelector<HTMLInputElement>("#c-url")!;
    const user = box.querySelector<HTMLInputElement>("#c-user")!;
    user.value = gitUser();
    const token = box.querySelector<HTMLInputElement>("#c-token")!;
    const err = box.querySelector<HTMLElement>("#c-err")!;
    const go = box.querySelector<HTMLButtonElement>("#c-go")!;
    box.querySelector("#c-cancel")!.addEventListener("click", close);
    go.addEventListener("click", async () => {
      const repo = url.value.trim();
      if (!repo) { err.textContent = "URL을 입력하세요."; return; }
      const parent = await pickFolder({ directory: true, multiple: false, title: "저장할 위치(상위 폴더)" });
      if (typeof parent !== "string") return;
      const name = repo.replace(/\/+$/, "").replace(/\.git$/, "").split("/").pop() || "wiki";
      const sep = parent.includes("\\") ? "\\" : "/";
      const dest = `${parent}${sep}${name}`;
      go.disabled = true; err.textContent = "가져오는 중…";
      try {
        localStorage.setItem(USERNAME_KEY, user.value || "git");
        if (token.value) await invoke("git_save_token", { token: token.value });
        await invoke("git_clone", { url: repo, dest, username: user.value || "git" });
        close();
        await openVault(dest);
      } catch (e) { err.textContent = describeGitError(e); go.disabled = false; }
    });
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

window.addEventListener("keydown", (e) => {
  const mod = e.metaKey || e.ctrlKey;
  if (!mod) return;
  if (e.key === "k") { e.preventDefault(); el.search.focus(); el.search.select(); }
  else if (e.key === "s" && state.editing) { e.preventDefault(); void saveEdit(); }
  else if (e.key === "e" && !state.editing) { e.preventDefault(); void startEdit(); }
  else if (e.key === "[") { e.preventDefault(); void goBack(); }
  else if (e.key === "]") { e.preventDefault(); void goForward(); }
});

// 사이드바 폭 조절
{
  const sidebar = $("sidebar");
  $("sidebar-resizer").addEventListener("mousedown", (down) => {
    down.preventDefault();
    const move = (e: MouseEvent) => (sidebar.style.width = `${e.clientX}px`);
    const up = () => { window.removeEventListener("mousemove", move); window.removeEventListener("mouseup", up); };
    window.addEventListener("mousemove", move);
    window.addEventListener("mouseup", up);
  });
}

// 시작: 마지막으로 연 볼트를 다시 연다.
{
  void (async () => {
    const start = (await invoke<string | null>("initial_vault")) ?? localStorage.getItem(LAST_VAULT_KEY);
    if (start) await openVault(start);
    else showEmpty("폴더를 열어 문서를 읽으세요.");
  })();
}
