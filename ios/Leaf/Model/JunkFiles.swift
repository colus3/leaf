import Foundation

/// 문서가 아닌 OS·Office 부산물 파일 규칙. 사이드바·검색에서 숨길 파일과 git에 새로 올리지 않을 파일을 한 곳에서 정한다.
/// core(Rust)도 같은 규칙을 쓴다.
///
/// - Office 잠금 파일: `~$표.xlsx` (Excel·PowerPoint·Word가 파일을 열 때 만든다)
/// - LibreOffice 잠금 파일: `.~lock.표.xlsx#`
/// - macOS `.DS_Store`, Windows `Thumbs.db`·`desktop.ini`
enum JunkFiles {
    /// Windows 파일 이름은 대소문자를 가리지 않으므로 소문자로 비교한다.
    private static let windowsNames: Set<String> = ["thumbs.db", "desktop.ini"]

    static func isOfficeLock(_ name: String) -> Bool {
        name.hasPrefix("~$")
    }

    static func isLibreOfficeLock(_ name: String) -> Bool {
        name.hasPrefix(".~lock.") && name.hasSuffix("#")
    }

    /// 사이드바 트리·검색에서 숨길 파일인가. `.`으로 시작하는 이름(숨김 파일)도 포함한다.
    static func isHiddenInVault(name: String) -> Bool {
        name.hasPrefix(".") || isOfficeLock(name) || windowsNames.contains(name.lowercased())
    }

    /// "모든 변경 커밋"에서 새로 스테이징하지 않고, 변경 개수에서 untracked로 세지 않을 파일인가.
    /// 이미 추적 중인 파일에는 적용하지 않는다(호출 쪽이 확인). `path`는 저장소 상대경로 또는 파일 이름.
    static func isUnstageable(path: String) -> Bool {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return isOfficeLock(name)
            || isLibreOfficeLock(name)
            || name == ".DS_Store"
            || windowsNames.contains(name.lowercased())
    }
}
