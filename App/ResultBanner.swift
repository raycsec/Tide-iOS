import UIKit
import UserNotifications

/// A single control in the current app window. No overlay window, responder
/// changes or full-screen hit target. The scene that presented it owns the tap.
@MainActor final class ResultBanner: UIControl {
    private static weak var current: ResultBanner?
    private let result: DownloadResults.Notice
    private var expiry: Task<Void, Never>?

    static func present(_ result: DownloadResults.Notice, jpeg: Data?) -> Bool {
        let app = UIApplication.shared
        guard app.applicationState == .active,
              let window = app.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .filter({ $0.activationState == .foregroundActive })
                .compactMap({ $0.keyWindow })
                .first(where: { $0.windowLevel == .normal && !$0.isHidden && $0.alpha > 0.01
                    && !$0.bounds.isEmpty && $0.rootViewController != nil }),
              let scene = window.windowScene else { return false }

        current?.clear()
        let card = ResultBanner(result, jpeg: jpeg)
        current = card
        window.addSubview(card)
        let safe = window.safeAreaLayoutGuide
        let fill = card.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -24)
        fill.priority = .defaultHigh
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            card.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
            card.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -24),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 560), fill
        ])
        window.layoutIfNeeded()
        guard card.window === window, !card.bounds.isEmpty,
              safe.layoutFrame.intersects(card.frame),
              scene.activationState == .foregroundActive else { card.clear(); return false }

        let center = NotificationCenter.default
        for event in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification,
                      UIScene.didDisconnectNotification] {
            center.addObserver(card, selector: #selector(ResultBanner.inactive(_:)), name: event, object: scene)
        }
        center.addObserver(card, selector: #selector(ResultBanner.inactive(_:)), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(card, selector: #selector(ResultBanner.inactive(_:)), name: UIWindow.didResignKeyNotification, object: window)
        center.addObserver(card, selector: #selector(ResultBanner.inactive(_:)), name: UIWindow.didBecomeHiddenNotification, object: window)
        card.show()
        return true
    }

    private init(_ result: DownloadResults.Notice, jpeg: Data?) {
        self.result = result
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 20
        layer.cornerCurve = .continuous
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)

        let image = UIImageView()
        image.clipsToBounds = true
        image.layer.cornerRadius = 12
        image.layer.cornerCurve = .continuous
        if let jpeg, let photo = UIImage(data: jpeg) {
            image.image = photo
            image.contentMode = .scaleAspectFill
        } else {
            image.image = UIImage(systemName: result.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                  withConfiguration: UIImage.SymbolConfiguration(pointSize: 29, weight: .medium))
            image.contentMode = .center
            let accent: UIColor = result.isSuccess ? .systemGreen : .systemOrange
            image.tintColor = accent
            image.backgroundColor = accent.withAlphaComponent(0.12)
        }

        let text = UIStackView()
        text.axis = .vertical
        text.spacing = 2
        func line(_ value: String, _ style: UIFont.TextStyle, _ size: CGFloat, _ limit: CGFloat, _ lines: Int) {
            guard !value.isEmpty else { return }
            let label = UILabel()
            label.text = value
            label.numberOfLines = lines
            label.font = UIFontMetrics(forTextStyle: style).scaledFont(
                for: .systemFont(ofSize: size, weight: style == .headline ? .semibold : .regular),
                maximumPointSize: limit, compatibleWith: traitCollection)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = style == .footnote ? .secondaryLabel : .label
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            text.addArrangedSubview(label)
        }
        line(result.title, .headline, 17, 28, 2)
        line(result.subtitle, .subheadline, 15, 25, 1)
        line(result.body, .footnote, 13, 23, 2)

        let row = UIStackView(arrangedSubviews: [image, text])
        row.isUserInteractionEnabled = false
        row.alignment = .center
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            image.widthAnchor.constraint(equalToConstant: 52),
            image.heightAnchor.constraint(equalToConstant: 52),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12)
        ])

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityIdentifier = "download.resultBanner"
        accessibilityLabel = [result.title, result.subtitle, result.body].filter { !$0.isEmpty }.joined(separator: "\n")
        addTarget(self, action: #selector(openResult), for: .touchUpInside)
        let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped))
        swipe.direction = .up
        addGestureRecognizer(swipe)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func show() {
        if !UIAccessibility.isReduceMotionEnabled {
            transform = CGAffineTransform(translationX: 0, y: -12)
            alpha = 0.2
            UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction, .curveEaseOut]) {
                self.transform = .identity
                self.alpha = 1
            }
        }
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: accessibilityLabel)
        }
        expiry = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                guard let self, Self.current === self else { return }
                if isTracking || (UIAccessibility.isVoiceOverRunning && accessibilityElementIsFocused()) { continue }
                dismiss()
                return
            }
        }
    }

    @objc private func openResult() {
        guard Self.current === self, isUserInteractionEnabled,
              let scene = window?.windowScene, scene.activationState == .foregroundActive,
              let packet = ShareDelivery.read(result.request) else { return }
        clear()
        Incoming.shared.receive(ShareRequest(packet: packet, scene: scene.session.persistentIdentifier,
                                            resultBatch: result.batch))
    }

    override func accessibilityActivate() -> Bool { openResult(); return true }
    override func accessibilityPerformEscape() -> Bool { dismiss(); return true }
    @objc private func swiped() { dismiss() }
    @objc private func inactive(_ note: Notification) { clear() }

    private func dismiss() {
        expiry?.cancel()
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        guard !UIAccessibility.isReduceMotionEnabled else { clear(); return }
        UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
            self.alpha = 0
            self.transform = CGAffineTransform(translationX: 0, y: -12)
        } completion: { [weak self] _ in self?.clear() }
    }

    private func clear() {
        expiry?.cancel()
        expiry = nil
        NotificationCenter.default.removeObserver(self)
        if Self.current === self { Self.current = nil }
        removeFromSuperview()
    }
}
