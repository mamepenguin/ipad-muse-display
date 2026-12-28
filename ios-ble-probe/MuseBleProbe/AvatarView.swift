import AVFoundation
import UIKit

enum AvatarMood {
    case idle
    case waking
    case working
}

enum AvatarAuraStyle {
    case calm
    case pulse
    case spin
}

/// Circular avatar display backed by official MP4 loops (video-only AVPlayerLooper)
/// with soft state aura, still-image fallback, and low-glare night tint for iOS 12+.
final class AvatarView: UIView {
    private let auraContainer = UIView()
    private let haloLayer = CAShapeLayer()
    private let spinArcLayer = CAShapeLayer()

    private let mediaContainer = UIView()
    private let imageView = UIImageView()
    private let playerLayer = AVPlayerLayer()
    private let placeholderLabel = UILabel()
    private let nightTintView = UIView()
    private let borderRingLayer = CAShapeLayer()

    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var currentClipURL: URL?
    private var assets = AvatarAssets()
    private var assetCache: [URL: AVAsset] = [:]
    private var currentMood: AvatarMood = .idle
    private var currentAuraStyle: AvatarAuraStyle = .calm
    private var isNightDimmed = false

    /// Holds the clip still while something covers the avatar: the A7 should not decode two videos at once.
    var isCovered = false {
        didSet {
            guard isCovered != oldValue else { return }
            if isCovered {
                queuePlayer?.pause()
            } else {
                queuePlayer?.play()
            }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        clipsToBounds = false

        // Ambient aura sits behind the circular avatar.
        auraContainer.translatesAutoresizingMaskIntoConstraints = false
        auraContainer.isUserInteractionEnabled = false
        addSubview(auraContainer)
        NSLayoutConstraint.activate([
            auraContainer.topAnchor.constraint(equalTo: topAnchor, constant: -14),
            auraContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -14),
            auraContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 14),
            auraContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 14),
        ])

        haloLayer.fillColor = UIColor.clear.cgColor
        haloLayer.lineWidth = 10
        haloLayer.strokeColor = UIColor(red: 0.29, green: 0.54, blue: 0.72, alpha: 0.26).cgColor
        haloLayer.opacity = 0.75
        auraContainer.layer.addSublayer(haloLayer)

        spinArcLayer.fillColor = UIColor.clear.cgColor
        spinArcLayer.lineWidth = 3.5
        spinArcLayer.lineCap = .round
        spinArcLayer.strokeStart = 0.0
        spinArcLayer.strokeEnd = 0.32
        spinArcLayer.strokeColor = UIColor(red: 0.68, green: 0.48, blue: 0.98, alpha: 0.95).cgColor
        spinArcLayer.isHidden = true
        auraContainer.layer.addSublayer(spinArcLayer)

        // Circular clipped avatar media container.
        mediaContainer.backgroundColor = UIColor(red: 0.055, green: 0.095, blue: 0.145, alpha: 1.0)
        mediaContainer.layer.masksToBounds = true
        mediaContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mediaContainer)
        NSLayoutConstraint.activate([
            mediaContainer.topAnchor.constraint(equalTo: topAnchor),
            mediaContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            mediaContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            mediaContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        mediaContainer.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: mediaContainer.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: mediaContainer.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: mediaContainer.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: mediaContainer.bottomAnchor),
        ])

        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.isHidden = true
        mediaContainer.layer.addSublayer(playerLayer)

        placeholderLabel.text = "M"
        placeholderLabel.font = UIFont.systemFont(ofSize: 96, weight: .ultraLight)
        placeholderLabel.textColor = UIColor(red: 0.48, green: 0.80, blue: 0.96, alpha: 0.82)
        placeholderLabel.textAlignment = .center
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        mediaContainer.addSubview(placeholderLabel)
        NSLayoutConstraint.activate([
            placeholderLabel.centerXAnchor.constraint(equalTo: mediaContainer.centerXAnchor),
            placeholderLabel.centerYAnchor.constraint(equalTo: mediaContainer.centerYAnchor),
        ])

        // Warm dark-amber tint used in night mode to tame bright avatar frames on LCD.
        nightTintView.backgroundColor = UIColor(red: 0.18, green: 0.04, blue: 0.03, alpha: 1.0)
        nightTintView.alpha = 0.0
        nightTintView.isUserInteractionEnabled = false
        nightTintView.translatesAutoresizingMaskIntoConstraints = false
        mediaContainer.addSubview(nightTintView)
        NSLayoutConstraint.activate([
            nightTintView.topAnchor.constraint(equalTo: mediaContainer.topAnchor),
            nightTintView.leadingAnchor.constraint(equalTo: mediaContainer.leadingAnchor),
            nightTintView.trailingAnchor.constraint(equalTo: mediaContainer.trailingAnchor),
            nightTintView.bottomAnchor.constraint(equalTo: mediaContainer.bottomAnchor),
        ])

        borderRingLayer.fillColor = UIColor.clear.cgColor
        borderRingLayer.lineWidth = 1.5
        borderRingLayer.strokeColor = UIColor(white: 1.0, alpha: 0.14).cgColor
        mediaContainer.layer.addSublayer(borderRingLayer)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let side = min(bounds.width, bounds.height)
        let circlePath = UIBezierPath(ovalIn: mediaContainer.bounds.insetBy(dx: 0.75, dy: 0.75)).cgPath
        mediaContainer.layer.cornerRadius = side / 2.0
        playerLayer.frame = mediaContainer.bounds
        borderRingLayer.frame = mediaContainer.bounds
        borderRingLayer.path = circlePath

        let auraBounds = auraContainer.bounds
        haloLayer.frame = auraBounds
        haloLayer.path = UIBezierPath(ovalIn: auraBounds.insetBy(dx: 6, dy: 6)).cgPath

        spinArcLayer.frame = auraBounds
        spinArcLayer.path = UIBezierPath(ovalIn: auraBounds.insetBy(dx: 4, dy: 4)).cgPath
    }

    func updateAssets(_ newAssets: AvatarAssets) {
        self.assets = newAssets
        assetCache.removeAll()
        if let stillURL = newAssets.stillURL,
           let data = try? Data(contentsOf: stillURL),
           let image = UIImage(data: data) {
            imageView.image = image
            placeholderLabel.isHidden = true
        } else {
            placeholderLabel.isHidden = (newAssets.idleClipURL != nil)
        }
        applyMoodClip()
    }

    func setMood(_ mood: AvatarMood, accentColor: UIColor, borderColor: UIColor, auraStyle: AvatarAuraStyle, keepCurrentClip: Bool = false) {
        haloLayer.strokeColor = accentColor.withAlphaComponent(auraStyle == .calm ? 0.24 : 0.42).cgColor
        spinArcLayer.strokeColor = accentColor.withAlphaComponent(0.95).cgColor
        borderRingLayer.strokeColor = borderColor.cgColor

        if currentAuraStyle != auraStyle {
            currentAuraStyle = auraStyle
            applyAuraAnimation(auraStyle)
        }

        guard !keepCurrentClip, currentMood != mood else { return }
        currentMood = mood
        applyMoodClip()
    }

    func setNightMode(_ night: Bool, tintAlpha: CGFloat) {
        isNightDimmed = night
        UIView.animate(withDuration: 0.28, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.nightTintView.alpha = night ? tintAlpha : 0.0
            self.mediaContainer.alpha = night ? 0.72 : 1.0
            self.haloLayer.opacity = night ? 0.42 : 0.78
        }
    }

    private func applyAuraAnimation(_ style: AvatarAuraStyle) {
        haloLayer.removeAnimation(forKey: "pulse")
        haloLayer.removeAnimation(forKey: "pulseOpacity")
        spinArcLayer.removeAnimation(forKey: "spin")

        switch style {
        case .calm:
            spinArcLayer.isHidden = true
            haloLayer.opacity = isNightDimmed ? 0.42 : 0.65

        case .pulse:
            spinArcLayer.isHidden = true
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.98
            scale.toValue = 1.045
            scale.duration = 1.6
            scale.autoreverses = true
            scale.repeatCount = .infinity
            scale.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            haloLayer.add(scale, forKey: "pulse")

            let op = CABasicAnimation(keyPath: "opacity")
            op.fromValue = 0.45
            op.toValue = 0.95
            op.duration = 1.6
            op.autoreverses = true
            op.repeatCount = .infinity
            op.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            haloLayer.add(op, forKey: "pulseOpacity")

        case .spin:
            spinArcLayer.isHidden = false
            haloLayer.opacity = 0.35
            let rot = CABasicAnimation(keyPath: "transform.rotation.z")
            rot.fromValue = 0
            rot.toValue = CGFloat.pi * 2.0
            rot.duration = 3.2
            rot.repeatCount = .infinity
            spinArcLayer.add(rot, forKey: "spin")
        }
    }

    private func applyMoodClip() {
        let target: URL?
        switch currentMood {
        case .idle:
            target = assets.idleClipURL
        case .waking:
            target = assets.wakingClipURL ?? assets.idleClipURL
        case .working:
            target = assets.workingClipURL ?? assets.idleClipURL
        }

        guard let clipURL = target else {
            stopVideo()
            return
        }
        guard clipURL != currentClipURL || queuePlayer == nil else {
            if !isCovered { queuePlayer?.play() }
            return
        }

        stopVideo()
        currentClipURL = clipURL
        let item = makeVideoOnlyPlayerItem(url: clipURL)
        let player = AVQueuePlayer()
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        let newLooper = AVPlayerLooper(player: player, templateItem: item)
        self.queuePlayer = player
        self.looper = newLooper
        playerLayer.player = player
        playerLayer.isHidden = false
        placeholderLabel.isHidden = true
        if !isCovered { player.play() }
    }

    private func makeVideoOnlyPlayerItem(url: URL) -> AVPlayerItem {
        if let cached = assetCache[url] {
            return AVPlayerItem(asset: cached)
        }
        let asset = AVURLAsset(url: url)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else {
            assetCache[url] = asset
            return AVPlayerItem(asset: asset)
        }
        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            assetCache[url] = asset
            return AVPlayerItem(asset: asset)
        }
        do {
            try compTrack.insertTimeRange(CMTimeRange(start: .zero, duration: asset.duration), of: videoTrack, at: .zero)
            compTrack.preferredTransform = videoTrack.preferredTransform
            assetCache[url] = composition
            return AVPlayerItem(asset: composition)
        } catch {
            assetCache[url] = asset
            return AVPlayerItem(asset: asset)
        }
    }

    func stopVideo() {
        queuePlayer?.pause()
        looper?.disableLooping()
        looper = nil
        queuePlayer = nil
        playerLayer.player = nil
        playerLayer.isHidden = true
        currentClipURL = nil
    }
}
