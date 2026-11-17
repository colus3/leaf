// tokens.json -> tokens.css(desktop/web), LeafTokens.swift(ios) 생성.
// 사용: node design/tokens/build.mjs   (tokens.json을 고친 뒤 실행하고 결과물도 같이 커밋)
import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const dir = dirname(fileURLToPath(import.meta.url));
const t = JSON.parse(readFileSync(join(dir, 'tokens.json'), 'utf8'));
const kebab = s => s.replace(/[A-Z]/g, c => '-' + c.toLowerCase());
const colors = Object.entries(t.color);

// ---- CSS
const vars = mode => colors.map(([k, v]) => `  --leaf-${kebab(k)}: ${v[mode]};`).join('\n');
const fixed = [
  ...Object.entries(t.space).map(([k, v]) => `  --leaf-space-${kebab(k)}: ${v}px;`),
  ...Object.entries(t.radius).map(([k, v]) => `  --leaf-radius-${kebab(k)}: ${v}px;`),
  ...Object.entries(t.size).map(([k, v]) => `  --leaf-${kebab(k)}: ${/^(line)/.test(k) ? v : v + 'px'};`),
  `  --leaf-font-family-body: ${t.font.body};`,
  `  --leaf-font-family-mono: ${t.font.mono};`,
].join('\n');
const css = `/* 자동 생성: design/tokens/build.mjs. 직접 고치지 말고 tokens.json을 수정한다. */
:root {
${fixed}
${vars('light')}
  color-scheme: light dark;
}
@media (prefers-color-scheme: dark) {
  :root:not([data-theme="light"]) {
${vars('dark')}
  }
}
:root[data-theme="light"] { color-scheme: light; }
:root[data-theme="dark"] {
${vars('dark')}
  color-scheme: dark;
}
`;
writeFileSync(join(dir, 'tokens.css'), css);

// ---- Swift
const hex = h => {
  const x = h.slice(1);
  const rgb = parseInt(x.slice(0, 6), 16);
  const a = x.length === 8 ? parseInt(x.slice(6), 16) / 255 : 1;
  return `0x${rgb.toString(16).padStart(6, '0').toUpperCase()}, ${a.toFixed(2)}`;
};
const swiftCol = colors.map(([k, v]) =>
  `    /// ${v.doc}\n    static let ${k} = Color(light: (${hex(v.light)}), dark: (${hex(v.dark)}))`).join('\n');
const num = o => Object.entries(o).map(([k, v]) => `    static let ${k}: CGFloat = ${v}`).join('\n');
const swift = `// 자동 생성: design/tokens/build.mjs. 직접 고치지 말고 tokens.json을 수정한다.
// 사용: Text("hi").foregroundStyle(LeafColor.muted).padding(LeafSpace.lg)
import SwiftUI
import UIKit

private extension Color {
    /// (RGB 0xRRGGBB, alpha) 두 벌을 라이트/다크 동적 색으로 만든다.
    init(light: (UInt32, Double), dark: (UInt32, Double)) {
        self.init(uiColor: UIColor { trait in
            let (rgb, a) = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
                           blue: CGFloat(rgb & 0xFF) / 255, alpha: a)
        })
    }
}

enum LeafColor {
${swiftCol}
}

enum LeafSpace {
${num(t.space)}
}

enum LeafRadius {
${num(t.radius)}
}

enum LeafSize {
${num(t.size)}
}
`;
writeFileSync(join(dir, 'LeafTokens.swift'), swift);
console.log('tokens.css, LeafTokens.swift 생성');
