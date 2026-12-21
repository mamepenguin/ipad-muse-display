import CoreBluetooth
import Foundation

enum MuseBleConstants {
    static let serviceUUID = CBUUID(string: "7fdd3d1c-38ea-46cf-8b46-314ecf5f240c")
    static let rxUUID = CBUUID(string: "4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01")
    static let txUUID = CBUUID(string: "d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c")
    static let legacySuffixKey = "muse_ble_probe_suffix"
}

enum AdvertiseMode: Int {
    case serviceAndName = 0
    case serviceOnly = 1
    case nameOnly = 2

    var title: String {
        switch self {
        case .serviceAndName: return "UUID + Name"
        case .serviceOnly: return "UUID Only"
        case .nameOnly: return "Name Only"
        }
    }
}

enum NameFormat: Int {
    case noHyphen = 0
    case withHyphen = 1

    func bleName(for identity: GadgetIdentity) -> String {
        return identity.bleName(withHyphen: self == .withHyphen)
    }
}

protocol BleAdvertiserDelegate: AnyObject {
    func advertiser(_ advertiser: BleAdvertiser, didUpdateStateText text: String, isReady: Bool)
    func advertiser(_ advertiser: BleAdvertiser, didChangeAdvertising isAdvertising: Bool)
    func advertiser(_ advertiser: BleAdvertiser, didCompletePairing pairing: SavedPairing)
    func advertiser(_ advertiser: BleAdvertiser, didLog line: String)
}

final class BleAdvertiser: NSObject {
    weak var delegate: BleAdvertiserDelegate?

    let store: GadgetStateStore
    let identity: GadgetIdentity

    private(set) var isAdvertising = false
    private(set) var activeMode: AdvertiseMode = .serviceAndName
    private(set) var activeNameFormat: NameFormat = .noHyphen

    private var peripheralManager: CBPeripheralManager?
    private var gattService: CBMutableService?
    private var rxCharacteristic: CBMutableCharacteristic?
    private var txCharacteristic: CBMutableCharacteristic?
    private var serviceAdded = false
    private var serviceAdding = false
    private var pendingStart = false

    private var activeCentral: CBCentral?
    private var lastTxValue = Data()
    private var txQueue: [Data] = []
    private var txTimerScheduled = false
    private var waitingReadyForUpdate = false

    private var controller: BleSetupController?

