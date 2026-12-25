import Foundation
import Security

struct Pairing: Codable, Equatable, Sendable {
    var hosts: [String]
    var port: UInt16
    var token: String
    var name: String

    init?(url: URL) {
        guard url.scheme?.lowercased() == "blendercam", url.host() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        else { return nil }
        // Python's urlencode writes spaces as "+", which URLComponents leaves alone.
        func value(_ key: String) -> String? {
            items.first { $0.name == key }?.value?.replacingOccurrences(of: "+", with: " ")
        }
        let hosts = (value("h") ?? "").split(separator: ",").map(String.init)
        guard !hosts.isEmpty, let port = value("p").flatMap(UInt16.init), port > 0,
              let token = value("t"), token.count >= 32 else { return nil }
        self.hosts = hosts
        self.port = port
        self.token = token
        self.name = value("n") ?? "Blender"
    }
}

/// The token lets a device control Blender, so it's kept in the Keychain.
enum PairingStore {
    private static var query: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "BlenderCam", kSecAttrAccount: "pairing"]
    }

    static func load() -> Pairing? {
        var query = query
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: data)
    }

    static func save(_ pairing: Pairing?) {
        SecItemDelete(query as CFDictionary)
        guard let pairing, let data = try? JSONEncoder().encode(pairing) else { return }
        var item = query
        item[kSecValueData] = data
        item[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}
