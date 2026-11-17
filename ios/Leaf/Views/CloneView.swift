import SwiftUI

/// 원격 저장소를 복제해서 볼트로 연다.
struct CloneView: View {
    @Environment(Workspace.self) private var workspace
    @Environment(\.dismiss) private var dismiss
    @State private var urlString = ""
    @State private var username = ""
    @State private var token = ""
    @State private var isCloning = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://github.com/user/wiki.git", text: $urlString)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                } header: {
                    Text("저장소 주소")
                }
                Section {
                    TextField("사용자 이름", text: $username)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    SecureField("Personal Access Token", text: $token)
                } header: {
                    Text("인증 (공개 저장소면 비워 둠)")
                } footer: {
                    Text("토큰은 Keychain에 저장됩니다.")
                }
                if let errorMessage {
                    Section { Label(errorMessage, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                }
                if isCloning {
                    Section { HStack { ProgressView(); Text("복제 중…").foregroundStyle(.secondary) } }
                }
            }
            .navigationTitle("저장소 복제")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("취소") { dismiss() }.disabled(isCloning) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("복제") { clone() }.disabled(isCloning || urlString.isEmpty)
                }
            }
        }
        .interactiveDismissDisabled(isCloning)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func clone() {
        isCloning = true
        errorMessage = nil
        let credentials = GitCredentials(username: username, token: token)
        let address = urlString
        Task {
            do {
                let folder = try await SyncModel.clone(urlString: address, credentials: credentials)
                if !credentials.isEmpty, let host = SyncModel.host(of: address.trimmingCharacters(in: .whitespaces)) {
                    GitKeychain.save(credentials, host: host)
                }
                workspace.open(folder: folder)
                dismiss()
            } catch {
                errorMessage = (error as? GitError)?.message ?? error.localizedDescription
                isCloning = false
            }
        }
    }
}
