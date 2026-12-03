import AuthenticationServices
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// Device Flow(브라우저 승인) 진행 상태. 코드를 받아 보여 주고, 승인될 때까지 폴링하고, 연결을 저장한다.
@MainActor
@Observable
final class DeviceFlowModel {
    enum Phase: Equatable {
        case idle
        /// 승인 코드를 받는 중
        case requesting
        /// 코드를 보여 주고 승인을 기다리는 중
        case waiting(DeviceCode)
        /// 승인됨, 계정 정보를 읽는 중
        case finishing
        case connected(GitConnection)
        case failed(ConnectError)
    }

    private(set) var phase: Phase = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let store: ConnectionStore
    @ObservationIgnored let browser = WebAuthBrowser()

    init(store: ConnectionStore) {
        self.store = store
    }

    var code: DeviceCode? {
        if case .waiting(let code) = phase { return code }
        return nil
    }

    func start(service: GitService, host: String?, clientID: String?) {
        cancel()
        phase = .requesting
        let http = store.http
        task = Task { [weak self] in
            do {
                let code = try await ServiceAuth.startDeviceFlow(http: http, service: service, host: host, clientID: clientID)
                guard !Task.isCancelled else { return }
                self?.phase = .waiting(code)
                let tokens = try await ServiceAuth.waitDeviceFlow(http: http, code: code, retryNetworkErrors: true) { seconds in
                    do {
                        try await Task.sleep(for: .seconds(Double(seconds)))
                        return true
                    } catch {
                        return false
                    }
                }
                guard !Task.isCancelled else { return }
                self?.phase = .finishing
                let result = try await ServiceAuth.completeDeviceFlow(http: http, code: code, tokens: tokens)
                guard let self, !Task.isCancelled else { return }
                let connection = self.store.add(result)
                self.browser.close()
                self.phase = .connected(connection)
            } catch let error as ConnectError {
                guard !Task.isCancelled else { return }
                self?.browser.close()
                self?.phase = .failed(error)
            } catch {
                guard !Task.isCancelled else { return }
                self?.browser.close()
                self?.phase = .failed(ConnectError(.network, error.localizedDescription))
            }
        }
    }

    /// 코드를 클립보드에 넣고 승인 화면을 연다. 앱 안 브라우저(ASWebAuthenticationSession)를 먼저 쓰고, 안 되면 false.
    func copyAndOpen() -> Bool {
        guard let code, let url = code.browserURL else { return false }
        #if os(iOS)
        UIPasteboard.general.string = code.userCode
        #endif
        return browser.open(url)
    }

    func cancel() {
        task?.cancel()
        task = nil
        browser.close()
        if case .connected = phase { return }
        phase = .idle
    }
}

/// 승인 페이지를 앱 안 브라우저 시트로 연다.
/// Device Flow 는 콜백 주소로 돌아오지 않으므로(앱이 폴링) 승인되면 앱이 시트를 닫는다.
/// Safari 와 쿠키를 공유하므로(ephemeral 아님) 이미 로그인한 사용자는 코드만 붙여 넣으면 된다.
@MainActor
final class WebAuthBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private(set) var isOpen = false

    func open(_ url: URL) -> Bool {
        close()
        // 호출되지 않는 콜백 스킴 (사용자가 시트를 닫으면 completion 이 취소 오류로 불린다)
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "com.donghwan.leaf.device") { [weak self] _, _ in
            Task { @MainActor in self?.isOpen = false }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        isOpen = session.start()
        return isOpen
    }

    func close() {
        session?.cancel()
        session = nil
        isOpen = false
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(iOS)
            let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
            return windows.first(where: \.isKeyWindow) ?? windows.first ?? ASPresentationAnchor()
            #else
            return ASPresentationAnchor()
            #endif
        }
    }
}