    init(store: GadgetStateStore = GadgetStateStore()) {
        self.store = store
        let legacySuffix = UserDefaults.standard.string(forKey: MuseBleConstants.legacySuffixKey)
        self.identity = store.loadOrCreateIdentity(preferredSuffix: legacySuffix)
        super.init()

        let pairingSession = PairingSession(
            nodeId: identity.setupNodeId,
            deviceId: identity.deviceId,
            mac: identity.mac,
            firmwareVersion: MuseApiClient.appVersion,
            sdkTokenProvider: { [weak self] in self?.store.loadSdkToken() }
        )

        self.controller = BleSetupController(
            pairing: pairingSession,
            identity: identity,
            version: MuseApiClient.appVersion,
            transport: self,
            onStatusLog: { [weak self] msg in
                DispatchQueue.main.async {
                    self?.log(msg)
                }
            },
            onProvision: { [weak self] creds, commit in
                guard let self = self else { throw PairingError(status: "error_storage") }
                return try self.verifyAndSaveProvision(creds: creds, commit: commit)
            },
            onComplete: { [weak self] in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    guard let self = self else { return }
                    self.stopAdvertising()
                    if let saved = self.store.loadPairing() {
                        self.delegate?.advertiser(self, didCompletePairing: saved)
                    }
                }
            }
        )
    }

    var currentLocalName: String {
        return activeNameFormat.bleName(for: identity)
    }

    func activate() {
        guard peripheralManager == nil else { return }
        log("CBPeripheralManager initializing...")
        let options: [String: Any] = [CBPeripheralManagerOptionShowPowerAlertKey: true]
        peripheralManager = CBPeripheralManager(delegate: self, queue: .main, options: options)
    }

    func startAdvertising(mode: AdvertiseMode, nameFormat: NameFormat) {
        activeMode = mode
        activeNameFormat = nameFormat
        controller?.refreshOnlineCache()

        guard let manager = peripheralManager else {
            pendingStart = true
            activate()
            return
        }

        guard manager.state == .poweredOn else {
            log("Waiting for Bluetooth poweredOn (current: \(stateLabel(manager.state)))")
            pendingStart = true
            return
        }

        if !serviceAdded {
            pendingStart = true
            registerGattService(on: manager)
            return
        }

        beginAdvertising(on: manager)
    }

    func stopAdvertising() {
        pendingStart = false
        clearTxQueue()
        guard let manager = peripheralManager else { return }
        if manager.isAdvertising || isAdvertising {
            manager.stopAdvertising()
        }
        isAdvertising = false
        delegate?.advertiser(self, didChangeAdvertising: false)
        log("Stopped advertising")
    }

    private func verifyAndSaveProvision(
        creds: BleProvisionCredentials,
        commit: (() -> Bool) -> Bool
    ) throws -> Int {
        let apiUrl = creds.apiUrl.hasPrefix("https://") ? creds.apiUrl : ""
        let apiUrlV2 = creds.apiUrlV2.hasPrefix("https://") ? creds.apiUrlV2 : ""
        let apiRoot = ServerHosts.apiRoot(apiUrlV2)
        let (vmCount, statusCode) = MuseApiClient.verifyTokenAndFetchVmCount(
            accessToken: creds.accessToken,
            apiRoot: apiRoot
        )
        guard vmCount > 0 else {
            log("fetch_vms failed (status=\(statusCode.map(String.init) ?? "nil"), vmCount=0)")
            throw PairingError(status: "auth_failed")
        }

        let record = SavedPairing(
            accessToken: creds.accessToken,
            refreshToken: creds.refreshToken,
            tokenType: "device",
            username: creds.username,
            apiUrl: apiUrl,
            apiUrlV2: apiUrlV2,
            noiseHost: creds.noiseHost,
            accessTokenSavedAt: Int64(Date().timeIntervalSince1970),
            sdkTokenHint: GadgetStateStore.sdkTokenHint(store.loadSdkToken()),
            nodeId: identity.setupNodeId,
            preferredVmId: creds.preferredVmId
        )
        let saved = commit {
            return self.store.savePairing(record)
        }
        guard saved else {
            throw PairingError(status: "error_storage")
        }
        return vmCount
    }

    private func registerGattService(on manager: CBPeripheralManager) {
        if serviceAdding || serviceAdded { return }
        serviceAdding = true

        let rx = CBMutableCharacteristic(
            type: MuseBleConstants.rxUUID,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        let tx = CBMutableCharacteristic(
            type: MuseBleConstants.txUUID,
            properties: [.read, .notify],
            value: nil,
            permissions: [.readable]
        )
        let service = CBMutableService(type: MuseBleConstants.serviceUUID, primary: true)
        service.characteristics = [rx, tx]

        rxCharacteristic = rx
        txCharacteristic = tx
        gattService = service

        log("Adding GATT service \(MuseBleConstants.serviceUUID.uuidString)")
        manager.removeAllServices()
        manager.add(service)
    }

    private func beginAdvertising(on manager: CBPeripheralManager) {
        if manager.isAdvertising {
            manager.stopAdvertising()
        }

        var payload: [String: Any] = [:]
        switch activeMode {
        case .serviceAndName:
            payload[CBAdvertisementDataServiceUUIDsKey] = [MuseBleConstants.serviceUUID]
            payload[CBAdvertisementDataLocalNameKey] = currentLocalName
        case .serviceOnly:
            payload[CBAdvertisementDataServiceUUIDsKey] = [MuseBleConstants.serviceUUID]
        case .nameOnly:
            payload[CBAdvertisementDataLocalNameKey] = currentLocalName
        }

        let hasToken = (store.loadSdkToken() != nil)
        log("startAdvertising mode=\(activeMode.title) name=\(currentLocalName) sdk_token=\(hasToken ? "set" : "unset")")
        manager.startAdvertising(payload)
    }

    private func clearTxQueue() {
        txQueue.removeAll()
        txTimerScheduled = false
        waitingReadyForUpdate = false
    }

    private func drainTxQueue() {
        guard !waitingReadyForUpdate, !txTimerScheduled else { return }
        guard let next = txQueue.first else { return }
        guard let manager = peripheralManager, let tx = txCharacteristic, let central = activeCentral else {
            clearTxQueue()
            return
        }

        lastTxValue = next
        let sent = manager.updateValue(next, for: tx, onSubscribedCentrals: [central])
        if sent {
            txQueue.removeFirst()
            if !txQueue.isEmpty {
                txTimerScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + BleFraming.chunkStaggerInterval) { [weak self] in
                    guard let self = self else { return }
                    self.txTimerScheduled = false
                    self.drainTxQueue()
                }
            }
        } else {
            // CoreBluetooth queue is full; resume in peripheralManagerIsReady(toUpdateSubscribers:).
            waitingReadyForUpdate = true
        }
    }

    private func stateLabel(_ state: CBManagerState) -> String {
        switch state {
        case .unknown: return "unknown"
        case .resetting: return "resetting"
        case .unsupported: return "unsupported"
        case .unauthorized: return "unauthorized"
        case .poweredOff: return "poweredOff"
        case .poweredOn: return "poweredOn"
        @unknown default: return "state(\(state.rawValue))"
        }
    }

    private func log(_ line: String) {
        delegate?.advertiser(self, didLog: line)
    }
}

