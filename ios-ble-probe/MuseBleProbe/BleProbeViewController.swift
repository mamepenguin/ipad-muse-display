import UIKit

final class BleProbeViewController: UIViewController {
    private let store = GadgetStateStore()
    private lazy var advertiser = BleAdvertiser(store: store)
    private lazy var runtime = MuseRuntime(store: store)

    private let backgroundGradient = CAGradientLayer()

    // Top chrome
    private let statusDot = UIView()
    private let statusLabel = UILabel()
    private let waveView = VoiceWaveView()
    private let topMuteButton = PressScaleButton(type: .system)
    private let dimButton = PressScaleButton(type: .system)
    private let settingsButton = PressScaleButton(type: .system)

    // Left column (Avatar + name)
    private let avatarView = AvatarView()
    private let avatarTapButton = PressScaleButton(type: .custom)
    private let museNameLabel = UILabel()

    // Right column (Ambient clock/card vs live captions)
    private let rightContainer = UIView()
    private let ambientStack = UIStackView()
    private let clockLabel = UILabel()
    private let dateLabel = UILabel()
    private let cardContainer = UIView()
    private let cardHeaderRow = UIStackView()
    private let cardMetaLabel = UILabel()
    private let cardDismissButton = PressScaleButton(type: .system)
    private let cardImageView = UIImageView()
    private let cardLabel = UILabel()

    // Fullscreen image lightbox
    private let lightboxOverlay = UIView()
    private let lightboxImageView = UIImageView()
    private let lightboxCaptionLabel = UILabel()

    private let callStack = UIStackView()
    private let callHeaderClock = UILabel()
    private let countdownLabel = UILabel()
    private let transcriptFadeContainer = UIView()
    private let transcriptFadeMask = CAGradientLayer()
    private let transcriptScroll = UIScrollView()
    private let transcriptLabel = UILabel()

    // Bottom chrome
    private let footerBar = UIView()
    private let callPill = UIView()
    private let bargeInButton = PressScaleButton(type: .system)
    private let callMuteButton = PressScaleButton(type: .system)
    private let endCallButton = PressScaleButton(type: .system)
    private let pairPillButton = PressScaleButton(type: .system)
    private let mediaStopButton = PressScaleButton(type: .system)
    private let mediaStage = MediaStageView()

    private var clockCenterOffsetX: NSLayoutConstraint?
    private var clockCenterOffsetY: NSLayoutConstraint?
    private var uiTimer: Timer?
    private var driftStep = 0

    private var logLines: [String] = []
    private var lastMicRms = 0
    private var connectionPaused = false
    private var nightDimmed = false
    private var savedBrightness: CGFloat?
    private var currentMuseName: String = "Muse"
    private var currentState: MuseRuntimeState = .connecting("接続中...")
    private var isInCall = false
    private var lastStatusDotPulse = false
    private var currentCountdown: Int?
    private var pinnedDisplayCard = ""
    private var latestChatMessage: String?
    private var latestChatTimestamp: String?
    private var latestChatImage: UIImage?
    private var latestChatImageAt: Date?
    private var agentActivityText: String?
    private var mediaStoppable = false

