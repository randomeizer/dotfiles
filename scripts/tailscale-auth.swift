#!/usr/bin/swift
import Foundation
import Security
import Darwin

private let service = "dotfiles.tailscale.oauth"
private let account = "policy"
private let endpoint = URL(string: "https://api.tailscale.com/api/v2/oauth/token")!
private let credentialsPage = "https://console.tailscale.com/admin/settings/trust-credentials"
private let margin: TimeInterval = 60

struct AuthError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

struct Credentials: Codable {
    let clientID: String
    let clientSecret: String
    enum CodingKeys: String, CodingKey {
        case clientID = "client_id", clientSecret = "client_secret"
    }
}

struct TokenResponse: Decodable {
    let accessToken: String
    let tokenType: String
    let expiresIn: Double
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token", tokenType = "token_type", expiresIn = "expires_in"
    }
}

func keychainQuery() -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: service, kSecAttrAccount as String: account]
}

func loadCredentials() throws -> Credentials {
    var query = keychainQuery()
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess else {
        throw AuthError("Keychain lookup failed (OSStatus \(status)); check the item, unlock Keychain, or allow access")
    }
    guard let data = result as? Data, let credentials = try? JSONDecoder().decode(Credentials.self, from: data),
          !credentials.clientID.isEmpty, !credentials.clientSecret.isEmpty else {
        throw AuthError("invalid Keychain item; register the OAuth client again")
    }
    return credentials
}

func saveCredentials(_ credentials: Credentials) throws {
    let data = try JSONEncoder().encode(credentials)
    let query = keychainQuery()
    var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
    if status == errSecItemNotFound {
        var attributes = query
        attributes[kSecValueData as String] = data
        status = SecItemAdd(attributes as CFDictionary, nil)
    }
    guard status == errSecSuccess else {
        throw AuthError("Keychain save failed (OSStatus \(status)); unlock Keychain or allow access")
    }
}

func register() throws {
    guard isatty(STDIN_FILENO) == 1 else { throw AuthError("registration requires an interactive terminal") }
    print("Client ID: ", terminator: "")
    fflush(stdout)
    guard let id = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
        throw AuthError("client ID and secret must not be empty")
    }
    var buffer = [CChar](repeating: 0, count: 4096)
    defer { buffer.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) } }
    guard readpassphrase("Client secret (hidden): ", &buffer, buffer.count, 0) != nil else {
        throw AuthError("could not read secret")
    }
    guard buffer[buffer.count - 2] == 0 else { throw AuthError("client secret is too long") }
    let secret = String(cString: buffer)
    guard !secret.isEmpty else { throw AuthError("client ID and secret must not be empty") }
    try saveCredentials(Credentials(clientID: id, clientSecret: secret))
    print("Saved in macOS Keychain.")
}

// Encode bytes according to application/x-www-form-urlencoded, not URL query rules.
func formEncode(_ value: String) -> String {
    value.utf8.map { byte in
        switch byte {
        case 65...90, 97...122, 48...57, 42, 45, 46, 95: return String(UnicodeScalar(byte))
        case 32: return "+"
        default: return String(format: "%%%02X", byte)
        }
    }.joined()
}