extension BleAdvertiser: BleSetupTransport {
    func currentMtu() -> Int {
        if Thread.isMainThread {
            if let central = activeCentral {
                return max(BleFraming.defaultAttMtu, central.maximumUpdateValueLength + 3)
            }
            return BleFraming.maxPacketBytes + 3
        }
        var mtu = BleFraming.maxPacketBytes + 3
        DispatchQueue.main.sync {
            if let central = self.activeCentral {
                mtu = max(BleFraming.defaultAttMtu, central.maximumUpdateValueLength + 3)
            }
        }
        return mtu
    }

    func sendPackets(_ packets: [Data]) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard self.activeCentral != nil else {
                self.log("TX skipped (no subscribed central)")
                return
            }
            self.txQueue.append(contentsOf: packets)
            self.drainTxQueue()
        }
    }

    func resetConnectionNote() {
        DispatchQueue.main.async { [weak self] in
            self?.log("Session reset (waiting for next client handshake)")
        }
    }
}

extension BleAdvertiser: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let label = stateLabel(peripheral.state)
        log("Bluetooth state -> \(label)")
        delegate?.advertiser(self, didUpdateStateText: label, isReady: peripheral.state == .poweredOn)

        if peripheral.state == .poweredOn {
            if !serviceAdded && !serviceAdding {
                registerGattService(on: peripheral)
            } else if serviceAdded && pendingStart {
                pendingStart = false
                beginAdvertising(on: peripheral)
            }
        } else {
            isAdvertising = false
            serviceAdded = false
            serviceAdding = false
            clearTxQueue()
            delegate?.advertiser(self, didChangeAdvertising: false)
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        serviceAdding = false
        if let error = error {
            log("ERROR didAddService: \(error.localizedDescription)")
            return
        }
        serviceAdded = true
        log("GATT service added (RX + TX)")
        if pendingStart {
            pendingStart = false
            beginAdvertising(on: peripheral)
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error = error {
            isAdvertising = false
            delegate?.advertiser(self, didChangeAdvertising: false)
            log("ERROR startAdvertising: \(error.localizedDescription)")
            return
        }
        isAdvertising = true
        delegate?.advertiser(self, didChangeAdvertising: true)
        log("Advertising ACTIVE (Community Pairing v5 ready)")
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didSubscribeTo characteristic: CBCharacteristic
    ) {
        activeCentral = central
        let mtu = max(BleFraming.defaultAttMtu, central.maximumUpdateValueLength + 3)
        log("SUBSCRIBED central=\(central.identifier.uuidString.prefix(8)) mtu=\(mtu)")
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        central: CBCentral,
        didUnsubscribeFrom characteristic: CBCharacteristic
    ) {
        if activeCentral?.identifier == central.identifier {
            activeCentral = nil
            clearTxQueue()
            controller?.onDisconnect()
        }
        log("UNSUBSCRIBED central=\(central.identifier.uuidString.prefix(8))")
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        waitingReadyForUpdate = false
        drainTxQueue()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == MuseBleConstants.txUUID else {
            peripheral.respond(to: request, withResult: .attributeNotFound)
            return
        }
        if request.offset > lastTxValue.count {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }
        request.value = lastTxValue.subdata(in: request.offset..<lastTxValue.count)
        peripheral.respond(to: request, withResult: .success)
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for req in requests {
            activeCentral = req.central
            if req.characteristic.uuid == MuseBleConstants.rxUUID, let data = req.value {
                peripheral.respond(to: req, withResult: .success)
                controller?.onWrite(data)
            } else {
                peripheral.respond(to: req, withResult: .attributeNotFound)
            }
        }
    }
}
