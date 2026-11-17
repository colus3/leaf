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
})();
