//! 도움말과 셸 자동완성 스크립트.

pub const USAGE: &str = "leaf — markdown 볼트를 터미널에서 읽고 git 으로 동기화한다

사용법: leaf [-C 볼트경로] <명령> [인자]
  볼트: -C > LEAF_VAULT 환경변수 > leaf config vault 로 저장한 기본 볼트 > 현재 폴더

읽기
  ls [경로]                파일 트리
  read <문서>              문서 읽기 (이름 또는 경로, 위키링크 규칙)
  search <질의>            전체 검색
  links <문서>             나가는 링크와 백링크
  mcp                      볼트를 MCP 서버로 제공 (stdio, 읽기 전용)

만들기·옮기기 (커밋은 하지 않는다)
  new <경로 또는 이름>     새 문서 (.md 를 붙인다. --dir 폴더, --edit 로 $EDITOR 열기)
  mkdir <경로>             새 폴더
  mv <경로> <대상폴더>     파일·폴더 이동 (깨지는 링크를 고친다)
  export <문서> [-o 경로]  표준 markdown 으로 내보내기 (위키링크 → 일반 링크, 이미지 복사)

git
  status                   브랜치, 원격, ahead/behind, 변경 파일
  commit -m <메시지> [경로...]  변경 커밋 (경로가 없으면 전부)
  sync [-m <메시지>]       commit → pull → push 를 한 번에
  pull                     원격 변경 받기
  push                     현재 브랜치 보내기

git 서비스 연결 (선택 사항)
  connect <github|gitlab|bitbucket|git>   계정 연결
  connections              연결 목록 (별칭 accounts)
  disconnect <연결>        연결 해제 (별칭 logout)
  repo list | repo add <owner/name|URL> [경로]

설정·관리
  config [vault <경로> | author <이름> <이메일>]   기본 볼트·커밋 작성자
  update [--check] [--version <태그>]              새 버전으로 바꾸기
  completions <bash|zsh>   셸 자동완성 스크립트
  help [명령]              명령별 도움말
  --version                버전

환경변수: LEAF_VAULT, LEAF_CONFIG_DIR, LEAF_GIT_USER/LEAF_GIT_TOKEN, LEAF_NO_UPDATE_CHECK=1, NO_COLOR, PAGER";

pub const LS: &str = "사용법: leaf ls [경로]
볼트의 파일 트리를 보여 준다. 경로를 주면 맨 위 그 항목(폴더)만.";

pub const READ: &str = "사용법: leaf read [--raw] [--no-pager] <문서>
문서를 읽는다. <문서> 는 이름(`Transformer`), 경로(`wiki/concepts/transformer.md`), `[[링크]]` 대상 모두 된다.
터미널이면 markdown 을 색으로 보기 좋게 바꾸고, 길면 $PAGER(기본 less)로 넘긴다.
파이프·리다이렉트면 원문 그대로 출력한다.
  --raw        터미널에서도 원문 그대로
  --no-pager   페이저 없이 바로 출력
NO_COLOR 가 있으면 색을 쓰지 않는다. 페이저는 LEAF_PAGER > PAGER > less (LESS 가 없으면 FRX).";

pub const SEARCH: &str = "사용법: leaf search <질의>
파일명과 본문(줄 단위)을 검색한다. 최대 50개.";

