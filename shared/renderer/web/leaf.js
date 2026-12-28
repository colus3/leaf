// Leaf 렌더러: window.LEAF.source (markdown 또는 코드)를 #leaf-doc 에 렌더링한다.
(function () {
  'use strict';

  const LEAF = window.LEAF || { mode: 'markdown', source: '' };

  // 플랫폼별 URL 차이(Windows WebView2의 http://leaf.localhost/... 등)를 흡수하는 설정.
  // 앱이 window.LEAF 에 넣어 주면 그 값을 쓰고, 없으면 아래 기본값을 쓴다.
  //   LEAF.wikilinkBase : [[위키링크]]·![[임베드]]가 만드는 URL의 접두어 (기본 'leaf://wikilink/')
  //                       예) 경로 prefix 라우팅이면 '/wikilink/' 또는 'http://leaf.localhost/wikilink/'
  //   LEAF.appBase      : 번들 파일(vendor/mermaid 등)의 접두어 (기본: leaf.js 자신이 있는 디렉토리)
  // 이름 뒤에는 encodeURIComponent 한 문서 이름이 그대로 붙는다.
  const WIKILINK_BASE = LEAF.wikilinkBase || 'leaf://wikilink/';
  const APP_BASE = (LEAF.appBase ||
    (document.currentScript && document.currentScript.src
      ? document.currentScript.src.replace(/[^/]*$/, '')
      : 'leaf://app/')).replace(/\/?$/, '/');
  const root = document.getElementById('leaf-doc');
  // 미리보기 모드: 편집기 옆에서 입력마다 LeafRender.update 로 다시 그린다. 문서 안 <script>는 실행하지 않는다.
  const PREVIEW = LEAF.preview === true;

  function escapeHTML(text) {
    return String(text)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  // 헤딩 id 규칙. [[문서#헤딩]] 링크도 같은 함수로 만들기 때문에 서로 맞물린다.
  function slugify(text) {
    return String(text).trim().toLowerCase()
      .replace(/\s+/g, '-')
      .replace(/[^\p{L}\p{N}\-_]/gu, '');
  }

  function splitOnce(text, sep) {
    const i = text.indexOf(sep);
    return i < 0 ? [text, ''] : [text.slice(0, i), text.slice(i + 1)];
  }

  // ---------------------------------------------------------------- [[위키링크]]

  const IMAGE_RE = /\.(png|jpe?g|gif|webp|svg|avif|heic|bmp)$/i;

  function wikilinkPlugin(md) {
    md.inline.ruler.before('link', 'wikilink', function (state, silent) {
      const src = state.src;
      let pos = state.pos;
      let embed = false;
      if (src.charCodeAt(pos) === 0x21 /* ! */) { embed = true; pos++; }
      if (src.charCodeAt(pos) !== 0x5B || src.charCodeAt(pos + 1) !== 0x5B) return false;
      const end = src.indexOf(']]', pos + 2);
      if (end < 0) return false;
      const inner = src.slice(pos + 2, end);
      if (!inner.trim() || inner.includes('\n') || inner.includes('[')) return false;

      if (!silent) {
        const [target, alias] = splitOnce(inner, '|');
        const [rawPage, heading] = splitOnce(target, '#');
        const page = rawPage.trim();
        const anchor = heading ? '#' + encodeURIComponent(slugify(heading)) : '';

        if (embed && IMAGE_RE.test(page)) {
          const width = /^\d+$/.test(alias.trim()) ? ` width="${alias.trim()}"` : '';
          const token = state.push('html_inline', '', 0);
          // 너비 48px 이하는 글줄 안 아이콘으로 인라인, 그보다 크거나 너비가 없으면 블록으로 보여준다.
          const small = width && Number(alias.trim()) <= 48;
          token.content = `<img class="leaf-embed${small ? ' leaf-embed-inline' : ''}" src="${WIKILINK_BASE}${encodeURIComponent(page)}" alt="${escapeHTML(page)}"${width}>`;
        } else {
          const href = page ? WIKILINK_BASE + encodeURIComponent(page) + anchor : anchor;
          const label = alias.trim() || (heading ? (page ? `${page} › ${heading}` : heading) : page);
          const open = state.push('link_open', 'a', 1);
          open.attrs = [['href', href], ['class', 'wikilink']];
          if (page) open.attrs.push(['data-page', page]);
          const text = state.push('text', '', 0);
          text.content = label;
          state.push('link_close', 'a', -1);
        }
      }
      state.pos = end + 2;
      return true;
    });
  }

  // ==형광펜== (Obsidian 문법) -> <mark>
  function markPlugin(md) {
    md.inline.ruler.before('emphasis', 'mark', function (state, silent) {
      const src = state.src, start = state.pos;
      if (src.charCodeAt(start) !== 0x3D || src.charCodeAt(start + 1) !== 0x3D) return false;
      if (src.charCodeAt(start + 2) === 0x3D || /\s/.test(src.charAt(start + 2))) return false;
      const end = src.indexOf('==', start + 2);
      if (end < 0 || /\s/.test(src.charAt(end - 1))) return false;
      if (!silent) {
        state.push('mark_open', 'mark', 1);
        const saveMax = state.posMax;
        state.pos = start + 2; state.posMax = end;
        state.md.inline.tokenize(state);
        state.posMax = saveMax;
        state.push('mark_close', 'mark', -1);
      }
      state.pos = end + 2;
      return true;
    });
  }

  // ---------------------------------------------------------------- frontmatter

  function splitFrontmatter(source) {
    const m = /^---\r?\n([\s\S]*?)\r?\n---[ \t]*(\r?\n|$)/.exec(source);
    return m ? { frontmatter: m[1], body: source.slice(m[0].length) } : { frontmatter: null, body: source };
  }

  // YAML 전체를 해석하진 않고, LLM 문서에 흔한 "키: 값" / "- 목록" 형태만 표로 보여준다.
  function renderFrontmatter(yaml) {
    const rows = [];
    let current = null;
    for (const line of yaml.split(/\r?\n/)) {
      const kv = /^([^\s#:][^:]*):\s*(.*)$/.exec(line);
      const item = /^\s+-\s+(.*)$/.exec(line);
      if (kv) {
        current = { key: kv[1].trim(), values: [] };
        const value = kv[2].trim();
        if (value) {
          const list = /^\[(.*)\]$/.exec(value);
          current.values = list
            ? (list[1].match(/"[^"]*"|'[^']*'|[^,]+/g) || []).map(v => v.trim()).filter(Boolean)
            : [value];
        }
        rows.push(current);
      } else if (item && current) {
        current.values.push(item[1].trim());
      }
    }
    if (!rows.length) return `<pre class="leaf-frontmatter-raw">${escapeHTML(yaml)}</pre>`;

    const unquote = v => v.replace(/^(['"])(.*)\1$/, '$2');
    const body = rows.map(({ key, values }) => {
      const isTags = /^(tags?|aliases|categories)$/i.test(key);
      const cells = values.map(v => isTags
        ? `<span class="leaf-tag">${escapeHTML(unquote(v))}</span>`
        : escapeHTML(unquote(v))).join(isTags ? ' ' : ', ');
      return `<tr><th>${escapeHTML(key)}</th><td>${cells}</td></tr>`;
    }).join('');
    return `<table class="leaf-frontmatter">${body}</table>`;
  }

  // ---------------------------------------------------------------- callout (> [!note])

  const CALLOUT_COLORS = {
    note: 'blue', info: 'blue', todo: 'blue',
    abstract: 'cyan', summary: 'cyan', tldr: 'cyan', tip: 'cyan', hint: 'cyan', important: 'purple',
    success: 'green', check: 'green', done: 'green',
    question: 'yellow', help: 'yellow', faq: 'yellow',
    warning: 'orange', caution: 'orange', attention: 'orange',
    failure: 'red', fail: 'red', missing: 'red', danger: 'red', error: 'red', bug: 'red',
    example: 'purple', quote: 'gray', cite: 'gray',
  };

  function renderCallouts(container) {
    container.querySelectorAll('blockquote').forEach(bq => {
      const p = bq.firstElementChild;
      if (!p || p.tagName !== 'P') return;
      const m = /^\[!([A-Za-z-]+)\]([+-]?)[ \t]*([^\n]*)\n?/.exec(p.innerHTML);
      if (!m) return;

      const type = m[1].toLowerCase();
      const fold = m[2];
      p.innerHTML = p.innerHTML.slice(m[0].length);
      if (!p.innerHTML.trim()) p.remove();

      const box = document.createElement(fold ? 'details' : 'div');
      box.className = `callout callout-${CALLOUT_COLORS[type] || 'blue'}`;
      box.dataset.callout = type;
      if (fold === '+') box.open = true;
      if (bq.hasAttribute('data-source-line')) box.setAttribute('data-source-line', bq.getAttribute('data-source-line'));

      const title = document.createElement(fold ? 'summary' : 'div');
      title.className = 'callout-title';
      title.innerHTML = m[3] || type.charAt(0).toUpperCase() + type.slice(1);

      const body = document.createElement('div');
      body.className = 'callout-body';
      while (bq.firstChild) body.appendChild(bq.firstChild);

      box.append(title, body);
      bq.replaceWith(box);
    });
  }

  // ---------------------------------------------------------------- 후처리

  function assignHeadingIds(container) {
    const seen = new Map();
    container.querySelectorAll('h1, h2, h3, h4, h5, h6').forEach(h => {
      if (h.id) return;
      const base = slugify(h.textContent) || 'section';
      const n = seen.get(base) || 0;
      seen.set(base, n + 1);
      h.id = n ? `${base}-${n}` : base;
    });
  }

  // mermaid는 3MB 이상이라 필요한 문서에서만, 한 번만 불러온다.
  let mermaidLoading = null;
  function loadMermaid() {
    if (!mermaidLoading) {
      mermaidLoading = new Promise((resolve, reject) => {
        const script = document.createElement('script');
        script.src = APP_BASE + 'vendor/mermaid.min.js';
        script.onload = () => {
          window.mermaid.initialize({ startOnLoad: false, theme: liveMermaidTheme(), securityLevel: 'strict' });
          resolve(window.mermaid);
        };
        script.onerror = reject;
        document.head.appendChild(script);
      });
    }
    return mermaidLoading;
  }

  // 화면 다이어그램의 테마 ('dark' | 'default'). loadMermaid 의 initialize 와 같은 규칙.
  function liveMermaidTheme() {
    const forced = document.documentElement.dataset.theme;
    const dark = forced ? forced === 'dark' : window.matchMedia('(prefers-color-scheme: dark)').matches;
    return dark ? 'dark' : 'default';
  }

  // 지정한 테마로 다이어그램 하나를 SVG 문자열로 그린다 (인쇄용 밝은 판, 내보내기용 라이트/다크 두 벌).
  // 전역 initialize 를 바꾸지 않도록 원문 앞에 init 지시문을 넣는다. 문서가 직접 쓴 지시문은 뒤에 와서 우선한다.
  const mermaidThemed = new Map();
  let mermaidSeq = 0;
  function mermaidSvg(source, theme) {
    const key = theme + '\u0000' + source;
    if (!mermaidThemed.has(key)) {
      const directive = `%%{init: {"theme": "${theme}"}}%%\n`;
      const fm = /^\s*---\r?\n[\s\S]*?\r?\n---[ \t]*\r?\n/.exec(source);   // mermaid frontmatter 는 맨 앞이어야 한다
      const text = fm ? fm[0] + directive + source.slice(fm[0].length) : directive + source;
      mermaidThemed.set(key, loadMermaid()
        .then(mermaid => {
          const id = `leaf-mermaid-${theme}-${++mermaidSeq}`;
          return mermaid.render(id, text).then(r => uniqueSvgIds(r.svg, id));
        })
        .catch(() => { mermaidThemed.delete(key); return null; }));
    }
    return mermaidThemed.get(key);
  }

  // mermaid 는 화살표 marker 등에 'arrowhead' 같은 고정 id 를 쓴다. 한 문서에 SVG 가 여러 개면(라이트·다크 두 벌)
  // url(#arrowhead) 가 숨겨진(display:none) 쪽을 가리켜 화살표가 사라지므로 SVG 마다 id 에 접두어를 붙인다.
  function uniqueSvgIds(svg, prefix) {
    const ids = new Set();
    svg.replace(/\sid="([^"]+)"/g, (_, id) => { ids.add(id); return _; });
    for (const id of ids) {
      if (id.startsWith(prefix)) continue;
      const esc = id.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      const renamed = `${prefix}-${id}`;
      svg = svg.replace(new RegExp(`(\\sid=")${esc}"`, 'g'), `$1${renamed}"`)
        .replace(new RegExp(`#${esc}(?![\\w-])`, 'g'), `#${renamed}`);   // url(#…), href="#…", CSS 선택자
    }
    return svg;
  }

  // 미리보기에서 입력할 때마다 같은 다이어그램을 다시 그리지 않도록 원문 -> SVG 를 기억한다.
  const mermaidCache = new Map();
  // 그려진 노드 -> 원문. 그린 뒤에는 textContent 가 SVG 가 되므로 따로 기억한다 (인쇄용 다시 그리기).
  const mermaidSources = new WeakMap();

  // 캐시에 있는 다이어그램은 바로 채운다. 그려야 할 게 남았으면 true.
  function applyMermaidCache(container) {
    let pending = false;
    container.querySelectorAll('pre.mermaid:not([data-processed])').forEach(node => {
      const svg = mermaidCache.get(node.textContent);
      if (svg !== undefined) {
        mermaidSources.set(node, node.textContent);
        node.innerHTML = svg;
        node.setAttribute('data-processed', 'true');
      }
      else pending = true;
    });
    return pending;
  }

  // 그리기 작업을 차례로 이어 붙인다. 인쇄·내보내기는 이 체인이 끝나길 기다린다.
  let mermaidJob = Promise.resolve();
  function renderMermaid(container) {
    if (!applyMermaidCache(container)) return mermaidJob;
    mermaidJob = mermaidJob.then(() => drawMermaid(container));
    return mermaidJob;
  }
  function drawMermaid(container) {
    return loadMermaid().then(mermaid => {
      if (!container.isConnected) return;
      const nodes = Array.from(container.querySelectorAll('pre.mermaid:not([data-processed])'));
      if (!nodes.length) return;
      const sources = nodes.map(n => n.textContent);
      nodes.forEach((n, i) => mermaidSources.set(n, sources[i]));
      return mermaid.run({ nodes }).catch(() => {}).then(() => {
        nodes.forEach((n, i) => {
          if (n.isConnected && n.querySelector('svg')) mermaidCache.set(sources[i], n.innerHTML);
        });
      });
    }).catch(() => {});
  }

  // 존재하지 않는 문서로 가는 위키링크에 .missing 을 붙인다.
  // 앱이 볼트의 파일 목록을 LEAF.pages(상대경로 배열, 확장자 포함 가능)로 주거나
  // LEAF.exists(name) -> boolean 함수를 주면 동작하고, 둘 다 없으면 아무것도 하지 않는다.
  // pages·aliases 로 만든 조회 함수. 미리보기는 입력마다 부르므로 목록이 바뀔 때만 다시 만든다.
  let existsCache = null;   // { pages, aliases, fn }
  function markMissingLinks(container) {
    // 규칙은 core/README.md 의 "위키링크" 절과 같다 (바꿀 때는 둘을 같이 고친다).
    // 키 = '#헤딩' 제거 -> 앞뒤 공백, 앞쪽 './' '/' 제거 -> NFC -> 소문자.
    const key = n => {
      let k = String(n).split('#')[0].trim();
      while (/^(\.\/|\/)/.test(k)) k = k.replace(/^(\.\/|\/)/, '').trim();
      return k.normalize('NFC').toLowerCase();
    };
    const isMarkdown = p => /\.(md|markdown)$/i.test(p);
    let exists = typeof LEAF.exists === 'function' ? LEAF.exists : null;
    if (!exists && existsCache && existsCache.pages === LEAF.pages && existsCache.aliases === LEAF.aliases) {
      exists = existsCache.fn;
    }
    if (!exists && (Array.isArray(LEAF.pages) || Array.isArray(LEAF.aliases))) {
      const set = new Set();
      // frontmatter aliases: 접미사·확장자 변형 없이 정규화한 별칭 그대로가 키 (core 규칙)
      for (const alias of LEAF.aliases || []) set.add(key(alias));
      for (const file of LEAF.pages || []) {
        const full = key(file);
        const parts = full.split('/');
        for (let i = 0; i < parts.length; i++) {      // 경로의 모든 접미사 (/ 경계)
          const suffix = parts.slice(i).join('/');
          set.add(suffix);
          // markdown 만 확장자 없는 형태도 키. 그 밖의 파일은 확장자를 써야 한다.
          if (isMarkdown(suffix)) set.add(suffix.replace(/\.(md|markdown)$/, ''));
        }
      }
      // 조회: 키, 없으면 키 + '.md'
      exists = name => { const k = key(name); return set.has(k) || set.has(k + '.md'); };
      existsCache = { pages: LEAF.pages, aliases: LEAF.aliases, fn: exists };
    }
    if (!exists) return;
    container.querySelectorAll('a.wikilink[data-page]').forEach(a => {
      let ok = true;
      try { ok = !!exists(a.dataset.page); } catch (_) {}
      a.classList.toggle('missing', !ok);
    });
  }

  // innerHTML 로 넣은 <script>는 실행되지 않으므로 새 요소로 바꿔 치워 실행시킨다.
  // 문서 순서를 지키기 위해 하나씩 차례로 처리하고, 외부 src 는 로드가 끝난 뒤 다음으로 넘어간다.
  function activateScripts(container) {
    const scripts = Array.from(container.querySelectorAll('script'));
    (function next(i) {
      if (i >= scripts.length) return;
      const old = scripts[i];
      const fresh = document.createElement('script');
      for (const attr of old.attributes) fresh.setAttribute(attr.name, attr.value);
      fresh.async = false;
      fresh.textContent = old.textContent;
      if (old.src) {
        fresh.onload = fresh.onerror = () => next(i + 1);
        old.replaceWith(fresh);
      } else {
        old.replaceWith(fresh);   // 인라인은 삽입 즉시 동기 실행된다
        next(i + 1);
      }
    })(0);
  }

  function scrollToHash() {
    if (!location.hash) return;
    const id = decodeURIComponent(location.hash.slice(1));
    const target = document.getElementById(id) || document.getElementById(slugify(id));
    if (target) target.scrollIntoView();
  }

  function highlight(code, lang) {
    if (window.hljs && lang && hljs.getLanguage(lang)) {
      try { return hljs.highlight(code, { language: lang, ignoreIllegals: true }).value; } catch (_) {}
    }
    return '';
  }

  // ---------------------------------------------------------------- 렌더링

  // markdown-it 인스턴스는 한 번만 만들어 재사용한다 (미리보기에서 입력마다 render 를 부르기 때문).
  let mdInstance = null;
  function markdown() {
    if (mdInstance) return mdInstance;
    const md = window.markdownit({ html: true, linkify: true, typographer: false, highlight });
    md.use(wikilinkPlugin);
    md.use(markPlugin);
    if (window.markdownitFootnote) md.use(window.markdownitFootnote);
    if (window.markdownitTaskLists) md.use(window.markdownitTaskLists, { enabled: false });
    if (window.texmath && window.katex) {
      md.use(window.texmath, {
        engine: window.katex,
        delimiters: ['dollars', 'brackets'],
        katexOptions: { throwOnError: false },
      });
    }

    // 원문 줄 번호(0부터, frontmatter 포함)를 블록 요소의 data-source-line 에 단다. scrollToLine 이 쓴다.
    // env.lineOffset = 본문 앞 frontmatter 줄 수.
    md.core.ruler.push('leaf_source_line', state => {
      const offset = (state.env && state.env.lineOffset) || 0;
      for (const token of state.tokens) {
        if (token.map && token.nesting !== -1 && token.type !== 'inline') {
          token.attrSet('data-source-line', String(token.map[0] + offset));
        }
      }
    });

    const defaultFence = md.renderer.rules.fence;
    md.renderer.rules.fence = function (tokens, idx, options, env, self) {
      const token = tokens[idx];
      const lang = token.info.trim().split(/\s+/)[0];
      const line = token.attrGet('data-source-line');
      const lineAttr = line !== null ? ` data-source-line="${line}"` : '';
      if (lang === 'mermaid') return `<pre class="mermaid"${lineAttr}>${escapeHTML(token.content)}</pre>`;
      // 기본 fence 는 attrs 를 <code> 에 단다. 바깥 <pre> 에도 붙여 블록 단위로 찾을 수 있게 한다.
      return defaultFence(tokens, idx, options, env, self).replace(/^<pre>/, `<pre${lineAttr}>`);
    };

    // html_block 은 attrs 를 렌더링하지 않으므로 최상위에 한해 앞에 숨은 표식을 둔다.
    // (callout·목록 안에는 넣지 않는다: :first-child 같은 선택자에 끼어들지 않도록)
    const defaultHtmlBlock = md.renderer.rules.html_block;
    md.renderer.rules.html_block = function (tokens, idx, options, env, self) {
      const line = tokens[idx].attrGet('data-source-line');
      const html = defaultHtmlBlock(tokens, idx, options, env, self);
      return line !== null && tokens[idx].level === 0 ? `<leaf-line data-source-line="${line}" hidden></leaf-line>` + html : html;
    };

    mdInstance = md;
    return md;
  }

  function countLines(text) {
    let n = 0;
    for (let i = 0; i < text.length; i++) if (text.charCodeAt(i) === 10) n++;
    return n;
  }

  // target: 그릴 요소(기본 #leaf-doc). scripts: 'run'(실행) | 'remove'(제거) | 'keep'(그대로 둠, 내보내기용)
  function renderMarkdown(source, target, scripts) {
    target = target || root;
    scripts = scripts || (PREVIEW ? 'remove' : 'run');
    const md = markdown();
    const { frontmatter, body } = splitFrontmatter(source);
    // body 앞(frontmatter 와 닫는 ---)의 줄 수. body 는 그 다음 줄에서 시작한다.
    const lineOffset = countLines(source.slice(0, source.length - body.length));
    const fm = frontmatter ? renderFrontmatter(frontmatter).replace(/^<(table|pre) /, '<$1 data-source-line="0" ') : '';
    target.innerHTML = fm + md.render(body, { lineOffset });
    target.querySelectorAll('pre > code').forEach(code => code.classList.add('hljs'));

    renderCallouts(target);
    assignHeadingIds(target);
    markMissingLinks(target);
    // mermaid 는 호출한 쪽이 그린다 (처음엔 바로, update 는 디바운스).
    if (scripts === 'remove') {
      // 미리보기는 입력마다 다시 그리므로 문서 안 스크립트를 실행하지 않는다 (나머지 HTML 은 그대로).
      target.querySelectorAll('script').forEach(s => s.remove());
    } else if (scripts === 'run') {
      activateScripts(target);
    }
  }

  function renderCode(source, lang, target) {
    target = target || root;
    const highlighted = highlight(source, lang) || escapeHTML(source);
    target.classList.add('leaf-code');
    target.innerHTML = `<pre><code class="hljs">${highlighted}</code></pre>`;
  }

  function renderError(error, source) {
    root.innerHTML = `<div class="callout callout-red"><div class="callout-title">렌더링 오류</div>` +
      `<div class="callout-body"><pre>${escapeHTML(error && error.stack || error)}</pre></div></div>` +
      `<pre>${escapeHTML(source)}</pre>`;
  }

  try {
    if (LEAF.mode === 'code') renderCode(LEAF.source, LEAF.language);
    else renderMarkdown(LEAF.source);
  } catch (error) {
    renderError(error, LEAF.source);
  }
  if (LEAF.mode !== 'code') renderMermaid(root);
  scrollToHash();
  window.addEventListener('hashchange', scrollToHash);

  // ---------------------------------------------------------------- 앱용 API (window.LeafRender)
  // 미리보기(LEAF.preview === true)에서 앱이 페이지를 다시 로드하지 않고 렌더링만 갱신할 때 쓴다.
  // 일반 보기에서도 존재하며 동작한다.

  const scroller = () => document.scrollingElement || document.documentElement;
  let mermaidTimer = null;

  const LeafRender = window.LeafRender || {};
  LeafRender.update = function (source) {
    source = source == null ? '' : String(source);
    LEAF.source = source;
    const el = scroller();
    const top = el.scrollTop, left = el.scrollLeft;
    try {
      if (LEAF.mode === 'code') renderCode(source, LEAF.language);
      else renderMarkdown(source);
    } catch (error) {
      renderError(error, source);
    }
    el.scrollTop = top;
    el.scrollLeft = left;
    if (LEAF.mode !== 'code') {
      // 캐시에 있는 다이어그램은 바로 채우고, 새로 그릴 것만 마지막 입력 후 400ms 뒤에 그린다.
      clearTimeout(mermaidTimer);
      if (applyMermaidCache(root)) mermaidTimer = setTimeout(() => renderMermaid(root), 400);
    }
  };

  // 원문 줄 번호(0부터, frontmatter 포함)에 해당하는 블록이 보이게 즉시 스크롤한다.
  // 그 줄에서 시작하는 블록이 없으면 그 줄 이전에서 가장 가까운 블록으로 간다.
  LeafRender.scrollToLine = function (line) {
    line = Number(line) || 0;
    let best = null, bestLine = -1;
    for (const el of root.querySelectorAll('[data-source-line]')) {
      const n = Number(el.getAttribute('data-source-line'));
      if (n <= line && n > bestLine) { best = el; bestLine = n; }   // 같은 줄이면 먼저 나온(바깥) 요소
    }
    const el = scroller();
    if (!best || bestLine === 0) { el.scrollTop = 0; return; }   // 첫 블록·frontmatter 는 맨 위
    if (best.hidden) best = best.nextElementSibling || best.parentElement;   // html_block 표식
    if (!best) return;
    // scrollIntoView 의 behavior 는 CSS scroll-behavior 영향을 받으므로 직접 계산해 즉시 옮긴다.
    const margin = 16;
    el.scrollTop = Math.max(0, el.scrollTop + best.getBoundingClientRect().top - margin);
  };

  // 없는 위키링크 판정용 목록 갱신. LEAF.pages 와 같은 형식이며, 즉시 현재 문서에 다시 적용한다.
  LeafRender.setPages = function (pages, aliases) {
    LEAF.pages = Array.isArray(pages) ? pages : [];
    if (Array.isArray(aliases)) LEAF.aliases = aliases;
    markMissingLinks(root);
  };

  // ---------------------------------------------------------------- 내보내기·인쇄 (exportHTML, print)
  // exportHTML: 지금 문서를 네트워크 없이 열리는 HTML 파일 하나로 만든다.
  // print: 지연 렌더(Mermaid·이미지·글꼴)가 끝난 뒤 window.print().

  // 이미지·이미지 이름에서 MIME 을 추정한다 (스킴 핸들러가 octet-stream 을 줄 때, SVG 는 type 이 맞아야 보인다).
  const MIME_BY_EXT = { png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg', gif: 'image/gif', webp: 'image/webp',
    svg: 'image/svg+xml', avif: 'image/avif', bmp: 'image/bmp', woff2: 'font/woff2' };
  function mimeOf(url) {
    const m = /\.([a-z0-9]+)(?:[?#]|$)/i.exec(decodeURIComponent(String(url)));
    return m ? MIME_BY_EXT[m[1].toLowerCase()] : undefined;
  }

  // 번들 파일의 절대 URL (APP_BASE 가 '/app/' 같은 상대경로일 수 있다)
  const appURL = file => new URL(APP_BASE + file, location.href).href;

  function blobToDataURL(blob) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result);
      reader.onerror = () => reject(reader.error);
      reader.readAsDataURL(blob);
    });
  }

  // 실패하면 null. 이름으로 안 MIME 이 있고 응답 type 이 비었거나 다르면(이미지·글꼴) 그 MIME 으로 바꾼다.
  function fetchDataURL(url) {
    return fetch(url).then(r => { if (!r.ok) throw new Error(r.status); return r.blob(); }).then(blob => {
      const guess = mimeOf(url);
      if (guess && blob.type.split(';')[0] !== guess) blob = new Blob([blob], { type: guess });
      return blobToDataURL(blob);
    }).catch(() => null);
  }

  // 텍스트(CSS·스크립트). fetch 가 안 되면 이미 로드된 스타일시트의 규칙으로 대신한다.
  function fetchText(url) {
    return fetch(url).then(r => { if (!r.ok) throw new Error(r.status); return r.text(); }).catch(() => {
      for (const sheet of Array.from(document.styleSheets)) {
        if (sheet.href !== url) continue;
        try { return Array.from(sheet.cssRules).map(r => r.cssText).join('\n'); } catch (_) {}
      }
      return null;
    });
  }

  function isInternalURL(raw) {
    const value = String(raw || '').trim();
    if (!value || value.startsWith('#')) return false;
    if (value.startsWith(WIKILINK_BASE)) return true;
    let url;
    try { url = new URL(value, location.href); } catch (_) { return false; }
    if (url.protocol === 'leaf:' || url.protocol === 'file:') return true;
    if (url.protocol !== 'http:' && url.protocol !== 'https:') return false;   // mailto:, tel:, data: ...
    return location.origin !== 'null' && url.origin === location.origin;      // 앱 origin(/vault/, /wikilink/, 상대경로)
  }

  // 같은 문서를 가리키는 절대 URL(…/지금문서.md#x)이면 '#x', 아니면 null
  function sameDocumentAnchor(raw) {
    try {
      const url = new URL(raw, location.href);
      if (url.hash && url.href.split('#')[0] === location.href.split('#')[0]) return url.hash;
    } catch (_) {}
    return null;
  }

  // 화면에 실제로 쓰인 KaTeX 글꼴 "family|weight|style". 알 수 없으면 null (전부 넣는다).
  function usedKatexFonts() {
    if (!document.fonts || typeof document.fonts.forEach !== 'function') return null;
    const norm = w => ({ normal: '400', bold: '700' }[w] || String(w));
    const used = new Set();
    let seen = 0;
    document.fonts.forEach(face => {
      const family = String(face.family).replace(/["']/g, '').trim();
      if (!family.startsWith('KaTeX')) return;
      seen++;
      if (face.status === 'loaded') used.add(`${family}|${norm(face.weight)}|${face.style}`);
    });
    return seen && used.size ? used : null;
  }

  // KaTeX CSS 에서 쓰인 글꼴의 woff2 만 data: URL 로 넣는다.
  async function katexCSS() {
    const base = appURL('vendor/katex/katex.min.css');
    const css = await fetchText(base);
    if (!css) return '';
    const used = usedKatexFonts();
    const norm = w => ({ normal: '400', bold: '700' }[w] || w);
    const faces = css.match(/@font-face\s*\{[^}]*\}/g) || [];
    const replaced = await Promise.all(faces.map(async face => {
      const prop = name => ((new RegExp(name + '\\s*:\\s*([^;}]+)')).exec(face) || [])[1] || '';
      const family = prop('font-family').replace(/["']/g, '').trim();
      const key = `${family}|${norm(prop('font-weight').trim() || '400')}|${prop('font-style').trim() || 'normal'}`;
      if (used && !used.has(key)) return '';
      const woff2 = /url\(\s*["']?([^"')]+\.woff2)["']?\s*\)/.exec(face);
      if (!woff2) return face;
      const data = await fetchDataURL(new URL(woff2[1], base).href);
      return data ? face.replace(/src\s*:[^;}]*/, `src:url(${data}) format("woff2")`) : '';
    }));
    let i = 0;
    return css.replace(/@font-face\s*\{[^}]*\}/g, () => replaced[i++]);
  }

  // 인쇄·내보내기 전에 지연 렌더가 끝나길 기다린다: Mermaid(디바운스 포함), 글꼴, 이미지(최대 5초).
  async function settle() {
    if (LEAF.mode !== 'code') {
      if (mermaidTimer) { clearTimeout(mermaidTimer); mermaidTimer = null; }
      await renderMermaid(root);
    }
    if (document.fonts && document.fonts.ready) { try { await document.fonts.ready; } catch (_) {} }
    const images = Array.from(root.querySelectorAll('img')).filter(img => !img.complete);
    images.forEach(img => { if (img.loading === 'lazy') img.loading = 'eager'; });
    await Promise.race([
      Promise.all(images.map(img => new Promise(done => {
        img.addEventListener('load', done, { once: true });
        img.addEventListener('error', done, { once: true });
      }))),
      new Promise(done => setTimeout(done, 5000)),
    ]);
  }

  const DROP_ATTRS = ['data-source-line', 'data-page', 'data-processed'];
  const LINK_ONLY_ATTRS = /^(href|target|rel|download|ping|hreflang|type|referrerpolicy)$/i;

  async function buildExport(options) {
    await settle();
    // 원문을 별도 문서(스크립트·이미지가 동작하지 않는 inert 문서)에 다시 그린다.
    // 화면 DOM 은 문서 스크립트가 이미 바꿨을 수 있고(내보낸 파일에서 또 실행된다) 미리보기는 스크립트를 지웠기 때문.
    const doc = document.implementation.createHTMLDocument('');
    const article = doc.createElement('article');
    article.className = 'leaf-doc';
    if (LEAF.mode === 'code') renderCode(LEAF.source, LEAF.language, article);
    else renderMarkdown(LEAF.source, article, 'keep');

    // 앱 전용 표식 제거
    article.querySelectorAll('leaf-line').forEach(el => el.remove());
    for (const name of DROP_ATTRS) article.querySelectorAll(`[${name}]`).forEach(el => el.removeAttribute(name));
    article.querySelectorAll('.wikilink.missing').forEach(el => el.classList.remove('missing'));

    // 내부 링크: href 를 없애고 모양만 남긴다. 같은 문서 앵커·외부 링크는 그대로.
    article.querySelectorAll('a[href]').forEach(a => {
      const href = a.getAttribute('href');
      if (!isInternalURL(href)) return;
      const anchor = sameDocumentAnchor(href);
      if (anchor) { a.setAttribute('href', anchor); return; }
      const span = doc.createElement('span');
      for (const attr of Array.from(a.attributes)) if (!LINK_ONLY_ATTRS.test(attr.name)) span.setAttribute(attr.name, attr.value);
      if (!span.classList.contains('wikilink')) span.classList.add('leaf-link');
      while (a.firstChild) span.appendChild(a.firstChild);
      a.replaceWith(span);
    });
    article.querySelectorAll('area[href]').forEach(a => { if (isInternalURL(a.getAttribute('href'))) a.removeAttribute('href'); });

    const jobs = [];
    // 이미지 -> data: URL. 실패하면 원래 src 를 둔다.
    const dataURLs = new Map();
    const dataURL = url => { if (!dataURLs.has(url)) dataURLs.set(url, fetchDataURL(url)); return dataURLs.get(url); };
    article.querySelectorAll('img[src]').forEach(img => {
      const src = img.getAttribute('src');
      if (!isInternalURL(src)) return;
      if (img.hasAttribute('srcset')) img.removeAttribute('srcset');
      jobs.push(dataURL(new URL(src, location.href).href).then(data => { if (data) img.setAttribute('src', data); }));
    });
    // 문서 HTML 이 볼트 파일을 src 로 쓴 스크립트·스타일시트는 내용을 넣는다 (실패하면 그대로).
    article.querySelectorAll('script[src]').forEach(script => {
      const src = script.getAttribute('src');
      if (!isInternalURL(src)) return;
      jobs.push(fetchText(new URL(src, location.href).href).then(text => {
        if (text == null) return;
        script.removeAttribute('src');
        script.textContent = text.replace(/<\/(script)/gi, '<\\/$1');
      }));
    });
    article.querySelectorAll('link[rel~="stylesheet"][href]').forEach(link => {
      const href = link.getAttribute('href');
      if (!isInternalURL(href)) return;
      jobs.push(fetchText(new URL(href, location.href).href).then(text => {
        if (text == null) return;
        const style = doc.createElement('style');
        style.textContent = text;
        link.replaceWith(style);
      }));
    });
    // Mermaid: 라이트·다크 두 벌 SVG 를 넣고 CSS 가 고른다 (인쇄는 라이트). 못 그리면 화면 SVG, 그것도 없으면 원문.
    article.querySelectorAll('pre.mermaid').forEach(pre => {
      const source = pre.textContent;
      jobs.push(Promise.all([mermaidSvg(source, 'default'), mermaidSvg(source, 'dark')]).then(([light, dark]) => {
        if (light && dark) pre.innerHTML = `<span class="leaf-mermaid-light">${light}</span><span class="leaf-mermaid-dark">${dark}</span>`;
        else if (light || dark || mermaidCache.has(source)) pre.innerHTML = light || dark || mermaidCache.get(source);
      }));
    });

    // 순서는 앱 껍데기와 같다: KaTeX, highlight.js, leaf.css (leaf.css 가 hljs 의 pre 여백 등을 덮어쓴다)
    const styles = [article.querySelector('.katex') ? katexCSS() : ''];
    const hasCode = !!article.querySelector('pre code, code.hljs');
    styles.push(hasCode ? fetchText(appURL('vendor/hljs/github.css')) : '');
    styles.push(hasCode ? fetchText(appURL('vendor/hljs/github-dark.css'))
      .then(css => css ? `@media screen and (prefers-color-scheme: dark) {\n${css}\n}` : '') : '');
    styles.push(fetchText(appURL('leaf.css')));
    const css = await Promise.all(styles);
    await Promise.all(jobs);

    const h1 = article.querySelector('h1');
    const title = (options && options.title) || (h1 && h1.textContent.trim()) || 'Leaf 문서';
    const lang = document.documentElement.getAttribute('lang');
    return '<!doctype html>\n' +
      `<html${lang ? ` lang="${escapeHTML(lang)}"` : ''}>\n<head>\n<meta charset="utf-8">\n` +
      '<meta name="viewport" content="width=device-width, initial-scale=1">\n' +
      '<meta name="color-scheme" content="light dark">\n<meta name="generator" content="Leaf">\n' +
      `<title>${escapeHTML(title)}</title>\n` +
      css.filter(Boolean).map(text => `<style>\n${text.replace(/<\/(style)/gi, '<\\/$1')}\n</style>\n`).join('') +
      '</head>\n<body>\n' + article.outerHTML + '\n</body>\n</html>\n';
  }

  LeafRender.exportHTML = function (options) {
    return buildExport(options || {});
  };

  // 다크 화면에서 인쇄하면 Mermaid 를 밝은 테마로 바꿔 그렸다가 인쇄 뒤(afterprint 또는 finishPrint) 되돌린다.
  let printRestore = null;
  LeafRender.finishPrint = function () {
    if (printRestore) { const restore = printRestore; printRestore = null; restore(); }
  };
  LeafRender.preparePrint = async function () {
    await settle();
    LeafRender.finishPrint();
    if (LEAF.mode === 'code' || liveMermaidTheme() === 'default') return;
    const saved = [];
    await Promise.all(Array.from(root.querySelectorAll('pre.mermaid[data-processed]')).map(node => {
      const source = mermaidSources.get(node);
      if (source === undefined) return null;
      return mermaidSvg(source, 'default').then(svg => {
        if (svg && node.isConnected) { saved.push([node, node.innerHTML]); node.innerHTML = svg; }
      });
    }));
    if (saved.length) {
      printRestore = () => saved.forEach(([node, html]) => { if (node.isConnected) node.innerHTML = html; });
    }
  };
  LeafRender.print = async function () {
    await LeafRender.preparePrint();
    window.addEventListener('afterprint', () => LeafRender.finishPrint(), { once: true });
    window.print();
  };

  LeafRender.ready = true;
  window.LeafRender = LeafRender;
  try {
    const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.leafPreviewReady;
    if (handler) handler.postMessage(true);
  } catch (_) {}
  document.dispatchEvent(new Event('leaf-ready'));
})();
