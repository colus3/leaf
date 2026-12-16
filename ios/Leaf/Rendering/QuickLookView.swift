import QuickLook
import SwiftUI
import UIKit

/// QuickLook 미리보기(`QLPreviewController`)를 문서 영역에 끼워 넣는다. 엑셀·파워포인트·워드·iWork 파일을 읽기 전용으로 보여 준다.
struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    /// 시스템 QuickLook이 이 파일을 미리 볼 수 있는지 (hwp처럼 모르는 형식이면 false)
    static func canPreview(_ url: URL) -> Bool {
        QLPreviewController.canPreview(url as NSURL)
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        controller.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}