    private let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "M月d日（E）"
        return f
    }()
    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var palette: MusePalette {
        return nightDimmed ? .night : .standard
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = palette.backgroundTop
        setupBackground()
        setupUI()
        applyPalette(animated: false)

        advertiser.delegate = self
        runtime.delegate = self

        updateDisplayCard(store.loadDisplayCard())
        appendLog("iOS \(UIDevice.current.systemVersion) / \(UIDevice.current.model)")
        appendLog("Identity: node_id=\(runtime.identity.setupNodeId)")

        if store.loadPairing() != nil {
            applyState(.connecting("接続中..."))
            runtime.start()
        } else {
            applyState(.unpaired)
            advertiser.activate()
        }

        updateClock()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        backgroundGradient.frame = view.bounds
        transcriptFadeMask.frame = transcriptFadeContainer.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        restoreBrightnessIfNeeded()
    }

    deinit {
        uiTimer?.invalidate()
        restoreBrightnessIfNeeded()
        runtime.stop()
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    private func setupBackground() {
        backgroundGradient.type = .radial
        backgroundGradient.startPoint = CGPoint(x: 0.25, y: 0.50)
        backgroundGradient.endPoint = CGPoint(x: 0.92, y: 1.05)
        backgroundGradient.locations = [0.0, 0.72, 1.0]
        backgroundGradient.colors = [
            palette.backgroundGlow.cgColor,
            palette.backgroundTop.cgColor,
            palette.backgroundTop.cgColor,
        ]
        view.layer.insertSublayer(backgroundGradient, at: 0)
    }

    private func setupUI() {
        let guide = view.safeAreaLayoutGuide

        // Top-left status indicator
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        statusDot.layer.cornerRadius = 4.5
        statusDot.layer.shadowRadius = 7
        statusDot.layer.shadowOpacity = 0.85
        statusDot.layer.shadowOffset = .zero

        statusLabel.font = UIFont.systemFont(ofSize: 13.5, weight: .medium)
        statusLabel.text = "接続中..."

        waveView.translatesAutoresizingMaskIntoConstraints = false
        waveView.widthAnchor.constraint(equalToConstant: 24).isActive = true
        waveView.heightAnchor.constraint(equalToConstant: 16).isActive = true
        waveView.setAnimating(false)

        let statusStack = UIStackView(arrangedSubviews: [statusDot, statusLabel, waveView])
        statusStack.axis = .horizontal
        statusStack.spacing = 9
        statusStack.alignment = .center
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusStack)

        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9),
        ])

        // Top-right minimal icon controls
        styleCircleIconButton(topMuteButton, icon: .mic, action: #selector(tapMute))
        styleCircleIconButton(dimButton, icon: .moon, action: #selector(tapDim))
        styleCircleIconButton(settingsButton, icon: .gear, action: #selector(tapSettings))

        let topControls = UIStackView(arrangedSubviews: [topMuteButton, dimButton, settingsButton])
        topControls.axis = .horizontal
        topControls.spacing = 10
        topControls.alignment = .center
        topControls.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topControls)

        // Main 2-column ambient body
        let body = UIStackView()
        body.axis = .horizontal
        body.spacing = 52
        body.alignment = .center
        body.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(body)

        // Left column: circular avatar + name
        let avatarHost = UIView()
        avatarHost.translatesAutoresizingMaskIntoConstraints = false
        avatarHost.clipsToBounds = false

        avatarView.translatesAutoresizingMaskIntoConstraints = false
        avatarView.isUserInteractionEnabled = false
        avatarHost.addSubview(avatarView)

        avatarTapButton.translatesAutoresizingMaskIntoConstraints = false
        avatarTapButton.backgroundColor = .clear
        avatarTapButton.layer.cornerRadius = 148
        avatarTapButton.accessibilityLabel = "話す / 通話を終了"
        avatarTapButton.addTarget(self, action: #selector(avatarTouchDown), for: [.touchDown, .touchDragEnter])
        avatarTapButton.addTarget(self, action: #selector(avatarTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
        avatarTapButton.addTarget(self, action: #selector(tapTalk), for: .touchUpInside)
        avatarHost.addSubview(avatarTapButton)

        NSLayoutConstraint.activate([
            avatarHost.widthAnchor.constraint(equalToConstant: 296),
            avatarHost.heightAnchor.constraint(equalToConstant: 296),
            avatarView.topAnchor.constraint(equalTo: avatarHost.topAnchor),
            avatarView.leadingAnchor.constraint(equalTo: avatarHost.leadingAnchor),
            avatarView.trailingAnchor.constraint(equalTo: avatarHost.trailingAnchor),
            avatarView.bottomAnchor.constraint(equalTo: avatarHost.bottomAnchor),
            avatarTapButton.topAnchor.constraint(equalTo: avatarHost.topAnchor),
            avatarTapButton.leadingAnchor.constraint(equalTo: avatarHost.leadingAnchor),
            avatarTapButton.trailingAnchor.constraint(equalTo: avatarHost.trailingAnchor),
            avatarTapButton.bottomAnchor.constraint(equalTo: avatarHost.bottomAnchor),
        ])

        museNameLabel.text = "Muse"
        museNameLabel.font = UIFont.systemFont(ofSize: 19, weight: .medium)
        museNameLabel.textAlignment = .center

        let leftCol = UIStackView(arrangedSubviews: [avatarHost, museNameLabel])
        leftCol.axis = .vertical
        leftCol.spacing = 20
        leftCol.alignment = .center
        leftCol.translatesAutoresizingMaskIntoConstraints = false
        leftCol.widthAnchor.constraint(equalToConstant: 340).isActive = true

        // Right column
        rightContainer.translatesAutoresizingMaskIntoConstraints = false
        rightContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        setupAmbientView()
        setupCallView()

        body.addArrangedSubview(leftCol)
        body.addArrangedSubview(rightContainer)

        // Bottom minimal chrome
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        footerBar.layer.cornerRadius = 2
        footerBar.isUserInteractionEnabled = false
        view.addSubview(footerBar)

        setupCallPill()
        setupPairPill()
        setupMediaStopButton()
        setupLightbox()
        setupMediaStage()

        NSLayoutConstraint.activate([
            statusStack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 40),
            statusStack.centerYAnchor.constraint(equalTo: topControls.centerYAnchor),

            topControls.topAnchor.constraint(equalTo: guide.topAnchor, constant: 24),
            topControls.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -36),

            body.topAnchor.constraint(equalTo: topControls.bottomAnchor, constant: 12),
            body.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 44),
            body.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -48),
            body.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -88),

            rightContainer.heightAnchor.constraint(equalTo: body.heightAnchor, constant: -24),

            footerBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            footerBar.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -28),
            footerBar.widthAnchor.constraint(equalToConstant: 96),
            footerBar.heightAnchor.constraint(equalToConstant: 4),

            callPill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            callPill.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -20),
            callPill.heightAnchor.constraint(equalToConstant: 52),

            pairPillButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            pairPillButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -20),
            pairPillButton.heightAnchor.constraint(equalToConstant: 44),

            mediaStopButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            mediaStopButton.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -20),
            mediaStopButton.heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    private func setupAmbientView() {
        ambientStack.axis = .vertical
        ambientStack.spacing = 10
        ambientStack.alignment = .leading
        ambientStack.translatesAutoresizingMaskIntoConstraints = false
        rightContainer.addSubview(ambientStack)

        clockLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 136, weight: .light)
        clockLabel.adjustsFontSizeToFitWidth = true
        clockLabel.minimumScaleFactor = 0.7

        dateLabel.font = UIFont.systemFont(ofSize: 24, weight: .medium)

        cardContainer.layer.cornerRadius = 18
        cardContainer.layer.borderWidth = 1
        cardContainer.isHidden = true

        cardMetaLabel.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        cardDismissButton.setTitle("×", for: .normal)
        cardDismissButton.titleLabel?.font = UIFont.systemFont(ofSize: 16, weight: .medium)
        cardDismissButton.widthAnchor.constraint(equalToConstant: 24).isActive = true
        cardDismissButton.heightAnchor.constraint(equalToConstant: 20).isActive = true
        cardDismissButton.addTarget(self, action: #selector(tapDismissChatCard), for: .touchUpInside)

        cardHeaderRow.axis = .horizontal
        cardHeaderRow.alignment = .center
        cardHeaderRow.distribution = .equalSpacing
        cardHeaderRow.addArrangedSubview(cardMetaLabel)
        cardHeaderRow.addArrangedSubview(cardDismissButton)
        cardHeaderRow.isHidden = true

        cardImageView.contentMode = .scaleAspectFill
        cardImageView.clipsToBounds = true
        cardImageView.layer.cornerRadius = 12
        cardImageView.isUserInteractionEnabled = true
        cardImageView.isHidden = true
        cardImageView.heightAnchor.constraint(equalToConstant: 196).isActive = true
        let imgTap = UITapGestureRecognizer(target: self, action: #selector(tapOpenLightbox))
        cardImageView.addGestureRecognizer(imgTap)

        cardLabel.font = UIFont.systemFont(ofSize: 19, weight: .regular)
        cardLabel.numberOfLines = 6

        let cardInner = UIStackView(arrangedSubviews: [cardHeaderRow, cardImageView, cardLabel])
        cardInner.axis = .vertical
        cardInner.spacing = 8
        cardInner.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(cardInner)
        NSLayoutConstraint.activate([
            cardInner.topAnchor.constraint(equalTo: cardContainer.topAnchor, constant: 13),
            cardInner.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor, constant: 18),
            cardInner.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor, constant: -16),
            cardInner.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor, constant: -14),
        ])

        ambientStack.addArrangedSubview(clockLabel)
        ambientStack.addArrangedSubview(dateLabel)
        ambientStack.addArrangedSubview(cardContainer)
        ambientStack.setCustomSpacing(24, after: dateLabel)

        cardContainer.widthAnchor.constraint(equalTo: rightContainer.widthAnchor).isActive = true

        let offsetX = ambientStack.leadingAnchor.constraint(equalTo: rightContainer.leadingAnchor, constant: 0)
        let offsetY = ambientStack.centerYAnchor.constraint(equalTo: rightContainer.centerYAnchor, constant: -6)
        clockCenterOffsetX = offsetX
        clockCenterOffsetY = offsetY

        NSLayoutConstraint.activate([
            offsetX,
            offsetY,
            ambientStack.trailingAnchor.constraint(lessThanOrEqualTo: rightContainer.trailingAnchor),
        ])
    }

    private func setupCallView() {
        callStack.axis = .vertical
        callStack.spacing = 14
        callStack.translatesAutoresizingMaskIntoConstraints = false
        callStack.alpha = 0.0
        callStack.isHidden = true
        rightContainer.addSubview(callStack)

        NSLayoutConstraint.activate([
            callStack.topAnchor.constraint(equalTo: rightContainer.topAnchor, constant: 48),
            callStack.leadingAnchor.constraint(equalTo: rightContainer.leadingAnchor),
            callStack.trailingAnchor.constraint(equalTo: rightContainer.trailingAnchor),
            callStack.bottomAnchor.constraint(equalTo: rightContainer.bottomAnchor, constant: -24),
        ])

        callHeaderClock.font = UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .medium)

        countdownLabel.font = UIFont.monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        countdownLabel.textColor = UIColor(red: 0.98, green: 0.75, blue: 0.28, alpha: 1.0)
        countdownLabel.textAlignment = .right
        countdownLabel.isHidden = true

        let callHeader = UIStackView(arrangedSubviews: [callHeaderClock, countdownLabel])
        callHeader.axis = .horizontal
        callHeader.distribution = .equalSpacing
        callHeader.alignment = .center

        transcriptFadeContainer.translatesAutoresizingMaskIntoConstraints = false
        transcriptFadeContainer.backgroundColor = .clear

        transcriptFadeMask.colors = [
            UIColor.clear.cgColor,
            UIColor.black.cgColor,
            UIColor.black.cgColor,
        ]
        transcriptFadeMask.locations = [0.0, 0.16, 1.0]
        transcriptFadeContainer.layer.mask = transcriptFadeMask

        transcriptScroll.backgroundColor = .clear
        transcriptScroll.showsVerticalScrollIndicator = false
        transcriptScroll.alwaysBounceVertical = false
        transcriptScroll.translatesAutoresizingMaskIntoConstraints = false
        transcriptFadeContainer.addSubview(transcriptScroll)

        transcriptLabel.font = UIFont.systemFont(ofSize: 28, weight: .medium)
        transcriptLabel.numberOfLines = 0
        transcriptLabel.translatesAutoresizingMaskIntoConstraints = false
        transcriptScroll.addSubview(transcriptLabel)

        NSLayoutConstraint.activate([
            transcriptScroll.topAnchor.constraint(equalTo: transcriptFadeContainer.topAnchor),
            transcriptScroll.leadingAnchor.constraint(equalTo: transcriptFadeContainer.leadingAnchor),
            transcriptScroll.trailingAnchor.constraint(equalTo: transcriptFadeContainer.trailingAnchor),
            transcriptScroll.bottomAnchor.constraint(equalTo: transcriptFadeContainer.bottomAnchor),

            transcriptLabel.topAnchor.constraint(equalTo: transcriptScroll.topAnchor, constant: 24),
            transcriptLabel.leadingAnchor.constraint(equalTo: transcriptScroll.leadingAnchor),
            transcriptLabel.trailingAnchor.constraint(equalTo: transcriptScroll.trailingAnchor),
            transcriptLabel.bottomAnchor.constraint(equalTo: transcriptScroll.bottomAnchor, constant: -16),
            transcriptLabel.widthAnchor.constraint(equalTo: transcriptScroll.widthAnchor),
        ])

        callStack.addArrangedSubview(callHeader)
        callStack.addArrangedSubview(transcriptFadeContainer)
    }

    private func setupCallPill() {
        callPill.translatesAutoresizingMaskIntoConstraints = false
        callPill.backgroundColor = UIColor(white: 1.0, alpha: 0.08)
        callPill.layer.cornerRadius = 26
        callPill.layer.borderWidth = 1
        callPill.layer.borderColor = UIColor(white: 1.0, alpha: 0.12).cgColor
        callPill.alpha = 0.0
        callPill.isHidden = true
        view.addSubview(callPill)

        bargeInButton.setImage(MuseIcons.image(.pause, size: 15), for: .normal)
        bargeInButton.setTitle("  割り込み", for: .normal)
        bargeInButton.titleLabel?.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        bargeInButton.setTitleColor(UIColor(red: 0.98, green: 0.84, blue: 0.56, alpha: 1.0), for: .normal)
        bargeInButton.tintColor = UIColor(red: 0.98, green: 0.84, blue: 0.56, alpha: 1.0)
        bargeInButton.backgroundColor = UIColor(red: 0.95, green: 0.62, blue: 0.15, alpha: 0.18)
        bargeInButton.layer.cornerRadius = 19
        bargeInButton.layer.borderWidth = 1
        bargeInButton.layer.borderColor = UIColor(red: 0.98, green: 0.72, blue: 0.28, alpha: 0.28).cgColor
        bargeInButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        bargeInButton.heightAnchor.constraint(equalToConstant: 38).isActive = true
        bargeInButton.addTarget(self, action: #selector(tapBargeIn), for: .touchUpInside)

        callMuteButton.setImage(MuseIcons.image(.mic, size: 17), for: .normal)
        callMuteButton.backgroundColor = UIColor(white: 1.0, alpha: 0.10)
        callMuteButton.tintColor = UIColor(red: 0.86, green: 0.90, blue: 0.96, alpha: 1.0)
        callMuteButton.layer.cornerRadius = 19
        callMuteButton.widthAnchor.constraint(equalToConstant: 38).isActive = true
        callMuteButton.heightAnchor.constraint(equalToConstant: 38).isActive = true
        callMuteButton.addTarget(self, action: #selector(tapMute), for: .touchUpInside)

        endCallButton.setImage(MuseIcons.image(.stop, size: 14), for: .normal)
        endCallButton.setTitle("  終了", for: .normal)
        endCallButton.titleLabel?.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        endCallButton.setTitleColor(.white, for: .normal)
        endCallButton.tintColor = .white
        endCallButton.backgroundColor = UIColor(red: 0.82, green: 0.26, blue: 0.24, alpha: 1.0)
        endCallButton.layer.cornerRadius = 19
        endCallButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 18, bottom: 0, right: 18)
        endCallButton.heightAnchor.constraint(equalToConstant: 38).isActive = true
        endCallButton.addTarget(self, action: #selector(tapTalk), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [bargeInButton, callMuteButton, endCallButton])
        stack.axis = .horizontal
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        callPill.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: callPill.topAnchor, constant: 7),
            stack.bottomAnchor.constraint(equalTo: callPill.bottomAnchor, constant: -7),
            stack.leadingAnchor.constraint(equalTo: callPill.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: callPill.trailingAnchor, constant: -8),
        ])
    }

    private func setupPairPill() {
        pairPillButton.translatesAutoresizingMaskIntoConstraints = false
        pairPillButton.setTitle("設定でペアリング", for: .normal)
        pairPillButton.titleLabel?.font = UIFont.systemFont(ofSize: 14.5, weight: .semibold)
        pairPillButton.setTitleColor(UIColor(red: 0.98, green: 0.84, blue: 0.44, alpha: 1.0), for: .normal)
        pairPillButton.backgroundColor = UIColor(red: 0.95, green: 0.72, blue: 0.22, alpha: 0.16)
        pairPillButton.layer.cornerRadius = 22
        pairPillButton.layer.borderWidth = 1
        pairPillButton.layer.borderColor = UIColor(red: 0.98, green: 0.78, blue: 0.34, alpha: 0.38).cgColor
        pairPillButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 22, bottom: 0, right: 22)
        pairPillButton.isHidden = true
        pairPillButton.addTarget(self, action: #selector(tapSettings), for: .touchUpInside)
        view.addSubview(pairPillButton)
    }

    private func setupMediaStopButton() {
        mediaStopButton.translatesAutoresizingMaskIntoConstraints = false
        mediaStopButton.setImage(MuseIcons.image(.stop, size: 16), for: .normal)
        mediaStopButton.setTitle("  停止", for: .normal)
        mediaStopButton.titleLabel?.font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        mediaStopButton.layer.cornerRadius = 24
        mediaStopButton.layer.borderWidth = 1
        mediaStopButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 26, bottom: 0, right: 26)
        mediaStopButton.isHidden = true
        mediaStopButton.addTarget(self, action: #selector(tapStopMedia), for: .touchUpInside)
        view.addSubview(mediaStopButton)
    }

    private func setupMediaStage() {
        mediaStage.frame = view.bounds
        mediaStage.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mediaStage.onStop = { [weak self] in self?.tapStopMedia() }
        view.addSubview(mediaStage)
    }

    private func updateMediaStopButton() {
        guard !isInCall else {
            mediaStopButton.isHidden = true
            return
        }
        mediaStopButton.isHidden = !mediaStoppable
        footerBar.isHidden = mediaStoppable || !pairPillButton.isHidden
    }

    private func setupLightbox() {
        lightboxOverlay.translatesAutoresizingMaskIntoConstraints = false
        lightboxOverlay.backgroundColor = UIColor(white: 0.0, alpha: 0.92)
        lightboxOverlay.alpha = 0.0
        lightboxOverlay.isHidden = true
        let closeTap = UITapGestureRecognizer(target: self, action: #selector(tapCloseLightbox))
        lightboxOverlay.addGestureRecognizer(closeTap)
        view.addSubview(lightboxOverlay)

        lightboxImageView.translatesAutoresizingMaskIntoConstraints = false
        lightboxImageView.contentMode = .scaleAspectFit
        lightboxImageView.layer.cornerRadius = 12
        lightboxImageView.clipsToBounds = true
        lightboxOverlay.addSubview(lightboxImageView)

        lightboxCaptionLabel.translatesAutoresizingMaskIntoConstraints = false
        lightboxCaptionLabel.font = UIFont.systemFont(ofSize: 16, weight: .medium)
        lightboxCaptionLabel.textColor = UIColor(white: 0.92, alpha: 1.0)
        lightboxCaptionLabel.textAlignment = .center
        lightboxCaptionLabel.numberOfLines = 2
        lightboxOverlay.addSubview(lightboxCaptionLabel)

        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            lightboxOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            lightboxOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            lightboxOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            lightboxOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            lightboxImageView.topAnchor.constraint(equalTo: guide.topAnchor, constant: 28),
            lightboxImageView.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 40),
            lightboxImageView.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -40),
            lightboxImageView.bottomAnchor.constraint(equalTo: lightboxCaptionLabel.topAnchor, constant: -14),

            lightboxCaptionLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 48),
            lightboxCaptionLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -48),
            lightboxCaptionLabel.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -24),
        ])
    }

    private func styleCircleIconButton(_ btn: PressScaleButton, icon: MuseIcons.Kind, action: Selector) {
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.setImage(MuseIcons.image(icon, size: 19), for: .normal)
        btn.layer.cornerRadius = 20
        btn.layer.borderWidth = 1
        btn.widthAnchor.constraint(equalToConstant: 40).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 40).isActive = true
        btn.addTarget(self, action: action, for: .touchUpInside)
    }

    private func applyPalette(animated: Bool) {
        let p = palette
        let apply = {
            self.view.backgroundColor = p.backgroundTop
            self.backgroundGradient.colors = [
                p.backgroundGlow.cgColor,
                p.backgroundTop.cgColor,
                p.backgroundTop.cgColor,
            ]
            self.clockLabel.textColor = p.primaryText
            self.dateLabel.textColor = p.secondaryText
            self.museNameLabel.textColor = self.nightDimmed ? p.primaryText : UIColor(red: 0.86, green: 0.90, blue: 0.95, alpha: 1.0)
            self.statusLabel.textColor = p.secondaryText
            self.callHeaderClock.textColor = p.secondaryText
            self.transcriptLabel.textColor = self.nightDimmed ? p.primaryText : UIColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)

            self.cardContainer.backgroundColor = p.cardFill
            self.cardContainer.layer.borderColor = p.cardBorder.cgColor
            self.cardMetaLabel.textColor = p.secondaryText
            self.cardDismissButton.setTitleColor(p.secondaryText, for: .normal)
            self.cardLabel.textColor = self.nightDimmed ? p.primaryText : UIColor(red: 0.92, green: 0.95, blue: 0.99, alpha: 1.0)
            self.cardImageView.alpha = self.nightDimmed ? 0.45 : 1.0

            self.footerBar.backgroundColor = p.footerBar

            let muted = self.runtime.audio.isMuted
            self.updateMuteAppearance(muted: muted)

            self.dimButton.setImage(MuseIcons.image(self.nightDimmed ? .sun : .moon, size: 19), for: .normal)
            self.dimButton.backgroundColor = p.controlFill
            self.dimButton.layer.borderColor = p.controlBorder.cgColor
            self.dimButton.tintColor = p.controlIcon

            self.settingsButton.backgroundColor = p.controlFill
            self.settingsButton.layer.borderColor = p.controlBorder.cgColor
            self.settingsButton.tintColor = p.controlIcon

            self.mediaStopButton.backgroundColor = p.controlFill
            self.mediaStopButton.layer.borderColor = p.controlBorder.cgColor
            self.mediaStopButton.tintColor = p.controlIcon
            self.mediaStopButton.setTitleColor(p.controlIcon, for: .normal)
        }

        if animated {
            UIView.animate(withDuration: 0.28, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: apply)
        } else {
            apply()
        }
        avatarView.setNightMode(nightDimmed, tintAlpha: p.avatarNightTintAlpha)
    }

    private func updateMuteAppearance(muted: Bool) {
        let p = palette
        let icon = MuseIcons.image(muted ? .micOff : .mic, size: 18)
        topMuteButton.setImage(icon, for: .normal)
        callMuteButton.setImage(icon, for: .normal)

        if muted {
            let redBg = UIColor(red: 0.80, green: 0.24, blue: 0.22, alpha: 0.88)
            topMuteButton.backgroundColor = redBg
            topMuteButton.layer.borderColor = UIColor(red: 0.96, green: 0.42, blue: 0.40, alpha: 0.55).cgColor
            topMuteButton.tintColor = .white
            callMuteButton.backgroundColor = redBg
            callMuteButton.tintColor = .white
        } else {
            topMuteButton.backgroundColor = p.controlFill
            topMuteButton.layer.borderColor = p.controlBorder.cgColor
            topMuteButton.tintColor = p.controlIcon
            callMuteButton.backgroundColor = UIColor(white: 1.0, alpha: 0.10)
            callMuteButton.tintColor = UIColor(red: 0.86, green: 0.90, blue: 0.96, alpha: 1.0)
        }
    }

    private func tick() {
        updateClock()
        if !isInCall {
            let sec = Calendar.current.component(.second, from: Date())
            if sec == 0 {
                driftStep = (driftStep + 1) % 8
                let dx: CGFloat = [0, 4, 8, 4, 0, -4, -8, -4][driftStep]
                let dy: CGFloat = [0, -3, 0, 3, 6, 3, 0, -3][driftStep]
                clockCenterOffsetX?.constant = max(0, dx + 8)
                clockCenterOffsetY?.constant = dy - 6
                UIView.animate(withDuration: 0.8, delay: 0, options: [.allowUserInteraction]) {
                    self.view.layoutIfNeeded()
                }
            }
        }
    }

    private func updateClock() {
        let now = Date()
        let timeText = clockFormatter.string(from: now)
        let attrClock = NSAttributedString(
            string: timeText,
            attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 136, weight: .light),
                .kern: -4.5,
                .foregroundColor: palette.primaryText,
            ]
        )
        clockLabel.attributedText = attrClock
        callHeaderClock.text = timeText

        let dateText = dateFormatter.string(from: now)
        dateLabel.attributedText = NSAttributedString(
            string: dateText,
            attributes: [
                .font: UIFont.systemFont(ofSize: 24, weight: .medium),
                .kern: 0.8,
                .foregroundColor: palette.secondaryText,
            ]
        )
    }

    private func setTranscriptText(_ text: String) {
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 8
        para.lineBreakMode = .byWordWrapping
        let fg = nightDimmed ? palette.primaryText : UIColor(red: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)
        transcriptLabel.attributedText = NSAttributedString(
            string: text,
            attributes: [
                .font: UIFont.systemFont(ofSize: 28, weight: .medium),
                .kern: -0.3,
                .paragraphStyle: para,
                .foregroundColor: fg,
            ]
        )
    }

    private func updateDisplayCard(_ text: String) {
        pinnedDisplayCard = text.trimmingCharacters(in: .whitespacesAndNewlines)
        renderCard()
    }

    private func renderCard() {
        let hasChatText = (latestChatMessage?.isEmpty == false)
        if latestChatImage != nil || hasChatText {
            let ts = latestChatTimestamp ?? ""
            cardMetaLabel.text = ts.isEmpty ? currentMuseName : "\(currentMuseName)  ・  \(ts)"
            cardHeaderRow.isHidden = false
            if let img = latestChatImage {
                cardImageView.image = img
                cardImageView.isHidden = false
                cardLabel.numberOfLines = 2
                cardLabel.font = UIFont.systemFont(ofSize: 16, weight: .medium)
            } else {
                cardImageView.image = nil
                cardImageView.isHidden = true
                cardLabel.numberOfLines = 6
                cardLabel.font = UIFont.systemFont(ofSize: 19, weight: .regular)
            }
            cardLabel.text = latestChatMessage ?? ""
            cardLabel.isHidden = !hasChatText
            cardContainer.isHidden = false
        } else if !pinnedDisplayCard.isEmpty {
            cardHeaderRow.isHidden = true
            cardImageView.image = nil
            cardImageView.isHidden = true
            cardLabel.numberOfLines = 6
            cardLabel.font = UIFont.systemFont(ofSize: 19, weight: .regular)
            cardLabel.text = pinnedDisplayCard
            cardLabel.isHidden = false
            cardContainer.isHidden = false
        } else {
            cardHeaderRow.isHidden = true
            cardImageView.image = nil
            cardImageView.isHidden = true
            cardLabel.text = ""
            cardContainer.isHidden = true
        }
    }

    @objc private func tapDismissChatCard() {
        latestChatMessage = nil
        latestChatTimestamp = nil
        latestChatImage = nil
        latestChatImageAt = nil
        renderCard()
    }

    @objc private func tapOpenLightbox() {
        guard let img = latestChatImage else { return }
        lightboxImageView.image = img
        lightboxCaptionLabel.text = latestChatMessage ?? ""
        lightboxCaptionLabel.isHidden = (latestChatMessage?.isEmpty != false)
        lightboxOverlay.isHidden = false
        UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.lightboxOverlay.alpha = 1.0
        }
    }

    @objc private func tapCloseLightbox() {
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseIn], animations: {
            self.lightboxOverlay.alpha = 0.0
        }) { _ in
            self.lightboxOverlay.isHidden = true
            self.lightboxImageView.image = nil
        }
    }

    private func setStatusDotBreathing(_ active: Bool) {
        guard lastStatusDotPulse != active else { return }
        lastStatusDotPulse = active
        statusDot.layer.removeAnimation(forKey: "breathe")
        if active {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 0.55
            anim.toValue = 1.0
            anim.duration = 2.2
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            statusDot.layer.add(anim, forKey: "breathe")
        }
    }

    private func transitionMode(inCall: Bool, showPairButton: Bool) {
        if inCall {
            ambientStack.isHidden = true
            ambientStack.alpha = 0
            callStack.isHidden = false
            footerBar.isHidden = true
            pairPillButton.isHidden = true
            callPill.isHidden = false
            UIView.animate(withDuration: 0.28, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                self.callStack.alpha = 1.0
                self.callPill.alpha = 1.0
                self.callPill.transform = .identity
            }
        } else {
            callStack.isHidden = true
            callStack.alpha = 0
            callPill.isHidden = true
            callPill.alpha = 0
            callPill.transform = CGAffineTransform(translationX: 0, y: 10)
            ambientStack.isHidden = false
            pairPillButton.isHidden = !showPairButton
            footerBar.isHidden = showPairButton
            UIView.animate(withDuration: 0.28, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                self.ambientStack.alpha = 1.0
            }
        }
        updateMediaStopButton()
    }

    private func applyState(_ state: MuseRuntimeState) {
        currentState = state
        let n = nightDimmed

        let dotColor: UIColor
        let borderColor: UIColor
        let mood: AvatarMood
        let aura: AvatarAuraStyle
        let text: String
        var speakingWave = false
        var keepClip = false
        var showPair = false
        var nextInCall = false

        switch state {
        case .unpaired:
            dotColor = UIColor(red: 0.98, green: 0.78, blue: 0.35, alpha: 1.0)
            borderColor = dotColor.withAlphaComponent(0.45)
            mood = .idle
            aura = .calm
            text = "BLE ペアリング待機"
            showPair = true

        case .connecting(let step):
            dotColor = UIColor(red: 0.35, green: 0.72, blue: 0.98, alpha: 1.0)
            borderColor = dotColor.withAlphaComponent(0.42)
            mood = .waking
            aura = .pulse
            text = step

        case let .standby(museName, _):
            if let name = museName, !name.isEmpty {
                currentMuseName = name
                museNameLabel.text = name
            }
            if let act = agentActivityText, !act.isEmpty {
                dotColor = UIColor(red: 0.68, green: 0.48, blue: 0.98, alpha: 1.0)
                borderColor = dotColor.withAlphaComponent(0.45)
                mood = .working
                aura = .spin
                text = act
            } else {
                dotColor = n
                    ? UIColor(red: 0.79, green: 0.34, blue: 0.24, alpha: 1.0)
                    : UIColor(red: 0.29, green: 0.54, blue: 0.72, alpha: 1.0)
                borderColor = palette.avatarBorder
                mood = .idle
                aura = .calm
                text = n ? "夜間待機" : (runtime.isWakeEnabled ? "「Hey Muse」待機中" : "待機中")
            }

        case .calling:
            nextInCall = true
            dotColor = UIColor(red: 0.18, green: 0.87, blue: 0.95, alpha: 1.0)
            borderColor = dotColor.withAlphaComponent(0.55)
            mood = .waking
            aura = .pulse
            text = "聴取中"
            if (transcriptLabel.text ?? "").isEmpty {
                setTranscriptText("…")
            }

        case .thinking:
            nextInCall = true
            dotColor = UIColor(red: 0.68, green: 0.48, blue: 0.98, alpha: 1.0)
            borderColor = dotColor.withAlphaComponent(0.55)
            mood = .working
            aura = .spin
            text = "思考中"

        case .speaking:
            nextInCall = true
            dotColor = UIColor(red: 0.25, green: 0.89, blue: 0.55, alpha: 1.0)
            borderColor = dotColor.withAlphaComponent(0.55)
            mood = .idle
            aura = .pulse
            text = "発話中"
            speakingWave = true
            // Keep the current video player alive on reply onset so A7 audio does not stutter.
            keepClip = true

        case .error(let msg):
            dotColor = UIColor(red: 0.95, green: 0.36, blue: 0.34, alpha: 1.0)
            borderColor = dotColor.withAlphaComponent(0.45)
            mood = .idle
            aura = .calm
            text = msg
        }

        let countdownActive = (currentCountdown != nil && nextInCall)
        let activeAccent = countdownActive
            ? UIColor(red: 0.98, green: 0.72, blue: 0.22, alpha: 1.0)
            : dotColor

        statusDot.backgroundColor = activeAccent
        statusDot.layer.shadowColor = activeAccent.cgColor
        statusLabel.text = text
        waveView.setColor(dotColor)
        waveView.setAnimating(speakingWave)
        setStatusDotBreathing(!nextInCall)

        avatarView.setMood(mood, accentColor: activeAccent, borderColor: borderColor, auraStyle: aura, keepCurrentClip: keepClip)

        let modeChanged = (isInCall != nextInCall)
        isInCall = nextInCall
        if modeChanged || showPair || !nextInCall {
            if modeChanged || showPair || pairPillButton.isHidden == showPair {
                transitionMode(inCall: nextInCall, showPairButton: showPair)
            }
        }
        if !nextInCall {
            countdownLabel.isHidden = true
            currentCountdown = nil
        }
    }

    private func appendLog(_ text: String) {
        let ts = timeFormatter.string(from: Date())
        logLines.append("[\(ts)] \(text)")
        if logLines.count > 250 {
            logLines.removeFirst(logLines.count - 250)
        }
    }

    private func restoreBrightnessIfNeeded() {
        if let saved = savedBrightness {
            UIScreen.main.brightness = saved
            savedBrightness = nil
        }
    }

    @objc private func avatarTouchDown() {
        UIView.animate(withDuration: 0.08, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
            self.avatarView.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
        }
    }

    @objc private func avatarTouchUp() {
        UIView.animate(
            withDuration: 0.30,
            delay: 0,
            usingSpringWithDamping: 0.85,
            initialSpringVelocity: 0.4,
            options: [.beginFromCurrentState, .allowUserInteraction]
        ) {
            self.avatarView.transform = .identity
        }
    }

    @objc private func tapTalk() {
        if store.loadPairing() == nil {
            tapSettings()
            return
        }
        if !isInCall {
            setTranscriptText("")
        }
        runtime.toggleCall()
    }

    @objc private func tapBargeIn() {
        runtime.bargeIn()
    }

    @objc private func tapStopMedia() {
        runtime.media.stop()
    }

    @objc private func tapMute() {
        let next = !runtime.audio.isMuted
        runtime.audio.setMuted(next)
        updateMuteAppearance(muted: next)
    }

    @objc private func tapDim() {
        nightDimmed.toggle()
        if nightDimmed {
            savedBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = 0.08
        } else {
            restoreBrightnessIfNeeded()
        }
        applyPalette(animated: true)
        updateClock()
        applyState(currentState)
    }

    @objc private func tapSettings() {
        let vc = SettingsViewController(
            store: store,
            runtime: runtime,
            advertiser: advertiser,
            connectionPaused: connectionPaused,
            logLinesProvider: { [weak self] in self?.logLines ?? [] },
            lastMicRmsProvider: { [weak self] in self?.lastMicRms ?? 0 }
        )
        vc.delegate = self
        vc.modalPresentationStyle = .formSheet
        vc.preferredContentSize = CGSize(width: 780, height: 590)
        present(vc, animated: true)
    }
}

