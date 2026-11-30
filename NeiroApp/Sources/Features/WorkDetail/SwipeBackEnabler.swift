import SwiftUI
import UIKit

/// 在隐藏系统返回按钮后恢复导航栈的边缘滑动返回。
/// 重新启用导航控制器的返回手势并清除代理，使自定义返回入口与原生手势共存。
struct SwipeBackEnabler: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        // 延迟到视图已挂载到 navigation stack 后再查找
        DispatchQueue.main.async {
            guard let nav = uiViewController.navigationController else { return }
            guard let gr = nav.interactivePopGestureRecognizer else { return }
            // 仅在状态不符时设置手势，避免视图更新反复改写导航控制器。
            if !gr.isEnabled { gr.isEnabled = true }
            if gr.delegate != nil { gr.delegate = nil }
        }
    }
}