func tokenRequest(_ credentials: Credentials) -> URLRequest {
    var request = URLRequest(url: endpoint, timeoutInterval: 20)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let fields = [("grant_type", "client_credentials"), ("client_id", credentials.clientID), ("client_secret", credentials.clientSecret)]
    request.httpBody = fields.map { "\(formEncode($0.0))=\(formEncode($0.1))" }.joined(separator: "&").data(using: .utf8)
    return request
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

func performRequest(_ request: URLRequest, configuration: URLSessionConfiguration = .ephemeral) throws -> (Data, Int) {
    let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let semaphore = DispatchSemaphore(value: 0)
    var body: Data?
    var status: Int?
    var failed = false
    let task = session.dataTask(with: request) { data, response, error in
        body = data
        status = (response as? HTTPURLResponse)?.statusCode
        failed = error != nil
        semaphore.signal()
    }
    task.resume()
    guard semaphore.wait(timeout: .now() + 25) == .success, !failed, let status = status, let body = body else {
        task.cancel()
        throw AuthError("Tailscale token request failed; check network connectivity")
    }
    return (body, status)
}

func parseToken(data: Data, status: Int, elapsed: TimeInterval) throws -> (String, Int) {
    guard (200...299).contains(status) else {
        throw AuthError("Tailscale token request failed (HTTP \(status)); check scopes and whether the OAuth client was revoked")
    }
    guard data.count <= 65536, let response = try? JSONDecoder().decode(TokenResponse.self, from: data),
          !response.accessToken.isEmpty, !response.accessToken.contains("\0"), response.tokenType.lowercased() == "bearer",
          response.expiresIn.isFinite, response.expiresIn > 0, response.expiresIn < 1_000_000_000,
          response.expiresIn - elapsed - margin >= 1 else {
        throw AuthError("Tailscale returned an invalid or near-expiry token response")
    }
    return (response.accessToken, Int(response.expiresIn - elapsed - margin))
}

func token() throws -> (String, Int) {
    let request = tokenRequest(try loadCredentials())
    let start = ProcessInfo.processInfo.systemUptime
    let (data, status) = try performRequest(request)
    return try parseToken(data: data, status: status, elapsed: ProcessInfo.processInfo.systemUptime - start)
}

func runCommand(_ arguments: [String], accessToken: String) throws -> Never {
    guard setenv("TAILSCALE_ACCESS_TOKEN", accessToken, 1) == 0 else { throw AuthError("could not set token environment") }
    let pointers = arguments.map { strdup($0) } + [nil]
    defer { for pointer in pointers { free(pointer) } }
    pointers.withUnsafeBufferPointer { buffer in
        _ = execvp(arguments[0], UnsafeMutablePointer(mutating: buffer.baseAddress!))
    }
    throw AuthError("could not start command: \(String(cString: strerror(errno)))")
}

func main(_ args: [String]) throws -> Int32 {
    switch args {
    case ["setup"]:
        print("""
        Tailscale policy API setup

        1. In the Trust credentials page opening in your browser, select
           Credential > OAuth and give the client a descriptive name.
           If the page does not open, visit: \(credentialsPage)

        2. Select these permissions:
           - Policy file: Write (policy_file)
           - Devices posture attributes: Write (devices:posture_attributes)
           - Devices core: Read (devices:core:read)
           The device permissions are required dependencies. Do not select
           unrelated permissions.

        3. Generate the credential and keep the resulting page open. The client
           secret cannot be copied again after the page is closed.

        4. In your own terminal, run:

               tailscale-auth register

           Enter the client ID and then the client secret at the prompts. The
           secret is hidden. Approve the macOS Keychain prompt if one appears.
           You can also save both values in Bitwarden for use on another device.
           Do not paste the secret into chat or a shell command.

           From this checkout without shell integration, use instead:

               swift scripts/tailscale-auth.swift register

        5. Verify that Tailscale accepts the registered client:

               tailscale-auth run -- /usr/bin/true

           From the checkout, replace tailscale-auth with
           swift scripts/tailscale-auth.swift. This checks token issuance;
           it does not read or change your policy.
        """)
        fflush(stdout)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [credentialsPage]
        do { try process.run(); process.waitUntilExit() } catch { throw AuthError("could not open the browser; open the URL above manually") }
        guard process.terminationStatus == 0 else { throw AuthError("could not open the browser; open the URL above manually") }
    case ["register"]:
        try register()
    case let args where args.count >= 3 && args[0] == "run" && args[1] == "--":
        let (access, remaining) = try token()
        fputs("tailscale-auth: token usable for approximately \(remaining) seconds (60-second margin); rerun for a new token.\n", stderr)
        try runCommand(Array(args.dropFirst(2)), accessToken: access)
    default:
        fputs("Usage: tailscale-auth {setup|register|run -- COMMAND [ARG ...]}\n", stderr)
        return 2
    }
    return 0
}

#if TESTING
if CommandLine.arguments.dropFirst() == ["test-run"] {
    do { try runCommand(["/usr/bin/printenv", "TAILSCALE_ACCESS_TOKEN"], accessToken: "fixture-token") }
    catch { fputs("\(error)\n", stderr); exit(1) }
} else {
    runTests()
}
#else
do {
    exit(try main(Array(CommandLine.arguments.dropFirst())))
} catch {
    fputs("tailscale-auth: \(error)\n", stderr)
    exit(1)
}
#endif
