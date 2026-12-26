import Foundation
import WalletDomain
import WalletAuthority

func forbidden(request: SafariRequest, authority: RequestAuthorityVersion, payload: WireProtocol.JSONObject) {
    _ = ExtensionBridge.Ingress(request: request, canonicalPayload: payload, fingerprint: Data(), authority: authority, replayOnly: false, responseOwner: .worker, approvalWindow: nil)
}
