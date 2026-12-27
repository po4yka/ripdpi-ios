import UIKit

final class ShareViewController: UIViewController {
    private let message = UILabel()
    private let send = UIButton(configuration: .filled())
    private let close = UIButton(configuration: .gray())
    private var pending: Task<Void, Never>?
    private var saved = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        preferredContentSize = CGSize(width: 400, height: 320)
        let title = UILabel()
        title.text = "RIPDPI"
        title.font = .preferredFont(forTextStyle: .title1)
        title.accessibilityTraits = .header
        message.text = String(localized: "Send this item for review. RIPDPI will ask before downloading a subscription or saving profiles.")
        message.font = .preferredFont(forTextStyle: .body)
        for label in [title, message] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
        }
        send.configuration?.title = String(localized: "Send to RIPDPI")
        send.addTarget(self, action: #selector(submit), for: .touchUpInside)
        close.configuration?.title = String(localized: "Cancel")
        close.addTarget(self, action: #selector(finish), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [title, message, send, close])
        stack.axis = .vertical
        stack.spacing = 16
        let scroll = UIScrollView()
        view.addSubview(scroll)
        scroll.addSubview(stack)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        let safe = view.safeAreaLayoutGuide
        let content = scroll.contentLayoutGuide
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: safe.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            send.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            close.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // A swipe can dismiss the sheet without invoking the Cancel button.
        guard !saved, close.isEnabled, pending != nil else { return }
        pending?.cancel()
        pending = nil
        // An interactive dismissal may itself be cancelled.
        send.configuration?.showsActivityIndicator = false
        send.isEnabled = true
    }

    @objc private func submit() {
        guard pending == nil, let context = extensionContext else { return }
        send.isEnabled = false
        send.configuration?.showsActivityIndicator = true
        pending = Task { [weak self] in
            do {
                let data = try await ShareInput.read(context.inputItems)
                guard !Task.isCancelled, let self else { return }
                // Once the atomic write starts, cancellation can no longer prevent delivery.
                self.isModalInPresentation = true
                self.close.isEnabled = false
                try await Task.detached(priority: .userInitiated) { try ImportInbox.put(data) }.value
                self.saved = true
                let minutes = Int(ImportInbox.lifetime / 60)
                self.show(String(localized: "Sent. Open RIPDPI within \(minutes) minutes to review the import."))
            } catch ImportInbox.Failure.occupied {
                self?.show(String(localized: "Open RIPDPI to review the previous import before sending another item."))
            } catch ImportInbox.Failure.unavailable {
                self?.show(String(localized: "Could not save the item. Try again later."))
            } catch {
                self?.show(String(localized: "Share one link, text item or TXT, JSON or CONF file up to 512 KiB."))
            }
        }
    }

    private func show(_ text: String) {
        guard !Task.isCancelled else { return }
        isModalInPresentation = false
        message.text = text
        send.removeFromSuperview()
        close.isEnabled = true
        if saved { close.configuration?.title = String(localized: "Done") }
        UIAccessibility.post(notification: .layoutChanged, argument: message)
    }

    @objc private func finish() {
        pending?.cancel()
        if saved {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }
}
