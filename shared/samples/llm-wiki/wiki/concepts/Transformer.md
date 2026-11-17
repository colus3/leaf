---
title: Transformer
aliases: [트랜스포머]
sources: ["Vaswani et al., 2017"]
---

# Transformer

Transformer는 [[Attention]]만으로 시퀀스를 처리하는 구조입니다.[^1]

```mermaid
graph LR
  A[입력 임베딩] --> B[Multi-Head Attention]
  B --> C[Feed Forward]
  C --> D[출력]
```

## 위치 인코딩

$$
PE_{(pos,2i)} = \sin\left(\frac{pos}{10000^{2i/d_{model}}}\right)
$$

인라인 수식 $d_k = 64$ 도 지원합니다.

## 구현 예시

```python
import torch.nn.functional as F

def attention(q, k, v):
    scores = q @ k.transpose(-2, -1) / k.size(-1) ** 0.5
    return F.softmax(scores, dim=-1) @ v
```

| 모델 | 레이어 | 파라미터 |
|---|---:|---:|
| base | 6 | 65M |
| big | 6 | 213M |

- [x] 개념 정리
- [ ] 실험 결과 추가

[^1]: Attention Is All You Need (2017).