pub const LINKS: &str = "사용법: leaf links <문서>
문서에서 나가는 위키링크(대상 경로, 없으면 \"(없음)\")와 이 문서를 가리키는 백링크.";

pub const NEW: &str = "사용법: leaf new [--dir <폴더>] [--edit] <경로 또는 이름>
새 markdown 문서를 만들고 볼트 상대경로를 출력한다. 내용은 `# <이름>` 한 줄.
이름이 .md·.markdown 으로 끝나지 않으면 .md 를 붙인다 (`메모` → `메모.md`, `a.txt` → `a.txt.md`).
  leaf new 메모                  현재 폴더(볼트 안이면) 또는 볼트 루트
  leaf new notes/회의            notes 폴더에 (폴더는 이미 있어야 한다)
  leaf new --dir notes 회의
  --dir, -d <폴더>   만들 폴더 (볼트 루트는 `.` 또는 `/`)
  --edit, -e         만든 뒤 $VISUAL 또는 $EDITOR 로 연다 (터미널일 때만)
같은 이름(대소문자·유니코드 정규화 무시)이 있거나, 쓸 수 없는 이름(/ \\ : * ? \" < > |, 제어 문자, . 으로 시작,
점·공백으로 끝남, CON·NUL 같은 Windows 예약 이름, 255바이트 초과)이면 거절한다. git 커밋은 하지 않는다.";

pub const MKDIR: &str = "사용법: leaf mkdir <경로>
볼트 안에 빈 폴더 하나를 만든다 (상위 폴더는 이미 있어야 한다). 이름 규칙과 중복 거절은 leaf new 와 같다.";

pub const MV: &str = "사용법: leaf mv [--no-link-update] [--dry-run] <경로> <대상폴더>
파일이나 폴더를 볼트 안의 다른 폴더로 옮긴다(이름은 그대로). 볼트 루트는 `.` 또는 `/`.
이동 때문에 더는 같은 문서로 해석되지 않는 링크(상대 markdown 링크, 경로 위키링크, 동률이 바뀐 이름 위키링크)를 고친다.
git 커밋은 하지 않는다 (leaf commit 또는 leaf sync 로).
  --no-link-update   링크를 고치지 않고 옮기기만
  --dry-run, -n      옮기지 않고 고칠 문서·링크 수만 보여 준다
대상 폴더에 같은 이름이 있거나, 폴더를 자기 하위로 옮기거나, 볼트 밖·.git 경로면 거절한다.";

pub const EXPORT: &str = "사용법: leaf export <문서> [-o <경로.md|폴더|->]
문서 하나를 GitHub·VS Code·Typora 등에서도 깨지지 않는 표준 markdown 으로 내보낸다. 원본은 바꾸지 않는다.
[[위키링크]] 는 [라벨](<상대경로#헤딩>) 로(못 찾으면 텍스트만), ![[이미지]] 와 볼트 안 이미지는 <이름>_files/ 로 복사하고 경로를 바꾼다.
코드 블록·인라인 코드·frontmatter 는 그대로.
  leaf export 메모                 현재 폴더에 메모.md (+ 메모_files/)
  leaf export 메모 -o ~/out/       그 폴더에 메모.md
  leaf export 메모 -o ~/out/a.md   a.md (+ a_files/)
  -o, --output <경로>   .md 파일 또는 폴더. `-` 면 표준 출력으로 본문만 (첨부는 복사하지 않음)
이미 있는 파일은 덮어쓴다. 원본 문서 자신에는 쓰지 않는다. HTML·PDF 내보내기는 앱에서만 된다 (CLI 는 md 만).";

pub const MCP: &str = "사용법: leaf [-C 볼트] mcp
볼트를 MCP 서버(stdio, JSON-RPC, 읽기 전용)로 제공한다. stdout 은 프로토콜 전용이다.
  claude mcp add leaf -- /절대경로/leaf -C ~/wiki mcp";

pub const STATUS: &str = "사용법: leaf status
현재 브랜치, 원격(origin) 주소, 마지막 fetch 기준 ahead/behind, 변경 파일 목록.
원격의 최신 상태는 pull 이나 sync 를 해야 반영된다.";

pub const COMMIT: &str = "사용법: leaf commit -m <메시지> [경로...]
경로(볼트 기준. 폴더면 그 아래 전부)의 변경만 커밋한다. 경로가 없으면 모든 변경(새 파일·삭제 포함).
작성자: LEAF_AUTHOR_NAME/LEAF_AUTHOR_EMAIL > leaf config author > 저장소 .git/config 의 user.name/email > Leaf <leaf@localhost>.";

pub const SYNC: &str = "사용법: leaf sync [-m <메시지>]
변경이 있으면 커밋하고(메시지가 없으면 \"Update N files\"), pull 한 뒤 보낼 커밋이 있으면 push 한다.
갈라진 기록은 충돌이 없으면 병합 커밋을 만든다. 충돌이면 멈추고 파일을 알려 준다.
인증은 pull/push 와 같다 (LEAF_GIT_TOKEN > 저장소에 기억한 연결 > 원격 주소로 고른 연결).";

pub const PULL: &str = "사용법: leaf pull
원격 변경을 받는다. fast-forward, 갈라졌으면 충돌 없을 때 병합 커밋.
인증: LEAF_GIT_TOKEN(+LEAF_GIT_USER) > 저장소에 기억한 연결 > 원격 주소의 host·owner 로 고른 연결 > 없음.";

pub const PUSH: &str = "사용법: leaf push
현재 브랜치를 origin 으로 보낸다. 원격에 브랜치가 없으면 새로 만든다. 원격이 앞서 있으면 먼저 pull.";

pub const CONNECT: &str = "사용법: leaf connect <github|gitlab|bitbucket|git> [--host H] [--token] [--user U] [--client-id ID] [--no-browser]
  leaf connect github                  브라우저 승인 (화면이 없으면 출력된 주소를 다른 기기에서 열고 코드 입력)
  leaf connect github --token          PAT 로 연결 (입력하거나 LEAF_GIT_TOKEN)
  leaf connect gitlab --host gitlab.example.com
  leaf connect git --host git.corp.example --user me   사내 git: 토큰 연결";

pub const CONNECTIONS: &str = "사용법: leaf connections
연결한 계정과 leaf repo add 로 등록한 저장소. (별칭 accounts)";

pub const DISCONNECT: &str = "사용법: leaf disconnect <연결>
토큰을 지우고 연결을 해제한다. <연결> 은 id(host/login), 유일한 login·host·서비스 이름. (별칭 logout)";

pub const REPO: &str = "사용법:
  leaf repo list [--connection 연결]                       연결한 계정의 저장소
  leaf repo add <owner/name|URL> [경로] [--connection 연결]  clone 하고 등록";

pub const CONFIG: &str = "사용법:
  leaf config                       지금 설정
  leaf config vault <경로>          기본 볼트 저장 (-C, LEAF_VAULT 가 없을 때 쓴다)
  leaf config vault --unset
  leaf config author <이름> <이메일>  커밋 작성자
  leaf config author --unset
설정 파일: <설정 폴더>/config.json (LEAF_CONFIG_DIR > $XDG_CONFIG_HOME/leaf > ~/.config/leaf)";

pub const UPDATE: &str = "사용법: leaf update [--check] [--version <태그>] [--force]
GitHub Release(colus3/leaf)에서 이 OS·아키텍처의 파일을 받아 SHA-256 을 확인하고 실행 중인 leaf 를 바꾼다.
  --check            확인만 한다
  --version <태그>   그 버전으로 바꾼다 (예: v0.3.0, 예전 버전으로 되돌리기도 된다)
  --force            같은 버전이어도 다시 설치 (cargo 로 빌드한 바이너리도 덮어씀)
/usr/local/bin 처럼 쓸 권한이 없는 곳에 설치했으면 sudo 로 실행한다 (Windows 는 관리자 권한 터미널).
Windows 는 실행 중인 leaf.exe 를 leaf.exe.old 로 비키고 바꾼다. .old 는 다음 실행 때 지운다.
다른 명령을 쓸 때 하루 한 번 새 버전을 확인해 알려 준다. 끄려면 LEAF_NO_UPDATE_CHECK=1.";

pub const COMPLETIONS: &str = "사용법: leaf completions <bash|zsh>
  bash: echo 'eval \"$(leaf completions bash)\"' >> ~/.bashrc
  zsh:  echo 'eval \"$(leaf completions zsh)\"' >> ~/.zshrc
명령, 옵션, 문서 이름(read·links·export)을 완성한다.";

/// 명령 이름 → 도움말
pub fn for_command(cmd: &str) -> Option<&'static str> {
    Some(match cmd {
        "ls" => LS,
        "read" => READ,
        "search" => SEARCH,
        "links" => LINKS,
        "new" => NEW,
        "mkdir" => MKDIR,
        "mv" => MV,
        "export" => EXPORT,
        "mcp" => MCP,
        "status" | "st" => STATUS,
        "commit" => COMMIT,
        "sync" => SYNC,
        "pull" => PULL,
        "push" => PUSH,
        "connect" | "login" => CONNECT,
        "connections" | "accounts" => CONNECTIONS,
        "disconnect" | "logout" => DISCONNECT,
        "repo" => REPO,
        "config" => CONFIG,
        "update" => UPDATE,
        "completions" => COMPLETIONS,
        "help" => USAGE,
        _ => return None,
    })
}

pub const COMMANDS: &str = "ls read search links new mkdir mv export status commit sync pull push mcp connect connections disconnect repo config update completions help";

pub fn completions(shell: &str) -> Result<String, String> {
    match shell {
        "bash" => Ok(BASH.replace("@COMMANDS@", COMMANDS)),
        "zsh" => Ok(ZSH.replace("@COMMANDS@", COMMANDS)),
        _ => Err(COMPLETIONS.into()),
    }
}

const BASH: &str = r#"# leaf bash 자동완성. 사용: eval "$(leaf completions bash)"
_leaf() {
    local cur prev words cword
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"
    local vault=() i=1
    if [[ "${COMP_WORDS[1]}" == "-C" ]]; then
        vault=(-C "${COMP_WORDS[2]}")
        i=3
    fi
    if [[ "$prev" == "-C" ]]; then
        compopt -o filenames 2>/dev/null
        COMPREPLY=( $(compgen -d -- "$cur") )
        return
    fi
    if (( COMP_CWORD == i )); then
        COMPREPLY=( $(compgen -W "@COMMANDS@ -C --version" -- "$cur") )
        return
    fi
    local cmd="${COMP_WORDS[i]}"
    case "$cmd" in
        read|links)
            local IFS=$'\n'
            COMPREPLY=( $(compgen -W "$(leaf "${vault[@]}" __complete docs 2>/dev/null) --raw --no-pager" -- "$cur") )
            ;;
        new|mkdir)
            if [[ "$cmd" == new && ( "$prev" == "--dir" || "$prev" == "-d" ) ]] || [[ "$cmd" == mkdir ]]; then
                local IFS=$'\n'
                COMPREPLY=( $(compgen -W "$(leaf "${vault[@]}" __complete dirs 2>/dev/null)" -- "$cur") )
            else
                COMPREPLY=( $(compgen -W "--dir --edit" -- "$cur") )
            fi
            ;;
        mv)
            local IFS=$'\n'
            COMPREPLY=( $(compgen -W "$(leaf "${vault[@]}" __complete paths 2>/dev/null) --no-link-update --dry-run" -- "$cur") )
            ;;
        export)
            if [[ "$prev" == "-o" || "$prev" == "--output" ]]; then
                compopt -o filenames 2>/dev/null
                COMPREPLY=( $(compgen -f -- "$cur") )
            else
                local IFS=$'\n'
                COMPREPLY=( $(compgen -W "$(leaf "${vault[@]}" __complete docs 2>/dev/null) -o" -- "$cur") )
            fi
            ;;
        ls|commit)
            if [[ "$prev" == "-m" ]]; then return; fi
            local IFS=$'\n'
            COMPREPLY=( $(compgen -W "$(leaf "${vault[@]}" __complete paths 2>/dev/null) -m" -- "$cur") )
            ;;
        sync) COMPREPLY=( $(compgen -W "-m" -- "$cur") ) ;;
        update) COMPREPLY=( $(compgen -W "--check --version --force" -- "$cur") ) ;;
        completions) COMPREPLY=( $(compgen -W "bash zsh" -- "$cur") ) ;;
        connect|login) COMPREPLY=( $(compgen -W "github gitlab bitbucket git --host --token --user --client-id --no-browser" -- "$cur") ) ;;
        repo) COMPREPLY=( $(compgen -W "list add --connection" -- "$cur") ) ;;
        config)
            if [[ "$prev" == "vault" ]]; then
                compopt -o filenames 2>/dev/null
                COMPREPLY=( $(compgen -d -- "$cur") )
            else
                COMPREPLY=( $(compgen -W "vault author --unset" -- "$cur") )
            fi
            ;;
        help) COMPREPLY=( $(compgen -W "@COMMANDS@" -- "$cur") ) ;;
    esac
}
complete -F _leaf leaf
"#;

