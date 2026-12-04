import Foundation
import Network

/// 學生端：透過 Bonjour 在本機網路公布 Kiosk 服務。
final class PeerAdvertiser {
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var generation: UInt64 = 0
    private let serviceName: String
    private let preferredPort: UInt16?
    private var role: PeerNodeRole
    private var nodeID: String
    private let queue = DispatchQueue(label: "focusin.bonjour.advertiser", qos: .userInitiated)

    init(serviceName: String,
         preferredPort: UInt16? = PeerTransport.defaultPort,
         role: PeerNodeRole = .student,
         nodeID: String = "") {
        self.serviceName = serviceName
        self.preferredPort = preferredPort
        self.role = role
        self.nodeID = nodeID
    }

    deinit {
        stop()
    }

    private func makeService(role: PeerNodeRole, nodeID: String) -> NWListener.Service {
        var txtDict: [String: String] = ["role": role.rawValue]
        if !nodeID.isEmpty {
            txtDict["id"] = nodeID
        }
        return NWListener.Service(
            name: serviceName,
            type: PeerTransport.serviceType,
            domain: "local.",
            txtRecord: NWTXTRecord(txtDict)
        )
    }

    func updateRole(_ role: PeerNodeRole, nodeID: String) {
        stateLock.lock()
        self.role = role
        self.nodeID = nodeID
        let current = listener
        stateLock.unlock()
        current?.service = makeService(role: role, nodeID: nodeID)
    }

    func start(onConnection: @escaping (NWConnection) -> Void) throws {
        stateLock.lock()
        generation &+= 1
        let gen = generation
        let previous = listener
        listener = nil
        stateLock.unlock()
        previous?.cancel()

        if let preferredPort, preferredPort > 0, let port = NWEndpoint.Port(rawValue: preferredPort) {
            try startListener(on: port, allowEphemeralFallback: true, generation: gen, onConnection: onConnection)
        } else {
            try startListener(on: .any, allowEphemeralFallback: false, generation: gen, onConnection: onConnection)
        }
    }

    private func startListener(on port: NWEndpoint.Port,
                               allowEphemeralFallback: Bool,
                               generation expectedGeneration: UInt64,
                               onConnection: @escaping (NWConnection) -> Void) throws {
        let listener = try NWListener(using: PeerTransport.webSocketParameters(), on: port)
        stateLock.lock()
        let currentRole = role
        let currentNodeID = nodeID
        stateLock.unlock()
        listener.service = makeService(role: currentRole, nodeID: currentNodeID)
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener else {
                connection.cancel()
                return
            }
            self.stateLock.lock()
            let isCurrent = (self.generation == expectedGeneration && self.listener === listener)
            self.stateLock.unlock()
            guard isCurrent else {
                connection.cancel()
                return
            }
            onConnection(connection)
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            if case .failed(let error) = state {
                DiagLog.log("Advertiser 監聽失敗 (port=\(port)): \(error)")
                listener.cancel()
                self.stateLock.lock()
                let isCurrent = (self.generation == expectedGeneration && self.listener === listener)
                let shouldFallback = allowEphemeralFallback && isCurrent
                if self.listener === listener {
                    self.listener = nil
                }
                self.stateLock.unlock()
                if shouldFallback {
                    DiagLog.log("Advertiser 預設埠佔用，自動切換動態埠重試")
                    try? self.startListener(on: .any,
                                            allowEphemeralFallback: false,
                                            generation: expectedGeneration,
                                            onConnection: onConnection)
                }
            }
        }

        stateLock.lock()
        guard generation == expectedGeneration else {
            stateLock.unlock()
            listener.cancel()
            return
        }
        self.listener = listener
        stateLock.unlock()

        listener.start(queue: queue)
    }

    var actualPort: UInt16? {
        stateLock.lock()
        let current = listener
        stateLock.unlock()
        guard let raw = current?.port?.rawValue, raw > 0 else { return nil }
        return raw
    }

    func stop() {
        stateLock.lock()
        generation &+= 1
        let current = listener
        listener = nil
        stateLock.unlock()
        current?.cancel()
    }

    enum Error: Swift.Error {
        case invalidPort
    }
}

/// 教師端：透過 Bonjour 自動發現同網段（同一子網路）的學生端與中繼端。
final class PeerBrowser {
    struct DiscoveredPeer: Equatable {
        let endpoint: NWEndpoint
        let name: String
        let role: PeerNodeRole
        let nodeID: String?
        let txt: [String: String]
    }

    private let stateLock = NSLock()
    private var browser: NWBrowser?
    private var generation: UInt64 = 0
    private let queue = DispatchQueue(label: "focusin.bonjour.browser", qos: .userInitiated)

