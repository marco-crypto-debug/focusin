import Foundation
import Network
import Security

/// 網路參數工廠：兩端共用同一套 NWParameters，預設協定棧最上層掛載 WebSocket。
/// 支援在設定教室 PIN 並啟用 TLS（`--enable-tls` 或 `ClassroomAuth.isTLSEnabled`）時，
/// 零憑證自動啟用 `TLS_PSK_WITH_AES_128_GCM_SHA256` 端到端加密，杜絕同網段竊聽畫面與控制命令。
enum PeerTransport {
    /// Bonjour 服務類型（兩端共用，同一 Wi-Fi 子網路內自動發現）。
    static let serviceType = "_classroom-ctrl._tcp."
    static let defaultPort: UInt16 = 4477

    /// 構建帶 WebSocket 應用程式協定的 NWParameters。
    static func webSocketParameters() -> NWParameters {
        // 自訂 TCP：關閉 Nagle 演算法（TCP_NODELAY）並啟用快速保活，降低多機影音與控制命令延遲
        // 注意：不可開啟 enableFastOpen，否則 NWConnection 在發送冪等初始數據前不會發起 TCP/WebSocket 握手
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3

        let tlsOptions: NWProtocolTLS.Options?
        if ClassroomAuth.isTLSEnabled, let pin = ClassroomAuth.classroomPIN {
            let tls = NWProtocolTLS.Options()
            let keyData = ClassroomAuth.derivedKeyData(for: pin)
            let identityData = Data("focusin-classroom-psk".utf8)
            let pskDispatch = keyData.withUnsafeBytes { DispatchData(bytes: $0) }
            let idDispatch = identityData.withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(
                tls.securityProtocolOptions,
                pskDispatch as __DispatchData,
                idDispatch as __DispatchData
            )
            sec_protocol_options_append_tls_ciphersuite(
                tls.securityProtocolOptions,
                tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!
            )
            tlsOptions = tls
        } else {
            tlsOptions = nil
        }

        let parameters = NWParameters(tls: tlsOptions, tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true                       // 協定層自動回覆 PONG
        ws.maximumMessageSize = 16 * 1024 * 1024      // 16 MB 上限，防止 Retina/4K 關鍵幀觸發 WebSocket 斷線
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = true
        parameters.serviceClass = .interactiveVideo   // WMM VI 即時視訊低延遲優先級
        return parameters
    }

    static func endpoint(host: String, port: UInt16 = defaultPort) -> NWEndpoint {
        let effectivePort = port > 0 ? port : defaultPort
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let formattedHost = (trimmed.contains(":") && !trimmed.hasPrefix("[")) ? "[\(trimmed)]" : trimmed
        let scheme = ClassroomAuth.isTLSEnabled ? "wss" : "ws"
        if let wsURL = URL(string: "\(scheme)://\(formattedHost):\(effectivePort)/") {
            return .url(wsURL)
        }
        let safePort = NWEndpoint.Port(rawValue: effectivePort)!
        return .hostPort(host: NWEndpoint.Host(trimmed), port: safePort)
    }
}