extension BleProbeViewController: MuseRuntimeDelegate {
    func runtime(_ runtime: MuseRuntime, didUpdateState state: MuseRuntimeState) {
        applyState(state)
    }

    func runtime(_ runtime: MuseRuntime, didUpdateTranscript text: String, isFinal: Bool) {
        if !text.isEmpty {
            setTranscriptText(text)
            view.layoutIfNeeded()
            let bottomY = max(0, transcriptScroll.contentSize.height - transcriptScroll.bounds.height)
            transcriptScroll.setContentOffset(CGPoint(x: 0, y: bottomY), animated: false)
        }
    }

    func runtime(_ runtime: MuseRuntime, didUpdateMicLevel rms: Int) {
        lastMicRms = rms
    }

    func runtime(_ runtime: MuseRuntime, didUpdateSilenceCountdown seconds: Int?) {
        currentCountdown = seconds
        if let sec = seconds {
            countdownLabel.text = "終了まで \(sec)s"
            countdownLabel.isHidden = false
        } else {
            countdownLabel.isHidden = true
        }
        if isInCall {
            applyState(currentState)
        }
    }

    func runtime(_ runtime: MuseRuntime, didUpdateDisplayCard text: String) {
        updateDisplayCard(text)
    }

    func runtime(_ runtime: MuseRuntime, didUpdateMedia snapshot: MediaSnapshot) {
        mediaStoppable = snapshot.isStoppable && snapshot.source?.isVideo != true
        updateMediaStopButton()
        mediaStage.update(backend: runtime.media.backend, snapshot: snapshot)
        avatarView.isCovered = snapshot.showsVideo
    }