    private var _onPeerFound: ((NWEndpoint, String) -> Void)?
    private var _onPeerDiscovered: ((DiscoveredPeer) -> Void)?
    private var _onPeerLost: ((NWEndpoint) -> Void)?

    var onPeerFound: ((NWEndpoint, String) -> Void)? {   // (endpoint, 服務名稱)
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onPeerFound
        }
        set {
            stateLock.lock()
            _onPeerFound = newValue
            stateLock.unlock()
        }
    }

    var onPeerDiscovered: ((DiscoveredPeer) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onPeerDiscovered
        }
        set {
            stateLock.lock()
            _onPeerDiscovered = newValue
            stateLock.unlock()
        }
    }

    var onPeerLost: ((NWEndpoint) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onPeerLost
        }
        set {
            stateLock.lock()
            _onPeerLost = newValue
            stateLock.unlock()
        }
    }

    deinit {
        stop()
    }

    private static func extractTXTRecord(from metadata: NWBrowser.Result.Metadata) -> (role: PeerNodeRole, nodeID: String?, txt: [String: String]) {
        if case .bonjour(let record) = metadata {
            let dict = record.dictionary
            let role = dict["role"].flatMap { PeerNodeRole(rawValue: $0.lowercased()) } ?? .student
            let rawID = dict["id"]
            let nodeID = (rawID?.isEmpty == false) ? rawID : nil
            return (role, nodeID, dict)
        }
        return (.student, nil, [:])
    }

    func start() {
        let parameters = NWParameters()
        parameters.includePeerToPeer = true            // 允許 AWDL/點對點 發現
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: PeerTransport.serviceType, domain: nil),
                                using: parameters)

        stateLock.lock()
        generation &+= 1
        let expectedGeneration = generation
        let previous = self.browser
        self.browser = browser
        stateLock.unlock()
        previous?.cancel()

        browser.browseResultsChangedHandler = { [weak self, weak browser] _, changes in
            guard let self, let browser else { return }
            self.stateLock.lock()
            let isCurrent = (self.generation == expectedGeneration && self.browser === browser)
            let foundHandler = self._onPeerFound
            let discoveredHandler = self._onPeerDiscovered
            let lostHandler = self._onPeerLost
            self.stateLock.unlock()
            guard isCurrent else { return }

            for change in changes {
                switch change {
                case .added(let result):
                    if case .service(let name, _, _, _) = result.endpoint {
                        let meta = Self.extractTXTRecord(from: result.metadata)
                        foundHandler?(result.endpoint, name)
                        discoveredHandler?(DiscoveredPeer(
                            endpoint: result.endpoint,
                            name: name,
                            role: meta.role,
                            nodeID: meta.nodeID,
                            txt: meta.txt
                        ))
                    }
                case .removed(let result):
                    lostHandler?(result.endpoint)
                case .changed(let old, let new, let flags):
                    if old.endpoint != new.endpoint {
                        lostHandler?(old.endpoint)
                        if case .service(let name, _, _, _) = new.endpoint {
                            let meta = Self.extractTXTRecord(from: new.metadata)
                            foundHandler?(new.endpoint, name)
                            discoveredHandler?(DiscoveredPeer(
                                endpoint: new.endpoint,
                                name: name,
                                role: meta.role,
                                nodeID: meta.nodeID,
                                txt: meta.txt
                            ))
                        }
                    } else {
                        let oldMeta = Self.extractTXTRecord(from: old.metadata)
                        let newMeta = Self.extractTXTRecord(from: new.metadata)
                        if flags.contains(.metadataChanged) || oldMeta.role != newMeta.role || oldMeta.nodeID != newMeta.nodeID || oldMeta.txt != newMeta.txt {
                            if case .service(let name, _, _, _) = new.endpoint {
                                discoveredHandler?(DiscoveredPeer(
                                    endpoint: new.endpoint,
                                    name: name,
                                    role: newMeta.role,
                                    nodeID: newMeta.nodeID,
                                    txt: newMeta.txt
                                ))
                            }
                        }
                    }
                case .identical:
                    break
                @unknown default:
                    break
                }
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser else { return }
            self.stateLock.lock()
            let isCurrent = (self.generation == expectedGeneration && self.browser === browser)
            self.stateLock.unlock()
            guard isCurrent else { return }
            if case .failed(let error) = state {
                DiagLog.log("Browser 發現失敗: \(error)")
            }
        }
        browser.start(queue: queue)
    }

    func stop() {
        stateLock.lock()
        generation &+= 1
        let current = browser
        browser = nil
        stateLock.unlock()
        current?.cancel()
    }
}
