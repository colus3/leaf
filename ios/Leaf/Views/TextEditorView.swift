import SwiftUI

/// 편집 화면의 배치. iPad(넓은 화면)는 셋 다, iPhone(좁은 화면)은 편집/미리보기만 쓴다.
enum EditorLayout: String, CaseIterable, Identifiable {
    case edit
    case split
    case preview

    var id: String { rawValue }

    var title: String {
        switch self {
        case .edit: "편집"
        case .split: "나란히"
        case .preview: "미리보기"
        }
    }

    var systemImage: String {
        switch self {
        case .edit: "pencil"
        case .split: "rectangle.split.2x1"
        case .preview: "eye"
        }
    }

    /// ⌘⇧P를 누를 때마다 넘어갈 다음 배치
    func next(compact: Bool) -> EditorLayout {
        if compact { return self == .preview ? .edit : .preview }
        switch self {
        case .edit: return .split
        case .split: return .preview
        case .preview: return .edit
        }
    }
}

/// markdown/텍스트 파일 간단 편집기. 입력이 멈추면 자동 저장하고, 화면을 떠날 때도 저장한다.
/// markdown은 쓰면서 미리보기(iPad: 편집/나란히/미리보기, iPhone: 편집↔미리보기)를 쓸 수 있다.
/// 파일마다 새 인스턴스가 만들어지도록 호출하는 쪽에서 `.id(fileURL)`을 붙인다.
struct TextEditorView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.horizontalSizeClass) private var sizeClass
    let fileURL: URL

    @State private var text = ""
    @State private var savedText = ""
    @State private var isLoaded = false
    @State private var saveTask: Task<Void, Never>?
    /// 편집 중에 디스크의 파일이 바깥에서 바뀐 경우 그 내용
    @State private var externalText: String?
    /// [내 편집 유지]를 눌렀지만 아직 덮어쓰기를 확인하지 않은 상태. 값은 그때의 디스크 내용
    @State private var unconfirmedOverwrite: String?
    @State private var isDeleted = false
    @State private var isOverwriteAlertShown = false
    @State private var isReloadAlertShown = false
    @State private var selection: TextSelection?
    /// 미리보기에서 누른 다른 문서 링크. 저장하고 이동할지 묻는다.
    @State private var pendingLink: URL?

    /// 마지막으로 고른 배치를 화면 폭별로 기억한다.
    @AppStorage("LeafEditorLayoutRegular") private var regularLayout: EditorLayout = .split
    @AppStorage("LeafEditorLayoutCompact") private var compactLayout: EditorLayout = .edit

    private var isCompact: Bool { sizeClass == .compact }
    private var canPreview: Bool { DocumentKind(url: fileURL) == .markdown }

    private var layout: EditorLayout {
        guard canPreview else { return .edit }
        if isCompact { return compactLayout == .split ? .edit : compactLayout }
        return regularLayout
    }

    private var layoutBinding: Binding<EditorLayout> {
        Binding(get: { layout }, set: { setLayout($0) })
    }

    private func setLayout(_ new: EditorLayout) {
        if isCompact { compactLayout = new } else { regularLayout = new }
    }

    var body: some View {
        content
            .overlay(alignment: .bottomTrailing) { status }
            .safeAreaInset(edge: .top, spacing: 0) { banner }
            .toolbar { layoutControl }
            .task { load() }
            .onChange(of: text) {
                workspace.hasUnsavedEdits = text != savedText
                scheduleSave()
            }
            .onChange(of: savedText) { workspace.hasUnsavedEdits = text != savedText }
            .onChange(of: workspace.saveRequest) { save() }
            .onChange(of: workspace.reloadToken) { checkExternalChange() }
            .onChange(of: workspace.previewToggleRequest) {
                guard canPreview else { return }
                setLayout(layout.next(compact: isCompact))
            }
            .onDisappear {
                save(interactive: false)
                workspace.hasUnsavedEdits = false
            }
            .alert("다른 곳의 변경을 덮어씁니다. 저장할까요?", isPresented: $isOverwriteAlertShown) {
                Button("취소", role: .cancel) {}
                Button("덮어쓰기") {
                    if let disk = unconfirmedOverwrite { savedText = disk }
                    unconfirmedOverwrite = nil
                    save()
                }
            }
            .alert("저장하지 않은 수정 내용이 사라집니다.", isPresented: $isReloadAlertShown) {
                Button("취소", role: .cancel) {}
                Button("다시 불러오기", role: .destructive) {
                    if let disk = externalText {
                        text = disk
                        savedText = disk
                    }
                    externalText = nil
                }
            }
            .alert(
                "편집 중인 문서를 저장하고 이동할까요?",
                isPresented: Binding(get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }),
                presenting: pendingLink
            ) { link in
                Button("취소", role: .cancel) {}
                Button("저장하고 이동") { follow(link) }
            } message: { _ in
                Text("미리보기의 링크를 따라 다른 문서로 갑니다. 편집 모드는 그대로입니다.")
            }
    }

    @ViewBuilder
    private var content: some View {
        switch layout {
        case .edit:
            editor
        case .preview:
            preview(cursorLine: nil)
        case .split:
            HStack(spacing: 0) {
                editor
                LeafColor.border.frame(width: 1)
                preview(cursorLine: cursorLine)
            }
        }
    }

    private var editor: some View {
        TextEditor(text: $text, selection: $selection)
            .font(.system(size: 15, design: .monospaced))
            .lineSpacing(4)
            .scrollContentBackground(.hidden)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .padding(.horizontal, 12)
            .background(Color.editorBackground)
            .disabled(!isLoaded)
            .accessibilityIdentifier("editor-text")
    }

    @ViewBuilder
    private func preview(cursorLine: Int?) -> some View {
        if isLoaded {
            MarkdownPreviewView(
                workspace: workspace,
                fileURL: fileURL,
                text: text,
                cursorLine: cursorLine,
                onInternalLink: { pendingLink = $0 }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.editorBackground
        }
    }

    /// 커서가 있는 원문 줄 (0부터). 나란히 보기에서 미리보기를 그 줄로 맞춘다.
    private var cursorLine: Int? {
        guard case .selection(let range) = selection?.indices else { return nil }
        let index = min(range.lowerBound, text.endIndex)
        return text.utf8[..<index].reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    }

    @ToolbarContentBuilder
    private var layoutControl: some ToolbarContent {
        if canPreview {
            ToolbarItem(placement: .primaryAction) {
                if isCompact {
                    // iPhone: 버튼 하나로 편집 ↔ 미리보기
                    let next = layout.next(compact: true)
                    Button(next == .preview ? "미리보기" : "원문 편집", systemImage: next.systemImage) {
                        setLayout(next)
                    }
                    .accessibilityIdentifier("editor-layout-toggle")
                    .help("편집 ↔ 미리보기 (⌘⇧P)")
                } else {
                    Picker("보기", selection: layoutBinding) {
                        ForEach(EditorLayout.allCases) { item in
                            Label(item.title, systemImage: item.systemImage)
                                .labelStyle(.iconOnly)
                                .accessibilityIdentifier("editor-layout-\(item.rawValue)")
                                .tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                    .accessibilityIdentifier("editor-layout")
                    .help("편집 / 나란히 / 미리보기 (⌘⇧P)")
                }
            }
        }
    }

    /// 미리보기에서 누른 링크: 지금 내용을 저장하고 그 문서로 간다 (사이드바에서 다른 문서를 고를 때와 같다).
    private func follow(_ link: URL) {
        save()
        // 덮어쓰기 확인이 필요하거나 저장할 수 없는 상태면 머문다 (확인 창이 뜬다).
        guard text == savedText else { return }
        workspace.openLink(link)
    }

    private var status: some View {
        Text(text == savedText ? "저장됨" : "편집 중…")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .padding(12)
    }

    @ViewBuilder
    private var banner: some View {
        if isDeleted {
            bannerBar("이 문서가 삭제되었습니다.") {
                Button("내용을 새 파일로 저장") {
                    do {
                        try workspace.write(text, to: fileURL)
                        savedText = text
                        isDeleted = false
                    } catch {
                        workspace.errorMessage = "저장하지 못했습니다: \(error.localizedDescription)"
                    }
                }
                Button("닫기") { workspace.closeDeletedDocument() }
            }
        } else if externalText != nil {
            bannerBar("다른 곳에서 이 문서가 변경되었습니다. 저장하지 않은 내용이 있습니다.") {
                Button("내 편집 유지") {
                    // 배너만 닫는다. 저장할 때 덮어쓰기를 한 번 더 확인한다.
                    unconfirmedOverwrite = externalText
                    externalText = nil
                }
                Button("다시 불러오기") { isReloadAlertShown = true }
            }
        }
    }

    private func bannerBar(_ message: String, @ViewBuilder buttons: () -> some View) -> some View {
        HStack(spacing: LeafSpace.md) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .lineLimit(3)
            Spacer(minLength: LeafSpace.sm)
            buttons()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, LeafSpace.lg)
        .padding(.vertical, LeafSpace.sm)
        .background(LeafColor.orange.opacity(0.12))
        .overlay(alignment: .bottom) { LeafColor.border.frame(height: 1) }
    }

    /// pull이나 다른 앱 때문에 디스크 내용이 달라졌는지 확인한다.
    private func checkExternalChange() {
        guard isLoaded else { return }
        guard let data = try? Data(contentsOf: fileURL) else {
            isDeleted = true
            return
        }
        isDeleted = false
        let disk = String(decoding: data, as: UTF8.self)
        guard disk != savedText else {
            if externalText != nil, disk == text { externalText = nil }
            return
        }
        if text == savedText {
            // 로컬 편집이 없으면 조용히 새 내용으로 바꾼다.
            text = disk
            savedText = disk
        } else {
            externalText = disk
        }
    }

    private func load() {
        do {
            let data = try Data(contentsOf: fileURL)
            text = String(decoding: data, as: UTF8.self)
            savedText = text
            isLoaded = true
        } catch {
            workspace.errorMessage = "파일을 열 수 없습니다: \(error.localizedDescription)"
        }
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            save()
        }
    }

    private func save(interactive: Bool = true) {
        saveTask?.cancel()
        guard isLoaded, externalText == nil, !isDeleted, text != savedText else { return }
        if unconfirmedOverwrite != nil {
            if interactive { isOverwriteAlertShown = true }
            return
        }
        do {
            try workspace.write(text, to: fileURL)
            savedText = text
        } catch {
            workspace.errorMessage = "저장하지 못했습니다: \(error.localizedDescription)"
        }
    }
}

extension Color {
    static var editorBackground: Color {
        #if os(macOS)
        Color(nsColor: .textBackgroundColor)
        #else
        Color(uiColor: .systemBackground)
        #endif
    }
}
