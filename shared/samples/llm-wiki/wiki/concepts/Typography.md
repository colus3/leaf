# 한글·영문 혼용 타이포그래피

읽기 확인용 문서입니다. 긴 문단에서 줄바꿈, 행간, 한영 혼용이 편한지 봅니다.

Transformer 아키텍처는 recurrent 구조 없이 self-attention만으로 sequence를 처리합니다. 2017년 논문 "Attention Is All You Need"가 발표된 뒤 BERT, GPT, T5 같은 모델이 줄줄이 나왔고, 지금은 LLM(Large Language Model)이라는 이름으로 거의 모든 NLP 작업의 기반이 되었습니다. 한 문단이 열 줄 가까이 이어져도 눈이 줄을 잃지 않아야 하고, `keep-all` 덕분에 어절 중간에서 끊기지 않아야 합니다.

매우 긴 토큰도 화면을 밀어내면 안 됩니다: https://example.com/a/very/long/path/that/keeps/going/and/going/and/going/without/any/break/opportunity?query=1234567890abcdef

숫자와 단위(예: 3.14 GB, 2026-11-17, 100%)가 문장 속에서 어색하지 않은지, `inline code`와 **굵은 글씨**, *기울임*이 한글과 섞여도 균형이 맞는지 확인하세요.

### 제목 레벨 비교

#### h4 제목
##### h5 제목
