// 자동 생성: design/tokens/build.mjs. 직접 고치지 말고 tokens.json을 수정한다.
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
    /// 문서·본문 배경
    static let bg = Color(light: (0xFBFAF6, 1.00), dark: (0x1A1C19, 1.00))
    /// 표 헤더, 카드, 입력창 배경
    static let surface = Color(light: (0xF1EFE7, 1.00), dark: (0x23261F, 1.00))
    /// 사이드바 배경 (bg보다 한 단계 어둡게)
    static let sidebar = Color(light: (0xF3F1E9, 1.00), dark: (0x171916, 1.00))
    /// 본문 글자
    static let fg = Color(light: (0x22261F, 1.00), dark: (0xE4E6DF, 1.00))
    /// 보조 글자, 메타 정보
    static let muted = Color(light: (0x6B7266, 1.00), dark: (0x9AA195, 1.00))
    /// 구분선, 테두리
    static let border = Color(light: (0xE3E1D8, 1.00), dark: (0x33372F, 1.00))
    /// 링크, 선택, 주요 버튼
    static let accent = Color(light: (0x2F7D4A, 1.00), dark: (0x6CC68B, 1.00))
    /// 위키링크 배경, 태그, 선택된 행
    static let accentSoft = Color(light: (0x2F7D4A, 0.12), dark: (0x6CC68B, 0.14))
    /// accent 배경 위의 글자
    static let onAccent = Color(light: (0xFFFFFF, 1.00), dark: (0x10170F, 1.00))
    /// 행·버튼 hover
    static let hover = Color(light: (0x22261F, 0.06), dark: (0xE4E6DF, 0.08))
    /// 코드 배경
    static let codeBg = Color(light: (0xF3F1EA, 1.00), dark: (0x22251F, 1.00))
    /// 형광펜, 검색 결과 강조
    static let mark = Color(light: (0xF0C83C, 0.38), dark: (0xE0B428, 0.28))
    /// callout note/info
    static let blue = Color(light: (0x3B82C4, 1.00), dark: (0x3B82C4, 1.00))
    /// callout tip
    static let cyan = Color(light: (0x1A9AA0, 1.00), dark: (0x1A9AA0, 1.00))
    /// callout success, git 동기화 완료
    static let green = Color(light: (0x2F9A55, 1.00), dark: (0x2F9A55, 1.00))
    /// callout question, git 변경됨
    static let yellow = Color(light: (0xC79A12, 1.00), dark: (0xC79A12, 1.00))
    /// callout warning, git 충돌 위험
    static let orange = Color(light: (0xD9772B, 1.00), dark: (0xD9772B, 1.00))
    /// callout danger, git 오류·충돌
    static let red = Color(light: (0xD0473F, 1.00), dark: (0xD0473F, 1.00))
    /// callout example
    static let purple = Color(light: (0x8A5CC7, 1.00), dark: (0x8A5CC7, 1.00))
    /// callout quote, 비활성
    static let gray = Color(light: (0x8A8F86, 1.00), dark: (0x8A8F86, 1.00))
}

enum LeafSpace {
    static let xs: CGFloat = 4
    static let sm: CGFloat = 8
    static let md: CGFloat = 12
    static let lg: CGFloat = 16
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
    static let xxxl: CGFloat = 48
}

enum LeafRadius {
    static let sm: CGFloat = 4
    static let md: CGFloat = 6
    static let lg: CGFloat = 8
    static let xl: CGFloat = 12
    static let pill: CGFloat = 999
}

enum LeafSize {
    static let fontSizeBody: CGFloat = 17
    static let fontSizeBodyCompact: CGFloat = 16
    static let fontSizeUi: CGFloat = 14
    static let fontSizeSmall: CGFloat = 12
    static let lineBody: CGFloat = 1.75
    static let lineUI: CGFloat = 1.4
    static let measure: CGFloat = 672
    static let sidebarWidth: CGFloat = 260
    static let sidebarMin: CGFloat = 200
    static let sidebarMax: CGFloat = 400
    static let toolbarHeight: CGFloat = 44
    static let rowHeight: CGFloat = 28
    static let rowHeightTouch: CGFloat = 44
    static let tapTarget: CGFloat = 44
}