    func runtime(_ runtime: MuseRuntime, didUpdateAvatar assets: AvatarAssets) {
        avatarView.updateAssets(assets)
    }

    func runtime(_ runtime: MuseRuntime, didUpdateChatMessage text: String, isDone: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let imgAt = latestChatImageAt, Date().timeIntervalSince(imgAt) > 10.0 {
            latestChatImage = nil
            latestChatImageAt = nil
        }
        latestChatMessage = trimmed
        if isDone || latestChatTimestamp == nil {
            latestChatTimestamp = clockFormatter.string(from: Date())
        }
        renderCard()
    }

    func runtime(_ runtime: MuseRuntime, didReceiveChatImage data: Data, caption: String) {
        guard let img = UIImage(data: data) else {
            appendLog("chat.image decode failed (\(data.count)B)")
            return
        }
        latestChatImage = img
        latestChatImageAt = Date()
        let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            latestChatMessage = trimmed
        }
        latestChatTimestamp = clockFormatter.string(from: Date())
        renderCard()
    }

    func runtime(_ runtime: MuseRuntime, didUpdateAgentActivity text: String?) {
        agentActivityText = text
        if !isInCall {
            applyState(currentState)
        }
    }

    func runtime(_ runtime: MuseRuntime, didLog line: String) {
        appendLog(line)
    }
}

