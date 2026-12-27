import CoreFoundation
import Foundation

enum ShippedExtensionMailbox {
    static func clean(in storage: any SharedPreferenceStorage) -> Bool {
        var changed = false
        for (key, value) in storage.dictionaryRepresentation() {
            if key == "initiatedRequests" {
                guard let ids = value as? [Any], ids.allSatisfy({ integer($0) != nil }) else { continue }
            } else {
                guard let id = Int(key), String(id) == key,
                      let response = value as? [String: Any], integer(response["id"]) == id,
                      isResponse(response) else { continue }
            }
            storage.removeObject(forKey: key)
            changed = true
        }
        return !changed || storage.synchronize()
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        return number as? Int
    }

    private static func isResponse(_ response: [String: Any]) -> Bool {
        guard let name = response["name"] as? String else { return false }
        let keys = Set(response.keys)
        if keys == ["name", "id"] { return name == "justShowApp" }
        guard let provider = response["provider"] as? String else { return false }
        switch provider {
        case "ethereum":
            guard ["requestAccounts", "switchEthereumChain", "addEthereumChain", "signMessage", "signPersonalMessage",
                   "signTypedMessage", "signTransaction", "ecRecover"].contains(name) else { return false }
        case "solana":
            guard ["connect", "signMessage", "signTransaction", "signAllTransactions", "signAndSendTransaction"].contains(name)
            else { return false }
        case "unknown", "multiple":
            guard name == "switchAccount" || name == "justShowApp" else { return false }
        default: return false
        }
        if response["error"] is String {
            var allowed: Set<String> = ["id", "name", "provider", "error"]
            if integer(response["errorCode"]) != nil { allowed.insert("errorCode") }
            let context = ["errorDataJSON", "errorPublicKey", "errorSignature"].filter { response[$0] is String }
            return context.count <= 1 && allowed.union(context) == keys
        }
        if provider == "multiple", name == "switchAccount" {
            guard keys == ["name", "id", "provider", "bodies", "providersToDisconnect", "configurationToStore"],
                  let bodies = response["bodies"] as? [[String: Any]], bodies.allSatisfy(configuration),
                  let disconnected = response["providersToDisconnect"] as? [String],
                  disconnected.allSatisfy({ $0 == "ethereum" || $0 == "solana" }),
                  let saved = response["configurationToStore"] as? NSArray else { return false }
            return saved.isEqual(to: bodies)
        }
        guard provider == "ethereum" || provider == "solana" else { return false }
        if ["requestAccounts", "switchEthereumChain", "addEthereumChain", "connect"].contains(name) {
            guard let saved = response["configurationToStore"] as? [String: Any], configuration(saved) else { return false }
            let body = response.filter { !["id", "name", "configurationToStore"].contains($0.key) }
            return NSDictionary(dictionary: saved).isEqual(to: body)
        }
        if name == "signAllTransactions" {
            return keys == ["name", "id", "provider", "results"] && response["results"] is [String]
        }
        return keys == ["name", "id", "provider", "result"] && response["result"] is String
    }

    private static func configuration(_ body: [String: Any]) -> Bool {
        switch body["provider"] as? String {
        case "ethereum":
            return Set(body.keys) == ["provider", "results", "chainId"] && body["results"] is [String] && body["chainId"] is String
        case "solana":
            return Set(body.keys) == ["provider", "publicKey"] && body["publicKey"] is String
        default: return false
        }
    }
}
