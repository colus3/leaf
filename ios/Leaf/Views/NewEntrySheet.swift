import SwiftUI

/// 새 문서·새 폴더 이름을 묻는 시트. 제안 이름을 채워 두고, 위치를 보여 주며 바꿀 수 있게 한다.
/// 이름이 규칙(`NewEntry`)에 어긋나면 이유를 바로 아래에 보여 주고 [만들기]를 막는다.
struct NewEntrySheet: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    let request: NewEntryRequest

    @State private var name = ""
    @State private var nameSelection: TextSelection?
    @State private var folder: URL?
    /// 고른 폴더에 이미 있는 이름들 (폴더가 바뀔 때만 다시 읽는다)
    @State private var existing: [String] = []
    @State private var isPickingFolder = false
    /// 만들기를 눌렀을 때 난 오류 (검사 뒤 파일이 생긴 경우 등)
    @State private var failure: String?
    @FocusState private var isNameFocused: Bool

    private var isDocument: Bool { request.kind == .document }

    private var problem: NewEntry.Problem? {
        NewEntry.problem(for: name, kind: request.kind, existing: existing)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("이름", text: $name, selection: $nameSelection)
                        .focused($isNameFocused)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit(create)
                        .accessibilityIdentifier("new-entry-name")
                } footer: {
                    if let message = failure ?? problem?.errorDescription {
                        Text(message)
                            .foregroundStyle(LeafColor.red)
                            .accessibilityIdentifier("new-entry-problem")
                    } else if isDocument, let file = try? NewEntry.fileName(for: name, kind: .document, existing: existing) {
                        Text("‘\(file)’ 파일을 만들고 편집기로 엽니다.")
                    }
                }
                Section("위치") {
                    Button {
                        isPickingFolder = true
                    } label: {
                        HStack {
                            Label(locationText, systemImage: isRootFolder ? "tray.full" : "folder")
                                .foregroundStyle(LeafColor.fg)
                                .lineLimit(1)
                                .truncationMode(.head)
                            Spacer()
                            Text("바꾸기").foregroundStyle(LeafColor.accent)
                        }
                    }
                    .accessibilityIdentifier("new-entry-location")
                }
            }
            .navigationTitle(isDocument ? "새 문서" : "새 폴더")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("만들기", action: create)
                        .disabled(problem != nil)
                        .accessibilityIdentifier("new-entry-create")
                }
            }
        }
        .onAppear {
            guard folder == nil else { return }
            folder = request.folder
            existing = NewEntry.existingNames(in: request.folder)
            name = NewEntry.suggestedName(kind: request.kind, existing: existing)
            // 제안 이름을 모두 골라 두어 바로 덮어 쓸 수 있게 한다.
            nameSelection = TextSelection(range: name.startIndex..<name.endIndex)
            isNameFocused = true
        }
        .onChange(of: name) { failure = nil }
        .sheet(isPresented: $isPickingFolder) {
            MoveFolderSheet(title: isDocument ? "새 문서 위치" : "새 폴더 위치", current: folder) { picked in
                folder = picked.standardizedFileURL
                existing = NewEntry.existingNames(in: picked)
                failure = nil
            }
            .tint(LeafColor.accent)
        }
    }

    private var isRootFolder: Bool {
        guard let folder, let root = workspace.rootURL else { return true }
        return folder.standardizedFileURL.path == root.path
    }

    private var locationText: String {
        guard let folder, let root = workspace.rootURL else { return "" }
        return isRootFolder ? "\(root.lastPathComponent) (볼트 루트)" : workspace.relativePath(of: folder)
    }

    private func create() {
        guard let folder, problem == nil else { return }
        do {
            try workspace.createEntry(name, kind: request.kind, in: folder)
            dismiss()
        } catch {
            failure = error.localizedDescription
            existing = NewEntry.existingNames(in: folder)
        }
    }
}
