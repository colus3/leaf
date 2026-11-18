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

  function renderMermaid(container) {
    const nodes = container.querySelectorAll('pre.mermaid');
    if (!nodes.length) return;
    // mermaid는 3MB 이상이라 필요한 문서에서만 불러온다.
    const script = document.createElement('script');
    script.src = APP_BASE + 'vendor/mermaid.min.js';
    script.onload = () => {
      const forced = document.documentElement.dataset.theme;
      const dark = forced ? forced === 'dark' : window.matchMedia('(prefers-color-scheme: dark)').matches;
      window.mermaid.initialize({ startOnLoad: false, theme: dark ? 'dark' : 'default', securityLevel: 'strict' });
      window.mermaid.run({ nodes });
    };
    document.head.appendChild(script);
  }

  // 존재하지 않는 문서로 가는 위키링크에 .missing 을 붙인다.
  // 앱이 볼트의 파일 목록을 LEAF.pages(상대경로 배열, 확장자 포함 가능)로 주거나
  // LEAF.exists(name) -> boolean 함수를 주면 동작하고, 둘 다 없으면 아무것도 하지 않는다.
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

  function renderMarkdown(source) {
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

    const defaultFence = md.renderer.rules.fence;
    md.renderer.rules.fence = function (tokens, idx, options, env, self) {
      const lang = tokens[idx].info.trim().split(/\s+/)[0];
      if (lang === 'mermaid') return `<pre class="mermaid">${escapeHTML(tokens[idx].content)}</pre>`;
      return defaultFence(tokens, idx, options, env, self);
    };

    const { frontmatter, body } = splitFrontmatter(source);
    root.innerHTML = (frontmatter ? renderFrontmatter(frontmatter) : '') + md.render(body);
    root.querySelectorAll('pre > code').forEach(code => code.classList.add('hljs'));

    renderCallouts(root);
    assignHeadingIds(root);
    markMissingLinks(root);
    renderMermaid(root);
    activateScripts(root);
  }

  function renderCode(source, lang) {
    const highlighted = highlight(source, lang) || escapeHTML(source);
    root.classList.add('leaf-code');
    root.innerHTML = `<pre><code class="hljs">${highlighted}</code></pre>`;
  }

  try {
    if (LEAF.mode === 'code') renderCode(LEAF.source, LEAF.language);
    else renderMarkdown(LEAF.source);
  } catch (error) {
    root.innerHTML = `<div class="callout callout-red"><div class="callout-title">렌더링 오류</div>` +
      `<div class="callout-body"><pre>${escapeHTML(error && error.stack || error)}</pre></div></div>` +
      `<pre>${escapeHTML(LEAF.source)}</pre>`;
  }
  scrollToHash();
  window.addEventListener('hashchange', scrollToHash);
})();