const ZSH: &str = r#"#compdef leaf
# leaf zsh 자동완성. 사용: eval "$(leaf completions zsh)"  (compinit 뒤에)
_leaf() {
    local -a vault cmds
    local i=2
    if [[ "${words[2]}" == "-C" ]]; then
        vault=(-C "${words[3]}")
        i=4
    fi
    if [[ "${words[CURRENT-1]}" == "-C" ]]; then
        _directories
        return
    fi
    if (( CURRENT == i )); then
        cmds=(@COMMANDS@)
        compadd -- $cmds -C --version
        return
    fi
    local -a items
    case "${words[i]}" in
        read|links)
            items=("${(@f)$(leaf $vault __complete docs 2>/dev/null)}")
            compadd -- $items --raw --no-pager
            ;;
        new)
            if [[ "${words[CURRENT-1]}" == (--dir|-d) ]]; then
                items=("${(@f)$(leaf $vault __complete dirs 2>/dev/null)}")
                compadd -- $items
            else
                compadd -- --dir --edit
            fi
            ;;
        mkdir)
            items=("${(@f)$(leaf $vault __complete dirs 2>/dev/null)}")
            compadd -- $items
            ;;
        mv)
            items=("${(@f)$(leaf $vault __complete paths 2>/dev/null)}")
            compadd -- $items --no-link-update --dry-run
            ;;
        export)
            if [[ "${words[CURRENT-1]}" == (-o|--output) ]]; then
                _files
            else
                items=("${(@f)$(leaf $vault __complete docs 2>/dev/null)}")
                compadd -- $items -o
            fi
            ;;
        ls|commit)
            [[ "${words[CURRENT-1]}" == "-m" ]] && return
            items=("${(@f)$(leaf $vault __complete paths 2>/dev/null)}")
            compadd -- $items -m
            ;;
        sync) compadd -- -m ;;
        update) compadd -- --check --version --force ;;
        completions) compadd -- bash zsh ;;
        connect|login) compadd -- github gitlab bitbucket git --host --token --user --client-id --no-browser ;;
        repo) compadd -- list add --connection ;;
        config)
            if [[ "${words[CURRENT-1]}" == "vault" ]]; then _directories; else compadd -- vault author --unset; fi
            ;;
        help) cmds=(@COMMANDS@); compadd -- $cmds ;;
    esac
}
if (( $+functions[compdef] )); then
    compdef _leaf leaf
fi
"#;
