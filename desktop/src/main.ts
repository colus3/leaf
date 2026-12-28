// Leaf 데스크톱 UI. 문서는 격리된 iframe(leaf:// 스킴)에서 렌더링하고,
// 스캔·검색·git은 Tauri command(core)를 호출한다.
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { getCurrentWebview } from "@tauri-apps/api/webview";
import { ask, open as pickFolder } from "@tauri-apps/plugin-dialog";
import { openUrl, revealItemInDir } from "@tauri-apps/plugin-opener";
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
// git 서비스 연결 (core auth, desktop connect.rs)
type ServiceKind = "github" | "gitlab" | "bitbucket" | "other";
interface ConnView {
  id: string; service: ServiceKind; host: string; login: string; display_name: string | null; avatar_url: string | null;
  method: "oauth" | "token"; git_username: string; client_id: string | null;
  revoke_url: string | null; can_list_repos: boolean; install_url: string | null; needs_reconnect: boolean;
  /** 갱신 토큰이 있어 만료되어도 자동으로 갱신된다 */
  auto_refresh: boolean;
}
interface ServiceInfo { service: ServiceKind; label: string; default_host: string | null; oauth: boolean; token_url: string | null; install_url: string | null }
interface DeviceStart { flow_id: string; user_code: string; verification_uri: string; verification_uri_complete: string | null; expires_at: number }
/** 볼트 목록 한 줄 (recent.rs) */
interface VaultEntry { path: string; name: string; cloned: boolean; opened_at: number; exists: boolean; remote: string | null; ssh: boolean; account: string | null }
/** core `CloneProgress` */
type CloneProgress =
  | { stage: "receiving"; received_objects: number; total_objects: number; received_bytes: number }
  | { stage: "resolving"; indexed_deltas: number; total_deltas: number }
  | { stage: "checkout"; done: number; total: number };
/** 기본 앱으로 열 파일인가 (external.rs). 판단은 Rust scheme.rs `kind_of` 한 곳에서 한다. */
interface ExternalInfo { external: boolean; family: "excel" | "powerpoint" | "word" | "other"; app: string | null }
/** 바깥에서 연 파일·폴더를 어떻게 열지 (open.rs `OpenAction`) */
type OpenAction =
  | { action: "vault"; root: string }
  | { action: "document"; root: string; path: string }
  | { action: "loose"; name: string; file: string; dir: string; url_path: string; markdown: boolean }
  | { action: "external"; name: string };
type LooseAction = Extract<OpenAction, { action: "loose" }>;
interface RemoteRepo { full_name: string; owner: string; name: string; description: string | null; private: boolean; clone_url: string; default_branch: string | null; updated_at: string | null }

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
  treeTitles: localStorage.getItem(TREE_TITLES_KEY) === "1", // 트리에 문서 제목 표시 (기본: 파일명)
  externalChange: false, // 편집 중인 파일이 바깥에서 바뀜
  selfWriteAt: 0,
  newDoc: null as { path: string; content: string } | null, // 방금 만든 문서 (아무것도 안 쓰고 취소하면 지운다)
  treeDir: null as string | null, // 트리에서 고른(누르거나 우클릭한) 폴더. 새 문서를 만들 위치. 문서를 열면 지운다
  external: null as ExternalInfo | null, // 지금 문서가 기본 앱으로 여는 파일이면 그 정보 (안내 화면 표시 중)
  loose: null as LooseAction | null, // 볼트 밖 파일 단독 보기 중 (읽기 전용). 이때 current 는 null
};

const el = {
  tree: $("tree"), results: $("results"), search: $<HTMLInputElement>("search"),
  viewer: $<HTMLIFrameElement>("viewer"), editor: $<HTMLTextAreaElement>("editor"),
  editwrap: $("editwrap"), preview: $<HTMLIFrameElement>("preview"), editView: $("edit-view"),
  empty: $("empty"), external: $("external"), title: $("doc-title"), dirtyDot: $("dirty-dot"),
  btnBack: $<HTMLButtonElement>("btn-back"), btnForward: $<HTMLButtonElement>("btn-forward"),
  btnEdit: $<HTMLButtonElement>("btn-edit"), btnExport: $<HTMLButtonElement>("btn-export"), btnSave: $<HTMLButtonElement>("btn-save"), btnCancel: $<HTMLButtonElement>("btn-cancel"),
  btnHome: $<HTMLButtonElement>("btn-home"), vaultName: $("vault-name"),
  btnNewDoc: $<HTMLButtonElement>("btn-new-doc"),
  gitLine: $("git-line"), gitText: $("git-text"),
  vaultSwitch: $<HTMLButtonElement>("vault-switch"), banner: $("banner"),
  blHead: $("backlinks-head"), blList: $("backlinks-list"), bl: $("backlinks"),
};

function errMsg(e: unknown): string {
  if (typeof e === "string") return e;
  if (e && typeof e === "object" && "message" in e) return String((e as { message: unknown }).message);
  return String(e);
}

let toastTimer = 0;
/** 아래쪽 알림. `action` 을 주면 버튼을 붙이고 조금 더 오래 보인다. */
function toast(text: string, error = false, action?: { label: string; run: () => void }) {
  const t = $("toast");
  t.textContent = text;
  t.className = error ? "error" : "";
  if (action) {
    const b = document.createElement("button");
    b.className = "toast-action";
    b.textContent = action.label;
    b.addEventListener("click", () => { t.hidden = true; action.run(); });
    t.append(b);
  }
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => (t.hidden = true), error ? 6000 : action ? 7000 : 2500);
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

