# Attention

[[Transformer]]의 핵심 연산입니다. 홈으로: [[index]]

## Scaled Dot-Product

\[
\mathrm{Attention}(Q,K,V) = \mathrm{softmax}\left(\frac{QK^\top}{\sqrt{d_k}}\right)V
\]

> [!tip] 왜 $\sqrt{d_k}$ 로 나누나?
> 내적 값이 커져 softmax 기울기가 사라지는 것을 막기 위해서입니다.