extension BleProbeViewController: SettingsViewControllerDelegate {
    func settingsDidTogglePause(_ vc: SettingsViewController) {
        connectionPaused.toggle()
        if connectionPaused {
            runtime.stop()
            applyState(.error("一時停止中"))
            appendLog("Connection loop paused")
        } else {
            appendLog("Connection loop resumed")
            runtime.start()
        }
    }

    func settingsDidToggleWake(_ vc: SettingsViewController, enabled: Bool) {
        runtime.setWakeEnabled(enabled)
        applyState(currentState)
    }

    func settingsDidChangeSensitivity(_ vc: SettingsViewController, sensitivity: Int) {
        runtime.setWakeSensitivity(sensitivity)
    }

    func settingsDidTapClearAvatar(_ vc: SettingsViewController) {
        runtime.clearCachedAvatar()
        appendLog("Cleared avatar cache (reconnect to re-sync)")
    }

    func settingsDidTapToggleAdv(_ vc: SettingsViewController) {
        if advertiser.isAdvertising {
            advertiser.stopAdvertising()
        } else {
            advertiser.startAdvertising(mode: .serviceAndName, nameFormat: .noHyphen)
        }
    }

    func settingsDidTapClearPairing(_ vc: SettingsViewController) {
        runtime.stop()
        runtime.media.stop()
        runtime.clearCachedAvatar()
        store.clearPairing()
        appendLog("Cleared pairing.json")
        applyState(.unpaired)
        advertiser.activate()
    }

    func settingsDidSaveSdkToken(_ vc: SettingsViewController, token: String) {
        store.saveSdkToken(token)
        appendLog("SDK token saved (\(GadgetStateStore.sdkTokenHint(token)))")
    }

    func settingsDidTapClearLog(_ vc: SettingsViewController) {
        logLines.removeAll()
    }
}

extension BleProbeViewController: BleAdvertiserDelegate {
    func advertiser(_ advertiser: BleAdvertiser, didUpdateStateText text: String, isReady: Bool) {
        if isReady && !advertiser.isAdvertising && store.loadPairing() == nil {
            advertiser.startAdvertising(mode: .serviceAndName, nameFormat: .noHyphen)
        }
    }

    func advertiser(_ advertiser: BleAdvertiser, didChangeAdvertising isAdvertising: Bool) {}

    func advertiser(_ advertiser: BleAdvertiser, didCompletePairing pairing: SavedPairing) {
        appendLog("PAIRING COMPLETE! Connecting...")
        connectionPaused = false
        runtime.start()
    }

    func advertiser(_ advertiser: BleAdvertiser, didLog line: String) {
        appendLog(line)
    }
}
