import SwiftUI
import UIKit

/// 파일을 다른 앱(Excel, PowerPoint 등)으로 보내는 버튼.
/// iOS는 다른 앱을 직접 실행할 수 없으므로 `UIDocumentInteractionController`의 "다음으로 열기" 목록을 띄우고,
/// 사용자가 거기서 앱을 고른다. 받는 앱에는 복사본이 가므로 그 앱에서 고친 내용은 볼트에 돌아오지 않는다.
struct OpenInAppButton: View {
    let url: URL
    let title: String
    var prominent = false

    @State private var anchor = Anchor()
    @State private var isNoAppAlertShown = false

    var body: some View {
        Group {
            if prominent {
                button.buttonStyle(.borderedProminent)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        // 메뉴를 띄울 기준 뷰. 버튼 뒤에 깔아서 iPad 팝오버가 버튼을 가리키게 한다.
        .background(AnchorView(anchor: anchor))
        .alert("이 파일을 열 수 있는 앱이 없습니다", isPresented: $isNoAppAlertShown) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("\(url.lastPathComponent)을(를) 열 수 있는 앱을 설치한 뒤 다시 시도하세요.")
        }
    }

    private var button: some View {
        Button(title, systemImage: "arrow.up.forward.app") {
            if !anchor.presentOpenIn(url: url) { isNoAppAlertShown = true }
        }
        .accessibilityIdentifier("open-in-app")
    }

    /// 메뉴를 띄울 UIView와, 메뉴가 떠 있는 동안 살아 있어야 하는 컨트롤러를 붙잡아 둔다.
    @MainActor
    final class Anchor {
        weak var view: UIView?
        private var controller: UIDocumentInteractionController?

        /// "다음으로 열기" 목록을 띄운다. 열 수 있는 앱이 없으면 false.
        func presentOpenIn(url: URL) -> Bool {
            guard let view else { return false }
            controller?.dismissMenu(animated: false)
            let controller = UIDocumentInteractionController(url: url)
            self.controller = controller
            if controller.presentOpenInMenu(from: view.bounds, in: view, animated: true) { return true }
            // 대상 앱이 없으면 공유·복사 등이 있는 옵션 메뉴라도 띄운다.
            return controller.presentOptionsMenu(from: view.bounds, in: view, animated: true)
        }
    }

    private struct AnchorView: UIViewRepresentable {
        let anchor: Anchor

        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
            anchor.view = view
            return view
        }

        func updateUIView(_ view: UIView, context: Context) {
            anchor.view = view
        }
    }
}

/// 다른 앱으로 보낸 파일은 복사본이라는 안내 문구
struct OpenInAppNote: View {
    /// 미리보기 위 좁은 줄에 넣을 때는 짧은 문구를 쓴다.
    var compact = false

    var body: some View {
        Text(compact
             ? "복사본이 열려서, 고친 내용은 Leaf에 돌아오지 않습니다."
             : "다른 앱에는 복사본이 열립니다. 거기서 고친 내용은 Leaf 볼트에 반영되지 않습니다.")
            .font(.caption)
            .foregroundStyle(LeafColor.muted)
    }
}
