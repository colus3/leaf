// 문서(iframe) 안에서 링크 클릭을 가로채 앱 UI로 넘긴다.
// 앱이 내비게이션을 처리한다: leaf 링크는 앱 내 탐색, http(s)는 외부 브라우저.
(function () {
  document.addEventListener('click', function (e) {
    if (e.defaultPrevented || e.button !== 0) return;
    var el = e.target;
    var a = el && el.closest ? el.closest('a[href]') : null;
    if (!a) return;
    var raw = a.getAttribute('href') || '';
    if (/^javascript:/i.test(raw)) return;
    // 같은 문서 안의 앵커는 브라우저가 처리한다.
    if (a.hash && a.href.split('#')[0] === location.href.split('#')[0]) return;
    e.preventDefault();
    parent.postMessage({ leaf: 'link', href: a.href, raw: raw }, '*');
  }, true);
  // 앱 단축키: 문서에 포커스가 있으면 앱 창이 키를 받지 못하므로 넘긴다.
  // ⌘N/Ctrl+N = 새 문서, ⌘S = 저장(편집 중일 때만 앱이 처리), ⌘\ = 편집 보기 전환
  document.addEventListener('keydown', function (e) {
    if (!(e.metaKey || e.ctrlKey) || e.shiftKey || e.altKey) return;
    var k = (e.key || '').toLowerCase();
    if (k !== 'n' && k !== 's' && k !== '\\') return;
    e.preventDefault();
    parent.postMessage({ leaf: 'key', key: k }, '*');
  }, true);

  // ------------------------------------------------------------ 편집 중 미리보기 (?preview)
  // 앱(tauri://)과 문서(leaf://)는 출처가 달라 contentWindow 를 직접 부를 수 없다. 그래서 postMessage 로 주고받는다.
  //   앱 → 문서: {leaf:'preview-update', source, line?}  다시 렌더 (스크롤 유지), line 이 있으면 그 줄로
  //             {leaf:'preview-line', line}             원문 줄(0부터)로 스크롤
  //   문서 → 앱: {leaf:'preview-ready'}                  렌더러가 준비됨 (앱이 지금 편집기 내용을 보낸다)
  // 렌더러(leaf.js)에 LeafRender API 가 없으면(옛 버전) leaf.js 를 다시 실행하고 줄은 비율로 근사한다.
  var LEAF = window.LEAF;
  if (!LEAF || !LEAF.preview) return;

  function api() { return window.LeafRender && typeof window.LeafRender.update === 'function' ? window.LeafRender : null; }

  var rerunning = false, queued = null;
  function fallbackUpdate(source, line) {
    // LeafRender 가 없을 때: LEAF.source 를 바꾸고 leaf.js 를 다시 실행한다.
    if (rerunning) { queued = { source: source, line: line }; return; }
    var cur = document.querySelector('script[src$="/leaf.js"]');
    if (!cur) return;
    rerunning = true;
    var y = window.scrollY;
    LEAF.source = source;
    var s = document.createElement('script');
    s.src = cur.src.split('?')[0] + '?_=' + Date.now();
    s.onload = s.onerror = function () {
      cur.remove();
      window.scrollTo(0, y);
      if (line != null) scrollLine(line);
      rerunning = false;
      if (queued) { var q = queued; queued = null; fallbackUpdate(q.source, q.line); }
    };
    document.body.appendChild(s);
  }

  function scrollLine(line) {
    // 편집기가 맨 아래면(마지막 줄) 미리보기도 맨 아래로
    var lines = String(LEAF.source || '').split('\n').length;
    if (lines > 1 && line >= lines - 1) { window.scrollTo(0, document.documentElement.scrollHeight); return; }
    var r = api();
    if (r && typeof r.scrollToLine === 'function') { r.scrollToLine(line); return; }
    // 근사: 전체 줄 수 대비 비율
    var total = String(LEAF.source || '').split('\n').length;
    var max = document.documentElement.scrollHeight - window.innerHeight;
    window.scrollTo(0, total > 1 ? max * Math.min(1, line / (total - 1)) : 0);
  }

  window.addEventListener('message', function (e) {
    if (e.source !== parent) return;
    var d = e.data;
    if (!d || typeof d !== 'object') return;
    if (d.leaf === 'preview-update' && typeof d.source === 'string') {
      var r = api();
      if (r) {
        LEAF.source = d.source;
        r.update(d.source);
        if (d.line != null) scrollLine(d.line);
      } else fallbackUpdate(d.source, d.line);
    } else if (d.leaf === 'preview-line' && typeof d.line === 'number') {
      scrollLine(d.line);
    }
  });

  function ready() { parent.postMessage({ leaf: 'preview-ready' }, '*'); }
  if (!window.LeafRender || window.LeafRender.ready) ready();
  else document.addEventListener('leaf-ready', ready, { once: true });
})();
