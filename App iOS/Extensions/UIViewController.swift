import UIKit

extension UIViewController {
    func dismissAfterCurrentTransition(animated: Bool, completion: @escaping @MainActor @Sendable () -> Void = {}) {
        if isBeingPresented, let transition = transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { _ in
               self.dismissAfterCurrentTransition(animated: animated, completion: completion)
           }) { return }
        if isBeingDismissed, let transition = transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { _ in completion() }) { return }
        guard presentingViewController != nil else {
            completion()
            return
        }
        dismiss(animated: animated, completion: completion)
    }

    var inNavigationController: UINavigationController {
        let navigationController = UINavigationController()
        navigationController.viewControllers = [self]
        return navigationController
    }

    func showMessageAlert(text: String, message: String? = nil, completion: (() -> Void)? = nil) {
        let alert = UIAlertController(title: text, message: message, preferredStyle: .alert)
        let okAction = UIAlertAction(title: Strings.ok, style: .default) { _ in
            completion?()
        }
        alert.addAction(okAction)
        present(alert, animated: true)
    }
}
