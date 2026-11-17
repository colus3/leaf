import SwiftUI

/// markdown/텍스트 파일 간단 편집기. 입력이 멈추면 자동 저장하고, 화면을 떠날 때도 저장한다.
/// 파일마다 새 인스턴스가 만들어지도록 호출하는 쪽에서 `.id(fileURL)`을 붙인다.
struct TextEditorView: View {
    @Environment(Workspace.self) private var workspace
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

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 15, design: .monospaced))
            .lineSpacing(4)
            .scrollContentBackground(.hidden)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .padding(.horizontal, 12)
            .background(Color.editorBackground)
            .overlay(alignment: .bottomTrailing) { status }
            .safeAreaInset(edge: .top, spacing: 0) { banner }
            .disabled(!isLoaded)
            .task { load() }
            .onChange(of: text) { scheduleSave() }
            .onChange(of: workspace.saveRequest) { save() }
            .onChange(of: workspace.reloadToken) { checkExternalChange() }
            .onDisappear { save(interactive: false) }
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
