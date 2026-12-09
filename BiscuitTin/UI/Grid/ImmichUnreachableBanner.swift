import UIKit

/// Two-line warm-amber translucent banner sitting directly beneath the navigation bar when the
/// configured Immich server cannot be reached (e.g. Tailscale/VPN disconnected).
///
/// Extends `additionalSafeAreaInsets.top` just like `BackupInfoBar` so the grid scrolls beneath
/// it and starts cleanly below it. Offers explicit `Retry` and `Dismiss` actions; the body is
/// non-interactive because Settings is already right above it in the navigation bar.
final class ImmichUnreachableBanner: UIView {

    var onRetry: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let tintView = UIView()
    private let separatorView = UIView()
    private let iconView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private let dismissButton = UIButton(type: .system)

    /// High-contrast warm amber for icons and button text across both appearances.
    private static let accentColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? .systemOrange
            : UIColor(red: 0.78, green: 0.41, blue: 0.0, alpha: 1.0)
    }

    private static let tintOverlayColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.systemOrange.withAlphaComponent(0.16)
            : UIColor.systemOrange.withAlphaComponent(0.13)
    }

    private static let separatorColor = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor.systemOrange.withAlphaComponent(0.30)
            : UIColor.systemOrange.withAlphaComponent(0.28)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "immichBanner"
        clipsToBounds = true
        // The banner sits inside the top safe-area strip below the navigation bar; inheriting
        // the window's top safe area into `layoutMargins` would inflate its own height.
        insetsLayoutMarginsFromSafeArea = false

        blurView.translatesAutoresizingMaskIntoConstraints = false
        blurView.isUserInteractionEnabled = false
        addSubview(blurView)

        tintView.translatesAutoresizingMaskIntoConstraints = false
        tintView.backgroundColor = Self.tintOverlayColor
        tintView.isUserInteractionEnabled = false
        addSubview(tintView)

        separatorView.translatesAutoresizingMaskIntoConstraints = false
        separatorView.backgroundColor = Self.separatorColor
        separatorView.isUserInteractionEnabled = false
        addSubview(separatorView)

        iconView.image = UIImage(
            systemName: "exclamationmark.icloud.fill",
            withConfiguration: UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .medium)
        )
        iconView.tintColor = Self.accentColor
        iconView.contentMode = .scaleAspectFit
        iconView.translatesAutoresizingMaskIntoConstraints = false

        spinner.color = Self.accentColor
        spinner.hidesWhenStopped = true
        spinner.transform = CGAffineTransform(scaleX: 0.8, y: 0.8)
        spinner.translatesAutoresizingMaskIntoConstraints = false

        let iconContainer = UIView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(iconView)
        iconContainer.addSubview(spinner)

        titleLabel.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(
            for: .systemFont(ofSize: 13, weight: .semibold)
        )
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.setContentHuggingPriority(.required, for: .vertical)
        titleLabel.accessibilityIdentifier = "immichBanner.title"

        subtitleLabel.font = .preferredFont(forTextStyle: .caption1)
        subtitleLabel.adjustsFontForContentSizeCategory = true
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 1
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        subtitleLabel.setContentHuggingPriority(.required, for: .vertical)
        subtitleLabel.accessibilityIdentifier = "immichBanner.subtitle"

        let textStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
        textStack.axis = .vertical
        textStack.spacing = 2
        textStack.alignment = .leading
        textStack.setContentHuggingPriority(.required, for: .vertical)
        textStack.setContentCompressionResistancePriority(.required, for: .vertical)
        textStack.translatesAutoresizingMaskIntoConstraints = false

        var retryConfig = UIButton.Configuration.tinted()
        retryConfig.cornerStyle = .capsule
        retryConfig.buttonSize = .mini
        retryConfig.baseForegroundColor = Self.accentColor
        retryConfig.baseBackgroundColor = .systemOrange
        retryConfig.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 11, bottom: 5, trailing: 11)
        retryConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
            return out
        }
        retryConfig.title = "Retry"
        retryButton.configuration = retryConfig
        retryButton.setContentHuggingPriority(.required, for: .horizontal)
        retryButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.accessibilityIdentifier = "immichBanner.retryButton"
        retryButton.accessibilityLabel = "Retry connecting to Immich"
        retryButton.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)

        var dismissConfig = UIButton.Configuration.plain()
        dismissConfig.image = UIImage(
            systemName: "xmark",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )
        dismissConfig.baseForegroundColor = .secondaryLabel
        dismissConfig.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 6, bottom: 7, trailing: 6)
        dismissButton.configuration = dismissConfig
        dismissButton.setContentHuggingPriority(.required, for: .horizontal)
        dismissButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.accessibilityIdentifier = "immichBanner.dismissButton"
        dismissButton.accessibilityLabel = "Dismiss offline notice"
        dismissButton.addAction(UIAction { [weak self] _ in self?.onDismiss?() }, for: .touchUpInside)

        let trailingStack = UIStackView(arrangedSubviews: [retryButton, dismissButton])
        trailingStack.axis = .horizontal
        trailingStack.spacing = 2
        trailingStack.alignment = .center
        trailingStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconContainer)
        addSubview(textStack)
        addSubview(trailingStack)

        directionalLayoutMargins = NSDirectionalEdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 8)

        NSLayoutConstraint.activate([
            blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
            blurView.trailingAnchor.constraint(equalTo: trailingAnchor),
            blurView.topAnchor.constraint(equalTo: topAnchor),
            blurView.bottomAnchor.constraint(equalTo: bottomAnchor),

            tintView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintView.topAnchor.constraint(equalTo: topAnchor),
            tintView.bottomAnchor.constraint(equalTo: bottomAnchor),

            separatorView.leadingAnchor.constraint(equalTo: leadingAnchor),
            separatorView.trailingAnchor.constraint(equalTo: trailingAnchor),
            separatorView.bottomAnchor.constraint(equalTo: bottomAnchor),
            separatorView.heightAnchor.constraint(equalToConstant: 0.5),

            iconContainer.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            iconContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconContainer.widthAnchor.constraint(equalToConstant: 20),
            iconContainer.heightAnchor.constraint(equalToConstant: 20),

            iconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            spinner.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: iconContainer.trailingAnchor, constant: 10),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -8),
            textStack.topAnchor.constraint(equalTo: layoutMarginsGuide.topAnchor),
            textStack.bottomAnchor.constraint(equalTo: layoutMarginsGuide.bottomAnchor),

            trailingStack.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Updates copy and spinner state.
    ///
    /// Putting the server host on line 1 and the offline/backup explanation on line 2 keeps both
    /// readable without clipping on narrow iPhone screens.
    func configure(host: String?, subtitle: String, isChecking: Bool) {
        let target = host ?? "Immich"
        titleLabel.text = isChecking ? "Reconnecting to \(target)…" : "Can’t reach \(target)"
        subtitleLabel.text = subtitle

        iconView.isHidden = isChecking
        if isChecking {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
        retryButton.isEnabled = !isChecking
    }

    /// Formats the subtitle for the given surface and backup queue count.
    static func subtitle(isPartnerLibrary: Bool, backupWaitingCount: Int) -> String {
        if !isPartnerLibrary, backupWaitingCount > 0 {
            let noun = backupWaitingCount == 1 ? "item" : "items"
            return "\(backupWaitingCount) \(noun) waiting to back up"
        }
        return isPartnerLibrary ? "Showing cached photos" : "Showing local & cached photos"
    }
}
