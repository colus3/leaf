//! 사용자의 전역 git 설정(url.insteadOf 등)이 core 의 git 동작에 새어 들어오지 않는지 확인한다.
//! 전역 설정은 프로세스 단위라서 이 파일에는 테스트를 하나만 둔다.

use leaf_core::{git, ErrorKind};

/// 로컬 경로 → `file://` URL. Windows 는 `file:///C:/...` (구분자 `/`)여야 libgit2 가 받는다.
fn file_url(p: &std::path::Path) -> String {
    let s = p.display().to_string().replace('\\', "/");
    if s.starts_with('/') { format!("file://{s}") } else { format!("file:///{s}") }
}

#[test]
fn 전역_insteadof가_무시된다() {
    let tmp = tempfile::tempdir().unwrap();
    let origin = tmp.path().join("origin.git");
    // libgit2 는 첫 호출 때 설정 경로를 정하므로 git2 를 부르기 전에 HOME 을 바꾼다
    std::env::set_var("HOME", tmp.path());
    std::env::set_var("XDG_CONFIG_HOME", tmp.path().join("xdg"));
    git2::Repository::init_bare(&origin).unwrap();
    // HOME/.gitconfig 가 존재하지 않는 호스트를 로컬 저장소로 바꿔치기한다 (사용자 설정의 토큰 삽입과 같은 경로)
    std::fs::write(
        tmp.path().join(".gitconfig"),
        format!("[url \"{}/\"]\n\tinsteadOf = https://nonexistent.invalid/\n", file_url(tmp.path())),
    )
    .unwrap();
    let e = git::clone("https://nonexistent.invalid/origin.git", tmp.path().join("c"), None).unwrap_err();
    assert_eq!(e.kind, ErrorKind::Network, "전역 설정이 적용되면 성공해 버린다: {e}");
}
