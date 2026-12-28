import AVFoundation
import UIKit

/// Covers the whole screen with the current video and a stop button.
final class MediaStageView: UIView {
    var onStop: (() -> Void)?

    private final class PlayerView: UIView {
        override class var layerClass: AnyClass { return AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { return layer as! AVPlayerLayer }
    }

    private let playerView = PlayerView()
    private let spinner = UIActivityIndicatorView(style: .whiteLarge)
    private let stopButton = PressScaleButton(type: .system)
    private var webView: UIView?

    private static let barHeight: CGFloat = 96
    private static let buttonHeight: CGFloat = 48

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isHidden = true
        alpha = 0

        playerView.playerLayer.videoGravity = .resizeAspect
        addSubview(playerView)
        spinner.hidesWhenStopped = true
        addSubview(spinner)

        let palette = MusePalette.standard
        stopButton.setImage(MuseIcons.image(.stop, size: 16), for: .normal)
        stopButton.setTitle("  停止", for: .normal)
        stopButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        stopButton.setTitleColor(palette.primaryText, for: .normal)
        stopButton.tintColor = palette.primaryText
        // Opaque enough to stay visible over a bright picture that reaches the corner.
        stopButton.backgroundColor = UIColor(white: 0.13, alpha: 0.88)
        stopButton.layer.borderColor = UIColor(white: 1.0, alpha: 0.24).cgColor
        stopButton.layer.borderWidth = 1
        stopButton.layer.cornerRadius = Self.buttonHeight / 2
        stopButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 26, bottom: 0, right: 26)
        stopButton.addTarget(self, action: #selector(tapStop), for: .touchUpInside)
        addSubview(stopButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func update(backend: MediaBackend?, snapshot: MediaSnapshot) {
        // Also while hidden: a paused web page has to stay in the window to resume after a call.
        let nextWebView = (backend as? YouTubeBackend)?.webView
        if webView !== nextWebView {
            webView?.removeFromSuperview()
            webView = nextWebView
            if let view = nextWebView {
                insertSubview(view, belowSubview: stopButton)
                setNeedsLayout()
            }
        }
        let player = (backend as? VideoBackend)?.player
        if playerView.playerLayer.player !== player {
            playerView.playerLayer.player = player
        }
        guard snapshot.showsVideo else {
            hide()
            return
        }
        // YouTube's terms forbid drawing over its player, which shows its own progress.
        if snapshot.state == .loading && webView == nil {
            spinner.startAnimating()
        } else {
            spinner.stopAnimating()
        }
        show()
    }

    private func show() {
        guard isHidden || alpha < 1 else { return }
        isHidden = false
        UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
            self.alpha = 1
        }
    }

    // Not animated: a call takes the screen at once, and a finished player has nothing left to fade out.
    private func hide() {
        layer.removeAllAnimations()
        alpha = 0
        isHidden = true
        spinner.stopAnimating()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerView.frame = bounds
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)

        // The bars keep the stop button off the YouTube player on any screen shape.
        let area = bounds.insetBy(dx: 0, dy: Self.barHeight)
        let width = min(area.width, area.height * 16 / 9)
        webView?.frame = CGRect(
            x: area.midX - width / 2, y: area.midY - width * 9 / 32, width: width, height: width * 9 / 16
        ).integral

        let size = CGSize(width: stopButton.intrinsicContentSize.width, height: Self.buttonHeight)
        stopButton.frame = CGRect(
            x: bounds.maxX - safeAreaInsets.right - 36 - size.width,
            y: bounds.maxY - safeAreaInsets.bottom - (Self.barHeight + size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    @objc private func tapStop() {
        onStop?()
    }
}
