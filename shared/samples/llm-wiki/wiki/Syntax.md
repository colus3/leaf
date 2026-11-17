---
title: 문법 총정리
tags: [sample, syntax]
status: draft
related: [Transformer, Attention]
---

# 문법 총정리

렌더러가 지원하는 문법을 한 문서에 모았습니다. 홈: [[index]]

## 링크와 임베드

- 기본: [[Transformer]], 별칭: [[Transformer|트랜스포머]]
- 헤딩: [[Attention#Scaled Dot-Product]], 같은 문서 헤딩: [[#표와 목록]]
- 없는 문서: [[아직 없음]]
- 이미지 임베드(너비 지정): ![[leaf.svg|80]]
- 일반 링크: [log](../log.md), [외부](https://example.com)

## Callout

> [!note] 노트
> 기본 callout입니다. **굵게**, `코드`, [[index|링크]]도 됩니다.

> [!tip]+ 펼쳐진 팁
> `+`는 기본 열림입니다.

> [!warning]- 접힌 경고
> `-`는 기본 닫힘입니다.

> [!danger] 위험
> 바깥 callout 안에 중첩할 수 있습니다.
> > [!example] 중첩 예시
> > 안쪽 callout입니다.

> [!question]
> 제목을 생략하면 타입 이름(Question)이 제목이 됩니다.

> [!quote]
> 일반 인용처럼 쓰는 quote 타입입니다.

> 그냥 인용문은 callout이 아닙니다.

## 표와 목록

| 문법 | 예 | 정렬 |
|:---|:---:|---:|
| 위키링크 | [[Transformer]] | 1 |
| 수식 | $E=mc^2$ | 22 |
| 코드 | `a \| b` | 333 |

1. 순서 목록
   - 중첩 목록
   - [x] 완료한 일
   - [ ] 할 일
2. ==형광펜==과 ~~취소선~~, 각주[^a]와 두 번째 각주[^b]

[^a]: 각주 본문입니다.
[^b]: 여러 줄 각주도 됩니다.

## 코드

```ts
interface Doc { path: string; links: string[] }
const home = (docs: Doc[]) => docs.find(d => d.path.endsWith('index.md'));
```

```rust
fn main() {
    println!("안녕, leaf");
}
```

```json
{ "name": "leaf", "tags": ["wiki", "git"] }
```

```
언어 표시가 없는 코드 블록
```

## HTML

마크다운 안의 HTML도 그대로 동작합니다: <kbd>Cmd</kbd> + <kbd>K</kbd>, H<sub>2</sub>O, <mark>mark</mark>.

<details><summary>details 펼치기</summary>

접힌 내용 안에서도 **markdown**이 렌더링됩니다.

</details>

<div id="html-demo" style="padding:12px;border:1px solid currentColor;border-radius:8px">
  스크립트 실행 확인: <b id="html-demo-out">실행 전</b>
</div>
<script>document.getElementById('html-demo-out').textContent = '스크립트 실행됨';</script>

## 수식과 다이어그램

$$
\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}
$$

```mermaid
sequenceDiagram
  사용자->>Leaf: 문서 열기
  Leaf->>git: pull
  git-->>Leaf: 최신 문서
```
