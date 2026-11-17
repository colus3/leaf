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
            .disabled(!isLoaded)
            .task { load() }
            .onChange(of: text) { scheduleSave() }
            .onChange(of: workspace.saveRequest) { save() }
            .onDisappear { save() }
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

    private func save() {
        saveTask?.cancel()
        guard isLoaded, text != savedText else { return }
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