/** 폴더를 볼트로 연다. `doc` 을 주면 홈 대신 그 문서(볼트 상대 경로)를 연다. */
async function openVault(path: string, doc?: string) {
  try {
    const info = await invoke<VaultInfo>("open_vault", { path });
    state.vault = info;
    state.tree = await invoke<FileNode[]>("vault_tree");
    await loadTitles();
    closeLoose();
    state.back = []; state.forward = []; state.current = null; state.editing = false;
    state.expanded.clear();
    localStorage.setItem(LAST_VAULT_KEY, path);
    el.vaultName.textContent = info.name;
    el.vaultSwitch.dataset.tip = info.root;
    el.btnHome.disabled = !info.home;
    el.btnNewDoc.disabled = false;
    state.treeDir = null;
    el.viewer.hidden = true; el.empty.hidden = true; el.external.hidden = true;
    renderTree();
    Object.assign(auto, { paused: false, offline: false, fail: "", failToasted: false, lastSync: 0 });
    setupAutoTimers();
    void refreshGit().then(() => { if (autoSettings().pull) void runAuto("pull"); });
    if (doc) await navigate(doc, "", { push: false });
    else if (info.home) await navigate(info.home, "", { push: false });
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
  closeLoose();
  el.viewer.hidden = true; hideEditor(); el.external.hidden = true; el.empty.hidden = false;
  state.external = null;
  $("empty-msg").textContent = message;
  $("btn-open-empty").hidden = !!state.vault; $("btn-clone-empty").hidden = !!state.vault;
  el.title.textContent = ""; el.bl.hidden = true;
  updateToolbar();
}

async function chooseFolder() {
  const picked = await pickFolder({ directory: true, multiple: false });
  if (typeof picked === "string") await openVault(picked);
}

// ---------------------------------------------------------------- 볼트 목록
// 볼트 이름(▾)을 누르면 최근에 연 볼트와 복제한 볼트를 보여 준다. 목록은 앱 설정 폴더의 vaults.json (recent.rs).

const IS_WINDOWS = navigator.userAgent.includes("Windows");
if (IS_WINDOWS) $("btn-new-doc").dataset.tip = "새 문서 (Ctrl+N)";
const ICON_DOWNLOAD = '<svg viewBox="0 0 24 24"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><path d="m7 10 5 5 5-5"/><path d="M12 15V3"/></svg>';
const ICON_FOLDER_PLUS = '<svg viewBox="0 0 24 24"><path d="M12 10v6"/><path d="M9 13h6"/><path d="M20 20a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2Z"/></svg>';

/** 화면 표시용 경로: 홈 폴더는 ~ 로 줄인다. */
function shortPath(p: string): string {
  const m = /^(\/Users\/[^/]+|\/home\/[^/]+|[A-Za-z]:\\Users\\[^\\]+)(.*)$/.exec(p);
  return m ? `~${m[2]}` : p;
}

const popoverStack: (() => void)[] = [];

/** 버튼 아래에 붙는 팝오버. 바깥을 누르거나 Esc를 누르면 닫힌다. */
function popover(anchor: HTMLElement | { x: number; y: number }, cls: string, build: (box: HTMLElement, close: () => void) => void, onClose?: () => void) {
  const scrim = document.createElement("div");
  scrim.className = "popover-scrim";
  const box = document.createElement("div");
  box.className = `popover ${cls}`;
  box.setAttribute("role", "menu");
  let closed = false;
  const close = () => {
    if (closed) return; closed = true;
    popoverStack.splice(popoverStack.indexOf(close), 1);
    scrim.remove(); box.remove(); window.removeEventListener("keydown", onKey, true); onClose?.();
  };
  // 겹친 팝오버(줄 메뉴)는 맨 위 것만 Esc로 닫는다
  const onKey = (e: KeyboardEvent) => { if (e.key === "Escape" && popoverStack[popoverStack.length - 1] === close) { e.stopPropagation(); close(); } };
  popoverStack.push(close);
  scrim.addEventListener("mousedown", close);
  window.addEventListener("keydown", onKey, true);
  document.body.append(scrim, box);
  build(box, close);
  // 우클릭 메뉴는 누른 자리에 띄운다
  const r = anchor instanceof HTMLElement ? anchor.getBoundingClientRect() : { left: anchor.x, bottom: anchor.y - 4 };
  box.style.top = `${Math.max(8, Math.min(r.bottom + 4, window.innerHeight - box.offsetHeight - 8))}px`;
  box.style.left = `${Math.max(8, Math.min(r.left, window.innerWidth - box.offsetWidth - 8))}px`;
}

async function openVaultMenu() {
  let entries: VaultEntry[] = [];
  try { entries = await invoke<VaultEntry[]>("vault_list"); } catch { /* 빈 목록 */ }
  el.vaultSwitch.classList.add("open");
  popover(el.vaultSwitch, "vault-menu", (box, close) => {
    const render = () => {
      box.textContent = "";
      const head = document.createElement("div");
      head.className = "head";
      head.textContent = entries.length ? "볼트" : "아직 연 볼트가 없습니다";
      box.append(head);
      for (const v of entries) box.append(vaultItem(v, close, () => { entries = entries.filter((x) => x.path !== v.path); render(); }));
      const sep = document.createElement("div");
      sep.className = "sep";
      const clone = menuItem(ICON_DOWNLOAD, "저장소 복제…", () => { close(); openCloneDialog(); });
      const open = menuItem(ICON_FOLDER_PLUS, "폴더 열기…", () => { close(); void chooseFolder(); });
      box.append(sep, clone, open);
    };
    render();
  }, () => el.vaultSwitch.classList.remove("open"));
}

function menuItem(icon: string, label: string, onClick: () => void, cls = ""): HTMLButtonElement {
  const b = document.createElement("button");
  b.className = `menu-item ${cls}`.trim();
  b.setAttribute("role", "menuitem");
  b.innerHTML = icon;
  b.append(label);
  b.addEventListener("click", onClick);
  return b;
}

function vaultItem(v: VaultEntry, closeMenu: () => void, removed: () => void): HTMLElement {
  const current = state.vault?.root === v.path;
  const item = document.createElement("div");
  item.className = "vault-item" + (v.exists ? "" : " missing");
  item.setAttribute("role", "menuitemradio");
  item.setAttribute("aria-checked", String(current));
  item.innerHTML = '<span class="check"></span><div class="body"><div class="t"></div><div class="s path"></div><div class="s remote"></div></div><button class="more" aria-label="더 보기">⋯</button>';
  item.querySelector(".check")!.textContent = current ? "✓" : "";
  const t = item.querySelector(".t")!;
  t.textContent = v.name;
  const badge = (text: string, cls = "") => { const b = document.createElement("span"); b.className = `badge ${cls}`.trim(); b.textContent = text; t.append(" ", b); };
  if (!v.exists) badge("폴더 없음", "err");
  else if (v.remote && v.ssh) badge("SSH");
  else if (v.remote && !v.account) badge("계정 없음", "warn");
  const pathEl = item.querySelector<HTMLElement>(".path")!;
  pathEl.textContent = shortPath(v.path);
  pathEl.title = v.path;
  item.querySelector(".remote")!.textContent = v.remote ? (v.account ? `${v.remote} · ${v.account.split(" · ")[0]}` : v.remote) : "로컬 폴더";
  item.addEventListener("click", async (e) => {
    if ((e.target as HTMLElement).closest(".more")) return;
    if (!v.exists) { toast("폴더를 찾을 수 없습니다. 옮겼거나 지웠다면 목록에서 제거하세요.", true); return; }
    closeMenu();
    if (current || !(await confirmDiscard())) return;
    await openVault(v.path);
  });
  const more = item.querySelector<HTMLButtonElement>(".more")!;
  more.addEventListener("click", (e) => {
    e.stopPropagation();
    more.classList.add("open");
    popover(more, "context-menu", (box, close) => {
      const reveal = menuItem("", IS_WINDOWS ? "탐색기에서 보기" : "Finder에서 보기", async () => {
        close();
        try { await revealItemInDir(v.path); } catch (err) { toast(errMsg(err), true); }
      });
      reveal.disabled = !v.exists;
      const forget = menuItem("", "목록에서 제거", async () => {
        close();
        try { await invoke("vault_forget", { path: v.path }); removed(); } catch (err) { toast(errMsg(err), true); }
      }, "danger");
      forget.title = "폴더와 파일은 지우지 않습니다";
      box.append(reveal, forget);
    }, () => more.classList.remove("open"));
  });
  return item;
}

// ---------------------------------------------------------------- 트리

function renderTree() {
  el.tree.textContent = "";
  const entries = new Map<string, string>(state.git?.entries.map((e) => [e.path, e.status]) ?? []);
  // 홈과 변경 기록은 트리 맨 위에 고정한다.
  if (state.vault?.home) el.tree.append(row(0, "홈", state.vault.home, false, undefined, entries.get(state.vault.home), undefined, true));
  const log = logPath();
  if (log) el.tree.append(row(0, "변경 기록", log, false, undefined, entries.get(log), undefined, true));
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
  if (drag.active) showDropTarget(); // 끄는 중에 폴더를 펼쳐 다시 그린 경우
}

/** 트리 한 줄. `pinned`(맨 위의 홈·변경 기록)는 끌어 옮기지 않는다. */
function row(depth: number, label: string, path: string, isDir: boolean, open?: boolean, gitStatus?: string, kind?: FileKind, pinned = false): HTMLElement {
  const r = document.createElement("div");
  r.className = "row" + (!isDir && state.current?.path === path ? " active" : "") + (isDir && state.treeDir === path ? " selected" : "");
  r.dataset.path = path;
  if (isDir) r.dataset.dir = "1";
  if (pinned) r.dataset.pinned = "1";
  r.style.paddingLeft = `${8 + depth * 16}px`;
  const chev = document.createElement("span");
  chev.className = "chev" + (open ? " open" : "");
  chev.textContent = isDir ? "›" : "";
  const text = document.createElement("span");
  text.className = "label"; text.textContent = label;
  r.append(chev, text);
  if (kind && kind !== "markdown" && kind !== "directory") {
    const k = document.createElement("span");
    // 그 외 파일은 확장자(XLSX, PPTX, CSV …)로 구분한다
    const ext = /\.([^./]+)$/.exec(path)?.[1] ?? "";
    k.className = "kind"; k.textContent = kind === "other" ? ext.toUpperCase().slice(0, 5) : kind.toUpperCase();
    r.append(k);
  }
  if (gitStatus) { const d = document.createElement("span"); d.className = `dot ${gitStatus}`; r.append(d); }
  r.addEventListener("click", () => {
    if (isDir) {
      if (state.expanded.has(path)) state.expanded.delete(path); else state.expanded.add(path);
      state.treeDir = path;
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

// ---------------------------------------------------------------- 트리에서 문서·폴더 옮기기 (drag & drop, 우클릭 "이동…")
// 이동과 링크 고치기는 core(`move_preview`, `move_entry` command)가 하고, 여기서는 화면과 경로 갱신만 한다.
// HTML5 drag & drop 대신 포인터 이벤트로 직접 끈다. Tauri 창의 파일 드롭 처리(dragDropEnabled)와 부딪히지 않고
// (Windows WebView2는 그 설정이 켜져 있으면 HTML5 drop 이벤트가 오지 않는다), 끄는 중에 트리를 다시 그려도(폴더 펼치기) 끊기지 않는다.

/** core `MoveResult` (move_preview 결과). changed_files = 링크를 고칠 문서(이동 후 경로) */
interface MovePreview {
  from: string; to: string; is_dir: boolean;
  moved: { from: string; to: string }[];
  changed_files: { path: string; links: number }[];
  total_links: number;
}
/** move_entry 결과: MoveResult + 옮긴 뒤 트리 */
interface MoveOutcome extends MovePreview { tree: FileNode[] }

const parentDir = (p: string) => (p.includes("/") ? p.slice(0, p.lastIndexOf("/")) : "");
/** 놓을 수 있는 폴더인가: 자기 자신, 자기 하위, 지금 있는 폴더는 안 된다. "" = 볼트 맨 위. */
const canMoveTo = (from: string, toDir: string) =>
  toDir !== parentDir(from) && toDir !== from && !toDir.startsWith(`${from}/`);
const dirLabel = (dir: string) => (dir ? `${dir}/` : "볼트 맨 위");

const DRAG_THRESHOLD = 5;   // 이만큼 움직여야 끌기로 본다 (그 전에는 클릭)
const HOVER_EXPAND_MS = 600; // 닫힌 폴더 위에 이만큼 머물면 펼친다
const drag = {
  from: "", label: "", isDir: false, x0: 0, y0: 0, x: 0, y: 0,
  active: false, target: null as string | null,
  ghost: null as HTMLElement | null,
  hoverDir: "", hoverTimer: 0, scrollRaf: 0,
  suppressClick: false,
};

el.tree.addEventListener("pointerdown", (e) => {
  if (e.button !== 0 || drag.from) return;
  const r = (e.target as HTMLElement).closest<HTMLElement>(".row");
  if (!r?.dataset.path || r.dataset.pinned) return;
  drag.from = r.dataset.path;
  drag.isDir = r.dataset.dir === "1";
  drag.label = r.querySelector(".label")?.textContent ?? baseName(drag.from);
  drag.x0 = drag.x = e.clientX; drag.y0 = drag.y = e.clientY;
  window.addEventListener("pointermove", onDragMove);
  window.addEventListener("pointerup", onDragUp);
  window.addEventListener("pointercancel", endDrag);
  window.addEventListener("blur", endDrag);
  window.addEventListener("keydown", onDragKey, true);
});

function onDragMove(e: PointerEvent) {
  if (!(e.buttons & 1)) { endDrag(); return; } // 창 밖에서 버튼을 놓은 경우
  drag.x = e.clientX; drag.y = e.clientY;
  if (!drag.active) {
    if (Math.hypot(drag.x - drag.x0, drag.y - drag.y0) < DRAG_THRESHOLD) return;
    drag.active = true;
    window.getSelection()?.removeAllRanges();
    document.body.classList.add("tree-dragging");
    const g = document.createElement("div");
    g.className = "drag-ghost";
    g.textContent = drag.label;
    document.body.append(g);
    drag.ghost = g;
    autoScroll();
  }
  e.preventDefault();
  drag.ghost!.style.transform = `translate(${drag.x + 12}px, ${drag.y + 10}px)`;
  updateDropTarget();
}

/** 포인터 아래의 놓을 자리. 폴더 줄 = 그 폴더, 파일 줄 = 그 파일의 폴더, 트리 빈 곳·볼트 이름 = 볼트 맨 위. */
function updateDropTarget() {
  const hit = document.elementFromPoint(drag.x, drag.y) as HTMLElement | null;
  const r = hit?.closest<HTMLElement>(".row");
  let target: string | null = null;
  let hoverDir = "";
  if (r && el.tree.contains(r)) {
    const p = r.dataset.path ?? "";
    if (r.dataset.pinned) target = null;
    else if (r.dataset.dir) { target = p; hoverDir = p; }
    else target = parentDir(p);
  } else if (hit && (hit === el.tree || el.tree.contains(hit) || hit.closest("#sidebar-head"))) {
    target = "";
  }
  if (target !== null && !canMoveTo(drag.from, target)) target = null;
  if (target !== drag.target) { drag.target = target; showDropTarget(); }
  // 닫힌 폴더 위에 잠시 머물면 펼친다 (끄는 폴더 자신과 그 하위는 펼치지 않는다)
  if (hoverDir !== drag.hoverDir) {
    drag.hoverDir = hoverDir;
    clearTimeout(drag.hoverTimer);
    if (hoverDir && !state.expanded.has(hoverDir) && hoverDir !== drag.from && !hoverDir.startsWith(`${drag.from}/`)) {
      drag.hoverTimer = window.setTimeout(() => {
        if (!drag.active || drag.hoverDir !== hoverDir) return;
        state.expanded.add(hoverDir);
        renderTree();
      }, HOVER_EXPAND_MS);
    }
  }
}

function showDropTarget() {
  document.querySelectorAll(".drop-target").forEach((n) => n.classList.remove("drop-target"));
  const t = drag.target;
  if (t === null) return;
  if (t === "") { el.tree.classList.add("drop-target"); el.vaultSwitch.classList.add("drop-target"); return; }
  for (const r of el.tree.querySelectorAll<HTMLElement>(".row[data-dir]")) if (r.dataset.path === t) r.classList.add("drop-target");
}

/** 트리 위·아래 끝 근처에서는 트리를 스크롤한다. */
function autoScroll() {
  cancelAnimationFrame(drag.scrollRaf);
  if (!drag.active) return;
  const b = el.tree.getBoundingClientRect();
  const EDGE = 28;
  if (drag.x >= b.left && drag.x <= b.right) {
    const step = drag.y < b.top + EDGE ? -8 : drag.y > b.bottom - EDGE ? 8 : 0;
    if (step) { el.tree.scrollTop += step; updateDropTarget(); }
  }
  drag.scrollRaf = requestAnimationFrame(autoScroll);
}

function onDragUp(e: PointerEvent) {
  const { active, from, target } = drag;
  if (active) {
    e.preventDefault();
    drag.suppressClick = true; // 놓은 자리의 줄이 클릭으로 열리지 않게
    window.setTimeout(() => (drag.suppressClick = false), 0);
  }
  endDrag();
  if (active && target !== null) void moveEntry(from, target);
}

function onDragKey(e: KeyboardEvent) {
  if (e.key === "Escape" && drag.active) { e.preventDefault(); e.stopPropagation(); endDrag(); }
}

function endDrag() {
  window.removeEventListener("pointermove", onDragMove);
  window.removeEventListener("pointerup", onDragUp);
  window.removeEventListener("pointercancel", endDrag);
  window.removeEventListener("blur", endDrag);
  window.removeEventListener("keydown", onDragKey, true);
  clearTimeout(drag.hoverTimer);
  cancelAnimationFrame(drag.scrollRaf);
  drag.ghost?.remove();
  document.body.classList.remove("tree-dragging");
  Object.assign(drag, { from: "", active: false, target: null, ghost: null, hoverDir: "" });
  showDropTarget();
}

window.addEventListener("click", (e) => {
  if (drag.suppressClick) { drag.suppressClick = false; e.stopPropagation(); e.preventDefault(); }
}, true);

// 우클릭 메뉴: 트랙패드로 끌기 불편할 때를 위한 "이동…"
const ICON_MOVE = '<svg viewBox="0 0 24 24"><path d="M2 9V5a2 2 0 0 1 2-2h3.9a2 2 0 0 1 1.69.9l.81 1.2a2 2 0 0 0 1.67.9H20a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2v-1"/><path d="M2 13h10"/><path d="m9 16 3-3-3-3"/></svg>';
el.tree.addEventListener("contextmenu", (e) => {
  e.preventDefault(); // 웹뷰 기본 메뉴(새로고침 등)는 띄우지 않는다
  if (!state.vault) return;
  const r = (e.target as HTMLElement).closest<HTMLElement>(".row");
  const at = { x: e.clientX, y: e.clientY };
  if (!r?.dataset.path) {
    // 빈 공간 = 볼트 맨 위
    popover(at, "context-menu", (box, close) => {
      box.append(
        menuItem(ICON_FILE_PLUS, "새 문서", () => { close(); void openNewDocDialog(""); }),
        menuItem(ICON_FOLDER_NEW, "새 폴더", () => { close(); void openNewFolderDialog(""); }),
      );
    });
    return;
  }
  const path = r.dataset.path;
  const isDir = r.dataset.dir === "1";
  if (isDir) { state.treeDir = path; renderTree(); }
  popover(at, "context-menu", (box, close) => {
    if (isDir) {
      box.append(
        menuItem(ICON_FILE_PLUS, "새 문서", () => { close(); void openNewDocDialog(path); }),
        menuItem(ICON_FOLDER_NEW, "새 폴더", () => { close(); void openNewFolderDialog(path); }),
      );
    } else {
      box.append(
        menuItem(ICON_EXTERNAL, "기본 앱으로 열기", () => { close(); void openExternal(path, true); }),
        menuItem(ICON_FILE_PLUS, "같은 폴더에 새 문서", () => { close(); void openNewDocDialog(parentDir(path)); }),
      );
      const target = vaultExportTarget(path);
      if (target) {
        const item = menuItem(ICON_EXPORT, "다른 형식으로 저장", () => openExportSubmenu(item, target, close), "has-sub");
        item.setAttribute("aria-haspopup", "menu");
        box.append(item);
      }
    }
    if (!r.dataset.pinned) { // 맨 위의 홈·변경 기록은 옮기지 않는다
      const sep = document.createElement("div");
      sep.className = "sep";
      box.append(sep, menuItem(ICON_MOVE, "이동…", () => { close(); void pickMoveTarget(path, isDir); }));
    }
  });
});

/** 볼트의 모든 폴더 경로 ("" = 볼트 맨 위가 처음). */
function allDirs(): string[] {
  const dirs: string[] = [""];
  const walk = (nodes: FileNode[]) => {
    for (const n of nodes) if (n.kind === "directory") { dirs.push(n.path); if (n.children) walk(n.children); }
  };
  walk(state.tree);
  return dirs;
}

/** 옮길 폴더를 고르는 창 (놓을 수 없는 폴더는 빼고 보인다). */
async function pickMoveTarget(from: string, isDir: boolean): Promise<void> {
  const chosen = await chooseDirDialog({
    title: "이동", ok: "이동",
    message: `${baseName(from)}${isDir ? "/" : ""}을(를) 옮길 폴더를 고르세요.`,
    options: allDirs().filter((d) => canMoveTo(from, d)),
  });
  if (chosen !== null) await moveEntry(from, chosen);
}

/** 폴더 하나를 고르는 창 (이동, 새 문서·새 폴더 위치). 고른 폴더("" = 볼트 맨 위), 취소하면 null. */
function chooseDirDialog(opts: { title: string; message: string; ok: string; options: string[]; initial?: string }): Promise<string | null> {
  const options = opts.options;
  let chosen: string | null = null;
  return new Promise((resolve) => {
    dialog((box, close) => {
      box.classList.add("move-dialog");
      box.innerHTML = `<h3></h3><div class="muted" style="padding:0"></div>
        <input id="m-filter" type="search" placeholder="폴더 찾기" spellcheck="false">
        <div id="m-list" class="move-list" role="listbox"></div>
        <div class="buttons"><button id="m-cancel">취소</button><button id="m-ok" class="primary" disabled></button></div>`;
      box.querySelector("h3")!.textContent = opts.title;
      box.querySelector(".muted")!.textContent = opts.message;
      const filter = box.querySelector<HTMLInputElement>("#m-filter")!;
      const list = box.querySelector<HTMLElement>("#m-list")!;
      const ok = box.querySelector<HTMLButtonElement>("#m-ok")!;
      ok.textContent = opts.ok;
      let sel: string | null = opts.initial !== undefined && options.includes(opts.initial) ? opts.initial : null;
      const shown = () => {
        const q = filter.value.trim().toLowerCase();
        return options.filter((d) => !q || d.toLowerCase().includes(q));
      };
      const draw = () => {
        const items = shown();
        if (sel !== null && !items.includes(sel)) sel = null;
        if (sel === null && filter.value.trim() && items.length) sel = items[0];
        list.textContent = "";
        for (const d of items) {
          const item = document.createElement("div");
          item.className = "move-item" + (d === sel ? " sel" : "");
          item.setAttribute("role", "option");
          item.textContent = d ? `${d}/` : `${state.vault?.name ?? "볼트"} (맨 위)`;
          item.addEventListener("click", () => { sel = d; draw(); });
          item.addEventListener("dblclick", () => { sel = d; submit(); });
          list.append(item);
        }
        if (!items.length) list.innerHTML = '<div class="muted">고를 수 있는 폴더가 없습니다</div>';
        ok.disabled = sel === null;
        list.querySelector(".sel")?.scrollIntoView({ block: "nearest" });
      };
      const submit = () => { if (sel === null) return; chosen = sel; close(); };
      filter.addEventListener("input", draw);
      filter.addEventListener("keydown", (e) => {
        if (e.key === "Enter") submit();
        else if (e.key === "Escape") { e.stopPropagation(); close(); }
        else if (e.key === "ArrowDown" || e.key === "ArrowUp") {
          e.preventDefault();
          const items = shown();
          if (!items.length) return;
          const idx = sel === null ? -1 : items.indexOf(sel);
          sel = items[Math.max(0, Math.min(items.length - 1, idx + (e.key === "ArrowDown" ? 1 : -1)))];
          draw();
        }
      });
      ok.addEventListener("click", submit);
      box.querySelector("#m-cancel")!.addEventListener("click", close);
      draw();
      filter.focus();
    }, () => resolve(chosen));
  });
}

/** 고칠 링크가 있을 때 묻는다: "update"(옮기고 링크 고치기) | "keep"(링크는 그대로) | null(취소) */
function confirmMoveLinks(from: string, toDir: string, p: MovePreview): Promise<"update" | "keep" | null> {
  return new Promise((resolve) => {
    let result: "update" | "keep" | null = null;
    dialog((box, close) => {
      box.innerHTML = `<h3>링크 고치기</h3><div class="muted" style="padding:0"></div><div class="muted" style="padding:0"></div>
        <div class="buttons"><button id="mv-cancel">취소</button><button id="mv-keep">링크는 그대로 두고 옮기기</button><button id="mv-ok" class="primary">옮기기</button></div>`;
      const [what, how] = box.querySelectorAll(".muted");
      what.textContent = `${baseName(from)} → ${dirLabel(toDir)}`;
      how.textContent = `${p.changed_files.length}개 문서의 ${p.total_links}개 링크를 새 위치로 고칩니다.`;
      const pick = (r: typeof result) => { result = r; close(); };
      box.querySelector("#mv-ok")!.addEventListener("click", () => pick("update"));
      box.querySelector("#mv-keep")!.addEventListener("click", () => pick("keep"));
      box.querySelector("#mv-cancel")!.addEventListener("click", () => pick(null));
      box.addEventListener("keydown", (e) => { if (e.key === "Escape") pick(null); });
      box.querySelector<HTMLButtonElement>("#mv-ok")!.focus();
    }, () => resolve(result));
  });
}

/** 편집 중이면 먼저 정리한다. 저장하지 않은 변경은 저장해야 옮긴다 (링크 고치기가 그 문서를 바꿀 수도 있다). */
async function finishEditingForMove(): Promise<boolean> {
  if (!state.editing) return true;
  if (state.dirty) {
    const ok = await ask("편집 중인 문서에 저장하지 않은 변경이 있습니다. 저장한 뒤 옮길까요?", { title: "이동", okLabel: "저장하고 옮기기", cancelLabel: "취소", kind: "warning" });
    return ok && (await saveEdit());
  }
  return confirmDiscard(); // 바뀐 것이 없으면 편집을 닫는다 (방금 만든 빈 문서는 지운다)
}

let moving = false;
/** `from`(파일·폴더)을 `toDir`("" = 볼트 맨 위)로 옮긴다. */
async function moveEntry(from: string, toDir: string) {
  if (moving || !state.vault || !canMoveTo(from, toDir)) return;
  if (auto.running || state.gitBusy) { toast("동기화가 끝난 뒤에 옮기세요.", true); return; }
  moving = true;
  try {
    if (!(await finishEditingForMove())) return;
    if (!findNode(state.tree, from)) return; // 방금 지운 새 문서 등
    const preview = await invoke<MovePreview>("move_preview", { from, toDir });
    let updateLinks = true;
    if (preview.total_links > 0) {
      const choice = await confirmMoveLinks(from, toDir, preview);
      if (!choice) return;
      updateLinks = choice === "update";
    }
    state.selfWriteAt = Date.now(); // 감시가 알리는 이동·링크 수정은 내가 한 것
    const out = await invoke<MoveOutcome>("move_entry", { from, toDir, updateLinks });
    state.selfWriteAt = Date.now();
    state.tree = out.tree;
    applyMovedPaths(from, out.to);
    await loadTitles();
    const homeNow = await invoke<string | null>("home_path").catch(() => null);
    state.vault.home = homeNow; el.btnHome.disabled = !homeNow;
    // 열린 문서: 옮겨졌으면 새 경로로, 링크가 고쳐졌을 수 있으니 다시 불러온다
    if (state.current && findNode(state.tree, state.current.path)) await show(state.current.path, state.current.hash, true);
    else renderTree();
    await refreshGit();
    schedulePush(); // 커밋은 기존 동기화 흐름(자동 동기화 포함)이 한다
    const fixed = updateLinks ? out.total_links : 0;
    toast(`${baseName(from)}${out.is_dir ? "/" : ""} → ${toDir ? `${toDir}/ 로` : "볼트 맨 위로"} 옮김${fixed ? ` · 링크 ${fixed}개 고침` : ""}`);
  } catch (e) {
    toast(errMsg(e), true);
  } finally {
    moving = false;
  }
}

/** 옮긴 뒤 앱이 들고 있는 경로(열린 문서, 뒤로/앞으로, 펼친 폴더, 방금 만든 문서)를 새 위치로 바꾼다. */
function applyMovedPaths(from: string, to: string) {
  const remap = (p: string) => (p === from ? to : p.startsWith(`${from}/`) ? to + p.slice(from.length) : p);
  const fix = <T extends { path: string }>(x: T): T => ({ ...x, path: remap(x.path) });
  if (state.current) state.current = fix(state.current);
  state.back = state.back.map(fix);
  state.forward = state.forward.map(fix);
  if (state.newDoc) state.newDoc = fix(state.newDoc);
  if (state.treeDir !== null) state.treeDir = remap(state.treeDir);
  state.expanded = new Set([...state.expanded].map(remap));
  if (backlinksFor) backlinksFor = remap(backlinksFor);
  updateToolbar();
}

// ---------------------------------------------------------------- 문서 이동

/** 문서를 연다 (사이드바·검색·링크). 앱 안에서 보여 줄 수 없는 파일이면 기본 앱으로 띄운다. */
async function navigate(path: string, hash = "", opts: { push?: boolean } = {}) {
  if (!(await confirmDiscard())) return;
  if (opts.push !== false && state.current && findNode(state.tree, state.current.path)) { state.back.push(state.current); state.forward = []; }
  await show(path, hash, false, true);
}

/** 문서를 보여 준다. `launch`: 기본 앱으로 여는 파일이면 앱을 띄운다 (뒤로·앞으로·다시 불러오기에서는 안내만 보인다). */
async function show(path: string, hash: string, bust = false, launch = false) {
  closeLoose();
  if (state.current?.path !== path) state.treeDir = null; // 다른 문서를 열면 폴더 선택을 푼다
  state.current = { path, hash };
  state.editing = false; state.dirty = false; setExternalChange(false);
  const info = isMarkdown(path) ? null : await invoke<ExternalInfo>("external_info", { path }).catch(() => null);
  if (state.current?.path !== path) return; // 기다리는 동안 다른 문서를 눌렀다
  state.external = info?.external ? info : null;
  el.empty.hidden = true; hideEditor();
  el.external.hidden = !state.external; el.viewer.hidden = !!state.external;
  if (state.external) {
    el.viewer.src = "about:blank";
    renderExternal(path, state.external);
    if (launch) void openExternal(path);
  } else {
    el.viewer.src = docURL(path, hash, bust);
  }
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

// ---------------------------------------------------------------- 기본 앱으로 열기
// xlsx·pptx·hwp 처럼 앱 안에서 보여 줄 수 없는 파일. 경로 검사(볼트 밖·.git 거절)와 실행은 Rust(external.rs)가 한다.

const ICON_EXTERNAL = '<svg viewBox="0 0 24 24"><path d="M15 3h6v6"/><path d="M10 14 21 3"/><path d="M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6"/></svg>';
const appLabel = (info: ExternalInfo) => info.app ?? "기본 앱";

function renderExternal(path: string, info: ExternalInfo) {
  const ext = /\.([^./]+)$/.exec(path)?.[1] ?? "";
  const badge = $("ext-badge");
  badge.textContent = ext.toUpperCase().slice(0, 5);
  badge.hidden = !ext;
  badge.className = info.family;
  $("ext-name").textContent = baseName(path);
  $("ext-status").textContent = `${appLabel(info)}에서 열 수 있는 파일이에요.`;
  $("ext-error").hidden = true;
  $("ext-open").textContent = info.app ? `${info.app}에서 열기` : "기본 앱으로 열기";
}

/** 기본 앱으로 연다. `toastOnly`: 안내 화면 없이 (우클릭 메뉴에서 다른 문서를 보는 중일 때) 결과만 알린다. */
async function openExternal(path: string, toastOnly = false) {
  const onPanel = () => !toastOnly && state.external && state.current?.path === path;
  if (onPanel()) $("ext-status").textContent = "여는 중…";
  try {
    await invoke("open_external", { path });
    if (onPanel()) {
      $("ext-status").textContent = `${appLabel(state.external!)}에서 열었어요.`;
      $("ext-open").textContent = "다시 열기";
      $("ext-error").hidden = true;
    } else if (toastOnly) toast(`${baseName(path)}을(를) 기본 앱에서 열었습니다.`);
  } catch (e) {
    if (onPanel()) {
      $("ext-status").textContent = `${appLabel(state.external!)}에서 열지 못했어요.`;
      $("ext-error").textContent = errMsg(e);
      $("ext-error").hidden = false;
      $("ext-open").textContent = "다시 시도";
    } else toast(errMsg(e), true);
  }
}

$("ext-reveal").textContent = IS_WINDOWS ? "탐색기에서 보기" : "Finder에서 보기";
$("ext-open").addEventListener("click", () => { if (state.current) void openExternal(state.current.path); });
$("ext-reveal").addEventListener("click", async () => {
  if (!state.current) return;
  try { await invoke("reveal_file", { path: state.current.path }); } catch (e) { toast(errMsg(e), true); }
});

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
  el.btnExport.hidden = !currentExportTarget();
  el.btnSave.hidden = !state.editing; el.btnCancel.hidden = !state.editing;
  el.dirtyDot.hidden = !(state.editing && state.dirty);
  el.editView.hidden = !state.editing;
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

// ---------------------------------------------------------------- 내보내기 (문서 하나: HTML · Markdown · PDF)
// 저장 위치는 Rust(export.rs)가 띄운 저장 대화상자에서 정하고, 파일 쓰기도 Rust가 한다.
// - HTML: md 문서는 숨은 iframe에 저장된 파일을 띄워 렌더러 `LeafRender.exportHTML()` 결과(단일 HTML)를 받는다
//         (앱과 문서는 출처가 달라 bridge.js와 postMessage로 주고받는다). html 파일은 원본을 그대로 복사한다.
// - Markdown: core `write_markdown_export` (이미지는 `<이름>_files/` 폴더로).
// - PDF: 문서를 인쇄 창에 띄우고 시스템 인쇄 창을 연다 (export.rs).
// 언제나 **저장된 파일** 기준이다. 편집 중인 문서를 내보내면 먼저 저장한다.

type ExportFormat = "html" | "markdown" | "pdf";
/** 내보낼 문서. `loose`: 볼트 밖 단독 보기 파일 (path 는 파일 이름) */
interface ExportTarget { path: string; loose: boolean; kind: "markdown" | "html"; name: string; title: string }
interface MarkdownSaved { path: string; assets: number; assets_dir: string | null }

const ICON_EXPORT = '<svg viewBox="0 0 24 24"><path d="M12 3v12"/><path d="m8 7 4-4 4 4"/><path d="M8 11H6a2 2 0 0 0-2 2v6a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-6a2 2 0 0 0-2-2h-2"/></svg>';
const ICON_CODE = '<svg viewBox="0 0 24 24"><path d="m16 18 6-6-6-6"/><path d="m8 6-6 6 6 6"/></svg>';
const ICON_MD = '<svg viewBox="0 0 24 24"><rect x="2" y="5" width="20" height="14" rx="2"/><path d="M6 15V9l3 3 3-3v6"/><path d="M17 9v6"/><path d="m15 13 2 2 2-2"/></svg>';
const ICON_PDF = '<svg viewBox="0 0 24 24"><path d="M6 9V2h12v7"/><path d="M6 18H4a2 2 0 0 1-2-2v-5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v5a2 2 0 0 1-2 2h-2"/><rect x="6" y="14" width="12" height="8"/></svg>';

const isHtmlPath = (p: string) => /\.(html?|xhtml)$/i.test(p);
const stemOf = (p: string) => baseName(p).replace(/\.[^.]+$/, "") || baseName(p);

/** 볼트 파일의 내보내기 대상 (md·html 만). */
function vaultExportTarget(path: string): ExportTarget | null {
  const kind = isMarkdown(path) ? "markdown" : isHtmlPath(path) ? "html" : null;
  if (!kind) return null;
  const name = stemOf(path);
  return { path, loose: false, kind, name, title: state.titles.get(path) ?? name };
}

/** 지금 보고 있는 문서의 내보내기 대상 */
function currentExportTarget(): ExportTarget | null {
  if (state.loose) {
    const a = state.loose;
    const kind = a.markdown ? "markdown" : isHtmlPath(a.name) ? "html" : null;
    if (!kind) return null;
    return { path: a.name, loose: true, kind, name: stemOf(a.name), title: el.title.textContent || stemOf(a.name) };
  }
  if (!state.current || state.external) return null;
  const t = vaultExportTarget(state.current.path);
  if (t && el.title.textContent) t.title = el.title.textContent;
  return t;
}

/** 이 대상이 고를 수 있는 형식 (Markdown 은 볼트의 md 문서만) */
function exportFormats(t: ExportTarget): ExportFormat[] {
  return t.kind === "markdown" && !t.loose ? ["pdf", "html", "markdown"] : ["pdf", "html"];
}

function fillExportMenu(box: HTMLElement, t: ExportTarget, close: () => void) {
  const items: Record<ExportFormat, [string, string]> = {
    html: [ICON_CODE, "HTML로 저장…"],
    markdown: [ICON_MD, "Markdown으로 저장…"],
    pdf: [ICON_PDF, "PDF로 저장…"],
  };
  const head = document.createElement("div");
  head.className = "head";
  head.textContent = "다른 형식으로 저장";
  box.append(head);
  for (const f of exportFormats(t)) {
    const [icon, label] = items[f];
    const b = menuItem(icon, label, () => { close(); void exportDoc(t, f); });
    const key = f === "html" ? (IS_WINDOWS ? "Ctrl+Shift+E" : "⌘⇧E") : f === "pdf" ? (IS_WINDOWS ? "Ctrl+P" : "⌘P") : "";
    if (key) { const k = document.createElement("span"); k.className = "kbd"; k.textContent = key; b.append(k); }
    box.append(b);
  }
}

/** 우클릭 메뉴의 "다른 형식으로 저장 ▸" 하위 메뉴. 고르면 바깥 메뉴도 닫는다. */
function openExportSubmenu(item: HTMLElement, t: ExportTarget, closeParent: () => void) {
  const r = item.getBoundingClientRect();
  const fits = r.right + 240 + 8 <= window.innerWidth;
  popover({ x: fits ? r.right + 2 : Math.max(8, r.left - 242), y: r.top }, "context-menu export-menu", (box, close) =>
    fillExportMenu(box, t, () => { close(); closeParent(); }));
}

function exportShortcut(f: ExportFormat) {
  if (document.querySelector(".overlay, .popover")) return;
  const t = currentExportTarget();
  if (t && exportFormats(t).includes(f)) void exportDoc(t, f);
}

let exporting = false;

async function exportDoc(t: ExportTarget, f: ExportFormat) {
  if (exporting) return;
  // 편집 중인 그 문서면 먼저 저장한다 (내보내기는 저장된 파일 기준)
  if (!t.loose && state.editing && state.current?.path === t.path && state.dirty) {
    if (!(await saveEdit())) return;
  }
  exporting = true;
  try {
    if (f === "pdf") {
      await invoke("export_print", { path: t.path, loose: t.loose, name: t.title });
      toast(IS_WINDOWS
        ? "인쇄 창에서 프린터를 \"Microsoft Print to PDF\"로 고르세요."
        : "인쇄 창 왼쪽 아래 \"PDF\" ▸ \"PDF로 저장\"을 고르세요.");
      return;
    }
    if (f === "markdown") {
      const out = await invoke<MarkdownSaved | null>("export_markdown", { path: t.path, name: t.name });
      if (out) exported(out.path, out.assets ? `이미지 ${out.assets}개를 ${out.assets_dir} 폴더에 함께 저장` : "");
      return;
    }
    const html = t.kind === "markdown" ? await renderExportHTML(t) : null;
    const dest = await invoke<string | null>("export_html", { path: t.path, loose: t.loose, name: t.name, html });
    if (dest) exported(dest);
  } catch (e) {
    toast(errMsg(e), true);
  } finally {
    exporting = false;
  }
}

function exported(dest: string, extra = "") {
  toast(`저장했어요${extra ? ` · ${extra}` : ""}`, false, {
    label: IS_WINDOWS ? "탐색기에서 보기" : "Finder에서 보기",
    run: () => void revealItemInDir(dest).catch((e) => toast(errMsg(e), true)),
  });
}

/** 저장된 md 문서를 숨은 iframe에 렌더해서 단일 HTML 문자열을 받는다. */
function renderExportHTML(t: ExportTarget): Promise<string> {
  const id = `${Date.now()}-${Math.random().toString(36).slice(2)}`;
  const frame = document.createElement("iframe");
  frame.className = "export-frame";
  frame.setAttribute("aria-hidden", "true");
  frame.tabIndex = -1;
  frame.src = t.loose && state.loose ? `${ORIGIN}${state.loose.url_path}?_=${Date.now()}` : docURL(t.path, "", true);
  return new Promise<string>((resolve, reject) => {
    const done = () => { clearTimeout(timer); window.removeEventListener("message", onMsg); frame.remove(); };
    const timer = window.setTimeout(() => { done(); reject(new Error("HTML을 만들지 못했습니다 (시간 초과)")); }, 30000);
    const onMsg = (ev: MessageEvent) => {
      if (ev.source !== frame.contentWindow) return;
      const d = ev.data as { leaf?: string; id?: string; html?: string; error?: string } | null;
      if (d?.leaf !== "export-html-result" || d.id !== id) return;
      done();
      if (typeof d.html === "string") resolve(d.html);
      else reject(new Error(d.error || "HTML을 만들지 못했습니다"));
    };
    window.addEventListener("message", onMsg);
    frame.addEventListener("load", () => frame.contentWindow?.postMessage({ leaf: "export-html", id, title: t.title }, "*"), { once: true });
    document.body.append(frame);
  });
}

// ---------------------------------------------------------------- 바깥에서 열기 (끌어다 놓기, Dock, 다음으로 열기, 실행 인자)
// 경로는 Rust(open.rs)가 OS 이벤트에서 받아 맡겨 두고 `open-request` 로 알린다. 무엇을 할지도 Rust가 정한다:
// 폴더 → 볼트, 열린 볼트·최근 볼트 안의 파일 → 그 문서, 볼트 밖 → 단독 보기(읽기 전용) 또는 기본 앱.

let openBusy = false; // 시작 중이거나 요청을 처리 중
let openAgain = false; // 그동안 새 요청이 왔다

async function handleOpenRequest() {
  if (openBusy) { openAgain = true; return; }
  openBusy = true;
  try {
    do {
      openAgain = false;
      try {
        const a = await invoke<OpenAction | null>("take_open_request");
        if (a) await runOpenAction(a);
      } catch (e) { toast(errMsg(e), true); }
    } while (openAgain);
  } finally { openBusy = false; }
}
void listen("open-request", () => void handleOpenRequest());

/** `hash`: 링크의 앵커 (`[[문서#헤딩]]`) */
async function runOpenAction(a: OpenAction, hash = "") {
  switch (a.action) {
    case "vault":
      if (await confirmDiscard()) await openVault(a.root);
      break;
    case "document":
      if (state.vault?.root === a.root) await navigate(a.path, hash);
      else if (await confirmDiscard()) await openVault(a.root, a.path);
      break;
    case "loose":
      if (await confirmDiscard()) showLoose(a, hash);
      break;
    case "external":
      toast(`${a.name}을(를) 기본 앱에서 열었습니다.`);
      break;
  }
}

/** 볼트 밖 파일을 읽기 전용으로 보여 준다. 사이드바(볼트)는 그대로 두고, 뒤로 가면 보던 문서로 돌아간다. */
function showLoose(a: LooseAction, hash = "") {
  if (state.current && findNode(state.tree, state.current.path)) { state.back.push(state.current); state.forward = []; }
  state.current = null; state.external = null; state.treeDir = null; state.loose = a;
  state.editing = false; state.dirty = false; setExternalChange(false);
  el.empty.hidden = true; hideEditor(); el.external.hidden = true; el.viewer.hidden = false;
  el.viewer.src = `${ORIGIN}${a.url_path}?_=${Date.now()}${hash}`;
  el.title.textContent = a.markdown ? a.name.replace(/\.(md|markdown)$/i, "") : a.name;
  el.bl.hidden = true; backlinksFor = null;
  const t = $("loose-text");
  t.textContent = "";
  const b = document.createElement("b");
  b.textContent = "볼트 밖 파일 · 읽기 전용";
  t.append(b, ` — ${shortPath(a.file)}`);
  t.title = a.file;
  $("loose-banner").hidden = false;
  renderTree();
  updateToolbar();
}

/** 단독 보기를 끝낸다 (다른 문서·볼트를 열 때). */
function closeLoose() {
  if (!state.loose) return;
  state.loose = null;
  $("loose-banner").hidden = true;
  void invoke("loose_close").catch(() => {});
}

$("loose-reveal").textContent = IS_WINDOWS ? "탐색기에서 보기" : "Finder에서 보기";
$("loose-reveal").addEventListener("click", async () => {
  if (!state.loose) return;
  try { await revealItemInDir(state.loose.file); } catch (e) { toast(errMsg(e), true); }
});
$("loose-open-folder").addEventListener("click", async () => {
  const a = state.loose;
  if (!a) return;
  // 그 폴더를 볼트로 열고 이 파일을 연다
  const name = a.file.slice(a.dir.length).replace(/^[\\/]+/, "");
  await openVault(a.dir, name);
});

// 끌고 들어오는 동안 "놓으면 열기" 오버레이. 놓은 경로는 Rust가 받으므로 여기서는 보여 주기만 한다.
// (사이드바 안의 이동은 포인터 이벤트라서 이 이벤트가 오지 않는다)
{
  const overlay = $("drop-overlay");
  const hide = () => (overlay.hidden = true);
  void getCurrentWebview().onDragDropEvent((ev) => {
    const p = ev.payload;
    if (p.type === "enter") {
      if (!p.paths.length) return;
      $("drop-sub").textContent = p.paths.length > 1
        ? `${p.paths.length}개 중 첫 번째만 엽니다 (폴더 우선)`
        : "폴더는 볼트로, 파일은 문서로 엽니다";
      overlay.hidden = false;
    } else if (p.type === "drop" || p.type === "leave") hide();
  });
  window.addEventListener("blur", hide);
}

// ---------------------------------------------------------------- 링크 가로채기
// 문서(iframe) 안의 bridge.js가 postMessage로 클릭한 링크를 보낸다.

window.addEventListener("message", (ev) => {
  // 편집 중 미리보기의 링크도 같은 처리: 외부는 브라우저, 내부는 navigate(저장 안 한 변경이 있으면 버릴지 묻는다)
  if (ev.source !== el.viewer.contentWindow && ev.source !== el.preview.contentWindow) return;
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
  if (path.startsWith("/loose/")) {
    // 볼트 밖 단독 보기 문서 안의 링크·위키링크: 그 파일 폴더 기준 (Rust가 폴더 밖을 거절한다)
    try { await runOpenAction(await invoke<OpenAction>("loose_follow", { rel: path.slice("/loose/".length) }), hash); }
    catch (e) { toast(errMsg(e), true); }
    return;
  }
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

/** 없는 위키링크: 링크한 문서와 같은 폴더에 새 md를 만들고 편집 모드로 연다.
 *  `[[하위/이름]]`이면 그 하위 폴더(없으면 만든다)에 만든다. 이름 규칙·중복 검사는 core. */
async function offerCreate(name: string) {
  const segs = name.split("/").map((x) => x.trim()).filter(Boolean);
  const base = segs.pop();
  if (!base || segs.some((x) => x === ".." || x === ".")) { toast(`문서를 찾을 수 없습니다: ${name}`, true); return; }
  const file = /\.(md|markdown)$/i.test(base) ? base : `${base}.md`;
  if (!(await ask(`${file} 문서가 아직 없습니다. 현재 문서와 같은 폴더에 만듭니다.`, { title: "새 문서를 만들까요?", okLabel: "만들기", cancelLabel: "취소" }))) return;
  try {
    let dir = state.current ? parentDir(state.current.path) : "";
    for (const seg of segs) { // 링크에 적힌 하위 폴더
      const next = dir ? `${dir}/${seg}` : seg;
      const node = findNode(state.tree, next);
      if (!node) await invoke<Created>("create_folder", { parent: dir, name: seg });
      else if (node.kind !== "directory") throw new Error(`폴더가 아님: ${next}`);
      dir = next;
    }
    await openCreatedDoc(await invoke<Created>("create_document", { dir, name: base }));
  } catch (e) { toast(errMsg(e), true); }
}

// ---------------------------------------------------------------- 새 문서·새 폴더
// 이름 규칙(금지 문자, .md 붙이기)과 중복 검사는 core(`create_document`, `create_folder`)가 한다. 오류 메시지도 core 것을 그대로 보인다.

const ICON_FILE_PLUS = '<svg viewBox="0 0 24 24"><path d="M15 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V7Z"/><path d="M14 2v4a2 2 0 0 0 2 2h4"/><path d="M9 15h6"/><path d="M12 18v-6"/></svg>';
const ICON_FOLDER_NEW = ICON_FOLDER_PLUS;

/** command 결과: 만든 항목의 볼트 상대 경로 + 만든 뒤 새로 스캔한 트리 */
interface Created { path: string; tree: FileNode[] }

/** 새 문서를 만들 폴더: 트리에서 고른 폴더 > 열린 문서의 폴더 > 볼트 맨 위. */
function newDocDir(): string {
  const d = state.treeDir;
  if (d !== null && (d === "" || findNode(state.tree, d)?.kind === "directory")) return d;
  if (state.current && findNode(state.tree, state.current.path)) return parentDir(state.current.path);
  return "";
}

/** 이름 입력 대화상자 (새 문서·새 폴더 공용). 위치를 보여 주고 바꿀 수 있다.
 *  `create(dir, name)`이 오류를 던지면 그 메시지를 입력칸 아래에 보이고 닫지 않는다. 만든 결과, 취소하면 null. */
function nameDialog(opts: {
  title: string; ok: string; dir: string; placeholder: string; suffix?: string;
  suggest?: (dir: string) => Promise<string>;
  create: (dir: string, name: string) => Promise<Created>;
}): Promise<Created | null> {
  return new Promise((resolve) => {
    let result: Created | null = null;
    let dir = opts.dir;
    dialog((box, close) => {
      box.classList.add("new-dialog");
      box.innerHTML = `<h3></h3>
        <div class="where"><span class="muted"></span><button id="n-where" class="link-btn">바꾸기…</button></div>
        <div class="name-field"><input id="n-name" spellcheck="false" autocomplete="off"><span class="suffix"></span></div>
        <div class="err" id="n-err"></div>
        <div class="buttons"><button id="n-cancel">취소</button><button id="n-ok" class="primary"></button></div>`;
      box.querySelector("h3")!.textContent = opts.title;
      box.querySelector("#n-ok")!.textContent = opts.ok;
      const where = box.querySelector<HTMLElement>(".where .muted")!;
      const input = box.querySelector<HTMLInputElement>("#n-name")!;
      const suffix = box.querySelector<HTMLElement>(".suffix")!;
      const err = box.querySelector<HTMLElement>("#n-err")!;
      const ok = box.querySelector<HTMLButtonElement>("#n-ok")!;
      input.placeholder = opts.placeholder;
      suffix.textContent = opts.suffix ?? "";
      suffix.hidden = !opts.suffix;
      let edited = false; // 사용자가 이름을 고쳤으면 위치를 바꿔도 제안으로 덮어쓰지 않는다
      const showWhere = () => { where.textContent = `위치: ${dir ? `${dir}/` : `${state.vault?.name ?? "볼트"} (맨 위)`}`; };
      const suggest = async () => {
        if (!opts.suggest || edited) return;
        try {
          const name = (await opts.suggest(dir)).replace(/\.md$/i, ""); // .md는 회색 글씨로 따로 보인다
          if (edited) return;
          input.value = name;
        } catch { /* 제안이 없으면 비워 둔다 */ }
        input.focus(); input.select();
      };
      const submit = async () => {
        const name = input.value.trim();
        if (!name || ok.disabled) { input.focus(); return; }
        ok.disabled = true; box.dataset.busy = "1";
        try {
          result = await opts.create(dir, name);
          delete box.dataset.busy;
          close();
        } catch (e) {
          err.textContent = errMsg(e);
          input.focus();
        } finally { ok.disabled = false; delete box.dataset.busy; }
      };
      input.addEventListener("input", () => { edited = true; err.textContent = ""; });
      input.addEventListener("keydown", (e) => {
        if (e.key === "Enter" && !e.isComposing) { e.preventDefault(); void submit(); }
        else if (e.key === "Escape") close();
      });
      box.querySelector("#n-where")!.addEventListener("click", async () => {
        const picked = await chooseDirDialog({ title: "위치", ok: "고르기", message: "만들 폴더를 고르세요.", options: allDirs(), initial: dir });
        if (picked !== null && picked !== dir) { dir = picked; err.textContent = ""; showWhere(); await suggest(); }
        input.focus();
      });
      ok.addEventListener("click", () => void submit());
      box.querySelector("#n-cancel")!.addEventListener("click", close);
      showWhere();
      input.focus();
      void suggest();
    }, () => resolve(result));
  });
}

/** 만든 뒤 공통 처리: 트리·제목 갱신, 감시 알림은 내가 한 것으로 본다. */
async function afterCreate(c: Created) {
  state.selfWriteAt = Date.now();
  state.tree = c.tree;
  await loadTitles();
}

/** "새 문서" (사이드바 버튼, ⌘N/Ctrl+N, 우클릭 메뉴). dir을 주지 않으면 `newDocDir()`. */
async function openNewDocDialog(dir?: string) {
  if (!state.vault) return;
  const created = await nameDialog({
    title: "새 문서", ok: "만들기", dir: dir ?? newDocDir(), placeholder: "문서 이름", suffix: ".md",
    suggest: (d) => invoke<string>("suggest_document_name", { dir: d }),
    create: (d, name) => invoke<Created>("create_document", { dir: d, name }),
  });
  if (created) await openCreatedDoc(created);
}

/** 방금 만든 문서를 열고 편집 모드로 들어간다. 아무것도 쓰지 않고 떠나면 지운다 (state.newDoc). */
async function openCreatedDoc(c: Created) {
  try {
    await afterCreate(c); // 먼저 트리를 바꾼다: 아래 confirmDiscard가 이전의 빈 새 문서를 지우면 트리를 다시 받는다
    if (!(await confirmDiscard())) { // 편집 중인 문서를 버리지 않으면 열지만 않는다 (새 문서는 트리에 남는다)
      renderTree(); refreshGit();
      return;
    }
    state.treeDir = null;
    await navigate(c.path);
    if (state.current?.path !== c.path) return;
    await startEdit();
    if (!state.editing) return;
    state.newDoc = { path: c.path, content: el.editor.value };
    placeCaretAfterTitle();
    refreshGit();
  } catch (e) { toast(errMsg(e), true); }
}

/** 커서를 제목(첫 `# ` 줄) 다음 줄에 둔다. 다음 줄이 없으면 만든다. 제목이 없으면 맨 끝. */
function placeCaretAfterTitle() {
  const v = el.editor.value;
  const m = /^#[ \t].*$/m.exec(v);
  let pos = v.length;
  if (m) {
    const eol = m.index + m[0].length;
    if (eol >= v.length) { el.editor.value = v + "\n"; pos = eol + 1; }
    else pos = eol + 1; // 줄바꿈 다음
    // 제목 다음이 빈 줄이고 그다음도 비어 있으면(템플릿 "# 제목\n\n") 빈 줄 한 칸 띄운 자리에 둔다
    const rest = el.editor.value.slice(pos);
    if (/^\n/.test(rest) && rest.trim() === "") pos += 1;
  }
  el.editor.setSelectionRange(pos, pos);
  editorChanged();
  if (editView !== "preview") el.editor.focus();
}

/** "새 폴더": 만든 뒤 트리에서 펼쳐 보이고 그 폴더를 고른 상태로 둔다. */
async function openNewFolderDialog(parent?: string) {
  if (!state.vault) return;
  const created = await nameDialog({
    title: "새 폴더", ok: "만들기", dir: parent ?? newDocDir(), placeholder: "폴더 이름",
    suggest: (d) => invoke<string>("suggest_folder_name", { parent: d }),
    create: (d, name) => invoke<Created>("create_folder", { parent: d, name }),
  });
  if (!created) return;
  await afterCreate(created);
  expandTo(created.path);
  state.expanded.add(created.path);
  state.treeDir = created.path;
  renderTree();
  el.tree.querySelector<HTMLElement>(`.row[data-path="${CSS.escape(created.path)}"]`)?.scrollIntoView({ block: "nearest" });
  refreshGit();
}

/** ⌘N/Ctrl+N. 다른 대화상자가 떠 있으면 무시한다. */
function newDocShortcut() {
  if (!state.vault || document.querySelector(".overlay, .popover")) return;
  void openNewDocDialog();
}
// 문서(iframe)에 포커스가 있을 때의 단축키는 bridge.js가 postMessage로 넘긴다.
window.addEventListener("message", (ev) => {
  if (ev.source !== el.viewer.contentWindow && ev.source !== el.preview.contentWindow) return;
  const data = ev.data as { leaf?: string; key?: string } | null;
  if (data?.leaf !== "key") return;
  if (data.key === "n") newDocShortcut();
  else if (data.key === "s" && state.editing) void saveEdit();
  else if (data.key === "\\" && state.editing) cycleEditView();
  else if (data.key === "export-html") exportShortcut("html");
  else if (data.key === "p") exportShortcut("pdf");
});

// ---------------------------------------------------------------- 편집

async function startEdit() {
  if (!state.current || !isMarkdown(state.current.path)) return;
  try {
    el.editor.value = await invoke<string>("read_text", { path: state.current.path });
  } catch (e) { toast(errMsg(e), true); return; }
  state.editing = true; state.dirty = false;
  el.viewer.hidden = true;
  showEditor(state.current.path);
  updateToolbar();
  if (editView !== "preview") el.editor.focus();
}

/** 저장한다. 저장했으면 true. */
async function saveEdit(): Promise<boolean> {
  if (!state.current) return false;
  if (state.externalChange && !(await ask("다른 곳의 변경을 덮어씁니다. 저장할까요?", { title: "저장", okLabel: "덮어쓰기", cancelLabel: "취소", kind: "warning" }))) return false;
  try {
    state.selfWriteAt = Date.now();
    await invoke("write_text", { path: state.current.path, content: el.editor.value });
    state.dirty = false; state.newDoc = null;
    await loadTitles();
    await show(state.current.path, state.current.hash, true);
    refreshGit();
    toast("저장했습니다");
    schedulePush();
    return true;
  } catch (e) { toast(errMsg(e), true); return false; }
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
  hideEditor(); el.viewer.hidden = false;
  updateToolbar();
}

el.editor.addEventListener("input", () => { state.dirty = true; updateToolbar(); editorChanged(); });
el.editor.addEventListener("keydown", (e) => {
  if (e.key === "Tab") { // 탭 문자 대신 공백 2칸
    e.preventDefault();
    document.execCommand("insertText", false, "  ");
  }
});

// ---------------------------------------------------------------- 편집 보기 (편집만 / 나란히 / 미리보기만)
// 미리보기는 문서 보기와 같은 껍데기(scheme.rs, `?preview`)를 iframe에 띄우고, 편집기 내용을 postMessage로 보내 다시 그린다.
// 앱(tauri://)과 iframe(leaf://)은 출처가 달라 contentWindow.LeafRender 를 직접 부를 수 없다. 받는 쪽은 bridge.js.

type EditView = "edit" | "split" | "preview";
const EDIT_VIEW_KEY = "leaf.editView";
const EDIT_SPLIT_KEY = "leaf.editSplit";
const EDIT_VIEWS: EditView[] = ["edit", "split", "preview"];

/** 저장한 보기. 처음이면 창이 넓을 때(900px 이상) 나란히, 좁으면 편집만. */
function initialEditView(): EditView {
  const saved = localStorage.getItem(EDIT_VIEW_KEY) as EditView | null;
  if (saved && EDIT_VIEWS.includes(saved)) return saved;
  return window.innerWidth >= 900 ? "split" : "edit";
}
let editView: EditView = initialEditView();

const preview = {
  path: null as string | null, // iframe에 띄운 문서 (편집 중인 문서)
  ready: false,                // bridge.js가 preview-ready를 보냈다
  timer: 0,
};

function showEditor(path: string) {
  editView = initialEditView();
  el.editwrap.hidden = false;
  preview.path = path; preview.ready = false;
  lineTops = null; lastSyncedLine = -1;
  applyEditView();
}

function hideEditor() {
  el.editwrap.hidden = true;
  clearTimeout(preview.timer);
  if (preview.path) { preview.path = null; preview.ready = false; el.preview.src = "about:blank"; }
}

function previewShown(): boolean { return !el.editwrap.hidden && editView !== "edit"; }

function applyEditView() {
  el.editwrap.classList.remove("view-edit", "view-split", "view-preview");
  el.editwrap.classList.add(`view-${editView}`);
  el.editView.querySelectorAll<HTMLButtonElement>("button[data-view]").forEach((b) => {
    const on = b.dataset.view === editView;
    b.classList.toggle("on", on);
    b.setAttribute("aria-pressed", String(on));
  });
  lineTops = null; // 편집기 폭이 바뀌면 줄 위치도 바뀐다
  if (!previewShown() || !preview.path) return;
  // 미리보기를 처음 보일 때 띄운다 (편집만 보기에서는 띄우지 않는다)
  if (!el.preview.src || el.preview.src === "about:blank") {
    preview.ready = false;
    el.preview.src = previewURL(preview.path);
  } else sendPreview();
}

function previewURL(path: string): string {
  const enc = path.split("/").map(encodeURIComponent).join("/");
  return `${ORIGIN}/vault/${enc}?preview&_=${Date.now()}`;
}

function setEditView(v: EditView) {
  const wasEditorFocused = document.activeElement === el.editor;
  editView = v;
  try { localStorage.setItem(EDIT_VIEW_KEY, v); } catch { /* 저장 실패는 무시 */ }
  applyEditView();
  if (v !== "preview" && (wasEditorFocused || document.activeElement === document.body || document.activeElement === el.preview)) el.editor.focus();
}

/** ⌘\ / Ctrl+\: 편집만 → 나란히 → 미리보기만 → … */
function cycleEditView() {
  setEditView(EDIT_VIEWS[(EDIT_VIEWS.indexOf(editView) + 1) % EDIT_VIEWS.length]);
}

el.editView.addEventListener("click", (e) => {
  const b = (e.target as HTMLElement).closest<HTMLButtonElement>("button[data-view]");
  if (b) setEditView(b.dataset.view as EditView);
});

/** 편집기 내용이 바뀌었다 (입력, 다시 불러오기 등): 줄 위치를 다시 재고 미리보기를 ~150ms 뒤에 다시 그린다. */
function editorChanged() {
  lineTops = null;
  if (!previewShown()) return;
  clearTimeout(preview.timer);
  preview.timer = window.setTimeout(sendPreview, 150);
}

function postPreview(msg: Record<string, unknown>) {
  // 대상 iframe은 우리 스킴(leaf://, http://leaf.localhost)의 문서다. 커스텀 스킴 origin은 환경마다 표기가 달라 "*"로 보낸다.
  el.preview.contentWindow?.postMessage(msg, "*");
}

function sendPreview() {
  clearTimeout(preview.timer);
  if (!previewShown() || !preview.ready) return;
  const line = editView === "split" ? topLine() : null;
  if (line !== null) lastSyncedLine = line;
  postPreview({ leaf: "preview-update", source: el.editor.value, line });
}

window.addEventListener("message", (ev) => {
  if (ev.source !== el.preview.contentWindow || !preview.path) return;
  const data = ev.data as { leaf?: string } | null;
  if (data?.leaf === "preview-ready") { preview.ready = true; sendPreview(); }
});

// 스크롤 동기화 (편집기 → 미리보기): 편집기 맨 위에 보이는 원문 줄을 미리보기 맨 위로.
// 긴 줄은 textarea 안에서 여러 줄로 접히므로, 같은 글꼴·폭의 보이지 않는 div로 각 원문 줄의 위치를 잰다.
let lineTops: number[] | null = null;
function measureLineTops(): number[] {
  if (lineTops) return lineTops;
  const ta = el.editor, cs = getComputedStyle(ta);
  const m = document.createElement("div");
  Object.assign(m.style, {
    position: "absolute", visibility: "hidden", left: "-99999px", top: "0", boxSizing: "border-box",
    width: `${ta.clientWidth}px`, font: cs.font, letterSpacing: cs.letterSpacing, tabSize: cs.tabSize,
    padding: `${cs.paddingTop} ${cs.paddingRight} 0 ${cs.paddingLeft}`, whiteSpace: "pre-wrap", overflowWrap: "break-word",
  } as Partial<CSSStyleDeclaration>);
  const frag = document.createDocumentFragment();
  for (const line of ta.value.split("\n")) {
    const d = document.createElement("div");
    d.textContent = line || "\u200b";
    frag.appendChild(d);
  }
  m.appendChild(frag);
  document.body.appendChild(m);
  lineTops = Array.from(m.children, (c) => (c as HTMLElement).offsetTop);
  m.remove();
  return lineTops;
}

/** 편집기 맨 위에 보이는 원문 줄 (0부터) */
function topLine(): number {
  const ta = el.editor;
  if (ta.scrollTop <= 0 || ta.clientWidth === 0) return 0;
  const tops = measureLineTops();
  if (ta.scrollTop >= ta.scrollHeight - ta.clientHeight - 1) return tops.length - 1; // 맨 아래
  const y = ta.scrollTop + parseFloat(getComputedStyle(ta).paddingTop);
  let lo = 0, hi = tops.length - 1;
  while (lo < hi) { const mid = (lo + hi + 1) >> 1; if (tops[mid] <= y) lo = mid; else hi = mid - 1; }
  return lo;
}

let syncRaf = 0, lastSyncedLine = -1;
el.editor.addEventListener("scroll", () => {
  if (editView !== "split" || !preview.ready) return;
  cancelAnimationFrame(syncRaf);
  syncRaf = requestAnimationFrame(() => {
    const line = topLine();
    if (line === lastSyncedLine) return;
    lastSyncedLine = line;
    postPreview({ leaf: "preview-line", line });
  });
});
window.addEventListener("resize", () => { lineTops = null; });

// 나란히 보기 경계: 끌어서 비율 조절 (20%~80%), 두 번 누르면 반반. 비율은 기억한다.
{
  const handle = $("split-handle");
  const clamp = (r: number) => Math.min(0.8, Math.max(0.2, r));
  const apply = (r: number) => { el.editwrap.style.setProperty("--split", String(clamp(r))); lineTops = null; };
  const save = () => { try { localStorage.setItem(EDIT_SPLIT_KEY, el.editwrap.style.getPropertyValue("--split")); } catch { /* 무시 */ } };
  const saved = Number(localStorage.getItem(EDIT_SPLIT_KEY));
  apply(saved > 0 ? saved : 0.5);
  let raf = 0;
  handle.addEventListener("pointerdown", (down) => {
    if (down.button !== 0) return;
    down.preventDefault();
    handle.setPointerCapture(down.pointerId);
    document.body.classList.add("resizing");
    const box = el.editwrap.getBoundingClientRect();
    const move = (e: PointerEvent) => {
      cancelAnimationFrame(raf);
      raf = requestAnimationFrame(() => apply((e.clientX - box.left) / box.width));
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
  handle.addEventListener("dblclick", () => { apply(0.5); save(); });
}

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
    editorChanged();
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
  else if (state.external) $("ext-status").textContent = "파일이 바뀌었어요. 동기화하면 함께 커밋됩니다."; // 다른 앱에서 저장함. 다시 띄우지 않는다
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
  else if (auto.fail === "reconnect" || conn.vault?.needs_reconnect) { cls = "warn"; text = "다시 연결 필요"; }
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
  await loadVaultConn();
  renderSshBanner();
}

/** 모달 대화상자. 바깥을 누르거나 close()를 부르면 닫히고, 닫힐 때 onClose를 한 번 부른다. */
function dialog(build: (box: HTMLElement, close: () => void) => void, onClose?: () => void) {
  const overlay = document.createElement("div");
  overlay.className = "overlay";
  const box = document.createElement("div");
  box.className = "dialog";
  overlay.append(box);
  let closed = false;
  const close = () => { if (closed) return; closed = true; overlay.remove(); onClose?.(); };
  // 작업 중(box.dataset.busy)에는 바깥을 눌러도 닫지 않는다
  overlay.addEventListener("mousedown", (e) => { if (e.target === overlay && !box.dataset.busy) close(); });
  document.body.append(overlay);
  build(box, close);
}

// ---- git 서비스 연결 (설정 → 연결된 서비스). 앱의 로그인이 아니다: 연결이 없어도 폴더 열기·공개 저장소 clone·토큰 입력은 그대로 된다.
// 규칙(Device Flow, 토큰 확인·갱신, 저장소 목록, 저장소별 연결 고르기)은 core가 하고, 여기서는 화면만 그린다.

const conn = {
  list: [] as ConnView[],
  services: [] as ServiceInfo[],
  vault: null as ConnView | null, // 열린 볼트의 원격에 쓰는 연결
};

async function loadConnections() {
  try { conn.list = await invoke<ConnView[]>("conn_list"); } catch { conn.list = []; }
  if (!conn.services.length) { try { conn.services = await invoke<ServiceInfo[]>("conn_services"); } catch { /* 무시 */ } }
}

async function loadVaultConn() {
  conn.vault = state.vault && state.remote && !state.remote.ssh ? await invoke<ConnView | null>("conn_for_vault").catch(() => null) : null;
}

const SERVICE_LABEL: Record<ServiceKind, string> = { github: "GitHub", gitlab: "GitLab", bitbucket: "Bitbucket", other: "git 서버" };

/** 호스트로 서비스 종류를 짐작한다 (self-managed GitLab은 알 수 없어 other — 토큰 연결로 동작한다). */
function serviceForHost(host: string): ServiceKind {
  const h = host.toLowerCase();
  if (h === "github.com" || h === "www.github.com") return "github";
  if (h === "gitlab.com") return "gitlab";
  if (h === "bitbucket.org") return "bitbucket";
  return "other";
}

function connName(c: ConnView): string { return c.display_name && c.display_name !== c.login ? `${c.display_name} (${c.login})` : c.login; }
function connDetail(c: ConnView): string {
  const svc = SERVICE_LABEL[c.service];
  const def = conn.services.find((s) => s.service === c.service)?.default_host;
  // 토큰 상태: 갱신 토큰이 있으면 "자동 갱신". 문제가 있을 때만 "다시 연결 필요" 배지(connRow)를 붙인다.
  const auth = c.method === "oauth" ? "브라우저 승인" : "토큰";
  return `${svc}${c.host !== def ? ` · ${c.host}` : ""} · ${auth}${c.auto_refresh && !c.needs_reconnect ? " · 자동 갱신" : ""}`;
}

/** 연결 한 줄 (아바타 + 이름 + 설명). 버튼은 호출하는 쪽이 붙인다. */
function connRow(c: ConnView): HTMLElement {
  const r = document.createElement("div");
  r.className = "conn";
  if (c.avatar_url) { const img = document.createElement("img"); img.src = c.avatar_url; img.alt = ""; r.append(img); }
  else { const ph = document.createElement("span"); ph.className = "avatar"; ph.textContent = c.login.slice(0, 1).toUpperCase(); r.append(ph); }
  const text = document.createElement("div");
  text.className = "conn-text";
  text.innerHTML = '<div class="t"></div><div class="s"></div>';
  text.querySelector(".t")!.textContent = connName(c);
  text.querySelector(".s")!.textContent = connDetail(c);
  if (c.needs_reconnect) { const b = document.createElement("span"); b.className = "badge err"; b.textContent = "다시 연결 필요"; text.querySelector(".t")!.append(" ", b); }
  r.append(text);
  return r;
}

async function copyText(text: string) {
  try { await navigator.clipboard.writeText(text); return; } catch { /* 아래 대체 방법 */ }
  const ta = document.createElement("textarea");
  ta.value = text; document.body.append(ta); ta.select();
  try { document.execCommand("copy"); } finally { ta.remove(); }
}

/** 연결이 바뀐 뒤 화면 상태를 다시 맞춘다. */
async function afterConnectionsChanged() {
  await loadConnections();
  await loadVaultConn();
  if (auto.fail === "reconnect" && !conn.vault?.needs_reconnect) { auto.fail = ""; auto.failToasted = false; }
  renderGitLine();
  renderSettingsDot();
}

/** 다시 연결해야 하는 연결이 있으면 설정 버튼에 점을 표시한다. */
function renderSettingsDot() {
  $("settings-dot").hidden = !conn.list.some((c) => c.needs_reconnect);
}

/** 설정: 연결된 서비스 + 표시 옵션 (톱니 버튼) */
function openSettingsDialog() {
  dialog((box, close) => {
    box.classList.add("wide");
    const render = () => {
      box.innerHTML = `
        <h3>설정</h3>
        <h4>연결된 서비스</h4>
        <div class="muted" style="padding:0">git 서비스 계정을 연결하면 저장소 목록에서 골라 복제하고, 토큰을 따로 입력하지 않고 동기화할 수 있습니다. 연결하지 않아도 폴더 열기와 공개 저장소 복제는 그대로 됩니다.</div>
        <div class="conn-list"></div>
        <div><button id="s-add">+ 서비스 연결</button></div>
        <h4>표시</h4>
        <label class="check" style="justify-content:space-between">사이드바 트리에 표시할 이름
          <span class="seg"><button id="s-titles">문서 제목</button><button id="s-files">파일명</button></span></label>
        <div class="buttons"><button id="s-close" class="primary">닫기</button></div>`;
      const list = box.querySelector<HTMLElement>(".conn-list")!;
      if (!conn.list.length) list.innerHTML = '<div class="muted" style="padding:0">연결된 서비스가 없습니다.</div>';
      for (const c of conn.list) {
        const row = connRow(c);
        if (c.needs_reconnect) {
          const re = document.createElement("button");
          re.textContent = "다시 연결"; re.className = "primary";
          re.addEventListener("click", async () => { if (await reconnect(c)) render(); });
          row.append(re);
        }
        const rm = document.createElement("button");
        rm.textContent = "연결 해제";
        rm.addEventListener("click", async () => { if (await disconnect(c)) render(); });
        row.append(rm);
        list.append(row);
      }
      const titles = box.querySelector<HTMLButtonElement>("#s-titles")!;
      const files = box.querySelector<HTMLButtonElement>("#s-files")!;
      const syncSeg = () => { titles.classList.toggle("on", state.treeTitles); files.classList.toggle("on", !state.treeTitles); };
      const setTitles = (on: boolean) => {
        state.treeTitles = on;
        try { localStorage.setItem(TREE_TITLES_KEY, on ? "1" : "0"); } catch { /* 무시 */ }
        syncSeg(); renderTree();
      };
      titles.addEventListener("click", () => setTitles(true));
      files.addEventListener("click", () => setTitles(false));
      syncSeg();
      box.querySelector("#s-close")!.addEventListener("click", close);
      box.querySelector("#s-add")!.addEventListener("click", async () => { if (await openConnectDialog()) render(); });
    };
    void loadConnections().then(() => { renderSettingsDot(); if (box.isConnected) render(); });
    render();
  });
}
const openConnectionsDialog = openSettingsDialog;

async function disconnect(c: ConnView): Promise<boolean> {
  if (!(await ask(`${connName(c)} (${connDetail(c)}) 연결을 이 기기에서 지웁니다. 이 계정으로 동기화하던 저장소는 다시 연결하거나 토큰을 입력해야 합니다.`, { title: "연결을 해제할까요?", okLabel: "연결 해제", cancelLabel: "취소", kind: "warning" }))) return false;
  try {
    const revoke = await invoke<string | null>("conn_remove", { id: c.id });
    await afterConnectionsChanged();
    toast("연결을 해제했습니다.");
    // 서비스 쪽 승인(토큰)은 Leaf가 취소할 수 없으므로 화면을 안내한다
    if (revoke && (await ask(`Leaf에서 연결을 지웠습니다. ${SERVICE_LABEL[c.service]}에 남아 있는 ${c.method === "oauth" ? "앱 승인" : "토큰"}도 취소하려면 ${SERVICE_LABEL[c.service]} 설정 화면에서 직접 취소하세요.`, { title: "서비스 쪽 승인 취소", okLabel: "설정 화면 열기", cancelLabel: "닫기" }))) await openUrl(revoke);
    return true;
  } catch (e) { toast(errMsg(e), true); return false; }
}

/** 만료된 연결을 다시 연결한다 (같은 서비스·호스트로 바로 시작). */
function reconnect(c: ConnView): Promise<ConnView | null> {
  // 브라우저 승인 연결은 처음 쓴 애플리케이션 ID(사내 GitLab 등)로 다시 승인한다
  return openConnectDialog({ service: c.service, host: c.host, token: c.method === "token", clientId: c.method === "oauth" ? c.client_id : null });
}

/**
 * 서비스 연결 대화상자. 서비스 고르기 → 브라우저 승인(Device Flow) 또는 토큰.
 * 연결되면 ConnView, 취소하면 null.
 */
function openConnectDialog(opts: { service?: ServiceKind; host?: string; token?: boolean; clientId?: string | null } = {}): Promise<ConnView | null> {
  return new Promise((resolve) => {
    let flowId: string | null = null;
    let result: ConnView | null = null;
    dialog((box, close) => {
      const done = async (c: ConnView) => {
        result = c;
        await afterConnectionsChanged();
        toast(`${connName(c)} 계정을 연결했습니다.`);
        close();
      };
      const cancelFlow = () => { if (flowId) void invoke("conn_device_cancel", { flowId }); flowId = null; };
      const svcInfo = (k: ServiceKind) => conn.services.find((s) => s.service === k) ?? { service: k, label: SERVICE_LABEL[k], default_host: null, oauth: false, token_url: null, install_url: null };

      // 1. 서비스 고르기
      const pickService = () => {
        cancelFlow();
        box.innerHTML = `<h3>서비스 연결</h3>
          <div class="muted" style="padding:0">연결할 git 서비스를 고르세요. 계정 여러 개를 함께 연결할 수 있습니다.</div>
          <div class="svc-list"></div>
          <div class="buttons"><button id="k-cancel">취소</button></div>`;
        const list = box.querySelector<HTMLElement>(".svc-list")!;
        for (const k of ["github", "gitlab", "bitbucket", "other"] as ServiceKind[]) {
          const info = svcInfo(k);
          const b = document.createElement("button");
          b.className = "svc";
          b.innerHTML = '<strong></strong><span class="muted" style="padding:0"></span>';
          b.querySelector("strong")!.textContent = info.label;
          b.querySelector("span")!.textContent = info.oauth ? "브라우저에서 승인" : k === "gitlab" ? "토큰 또는 등록한 앱으로 승인" : k === "other" ? "사내 git 등 · 토큰" : "토큰으로 연결";
          b.addEventListener("click", () => serviceStep(k));
          list.append(b);
        }
        box.querySelector("#k-cancel")!.addEventListener("click", close);
      };

      // 2. 서비스별: 브라우저 승인 또는 토큰
      // clientId: 사용자가 입력한(또는 연결에 저장된) 애플리케이션 ID. 비면 기본 ID.
      const serviceStep = (k: ServiceKind, preferToken = false, host = "", clientId = "") => {
        cancelFlow();
        const info = svcInfo(k);
        const hostEditable = k !== "bitbucket";
        const h = host || (k === "other" ? "" : info.default_host ?? "");
        // 기본 ID는 기본 호스트(github.com 등)에만 있다. 다른 호스트는 애플리케이션 ID를 입력해야 브라우저 승인을 쓸 수 있다
        const oauthHere = OAUTH_SERVICES.includes(k) && (!!clientId || (info.oauth && (!h || h === info.default_host)));
        if (oauthHere && !preferToken) return deviceStep(k, h, clientId);
        tokenStep(k, h, hostEditable, info, clientId);
      };

      const deviceStep = async (k: ServiceKind, host: string, clientId = "") => {
        const info = svcInfo(k);
        box.innerHTML = `<h3>${info.label} 연결</h3>
          <div id="d-body" class="muted" style="padding:0">승인 코드를 받는 중…</div>
          <div class="err" id="d-err"></div>
          <div class="buttons"><button id="d-token">토큰으로 연결</button><button id="d-cancel">취소</button></div>`;
        const body = box.querySelector<HTMLElement>("#d-body")!;
        const err = box.querySelector<HTMLElement>("#d-err")!;
        box.querySelector("#d-cancel")!.addEventListener("click", close);
        box.querySelector("#d-token")!.addEventListener("click", () => serviceStep(k, true, host, clientId));
        let start: DeviceStart;
        try {
          start = await invoke<DeviceStart>("conn_device_start", { service: k, host: host || null, clientId: clientId || null });
        } catch (e) {
          body.textContent = "";
          err.textContent = clientId && errKind(e) === "not_configured" ? CUSTOM_APP_ERROR : connectErrorText(e);
          return;
        }
        flowId = start.flow_id;
        const openTo = start.verification_uri_complete ?? start.verification_uri;
        const mins = Math.max(1, Math.round((start.expires_at - Date.now() / 1000) / 60));
        body.className = "device";
        body.innerHTML = `<div>브라우저에서 아래 코드를 입력하고 ${k === "github" && !clientId ? "Leaf Wiki 앱을" : "Leaf를"} 승인하세요.</div>
          <div class="device-code"></div>
          <button id="d-open" class="primary">코드 복사하고 브라우저 열기</button>
          <div class="muted" style="padding:0"></div>
          <div class="muted waiting" style="padding:0">승인을 기다리는 중…</div>`;
        body.querySelector(".device-code")!.textContent = start.user_code;
        body.querySelectorAll<HTMLElement>(".muted")[0].textContent = `${start.verification_uri} · ${mins}분 안에 승인하세요.`;
        body.querySelector("#d-open")!.addEventListener("click", async () => {
          await copyText(start.user_code);
          toast("코드를 복사했습니다. 브라우저에 붙여 넣으세요.");
          await openUrl(openTo);
        });
        const myFlow = start.flow_id;
        try {
          const c = await invoke<ConnView>("conn_device_wait", { flowId: myFlow });
          if (flowId !== myFlow) return; // 그 사이 취소·다른 단계로 이동
          flowId = null;
          await done(c);
        } catch (e) {
          if (flowId !== myFlow) return;
          flowId = null;
          const kind = errKind(e);
          if (kind === "denied" && !box.isConnected) return;
          body.querySelector(".waiting")?.remove();
          err.textContent = clientId && kind === "not_configured" ? CUSTOM_APP_ERROR : connectErrorText(e);
          if (kind === "expired" || kind === "denied" || kind === "network") {
            const again = document.createElement("button");
            again.textContent = "다시 시작"; again.className = "primary";
            again.addEventListener("click", () => void deviceStep(k, host, clientId));
            box.querySelector(".buttons")!.prepend(again);
          }
        }
      };

      const tokenStep = (k: ServiceKind, host: string, hostEditable: boolean, info: ServiceInfo, clientId = "") => {
        const askUser = k === "bitbucket" || k === "other"; // GitHub·GitLab은 API로 계정 이름을 읽는다
        const oauthable = OAUTH_SERVICES.includes(k);
        const hostHint = k === "gitlab" ? "gitlab.com 또는 사내 GitLab 주소" : k === "github" ? "github.com 또는 GitHub Enterprise 주소" : "git.example.com";
        box.innerHTML = `<h3>${info.label} ${oauthable ? "연결" : "토큰으로 연결"}</h3>
          ${hostEditable ? `<label>호스트<input id="t-host" placeholder="${hostHint}"></label>` : ""}
          ${oauthable ? `<div id="t-oauth">
            <label id="t-cid-row">애플리케이션 ID (선택)<input id="t-cid" spellcheck="false" autocomplete="off" placeholder="비우면 토큰으로 연결"></label>
            <div class="muted" id="t-cid-help" style="padding:0"></div>
            <div><button type="button" id="t-device" class="primary">브라우저에서 승인</button></div>
          </div>` : ""}
          <div class="card" id="t-guide"></div>
          ${askUser ? `<label>사용자 이름<input id="t-user" placeholder="${k === "bitbucket" ? "비우면 x-bitbucket-api-token-auth" : "git 사용자 이름"}"></label>` : ""}
          <label>토큰<input id="t-token" type="password"></label>
          <div class="muted" style="padding:0">토큰은 이 기기의 보안 저장소(Keychain 등)에만 저장되고, 문서나 git 설정에 기록되지 않습니다.</div>
          <div class="err" id="t-err"></div>
          <div class="buttons"><button id="t-back">뒤로</button><button id="t-go" class="primary" disabled>연결</button></div>`;
        const hostIn = box.querySelector<HTMLInputElement>("#t-host");
        const userIn = box.querySelector<HTMLInputElement>("#t-user");
        const tokenIn = box.querySelector<HTMLInputElement>("#t-token")!;
        const err = box.querySelector<HTMLElement>("#t-err")!;
        const go = box.querySelector<HTMLButtonElement>("#t-go")!;
        const guide = box.querySelector<HTMLElement>("#t-guide")!;
        if (hostIn) hostIn.value = host;
        const curHost = () => (hostIn?.value.trim() || host).replace(/^https?:\/\//, "").replace(/\/.*$/, "").toLowerCase();
        // 브라우저 승인: 기본 ID가 없는 호스트(사내 GitLab, GitHub Enterprise 등)면 애플리케이션 ID 칸을 보인다
        const cidIn = box.querySelector<HTMLInputElement>("#t-cid");
        const cidRow = box.querySelector<HTMLElement>("#t-cid-row");
        const cidHelp = box.querySelector<HTMLElement>("#t-cid-help");
        const deviceBtn = box.querySelector<HTMLButtonElement>("#t-device");
        if (cidIn) cidIn.value = clientId;
        if (cidHelp) cidHelp.textContent = k === "gitlab"
          ? "GitLab 관리자 설정 또는 사용자 설정 → 애플리케이션에서 '비공개' 해제, '장치 인증' 허용, scope read_api·read_repository·write_repository로 등록한 앱의 ID"
          : "GitHub 설정 → Developer settings에서 Device Flow를 허용해 등록한 GitHub App 또는 OAuth App의 Client ID";
        const hasDefaultId = () => info.oauth && (curHost() || info.default_host) === info.default_host;
        const renderOauth = () => {
          if (!cidIn || !deviceBtn) return;
          const showId = !hasDefaultId();
          cidRow!.hidden = cidHelp!.hidden = !showId;
          if (!showId) cidIn.value = "";
          deviceBtn.hidden = !(cidIn.value.trim() || hasDefaultId());
        };
        renderOauth();
        cidIn?.addEventListener("input", renderOauth);
        deviceBtn?.addEventListener("click", () => void deviceStep(k, curHost(), cidIn?.value.trim() ?? ""));
        const renderGuide = () => {
          const h = curHost();
          const url = k === "github" ? `https://${h || "github.com"}/settings/personal-access-tokens/new`
            : k === "gitlab" ? `https://${h || "gitlab.com"}/-/user_settings/personal_access_tokens?scopes=read_api,read_repository,write_repository`
            : info.token_url;
          const tips = k === "github" ? "Repository access: 쓸 저장소 선택 · Permissions: Contents → Read and write · 만료일 설정"
            : k === "gitlab" ? "Scopes: read_api, read_repository, write_repository"
            : k === "bitbucket" ? "Bitbucket API 토큰 (저장소 읽기·쓰기 권한)"
            : "서버에서 만든 액세스 토큰 또는 비밀번호";
          guide.innerHTML = `<div class="muted" style="padding:0"></div>${url ? '<div><button type="button" id="t-make">토큰 만들기 ↗</button></div>' : ""}`;
          guide.firstElementChild!.textContent = tips;
          guide.querySelector("#t-make")?.addEventListener("click", () => void openUrl(url!));
        };
        renderGuide();
        const update = () => (go.disabled = !tokenIn.value.trim() || (k === "other" && !curHost()));
        [hostIn, tokenIn].forEach((i) => i?.addEventListener("input", () => { update(); if (i === hostIn) { renderGuide(); renderOauth(); } }));
        box.querySelector("#t-back")!.addEventListener("click", () => (opts.service ? close() : pickService()));
        go.addEventListener("click", async () => {
          go.disabled = true; err.textContent = "확인하는 중…";
          try {
            const c = await invoke<ConnView>("conn_token", { service: k, host: curHost() || null, token: tokenIn.value.trim(), username: userIn?.value.trim() || null });
            await done(c);
          } catch (e) { err.textContent = connectErrorText(e); update(); }
        });
        (hostIn && !hostIn.value ? hostIn : tokenIn).focus();
      };

      if (opts.service) serviceStep(opts.service, !!opts.token, opts.host ?? "", opts.clientId ?? "");
      else pickService();
    }, () => {
      if (flowId) void invoke("conn_device_cancel", { flowId });
      flowId = null;
      resolve(result);
    });
  });
}

/** 브라우저 승인(Device Flow)을 지원하는 서비스 (core `auth::supports_oauth`) */
const OAUTH_SERVICES: ServiceKind[] = ["github", "gitlab"];
const CUSTOM_APP_ERROR = "애플리케이션 ID가 올바르지 않거나 그 앱에 장치 인증(Device Flow)이 꺼져 있습니다. 앱 설정을 확인하거나 토큰으로 연결하세요.";

const errKind = (e: unknown) => (e && typeof e === "object" ? (e as { kind?: string }).kind ?? "" : "");

function connectErrorText(e: unknown): string {
  switch (errKind(e)) {
    case "not_configured": return "이 서비스는 아직 브라우저 승인을 쓸 수 없습니다. 토큰으로 연결하세요.";
    case "unsupported": return "이 서비스는 브라우저 승인을 지원하지 않습니다. 토큰으로 연결하세요.";
    case "expired": return "승인 코드가 만료되었습니다. 다시 시작하세요.";
    case "denied": return "승인이 거부되었거나 취소되었습니다.";
    case "network": return "서비스에 연결하지 못했습니다. 인터넷 연결을 확인하세요.";
    case "auth": return "토큰이 올바르지 않거나 만료되었습니다. 토큰과 권한을 확인하세요.";
    case "reconnect_required": return "연결이 만료되었습니다. 다시 연결하세요.";
    default: return errMsg(e);
  }
}

/** 예전 버전이 호스트별로 저장한 PAT를 토큰 연결로 옮긴다 (앱 시작 때 한 번). */
async function migrateLegacyTokens() {
  const hosts = new Map<string, string>([["github.com", localStorage.getItem(USERNAME_KEY) ?? ""]]);
  for (let i = 0; i < localStorage.length; i++) {
    const k = localStorage.key(i);
    if (k?.startsWith(`${USERNAME_KEY}.`)) hosts.set(k.slice(USERNAME_KEY.length + 1), localStorage.getItem(k) ?? "");
  }
  try {
    const n = await invoke<number>("conn_migrate_legacy", { hosts: [...hosts] });
    if (n) { await afterConnectionsChanged(); }
  } catch { /* 다음에 쓸 때 다시 시도된다 */ }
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
    // 쓸 연결이 없으면 바로 동기화 화면(연결·토큰 입력)을 연다.
    if (!conn.vault) openGitDialog();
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
  fail: "" as "" | "auth" | "rejected" | "reconnect",  // 사용자가 해결하기 전까지 자동 재시도하지 않는다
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
  if (kind === "reconnect_required") {
    // 연결(OAuth 토큰)이 만료·취소됨: 상태 줄과 동기화 화면에 "다시 연결 필요"를 보인다
    auto.fail = "reconnect";
    void loadVaultConn().then(renderGitLine);
    if (!auto.failToasted) { auto.failToasted = true; toast("연결이 만료되어 동기화하지 못했습니다. 상태 줄을 눌러 다시 연결하세요.", true); }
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
      <div class="remote-line" id="g-remote-line"><span class="u"></span><button id="g-remote">원격 주소 바꾸기…</button></div>
      <ul></ul>
      <label>커밋 메시지<input id="g-msg"></label>
      <label>커밋 작성자 이름<input id="g-author" placeholder="비우면 Leaf"></label>
      <label>커밋 작성자 이메일<input id="g-email" placeholder="비우면 leaf@localhost"></label>
      <div id="g-conn" class="stack"></div>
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
    const remoteLine = box.querySelector<HTMLElement>("#g-remote-line")!;
    remoteLine.hidden = !state.remote;
    remoteLine.querySelector(".u")!.textContent = state.remote ? `원격: ${state.remote.url}` : "";
    box.querySelector("#g-remote")!.addEventListener("click", () => { close(); openRemoteDialog(); });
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
    // 인증: 이 저장소에 쓸 연결이 있으면 연결을 보여 주고, 없으면 예전처럼 사용자 이름 + 토큰 입력.
    // 입력한 토큰은 "토큰 연결"로 저장되고 이 저장소에 기억된다.
    let user: HTMLInputElement | null = null;
    let token: HTMLInputElement | null = null;
    const connBox = box.querySelector<HTMLElement>("#g-conn")!;
    const renderConn = () => {
      user = token = null;
      connBox.textContent = "";
      if (!state.remote) return;
      const c = conn.vault;
      if (c) {
        const card = document.createElement("div");
        card.className = c.needs_reconnect ? "card auth-fail" : "card";
        const head = document.createElement("div");
        head.className = "muted"; head.style.padding = "0";
        head.textContent = c.needs_reconnect ? "연결이 만료되었습니다. 다시 연결해야 동기화할 수 있습니다." : "이 연결로 동기화합니다";
        card.append(head, connRow(c));
        const btns = document.createElement("div");
        btns.className = "row-buttons";
        const same = conn.list.filter((x) => x.host === c.host);
        if (same.length > 1) {
          const sel = document.createElement("select");
          for (const x of same) sel.append(new Option(connName(x), x.id));
          sel.value = c.id;
          sel.title = "같은 서비스에 연결된 다른 계정으로 바꾸기";
          sel.addEventListener("change", async () => {
            try { await invoke("conn_set_vault", { id: sel.value }); } catch (e) { toast(errMsg(e), true); }
            await afterConnectionsChanged(); renderConn();
          });
          btns.append(sel);
        }
        const re = document.createElement("button");
        re.textContent = "다시 연결";
        if (c.needs_reconnect) re.className = "primary";
        re.addEventListener("click", async () => { if (await reconnect(c)) renderConn(); });
        const manage = document.createElement("button");
        manage.textContent = "연결 관리";
        manage.addEventListener("click", () => { close(); openConnectionsDialog(); });
        btns.append(re, manage);
        card.append(btns);
        connBox.append(card);
        return;
      }
      connBox.innerHTML = `
        <div class="muted" style="padding:0">이 저장소(${host})에 쓸 연결이 없습니다. 서비스를 연결하거나 토큰을 입력하세요. 공개 저장소는 비워 둬도 받을 수 있습니다.
          <button type="button" id="g-connect">서비스 연결</button></div>
        <label>사용자 이름 (HTTPS)<input id="g-user"></label>
        <label>개인 액세스 토큰 (PAT)<input id="g-token" type="password" placeholder="비워 두면 토큰 없이"></label>
        <div class="muted" style="padding:0">토큰은 이 기기의 보안 저장소(Keychain 등)에만 저장되고, 문서나 git 설정에 기록되지 않습니다.</div>`;
      user = connBox.querySelector<HTMLInputElement>("#g-user")!;
      token = connBox.querySelector<HTMLInputElement>("#g-token")!;
      user.value = gitUser(host) || state.remote?.provider.owner || "";
      connBox.querySelector("#g-connect")!.addEventListener("click", async () => {
        const svc = serviceForHost(host);
        const c = await openConnectDialog(svc === "other" ? { service: svc, host } : { service: svc });
        if (c && c.host === host) { await invoke("conn_set_vault", { id: c.id }).catch(() => {}); await afterConnectionsChanged(); }
        renderConn();
      });
    };
    renderConn();
    const username = () => user?.value || gitUser(host) || state.remote?.provider.owner || "git";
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
        if (user?.value) localStorage.setItem(userKey(host), user.value);
        if (token?.value) {
          // 입력한 토큰은 토큰 연결로 저장하고 이 저장소에 기억한다 (GitHub·GitLab은 토큰을 확인한다)
          const c = await invoke<ConnView>("conn_token", { service: serviceForHost(host), host, token: token.value, username: user?.value || null });
          await invoke("conn_set_vault", { id: c.id });
          token.value = "";
          await afterConnectionsChanged();
        }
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
        const kind = errKind(e);
        const c = conn.vault;
        if (kind === "reconnect_required") {
          await loadVaultConn(); renderConn(); renderGitLine();
          err.textContent = "연결이 만료되었습니다. 다시 연결하세요.";
        } else if (kind === "auth" && c) {
          // 연결로 인증했는데 실패: 권한 없음(GitHub App이 이 저장소에 설치되지 않음 등) 또는 토큰 만료
          authBox.innerHTML = `<strong>인증에 실패했습니다</strong><div></div>`;
          authBox.querySelector("div")!.textContent = `연결된 계정(${connName(c)})에 이 저장소 권한이 없거나, 토큰이 만료·취소되었을 수 있습니다.`
            + (c.install_url ? " Leaf Wiki 앱이 이 저장소에 설치되어 있는지 확인하세요." : "");
          authBox.hidden = false;
          if (c.install_url) {
            const b = document.createElement("button");
            b.textContent = "Leaf Wiki 앱에 저장소 추가 ↗";
            b.addEventListener("click", () => void openUrl(c.install_url!));
            extra.append(b);
          }
          const b = document.createElement("button");
          b.textContent = "다시 연결"; b.className = "primary";
          b.addEventListener("click", async () => { if (await reconnect(c)) renderConn(); });
          extra.append(b); extra.hidden = false;
        } else if (kind === "auth") {
          // 인증 실패 안내 + [토큰 다시 입력]
          authBox.innerHTML = authFailureHTML(github);
          authBox.hidden = false;
          wireTokenLinks(authBox);
          const b = document.createElement("button");
          b.textContent = "토큰 다시 입력"; b.className = "primary";
          b.addEventListener("click", () => token?.focus());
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
      const r = await invoke<string>("git_pull", { username: username() });
      if (r === "up_to_date") return "이미 최신입니다.";
      return r === "merged" ? "원격 변경을 병합했습니다." : "원격 변경을 가져왔습니다.";
    }));
    box.querySelector("#g-commit")!.addEventListener("click", () => run("커밋 중…", async () => {
      localStorage.setItem(AUTHOR_KEY, `${author.value}\n${email.value}`);
      await invoke("git_commit", { message: msg.value.trim(), authorName: author.value, authorEmail: email.value });
      return "커밋했습니다. 보내기(push)를 누르면 원격에 반영됩니다.";
    }));
    box.querySelector("#g-push")!.addEventListener("click", () => run("보내는 중…", async () => {
      await invoke("git_push", { username: username() });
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

/** 원격 주소 바꾸기: 주소 입력 또는 연결된 계정의 저장소 목록에서 고르기. 바꾸면 fetch로 확인한다 (git_set_remote). */
function openRemoteDialog() {
  const current = state.remote;
  if (!current) return;
  dialog((box, close) => {
    box.classList.add("wide");
    box.innerHTML = `
      <h3>원격 주소 바꾸기</h3>
      <div class="muted" style="padding:0">지금: <span id="r-cur"></span></div>
      <div id="r-pick" class="stack"></div>
      <label>새 원격 주소<input id="r-url" spellcheck="false" placeholder="https://github.com/사용자/저장소.git"></label>
      <label id="r-conn-row" hidden>인증<select id="r-conn"></select></label>
      <div class="muted" id="r-note" style="padding:0" hidden></div>
      <div class="err" id="r-err"></div>
      <div class="buttons"><button id="r-force" hidden>확인 없이 바꾸기</button><button id="r-cancel">취소</button><button id="r-go" class="primary" disabled>바꾸기</button></div>`;
    box.querySelector("#r-cur")!.textContent = current.url;
    const url = box.querySelector<HTMLInputElement>("#r-url")!;
    const connRowEl = box.querySelector<HTMLElement>("#r-conn-row")!;
    const connSel = box.querySelector<HTMLSelectElement>("#r-conn")!;
    const note = box.querySelector<HTMLElement>("#r-note")!;
    const err = box.querySelector<HTMLElement>("#r-err")!;
    const go = box.querySelector<HTMLButtonElement>("#r-go")!;
    const force = box.querySelector<HTMLButtonElement>("#r-force")!;
    let info: ProviderInfo | null = null;
    let picked: { connection: string; url: string } | null = null;
    const picker = repoPicker(box.querySelector<HTMLElement>("#r-pick")!, {
      selected: () => picked?.url ?? null,
      onPick: (c, r) => { picked = { connection: c.id, url: r.clone_url }; url.value = r.clone_url; void analyze(); },
    });
    // 주소를 분석해 https로 맞추고, 그 호스트의 연결을 고르게 한다
    const analyze = async () => {
      const raw = url.value.trim();
      info = null; force.hidden = true; err.textContent = ""; note.hidden = true; connRowEl.hidden = true;
      if (picked && picked.url !== raw) picked = null;
      if (!raw) { go.disabled = true; return; }
      const p = await invoke<ProviderInfo>("git_provider", { url: raw });
      if (url.value.trim() !== raw) return;
      if (!p.host || !p.https_url.toLowerCase().startsWith("http")) {
        err.textContent = "https 저장소 주소를 입력하세요. 예: https://github.com/사용자/저장소.git";
        go.disabled = true; return;
      }
      info = p;
      if (p.https_url !== raw) {
        note.textContent = looksSsh(raw) ? "SSH 주소를 https 주소로 바꿨습니다. 토큰으로 인증합니다." : "저장소 주소 형식으로 바꿨습니다.";
        note.hidden = false;
        url.value = p.https_url;
        if (picked && picked.url === raw) picked.url = p.https_url;
      }
      const host = p.host.toLowerCase() === "www.github.com" ? "github.com" : p.host.toLowerCase();
      const same = conn.list.filter((c) => c.host === host);
      connSel.textContent = "";
      for (const c of same) connSel.append(new Option(`${connName(c)} · ${connDetail(c)}`, c.id));
      connSel.append(new Option(same.length ? "자동 (주소에 맞는 연결)" : "연결 없음 (공개 저장소)", ""));
      const auto = picked?.connection ?? (same.length ? (await invoke<ConnView | null>("conn_for_url", { url: url.value.trim() }).catch(() => null))?.id : undefined);
      connSel.value = auto ?? "";
      connRowEl.hidden = false;
      go.disabled = url.value.trim() === current.url;
    };
    let timer = 0;
    url.addEventListener("input", () => { clearTimeout(timer); go.disabled = true; timer = window.setTimeout(() => void analyze(), 400); });
    url.addEventListener("blur", () => { clearTimeout(timer); void analyze(); });
    connSel.addEventListener("change", () => { force.hidden = true; err.textContent = ""; });
    box.querySelector("#r-cancel")!.addEventListener("click", close);
    const apply = async (verify: boolean) => {
      if (!info) return;
      go.disabled = true; force.hidden = true; box.dataset.busy = "1";
      err.textContent = verify ? "새 원격에 연결해 확인하는 중…" : "";
      const host = info.host;
      try {
        await invoke("git_set_remote", { url: url.value.trim(), connection: connSel.value || null, verify, username: gitUser(host) || info.username_hint || "git" });
        delete box.dataset.busy;
        close();
        autoReset();
        await refreshGit();
        toast(verify ? "원격 주소를 바꾸고 연결을 확인했습니다." : "원격 주소를 바꿨습니다.");
      } catch (e) {
        delete box.dataset.busy;
        go.disabled = false;
        const kind = errKind(e);
        err.textContent = kind === "auth" ? "새 원격에 인증하지 못했습니다. 고른 계정에 이 저장소 권한이 있는지 확인하세요. 원격 주소는 바꾸지 않았습니다."
          : kind === "reconnect_required" ? "고른 연결이 만료되었습니다. 설정에서 다시 연결하세요. 원격 주소는 바꾸지 않았습니다."
          : kind === "network" ? "새 원격에 연결하지 못했습니다. 주소와 인터넷 연결을 확인하세요. 원격 주소는 바꾸지 않았습니다."
          : `확인하지 못했습니다: ${describeGitError(e)} 원격 주소는 바꾸지 않았습니다.`;
        force.hidden = !verify;
      }
    };
    go.addEventListener("click", () => void apply(true));
    force.addEventListener("click", () => void apply(false));
    void loadConnections().then(picker.refresh);
    url.focus();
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

function formatBytes(n: number): string {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(0)} KB`;
  if (n < 1024 * 1024 * 1024) return `${(n / 1024 / 1024).toFixed(1)} MB`;
  return `${(n / 1024 / 1024 / 1024).toFixed(2)} GB`;
}

/** 입력 한 칸짜리 대화상자. 확인하면 입력값, 취소하면 null. check가 문자열을 돌려주면 오류로 보여 주고 닫지 않는다. */
function promptDialog(opts: { title: string; message: string; value: string; ok: string; check?: (v: string) => Promise<string | null> }): Promise<string | null> {
  return new Promise((resolve) => {
    let result: string | null = null;
    dialog((box, close) => {
      box.innerHTML = `<h3></h3><div class="muted" style="padding:0"></div><input id="p-in" spellcheck="false"><div class="err" id="p-err"></div>
        <div class="buttons"><button id="p-cancel">취소</button><button id="p-ok" class="primary"></button></div>`;
      box.querySelector("h3")!.textContent = opts.title;
      box.querySelector(".muted")!.textContent = opts.message;
      box.querySelector("#p-ok")!.textContent = opts.ok;
      const input = box.querySelector<HTMLInputElement>("#p-in")!;
      const err = box.querySelector<HTMLElement>("#p-err")!;
      input.value = opts.value;
      const submit = async () => {
        const v = input.value.trim();
        if (!v) return;
        const problem = opts.check ? await opts.check(v) : null;
        if (problem) { err.textContent = problem; input.focus(); return; }
        result = v; close();
      };
      box.querySelector("#p-ok")!.addEventListener("click", () => void submit());
      box.querySelector("#p-cancel")!.addEventListener("click", close);
      input.addEventListener("keydown", (e) => { if (e.key === "Enter") void submit(); else if (e.key === "Escape") close(); });
      input.focus(); input.select();
    }, () => resolve(result));
  });
}

/** 복제할 폴더 경로. 같은 이름의 폴더(비어 있지 않음)가 있으면 새 이름을 묻는다. 취소하면 null. */
async function chooseCloneDest(parent: string, name: string): Promise<string | null> {
  const sep = parent.includes("\\") ? "\\" : "/";
  const join = (n: string) => `${parent.replace(/[\\/]+$/, "")}${sep}${n}`;
  const free = async (n: string) => (await invoke<string>("path_state", { path: join(n) }).catch(() => "exists")) !== "exists";
  if (await free(name)) return join(name);
  let suggest = `${name}-2`;
  for (let i = 3; !(await free(suggest)) && i < 100; i++) suggest = `${name}-${i}`;
  const picked = await promptDialog({
    title: "같은 이름의 폴더가 있습니다",
    message: `${shortPath(join(name))} 폴더가 이미 있어 그 안에 복제할 수 없습니다. 새 폴더 이름을 입력하세요.`,
    value: suggest,
    ok: "이 이름으로 복제",
    check: async (v) => {
      if (/[\\/:*?"<>|]/.test(v) || v === "." || v === "..") return "폴더 이름에 쓸 수 없는 문자가 있습니다.";
      return (await free(v)) ? null : "이 이름의 폴더도 이미 있습니다.";
    },
  });
  return picked ? join(picked) : null;
}

/** 연결된 계정의 저장소 목록 (복제 대화상자, 원격 주소 바꾸기). 고르면 onPick. */
function repoPicker(pick: HTMLElement, opts: { selected: () => string | null; onPick: (c: ConnView, r: RemoteRepo) => void }) {
  const repoCache = new Map<string, RemoteRepo[]>();
  let account = "";
  const render = async () => {
    const listable = conn.list.filter((c) => c.can_list_repos);
    pick.textContent = "";
    if (!listable.length) {
      const d = document.createElement("div");
      d.className = "muted"; d.style.padding = "0";
      d.textContent = "GitHub·GitLab 계정을 연결하면 저장소 목록에서 골라 가져올 수 있습니다. ";
      const b = document.createElement("button");
      b.textContent = "서비스 연결";
      b.addEventListener("click", async () => { if (await openConnectDialog()) void render(); });
      d.append(b);
      pick.append(d);
      return;
    }
    if (!listable.some((c) => c.id === account)) account = listable[0].id;
    const head = document.createElement("div");
    head.className = "row-buttons";
    const sel = document.createElement("select");
    for (const c of listable) sel.append(new Option(`${connName(c)} · ${SERVICE_LABEL[c.service]}`, c.id));
    sel.value = account;
    sel.addEventListener("change", () => { account = sel.value; void render(); });
    const filter = document.createElement("input");
    filter.type = "search"; filter.placeholder = "저장소 검색"; filter.style.flex = "1";
    const reload = document.createElement("button");
    reload.textContent = "새로고침"; reload.title = "목록 다시 불러오기";
    reload.addEventListener("click", () => { repoCache.delete(account); void render(); });
    head.append(sel, filter, reload);
    const list = document.createElement("div");
    list.className = "repo-list";
    pick.append(head, list);
    const c = listable.find((x) => x.id === account)!;
    let repos = repoCache.get(account);
    if (!repos) {
      list.innerHTML = '<div class="muted">불러오는 중…</div>';
      try {
        repos = await invoke<RemoteRepo[]>("conn_repos", { id: account });
        repoCache.set(account, repos);
      } catch (e) {
        if (account !== c.id || !list.isConnected) return;
        list.innerHTML = '<div class="muted"></div>';
        list.firstElementChild!.textContent = errKind(e) === "reconnect_required" ? "연결이 만료되었습니다." : `목록을 불러오지 못했습니다: ${connectErrorText(e)}`;
        if (errKind(e) === "reconnect_required") {
          const b = document.createElement("button");
          b.textContent = "다시 연결"; b.className = "primary";
          b.addEventListener("click", async () => { if (await reconnect(c)) { repoCache.delete(c.id); void render(); } });
          list.firstElementChild!.append(" ", b);
        }
        return;
      }
    }
    if (account !== c.id || !list.isConnected) return;
    const draw = () => {
      list.textContent = "";
      const q = filter.value.trim().toLowerCase();
      const shown = repos!.filter((r) => !q || r.full_name.toLowerCase().includes(q) || (r.description ?? "").toLowerCase().includes(q));
      if (!repos!.length) {
        const d = document.createElement("div");
        d.className = "muted";
        if (c.install_url) {
          // GitHub App 사용자 토큰은 앱이 설치된 저장소만 보인다
          d.textContent = "Leaf Wiki 앱이 설치된 저장소가 없습니다. GitHub에서 앱을 설치하고 쓸 저장소를 고른 뒤 새로고침하세요. ";
          const b = document.createElement("button");
          b.textContent = "Leaf Wiki 앱 설치하기 ↗"; b.className = "primary";
          b.addEventListener("click", () => void openUrl(c.install_url!));
          d.append(b);
        } else d.textContent = "이 계정으로 볼 수 있는 저장소가 없습니다. 아래에 주소를 직접 입력하세요.";
        list.append(d);
        return;
      }
      if (!shown.length) list.innerHTML = '<div class="muted">찾는 저장소가 없습니다</div>';
      for (const r of shown) {
        const item = document.createElement("div");
        item.className = "repo" + (opts.selected() === r.clone_url ? " sel" : "");
        item.innerHTML = '<div class="t"></div><div class="s"></div>';
        item.querySelector(".t")!.textContent = r.full_name;
        if (r.private) { const b = document.createElement("span"); b.className = "badge"; b.textContent = "비공개"; item.querySelector(".t")!.append(" ", b); }
        item.querySelector(".s")!.textContent = r.description ?? "";
        item.addEventListener("click", () => { opts.onPick(c, r); draw(); });
        list.append(item);
      }
      if (c.install_url) {
        const more = document.createElement("div");
        more.className = "muted"; more.style.fontSize = "12px";
        more.textContent = "목록에 없는 저장소는 Leaf Wiki 앱 설정에서 추가하세요. ";
        const b = document.createElement("button");
        b.textContent = "저장소 추가 ↗";
        b.addEventListener("click", () => void openUrl(c.install_url!));
        more.append(b);
        list.append(more);
      }
    };
    filter.addEventListener("input", draw);
    draw();
  };
  return { refresh: () => void render() };
}

function openCloneDialog() {
  dialog((box, close) => {
    box.classList.add("wide");
    box.innerHTML = `
      <h3>저장소 복제</h3>
      <div id="c-pick" class="stack"></div>
      <label>저장소 주소<input id="c-url" placeholder="https://github.com/사용자/저장소.git"></label>
      <div class="muted" id="c-note" style="padding:0" hidden></div>
      <div class="err" id="c-urlerr" hidden></div>
      <div id="c-auth" class="stack" hidden></div>
      <div class="progress" id="c-progress" hidden>
        <div class="line"><span id="c-stage"></span><span class="muted" id="c-elapsed"></span></div>
        <div class="bar indeterminate"><div></div></div>
        <div class="muted" id="c-detail"></div>
      </div>
      <div class="err" id="c-err"></div>
      <div class="buttons" id="c-extra" hidden></div>
      <div class="buttons"><button id="c-cancel">취소</button><button id="c-go" class="primary" disabled>위치 선택 후 복제</button></div>`;
    const pick = box.querySelector<HTMLElement>("#c-pick")!;
    const url = box.querySelector<HTMLInputElement>("#c-url")!;
    const note = box.querySelector<HTMLElement>("#c-note")!;
    const urlErr = box.querySelector<HTMLElement>("#c-urlerr")!;
    const authBox = box.querySelector<HTMLElement>("#c-auth")!;
    const err = box.querySelector<HTMLElement>("#c-err")!;
    const extra = box.querySelector<HTMLElement>("#c-extra")!;
    const go = box.querySelector<HTMLButtonElement>("#c-go")!;
    let info: ProviderInfo | null = null;
    let user: HTMLInputElement | null = null;
    let token: HTMLInputElement | null = null;
    let connSel: HTMLSelectElement | null = null; // 연결 id | "" (연결 없이) | "token" (토큰 직접 입력)
    let picked: { connection: string; url: string } | null = null; // 목록에서 고른 저장소

    // ---- 연결된 계정의 저장소 목록
    const picker = repoPicker(pick, {
      selected: () => picked?.url ?? null,
      onPick: (c, r) => { picked = { connection: c.id, url: r.clone_url }; url.value = r.clone_url; void analyze(); },
    });

    const updateGo = () => {
      go.disabled = !info || !info.host;
    };

    // 정규화: 입력이 멈추거나 포커스를 잃으면 core로 주소를 분석한다.
    const analyze = async () => {
      const raw = url.value.trim();
      note.hidden = true; urlErr.hidden = true; authBox.hidden = true; extra.hidden = true; info = null; user = token = null; connSel = null;
      if (picked && picked.url !== raw) picked = null;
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
        if (picked && picked.url === raw) picked.url = p.https_url;
      }
      await renderAuth(false);
    };

    const renderAuth = async (forceToken: boolean, authFailed = false) => {
      if (!info) return;
      const github = isGithub(info);
      const host = info.host.toLowerCase() === "www.github.com" ? "github.com" : info.host.toLowerCase();
      const same = conn.list.filter((c) => c.host === host);
      // 기본 선택: 목록에서 고른 연결 > core가 고른 연결(owner·사용자명 규칙) > 토큰 입력
      const auto = picked?.connection ?? (same.length ? (await invoke<ConnView | null>("conn_for_url", { url: url.value.trim() }).catch(() => null))?.id : undefined);
      authBox.innerHTML = authFailed ? `<div class="auth-fail">${authFailureHTML(github)}</div>` : "";
      if (same.length) {
        const lab = document.createElement("label");
        lab.textContent = "인증";
        connSel = document.createElement("select");
        for (const c of same) connSel.append(new Option(`${connName(c)} · ${connDetail(c)}`, c.id));
        connSel.append(new Option("연결 없이 (공개 저장소)", ""), new Option("토큰 직접 입력", "token"));
        connSel.value = forceToken ? "token" : auto ?? same[0].id;
        lab.append(connSel);
        authBox.append(lab);
      } else {
        const d = document.createElement("div");
        d.className = "muted"; d.style.padding = "0";
        d.textContent = `${host} 계정을 연결하면 토큰 없이 가져올 수 있습니다. 공개 저장소는 비워 둬도 됩니다. `;
        const b = document.createElement("button");
        b.textContent = "서비스 연결";
        b.addEventListener("click", async () => {
          const svc = serviceForHost(host);
          const c = await openConnectDialog(svc === "other" ? { service: svc, host } : { service: svc });
          if (c) { picker.refresh(); await renderAuth(false); }
        });
        d.append(b);
        authBox.append(d);
      }
      const fields = document.createElement("div");
      fields.className = "stack";
      fields.innerHTML = (github ? githubGuideHTML() : `<div class="muted" style="padding:0">${host} 계정의 사용자 이름과 액세스 토큰을 입력하세요.</div>`) + `
        ${github ? "" : '<label>사용자 이름<input id="c-user"></label>'}
        <label>${github ? "토큰" : "토큰 또는 비밀번호"}<input id="c-token" type="password" placeholder="공개 저장소는 비워 두세요"></label>
        <div class="muted" style="padding:0">토큰은 이 기기의 보안 저장소에만 저장되고(토큰 연결), 문서나 git 설정에 기록되지 않습니다.</div>`;
      authBox.append(fields);
      wireTokenLinks(fields);
      user = fields.querySelector<HTMLInputElement>("#c-user");
      token = fields.querySelector<HTMLInputElement>("#c-token")!;
      if (user) user.value = gitUser(host) || info.username_hint || "";
      const syncFields = () => (fields.hidden = !!connSel && connSel.value !== "token");
      connSel?.addEventListener("change", syncFields);
      syncFields();
      authBox.hidden = false;
      updateGo();
    };

    let timer = 0;
    url.addEventListener("input", () => { clearTimeout(timer); timer = window.setTimeout(() => void analyze(), 400); go.disabled = true; });
    url.addEventListener("blur", () => { clearTimeout(timer); void analyze(); });
    // 복제 중에는 [취소]가 복제를 멈춘다 (core가 받던 폴더를 지운다)
    let cloning = false;
    box.querySelector("#c-cancel")!.addEventListener("click", () => {
      if (cloning) { void invoke("git_clone_cancel"); progress.stage.textContent = "취소하는 중…"; }
      else close();
    });
    const progress = {
      box: box.querySelector<HTMLElement>("#c-progress")!,
      stage: box.querySelector<HTMLElement>("#c-stage")!,
      elapsed: box.querySelector<HTMLElement>("#c-elapsed")!,
      bar: box.querySelector<HTMLElement>("#c-progress .bar")!,
      detail: box.querySelector<HTMLElement>("#c-detail")!,
    };
    const showProgress = (p: CloneProgress | null) => {
      const { stage, bar, detail } = progress;
      let frac: number | null = null;
      if (!p) { stage.textContent = "원격에 연결하는 중…"; detail.textContent = ""; }
      else if (p.stage === "receiving") {
        stage.textContent = "객체 받는 중";
        frac = p.total_objects ? p.received_objects / p.total_objects : null;
        detail.textContent = `${p.received_objects.toLocaleString()} / ${p.total_objects.toLocaleString()}개 · ${formatBytes(p.received_bytes)}`;
      } else if (p.stage === "resolving") {
        stage.textContent = "받은 객체 정리 중";
        frac = p.total_deltas ? p.indexed_deltas / p.total_deltas : null;
        detail.textContent = `${p.indexed_deltas.toLocaleString()} / ${p.total_deltas.toLocaleString()}`;
      } else {
        stage.textContent = "파일 풀어 놓는 중";
        frac = p.total ? p.done / p.total : null;
        detail.textContent = `${p.done.toLocaleString()} / ${p.total.toLocaleString()}개 파일`;
      }
      bar.classList.toggle("indeterminate", frac === null);
      (bar.firstElementChild as HTMLElement).style.width = frac === null ? "" : `${Math.round(frac * 100)}%`;
    };
    go.addEventListener("click", async () => {
      if (!info) return;
      const repo = url.value.trim();
      const host = info.host;
      const parent = await pickFolder({ directory: true, multiple: false, title: "저장할 위치(상위 폴더)" });
      if (typeof parent !== "string") return;
      const name = repo.replace(/\/+$/, "").replace(/\.git$/, "").split("/").pop() || "wiki";
      const dest = await chooseCloneDest(parent, name);
      if (!dest) return;
      go.disabled = true; err.textContent = ""; extra.hidden = true; extra.textContent = "";
      const choice = connSel?.value ?? "token";
      let usedConn: ConnView | undefined;
      try {
        let connection: string | null = null;
        if (choice !== "token" && choice !== "") connection = choice;
        else if (choice === "token" && token?.value) {
          // 입력한 토큰은 토큰 연결로 저장한다 (GitHub·GitLab은 토큰을 확인한다)
          if (user?.value) localStorage.setItem(userKey(host), user.value);
          const c = await invoke<ConnView>("conn_token", { service: serviceForHost(host), host, token: token.value, username: user?.value || null });
          await afterConnectionsChanged();
          connection = c.id;
        }
        usedConn = conn.list.find((c) => c.id === connection);
        // 진행 표시: 단계·받은 객체·바이트(core clone-progress 이벤트)와 경과 시간
        cloning = true; box.dataset.busy = "1";
        progress.box.hidden = false; authBox.hidden = true; pick.hidden = true; url.disabled = true;
        showProgress(null);
        const started = Date.now();
        const tick = () => { const sec = Math.floor((Date.now() - started) / 1000); progress.elapsed.textContent = `${Math.floor(sec / 60)}:${String(sec % 60).padStart(2, "0")}`; };
        tick();
        const timer = window.setInterval(tick, 1000);
        const unlisten = await listen<CloneProgress>("clone-progress", (ev) => { if (cloning) showProgress(ev.payload); });
        try {
          await invoke("git_clone", { url: repo, dest, connection, anonymous: choice === "", username: user?.value || "git" });
        } finally {
          cloning = false; delete box.dataset.busy;
          clearInterval(timer); unlisten();
          progress.box.hidden = true; pick.hidden = false; url.disabled = false;
        }
        close();
        await openVault(dest);
        toast("저장소를 복제했습니다.");
      } catch (e) {
        authBox.hidden = !info;
        const kind = errKind(e);
        if (kind === "denied") { err.textContent = "복제를 취소했습니다."; updateGo(); return; }
        if (kind === "reconnect_required" && usedConn) {
          err.textContent = "연결이 만료되었습니다. 다시 연결하세요.";
          const b = document.createElement("button");
          b.textContent = "다시 연결"; b.className = "primary";
          const c = usedConn;
          b.addEventListener("click", async () => { if (await reconnect(c)) { err.textContent = ""; extra.hidden = true; await renderAuth(false); } });
          extra.append(b); extra.hidden = false;
        } else if (kind === "auth" && usedConn) {
          err.textContent = `연결된 계정(${connName(usedConn)})으로 이 저장소에 접근하지 못했습니다. 권한이 없거나 토큰이 만료되었을 수 있습니다.`;
          if (usedConn.install_url) {
            const b = document.createElement("button");
            b.textContent = "Leaf Wiki 앱에 저장소 추가 ↗";
            const u = usedConn.install_url;
            b.addEventListener("click", () => void openUrl(u));
            extra.append(b);
          }
          const c = usedConn;
          const b = document.createElement("button");
          b.textContent = "다시 연결";
          b.addEventListener("click", async () => { if (await reconnect(c)) { err.textContent = ""; extra.hidden = true; } });
          extra.append(b); extra.hidden = false;
        } else if (kind === "auth") { err.textContent = ""; await renderAuth(true, true); }
        else err.textContent = describeGitError(e);
        updateGo();
      }
    });
    void loadConnections().then(picker.refresh);
    url.focus();
  });
}

// ---------------------------------------------------------------- 이벤트 연결

$("btn-open").addEventListener("click", () => void chooseFolder());
$("btn-open-empty").addEventListener("click", () => void chooseFolder());
$("btn-clone-empty").addEventListener("click", openCloneDialog);
$("btn-clone").addEventListener("click", openCloneDialog);
el.btnNewDoc.addEventListener("click", () => void openNewDocDialog());
$("btn-settings").addEventListener("click", openSettingsDialog);
el.vaultSwitch.addEventListener("click", () => void openVaultMenu());
el.btnHome.addEventListener("click", () => state.vault?.home && void navigate(state.vault.home));
el.btnBack.addEventListener("click", () => void goBack());
el.btnForward.addEventListener("click", () => void goForward());
el.btnEdit.addEventListener("click", () => void startEdit());
el.btnExport.addEventListener("click", () => {
  const t = currentExportTarget();
  if (!t) return;
  el.btnExport.classList.add("open");
  popover(el.btnExport, "context-menu export-menu", (box, close) => fillExportMenu(box, t, close), () => el.btnExport.classList.remove("open"));
});
el.btnSave.addEventListener("click", () => void saveEdit());
el.btnCancel.addEventListener("click", () => void cancelEdit());
el.gitLine.addEventListener("click", openGitDialog);
$("ssh-convert").addEventListener("click", () => void convertToHttps());
$("ssh-later").addEventListener("click", () => { sshDismissed = true; renderSshBanner(); });

window.addEventListener("keydown", (e) => {
  const mod = e.metaKey || e.ctrlKey;
  if (!mod) return;
  if (e.key === "k") { e.preventDefault(); el.search.focus(); el.search.select(); }
  else if (e.key.toLowerCase() === "e" && e.shiftKey && !e.altKey) { e.preventDefault(); exportShortcut("html"); }
  else if (e.key.toLowerCase() === "p" && !e.shiftKey && !e.altKey) { e.preventDefault(); exportShortcut("pdf"); }
  else if (e.key.toLowerCase() === "n" && !e.shiftKey && !e.altKey) { e.preventDefault(); newDocShortcut(); }
  else if (e.key === "s" && state.editing) { e.preventDefault(); void saveEdit(); }
  else if (e.key === "\\" && state.editing && !e.shiftKey && !e.altKey) { e.preventDefault(); cycleEditView(); }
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

// 시작: 바깥에서 연 경로(앱이 꺼진 상태에서 Dock·다음으로 열기·실행 인자)가 있으면 그것을, 아니면 마지막으로 연 볼트를 연다.
{
  openBusy = true; // 시작이 끝날 때까지 들어온 열기 요청은 미뤘다가 처리한다
  void (async () => {
    try {
      await loadConnections();
      renderSettingsDot();
      void migrateLegacyTokens();
      const req = await invoke<OpenAction | null>("take_open_request").catch((e) => { toast(errMsg(e), true); return null; });
      if (req && (req.action === "vault" || req.action === "document")) {
        await runOpenAction(req);
        return;
      }
      // LEAF_VAULT > 볼트 목록에서 마지막으로 연 볼트 > 예전 버전이 기억한 볼트
      const start = (await invoke<string | null>("initial_vault"))
        ?? (await invoke<string | null>("last_vault").catch(() => null))
        ?? localStorage.getItem(LAST_VAULT_KEY);
      if (start) await openVault(start);
      else showEmpty("폴더를 열어 문서를 읽으세요.");
      if (req) await runOpenAction(req); // 볼트 밖 파일: 사이드바는 마지막 볼트로 두고 단독 보기
    } finally {
      openBusy = false;
      if (openAgain) void handleOpenRequest();
    }
  })();
}
