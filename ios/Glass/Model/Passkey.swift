import AuthenticationServices
import UIKit

enum PasskeyAnswer {
    /// WebAuthn's response, as JSON.
    case signed(String)
    /// The person closed it, or there's no passkey here.
    case cancelled
    /// Not in this app (a build the website doesn't know): the website can still ask.
    case usePage
}

/// Has iOS ask for a passkey.
final class PasskeyRequest: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var done: CheckedContinuation<PasskeyAnswer, Never>?
    private var controller: ASAuthorizationController?

    static func ask(_ options: PasskeyOptions) async -> PasskeyAnswer {
        let request = PasskeyRequest()
        return await withTaskCancellationHandler { await request.run(options) } onCancel: { Task { @MainActor in request.controller?.cancel() } }
    }

    private func run(_ options: PasskeyOptions) async -> PasskeyAnswer {
        guard let challenge = Data(base64URL: options.challenge) else { return .usePage }
        let site = options.rpId ?? URL(string: Native.base)?.host() ?? "glassdesk.dev"
        let request = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: site).createCredentialAssertionRequest(challenge: challenge)
        request.userVerificationPreference = .required
        return await withCheckedContinuation { c in
            done = c
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.controller = controller
            controller.performRequests()
        }
    }

    private func finish(_ answer: PasskeyAnswer) {
        done?.resume(returning: answer)
        done = nil
        controller = nil
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        guard let c = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else { return finish(.usePage) }
        // As browsers write it: `signin.rs` passes it on.
        let answer: [String: Any] = ["id": c.credentialID.base64URL, "response": [
            "clientDataJSON": c.rawClientDataJSON.base64URL,
            "authenticatorData": c.rawAuthenticatorData.base64URL,
            "signature": c.signature.base64URL,
            "userHandle": c.userID.base64URL,
        ]]
        let json = (try? JSONSerialization.data(withJSONObject: answer)) ?? Data()
        finish(.signed(String(decoding: json, as: UTF8.self)))
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        print("glass: passkey: \(error)")
        finish((error as? ASAuthorizationError)?.code == .canceled ? .cancelled : .usePage)
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        UIApplication.shared.window ?? ASPresentationAnchor(windowScene: UIApplication.shared.scene!)
    }
}

extension UIApplication {
    var scene: UIWindowScene? { connectedScenes.compactMap { $0 as? UIWindowScene }.first }
    var window: UIWindow? { scene?.keyWindow ?? scene?.windows.first }
}

nonisolated extension Data {
    var base64URL: String { base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "") }
    init?(base64URL s: String) {
        let plain = s.replacing("-", with: "+").replacing("_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }
}
