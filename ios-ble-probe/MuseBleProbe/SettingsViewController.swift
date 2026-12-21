import UIKit

protocol SettingsViewControllerDelegate: AnyObject {
    func settingsDidTogglePause(_ vc: SettingsViewController)
    func settingsDidToggleWake(_ vc: SettingsViewController, enabled: Bool)
    func settingsDidChangeSensitivity(_ vc: SettingsViewController, sensitivity: Int)
    func settingsDidTapClearAvatar(_ vc: SettingsViewController)
    func settingsDidTapToggleAdv(_ vc: SettingsViewController)
    func settingsDidTapClearPairing(_ vc: SettingsViewController)
    func settingsDidSaveSdkToken(_ vc: SettingsViewController, token: String)
    func settingsDidTapClearLog(_ vc: SettingsViewController)
}

final class SettingsViewController: UIViewController {
    weak var delegate: SettingsViewControllerDelegate?

    private let store: GadgetStateStore
    private let runtime: MuseRuntime
    private let advertiser: BleAdvertiser

    private var connectionPaused: Bool
    private var logLinesProvider: () -> [String]
    private var lastMicRmsProvider: () -> Int

    private let statusBadge = UILabel()
    private let pairingMetaLabel = UILabel()
    private let voiceTileValue = UILabel()
    private let engineTileValue = UILabel()
    private let ramTileValue = UILabel()
    private let wwPeakTileValue = UILabel()
    private let detailMetricsLabel = UILabel()

    private let wakeSwitch = UISwitch()
    private let sensControl = UISegmentedControl(items: ["低", "標準", "高"])
    private let pauseButton = PressScaleButton(type: .system)
    private let advButton = PressScaleButton(type: .system)
    private let tokenField = UITextField()
    private let copyLogButton = PressScaleButton(type: .system)
    private let logView = UITextView()
    private var refreshTimer: Timer?

    init(
        store: GadgetStateStore,
        runtime: MuseRuntime,
        advertiser: BleAdvertiser,
        connectionPaused: Bool,
        logLinesProvider: @escaping () -> [String],
        lastMicRmsProvider: @escaping () -> Int
    ) {
        self.store = store
        self.runtime = runtime
        self.advertiser = advertiser
        self.connectionPaused = connectionPaused
        self.logLinesProvider = logLinesProvider
        self.lastMicRmsProvider = lastMicRmsProvider
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.055, green: 0.070, blue: 0.098, alpha: 1.0)
        setupUI()
        refresh()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit {
        refreshTimer?.invalidate()
    }

    override var prefersStatusBarHidden: Bool {
        return true
    }

    private func setupUI() {
        let guide = view.safeAreaLayoutGuide

        // Header bar
        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        let title = UILabel()
        title.text = "設定・診断"
        title.font = UIFont.systemFont(ofSize: 20, weight: .semibold)
        title.textColor = UIColor(red: 0.95, green: 0.96, blue: 0.99, alpha: 1.0)

        statusBadge.font = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
        statusBadge.textAlignment = .center
        statusBadge.layer.cornerRadius = 11
        statusBadge.layer.masksToBounds = true
        statusBadge.translatesAutoresizingMaskIntoConstraints = false
        statusBadge.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let titleStack = UIStackView(arrangedSubviews: [title, statusBadge])
        titleStack.axis = .horizontal
        titleStack.spacing = 10
        titleStack.alignment = .center
        titleStack.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleStack)

        let closeBtn = PressScaleButton(type: .system)
        closeBtn.setTitle("閉じる", for: .normal)
        closeBtn.titleLabel?.font = UIFont.systemFont(ofSize: 13.5, weight: .semibold)
        closeBtn.setTitleColor(UIColor(red: 0.92, green: 0.95, blue: 0.99, alpha: 1.0), for: .normal)
        closeBtn.backgroundColor = UIColor(red: 0.16, green: 0.20, blue: 0.27, alpha: 1.0)
        closeBtn.layer.cornerRadius = 10
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        closeBtn.widthAnchor.constraint(equalToConstant: 82).isActive = true
        closeBtn.heightAnchor.constraint(equalToConstant: 34).isActive = true
        closeBtn.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        header.addSubview(closeBtn)

