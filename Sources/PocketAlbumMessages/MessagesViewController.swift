import Messages
import SwiftUI
import UIKit

final class MessagesViewController: MSMessagesAppViewController {
    private let model = MessagesModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        model.host = self

        let hosting = UIHostingController(rootView: MessagesPickerView(model: model))
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        hosting.didMove(toParent: self)
    }

    override func willBecomeActive(with conversation: MSConversation) {
        super.willBecomeActive(with: conversation)
        model.isExpanded = presentationStyle == .expanded
        model.becameActive()
    }

    override func willTransition(to presentationStyle: MSMessagesAppPresentationStyle) {
        super.willTransition(to: presentationStyle)
        model.isExpanded = presentationStyle == .expanded
    }
}

extension MessagesViewController: MessagesPickerHost {
    func insertAttachment(at fileURL: URL, alternateFilename: String) async throws {
        guard let conversation = activeConversation else {
            throw MessagesPickerProblem.noConversation
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conversation.insertAttachment(fileURL, withAlternateFilename: alternateFilename) { @Sendable error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func requestPresentationStyle(expanded: Bool) {
        requestPresentationStyle(expanded ? .expanded : .compact)
    }

    func openHostApp() {
        guard let scheme = Bundle.main.object(forInfoDictionaryKey: "HostAppURLScheme") as? String,
              !scheme.isEmpty,
              let url = URL(string: "\(scheme)://") else {
            return
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}
