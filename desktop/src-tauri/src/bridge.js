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
  // ⌘N/Ctrl+N = 새 문서, ⌘S = 저장(편집 중일 때만 앱이 처리), ⌘\ = 편집 보기 전환,
  // ⌘⇧E = HTML로 저장
  document.addEventListener('keydown', function (e) {
    if (parent === window) return; // 인쇄 창(최상위)에서는 넘길 곳이 없다
    if (!(e.metaKey || e.ctrlKey) || e.altKey) return;
    var k = (e.key || '').toLowerCase();
    if (e.shiftKey) { if (k !== 'e') return; k = 'export-html'; }
    else if (k !== 'n' && k !== 's' && k !== '\\') return;
    e.preventDefault();
    parent.postMessage({ leaf: 'key', key: k }, '*');
  }, true);

  // ------------------------------------------------------------ 내보내기
  // 앱 → 문서: {leaf:'export-html', id, title?}
  // 문서 → 앱: {leaf:'export-html-result', id, html} 또는 {leaf:'export-html-result', id, error}
  // 렌더러가 다 그린 뒤(LeafRender.ready) LeafRender.exportHTML 을 부른다.
  function whenReady(fn) {
    var r = window.LeafRender;
    if (r && !r.ready) document.addEventListener('leaf-ready', function () { fn(); }, { once: true });
    else if (document.readyState === 'complete') fn();
    else window.addEventListener('load', function () { fn(); }, { once: true });
  }
  window.addEventListener('message', function (e) {
    if (e.source !== parent || parent === window) return;
    var d = e.data;
    if (!d || typeof d !== 'object' || d.leaf !== 'export-html') return;
    var reply = function (m) { m.leaf = 'export-html-result'; m.id = d.id; parent.postMessage(m, '*'); };
    whenReady(function () {
      var r = window.LeafRender;
      if (!r || typeof r.exportHTML !== 'function') { reply({ error: '이 문서는 HTML로 저장할 수 없습니다 (렌더러가 지원하지 않음)' }); return; }
      Promise.resolve()
        .then(function () { return r.exportHTML({ title: d.title }); })
        .then(function (html) { reply({ html: String(html) }); }, function (err) { reply({ error: String((err && err.message) || err) }); });
    });
  });

  // ------------------------------------------------------------ PDF로 저장 (?print, 앱이 띄운 보이지 않는 창)
  // 렌더가 끝나면(지연 렌더·Mermaid 밝은 테마: LeafRender.preparePrint) 앱에 /__print-ready 로 알린다.
  // 그러면 앱(export.rs)이 인쇄 대화상자 없이 이 페이지를 PDF 파일로 쓴다. 여기서는 window.print() 를 부르지 않는다.
  if (parent === window && /[?&]print(&|$)/.test(location.search)) {
    var signaled = false;
    var signal = function () {
      if (signaled) return;
      signaled = true;
      fetch(location.origin + '/__print-ready').catch(function () {});
    };
    whenReady(function () {
      var r = window.LeafRender;
      if (r && typeof r.preparePrint === 'function') {
        Promise.resolve().then(function () { return r.preparePrint(); }).then(signal, signal);
      } else setTimeout(signal, 500); // HTML 문서·옛 렌더러: 그린 뒤 잠깐 기다린다
    });
  }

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