        let divider = UIView()
        divider.backgroundColor = UIColor(white: 1.0, alpha: 0.08)
        divider.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(divider)

        // Two-column content
        let columns = UIStackView()
        columns.axis = .horizontal
        columns.spacing = 16
        columns.distribution = .fillEqually
        columns.alignment = .fill
        columns.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(columns)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: guide.topAnchor),
            header.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 22),
            header.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -22),
            header.heightAnchor.constraint(equalToConstant: 58),

            titleStack.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titleStack.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            closeBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            divider.topAnchor.constraint(equalTo: header.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),

            columns.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 16),
            columns.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 20),
            columns.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -20),
            columns.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -18),
        ])

        // Left column: Voice/WW + Status + SDK Token
        let leftCol = UIStackView()
        leftCol.axis = .vertical
        leftCol.spacing = 14
        leftCol.addArrangedSubview(buildWakeCard())
        leftCol.addArrangedSubview(buildStatusCard())
        leftCol.addArrangedSubview(buildTokenCard())
        let leftSpacer = UIView()
        leftSpacer.setContentHuggingPriority(.defaultLow, for: .vertical)
        leftCol.addArrangedSubview(leftSpacer)

        // Right column: Maintenance + Logs
        let rightCol = UIStackView()
        rightCol.axis = .vertical
        rightCol.spacing = 14
        rightCol.addArrangedSubview(buildMaintenanceCard())
        rightCol.addArrangedSubview(buildLogCard())

        columns.addArrangedSubview(leftCol)
        columns.addArrangedSubview(rightCol)
    }

    private func makeCard(title: String) -> (container: UIView, content: UIStackView) {
        let card = UIView()
        card.backgroundColor = UIColor(red: 0.082, green: 0.106, blue: 0.145, alpha: 1.0)
        card.layer.cornerRadius = 14
        card.layer.borderWidth = 1
        card.layer.borderColor = UIColor(white: 1.0, alpha: 0.075).cgColor

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        let heading = UILabel()
        heading.text = title
        heading.font = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
        heading.textColor = UIColor(red: 0.50, green: 0.58, blue: 0.69, alpha: 1.0)
        stack.addArrangedSubview(heading)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 13),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -13),
        ])

        return (card, stack)
    }

    private func buildWakeCard() -> UIView {
        let (card, stack) = makeCard(title: "音声・ウェイクワード")

        let wwLabel = UILabel()
        wwLabel.text = "「Hey Muse」で起動"
        wwLabel.font = UIFont.systemFont(ofSize: 14.5, weight: .medium)
        wwLabel.textColor = UIColor(red: 0.92, green: 0.95, blue: 0.99, alpha: 1.0)

        wakeSwitch.isOn = runtime.isWakeEnabled
        wakeSwitch.onTintColor = UIColor(red: 0.16, green: 0.72, blue: 0.50, alpha: 1.0)
        wakeSwitch.addTarget(self, action: #selector(wakeChanged), for: .valueChanged)

        let switchRow = UIStackView(arrangedSubviews: [wwLabel, wakeSwitch])
        switchRow.axis = .horizontal
        switchRow.alignment = .center

        let sensLabel = UILabel()
        sensLabel.text = "感度"
        sensLabel.font = UIFont.systemFont(ofSize: 14.5, weight: .medium)
        sensLabel.textColor = UIColor(red: 0.92, green: 0.95, blue: 0.99, alpha: 1.0)

        sensControl.selectedSegmentIndex = max(0, min(2, runtime.wakeSensitivity))
        sensControl.tintColor = UIColor(red: 0.30, green: 0.74, blue: 0.94, alpha: 1.0)
        sensControl.setTitleTextAttributes([.foregroundColor: UIColor(red: 0.80, green: 0.87, blue: 0.96, alpha: 1.0)], for: .normal)
        sensControl.setTitleTextAttributes([.foregroundColor: UIColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 1.0)], for: .selected)
        sensControl.widthAnchor.constraint(equalToConstant: 174).isActive = true
        sensControl.addTarget(self, action: #selector(sensChanged), for: .valueChanged)

        let sensRow = UIStackView(arrangedSubviews: [sensLabel, sensControl])
        sensRow.axis = .horizontal
        sensRow.alignment = .center

        stack.addArrangedSubview(switchRow)
        stack.addArrangedSubview(sensRow)
        return card
    }

    private func makeStatTile(label: String, valueLabel: UILabel) -> UIView {
        let tile = UIView()
        tile.backgroundColor = UIColor(red: 0.055, green: 0.072, blue: 0.102, alpha: 1.0)
        tile.layer.cornerRadius = 10
        tile.layer.borderWidth = 1
        tile.layer.borderColor = UIColor(white: 1.0, alpha: 0.055).cgColor

        let title = UILabel()
        title.text = label
        title.font = UIFont.systemFont(ofSize: 11, weight: .medium)
        title.textColor = UIColor(red: 0.48, green: 0.56, blue: 0.67, alpha: 1.0)

        valueLabel.font = UIFont(name: "Menlo-Bold", size: 15) ?? UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        valueLabel.textColor = UIColor(red: 0.92, green: 0.95, blue: 0.99, alpha: 1.0)

        let st = UIStackView(arrangedSubviews: [title, valueLabel])
        st.axis = .vertical
        st.spacing = 3
        st.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(st)
        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: tile.topAnchor, constant: 9),
            st.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 11),
            st.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -11),
            st.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -9),
        ])
        return tile
    }

    private func buildStatusCard() -> UIView {
        let (card, stack) = makeCard(title: "ステータス・診断")

        let row1 = UIStackView(arrangedSubviews: [
            makeStatTile(label: "Voice", valueLabel: voiceTileValue),
            makeStatTile(label: "AudioEngine", valueLabel: engineTileValue),
        ])
        row1.axis = .horizontal
        row1.spacing = 8
        row1.distribution = .fillEqually

        let row2 = UIStackView(arrangedSubviews: [
            makeStatTile(label: "RAM", valueLabel: ramTileValue),
            makeStatTile(label: "WW Peak", valueLabel: wwPeakTileValue),
        ])
        row2.axis = .horizontal
        row2.spacing = 8
        row2.distribution = .fillEqually

        detailMetricsLabel.font = UIFont(name: "Menlo", size: 11) ?? UIFont.systemFont(ofSize: 11)
        detailMetricsLabel.textColor = UIColor(red: 0.60, green: 0.72, blue: 0.84, alpha: 1.0)
        detailMetricsLabel.numberOfLines = 2

        pairingMetaLabel.font = UIFont(name: "Menlo", size: 10.5) ?? UIFont.systemFont(ofSize: 10.5)
        pairingMetaLabel.textColor = UIColor(red: 0.48, green: 0.57, blue: 0.68, alpha: 1.0)
        pairingMetaLabel.numberOfLines = 2

        stack.addArrangedSubview(row1)
        stack.addArrangedSubview(row2)
        stack.addArrangedSubview(detailMetricsLabel)
        stack.addArrangedSubview(pairingMetaLabel)
        return card
    }

    private func buildTokenCard() -> UIView {
        let (card, stack) = makeCard(title: "SDK TOKEN")

        tokenField.placeholder = "mgst_..."
        tokenField.text = store.loadSdkToken()
        tokenField.textColor = UIColor(red: 0.92, green: 0.95, blue: 0.99, alpha: 1.0)
        tokenField.backgroundColor = UIColor(red: 0.050, green: 0.065, blue: 0.092, alpha: 1.0)
        tokenField.font = UIFont(name: "Menlo", size: 12) ?? UIFont.systemFont(ofSize: 12)
        tokenField.autocapitalizationType = .none
        tokenField.autocorrectionType = .no
        tokenField.isSecureTextEntry = true
        tokenField.layer.cornerRadius = 8
        tokenField.layer.borderWidth = 1
        tokenField.layer.borderColor = UIColor(white: 1.0, alpha: 0.07).cgColor
        tokenField.leftView = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 36))
        tokenField.leftViewMode = .always
        tokenField.heightAnchor.constraint(equalToConstant: 36).isActive = true

        let pasteBtn = PressScaleButton(type: .system)
        styleActionButton(pasteBtn, title: "貼付", bg: UIColor(red: 0.16, green: 0.22, blue: 0.30, alpha: 1.0), fg: UIColor(red: 0.88, green: 0.93, blue: 0.99, alpha: 1.0), action: #selector(tapPaste))
        pasteBtn.widthAnchor.constraint(equalToConstant: 60).isActive = true

        let saveBtn = PressScaleButton(type: .system)
        styleActionButton(saveBtn, title: "保存", bg: UIColor(red: 0.16, green: 0.44, blue: 0.66, alpha: 1.0), fg: .white, action: #selector(tapSaveToken))
        saveBtn.widthAnchor.constraint(equalToConstant: 60).isActive = true

        let row = UIStackView(arrangedSubviews: [tokenField, pasteBtn, saveBtn])
        row.axis = .horizontal
        row.spacing = 8
        stack.addArrangedSubview(row)
        return card
    }

    private func buildMaintenanceCard() -> UIView {
        let (card, stack) = makeCard(title: "メンテナンス")

        let clearAvatarBtn = PressScaleButton(type: .system)
        let clearPairBtn = PressScaleButton(type: .system)

        updatePauseButton()
        styleActionButton(clearAvatarBtn, title: "アバター再取得", bg: UIColor(red: 0.15, green: 0.20, blue: 0.28, alpha: 1.0), fg: UIColor(red: 0.88, green: 0.93, blue: 0.99, alpha: 1.0), action: #selector(tapClearAvatar))
        styleActionButton(advButton, title: advertiser.isAdvertising ? "BLE 停止" : "BLE ペアリング", bg: UIColor(red: 0.11, green: 0.25, blue: 0.23, alpha: 1.0), fg: UIColor(red: 0.64, green: 0.93, blue: 0.82, alpha: 1.0), action: #selector(tapAdv))
        styleActionButton(clearPairBtn, title: "ペアリング解除", bg: UIColor(red: 0.26, green: 0.12, blue: 0.14, alpha: 1.0), fg: UIColor(red: 0.96, green: 0.64, blue: 0.64, alpha: 1.0), action: #selector(tapClearPairing))

        let row1 = UIStackView(arrangedSubviews: [pauseButton, clearAvatarBtn])
        row1.axis = .horizontal
        row1.spacing = 8
        row1.distribution = .fillEqually

        let row2 = UIStackView(arrangedSubviews: [advButton, clearPairBtn])
        row2.axis = .horizontal
        row2.spacing = 8
        row2.distribution = .fillEqually

        stack.addArrangedSubview(row1)
        stack.addArrangedSubview(row2)
        return card
    }

    private func buildLogCard() -> UIView {
        let card = UIView()
        card.backgroundColor = UIColor(red: 0.042, green: 0.052, blue: 0.074, alpha: 1.0)
        card.layer.cornerRadius = 14
        card.layer.borderWidth = 1
        card.layer.borderColor = UIColor(white: 1.0, alpha: 0.075).cgColor
        card.setContentHuggingPriority(.defaultLow, for: .vertical)

        let heading = UILabel()
        heading.text = "ログ"
        heading.font = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
        heading.textColor = UIColor(red: 0.50, green: 0.58, blue: 0.69, alpha: 1.0)

        copyLogButton.setTitle("コピー", for: .normal)
        copyLogButton.titleLabel?.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        copyLogButton.setTitleColor(UIColor(red: 0.45, green: 0.80, blue: 0.98, alpha: 1.0), for: .normal)
        copyLogButton.addTarget(self, action: #selector(tapCopyLog), for: .touchUpInside)

        let clearLogBtn = PressScaleButton(type: .system)
        clearLogBtn.setTitle("クリア", for: .normal)
        clearLogBtn.titleLabel?.font = UIFont.systemFont(ofSize: 12, weight: .medium)
        clearLogBtn.setTitleColor(UIColor(red: 0.56, green: 0.64, blue: 0.75, alpha: 1.0), for: .normal)
        clearLogBtn.addTarget(self, action: #selector(tapClearLog), for: .touchUpInside)

        let actions = UIStackView(arrangedSubviews: [copyLogButton, clearLogBtn])
        actions.axis = .horizontal
        actions.spacing = 12

        let topRow = UIStackView(arrangedSubviews: [heading, actions])
        topRow.axis = .horizontal
        topRow.distribution = .equalSpacing
        topRow.alignment = .center
        topRow.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(topRow)

        logView.isEditable = false
        logView.backgroundColor = .clear
        logView.textColor = UIColor(red: 0.62, green: 0.88, blue: 0.74, alpha: 0.92)
        logView.font = UIFont(name: "Menlo", size: 10.5) ?? UIFont.systemFont(ofSize: 10.5)
        logView.textContainerInset = UIEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
        logView.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(logView)

        NSLayoutConstraint.activate([
            topRow.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            topRow.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            topRow.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),

            logView.topAnchor.constraint(equalTo: topRow.bottomAnchor, constant: 6),
            logView.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            logView.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            logView.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
        ])

        return card
    }

    private func styleActionButton(_ btn: PressScaleButton, title: String, bg: UIColor, fg: UIColor, action: Selector) {
        btn.setTitle(title, for: .normal)
        btn.titleLabel?.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        btn.setTitleColor(fg, for: .normal)
        btn.backgroundColor = bg
        btn.layer.cornerRadius = 9
        btn.heightAnchor.constraint(equalToConstant: 36).isActive = true
        btn.addTarget(self, action: action, for: .touchUpInside)
    }

    private func updatePauseButton() {
        let title = connectionPaused ? "接続再開" : "接続停止"
        let bg = connectionPaused
            ? UIColor(red: 0.12, green: 0.34, blue: 0.24, alpha: 1.0)
            : UIColor(red: 0.15, green: 0.20, blue: 0.28, alpha: 1.0)
        let fg = connectionPaused
            ? UIColor(red: 0.60, green: 0.94, blue: 0.76, alpha: 1.0)
            : UIColor(red: 0.88, green: 0.93, blue: 0.99, alpha: 1.0)
        pauseButton.removeTarget(nil, action: nil, for: .allEvents)
        styleActionButton(pauseButton, title: title, bg: bg, fg: fg, action: #selector(tapPause))
    }

    private func refresh() {
        let p = store.loadPairing()
        if p == nil {
            statusBadge.text = "  未ペアリング  "
            statusBadge.backgroundColor = UIColor(red: 0.95, green: 0.72, blue: 0.22, alpha: 0.18)
            statusBadge.textColor = UIColor(red: 0.98, green: 0.82, blue: 0.42, alpha: 1.0)
        } else if connectionPaused {
            statusBadge.text = "  一時停止  "
            statusBadge.backgroundColor = UIColor(red: 0.95, green: 0.36, blue: 0.34, alpha: 0.18)
            statusBadge.textColor = UIColor(red: 0.98, green: 0.62, blue: 0.60, alpha: 1.0)
        } else {
            statusBadge.text = "  稼働中  "
            statusBadge.backgroundColor = UIColor(red: 0.20, green: 0.82, blue: 0.56, alpha: 0.16)
            statusBadge.textColor = UIColor(red: 0.48, green: 0.92, blue: 0.74, alpha: 1.0)
        }

        let warm = runtime.isPrewarmedReady
        voiceTileValue.text = warm ? "WARM" : "COLD"
        voiceTileValue.textColor = warm
            ? UIColor(red: 0.45, green: 0.92, blue: 0.72, alpha: 1.0)
            : UIColor(red: 0.96, green: 0.76, blue: 0.40, alpha: 1.0)

        let engRunning = runtime.audio.isEngineRunning
        engineTileValue.text = engRunning ? "RUN" : "STOP"
        engineTileValue.textColor = engRunning
            ? UIColor(red: 0.45, green: 0.92, blue: 0.72, alpha: 1.0)
            : UIColor(red: 0.98, green: 0.46, blue: 0.44, alpha: 1.0)

        let ww = runtime.wakeWord.stats()
        ramTileValue.text = String(format: "%.1f MB", ww.memoryMB)
        wwPeakTileValue.text = String(format: "%.2f (%d)", ww.peakScore, ww.detections)

        let micRms = max(runtime.audio.lastInputRms, lastMicRmsProvider())
        let avatar = runtime.avatarAssets
        let avatarText = "\(avatar.stillURL != nil ? "still " : "")\(avatar.idleClipURL != nil ? "idle " : "")\(avatar.wakingClipURL != nil ? "wake " : "")\(avatar.workingClipURL != nil ? "work" : "")"
        detailMetricsLabel.text = String(
            format: "WW:%@ %.1fms | mic:%d cb:%d q:%d\navatar: [%@]",
            ww.available ? (ww.enabled ? "ON" : "OFF") : "N/A",
            ww.avgMs,
            micRms,
            runtime.audio.inputCallbackCount,
            runtime.audio.queuedBytes,
            avatarText.trimmingCharacters(in: .whitespaces).isEmpty ? "none" : avatarText.trimmingCharacters(in: .whitespaces)
        )

        if let pair = p {
            pairingMetaLabel.text = "node: \(pair.nodeId)  vm: \(pair.preferredVmId.prefix(8))\nBLE: \(runtime.identity.bleName(withHyphen: false))"
        } else {
            pairingMetaLabel.text = "BLE: \(runtime.identity.bleName(withHyphen: false))"
        }

        if logView.selectedRange.length == 0 {
            let text = logLinesProvider().joined(separator: "\n")
            if logView.text != text {
                logView.text = text
            }
        }
        advButton.setTitle(advertiser.isAdvertising ? "BLE 停止" : "BLE ペアリング", for: .normal)
    }

    @objc private func tapClose() {
        dismiss(animated: true)
    }

    @objc private func wakeChanged() {
        delegate?.settingsDidToggleWake(self, enabled: wakeSwitch.isOn)
    }

    @objc private func sensChanged() {
        delegate?.settingsDidChangeSensitivity(self, sensitivity: sensControl.selectedSegmentIndex)
    }

    @objc private func tapPause() {
        connectionPaused.toggle()
        updatePauseButton()
        delegate?.settingsDidTogglePause(self)
        refresh()
    }

    @objc private func tapClearAvatar() {
        delegate?.settingsDidTapClearAvatar(self)
    }

    @objc private func tapAdv() {
        delegate?.settingsDidTapToggleAdv(self)
    }

    @objc private func tapClearPairing() {
        delegate?.settingsDidTapClearPairing(self)
        refresh()
    }

    @objc private func tapPaste() {
        if let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            tokenField.text = text
            delegate?.settingsDidSaveSdkToken(self, token: text)
        }
    }

    @objc private func tapSaveToken() {
        view.endEditing(true)
        let text = (tokenField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        delegate?.settingsDidSaveSdkToken(self, token: text)
    }

    @objc private func tapCopyLog() {
        UIPasteboard.general.string = logLinesProvider().joined(separator: "\n")
        copyLogButton.setTitle("コピー済", for: .normal)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.copyLogButton.setTitle("コピー", for: .normal)
        }
    }

    @objc private func tapClearLog() {
        delegate?.settingsDidTapClearLog(self)
        logView.text = ""
    }
}
