import Foundation

final class MockHTTP: URLProtocol {
    static var responseData = Data()
    static var responseStatus = 200
    static var observedRequest: URLRequest?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.observedRequest = request
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.responseStatus, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseData)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

func expectFailure(_ message: String, _ action: () throws -> Void) {
    do { try action(); require(false, message) } catch {}
}

func runTests() {
    let credentials = Credentials(clientID: "id +&", clientSecret: "fixture-secret+&")
    let data = try! JSONEncoder().encode(credentials)
    let decoded = try! JSONDecoder().decode(Credentials.self, from: data)
    require(decoded.clientID == credentials.clientID && decoded.clientSecret == credentials.clientSecret, "Keychain JSON roundtrip")
    let oldItem = Data(#"{"client_id":"id +&","client_secret":"fixture-secret+&"}"#.utf8)
    require((try! JSONDecoder().decode(Credentials.self, from: oldItem)).clientSecret == credentials.clientSecret, "existing Python item")
    let request = tokenRequest(credentials)
    require(request.httpMethod == "POST" && request.url?.host == "api.tailscale.com", "request endpoint")
    require(String(data: request.httpBody!, encoding: .utf8) == "grant_type=client_credentials&client_id=id+%2B%26&client_secret=fixture-secret%2B%26", "form encoding")
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockHTTP.self]
    MockHTTP.responseData = Data(#"{"access_token":"fixture-token","token_type":"Bearer","expires_in":120}"#.utf8)
    let (body, status) = try! performRequest(request, configuration: config)
    let (token, remaining) = try! parseToken(data: body, status: status, elapsed: 5)
    require(token == "fixture-token" && remaining == 55, "mocked token and lifetime")
    require(MockHTTP.observedRequest?.httpMethod == "POST", "mocked HTTP request")
    for body in [#"{"access_token":"x","token_type":"Bearer","expires_in":60}"#,
                 #"{"access_token":"x","expires_in":300}"#,
                 #"{"access_token":"x","token_type":"Bearer","expires_in":true}"#] {
        expectFailure("reject invalid response") { _ = try parseToken(data: Data(body.utf8), status: 200, elapsed: 0) }
    }
    do {
        _ = try parseToken(data: Data("fixture-secret".utf8), status: 401, elapsed: 0)
        require(false, "HTTP failure")
    } catch {
        require("\(error)".contains("HTTP 401") && !"\(error)".contains("fixture-secret"), "redacted HTTP error")
    }
    var redirect: URLRequest? = request
    NoRedirect().urlSession(URLSession.shared, task: URLSession.shared.dataTask(with: request),
                            willPerformHTTPRedirection: HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: nil)!,
                            newRequest: request) { redirect = $0 }
    require(redirect == nil, "redirects rejected")
    expectFailure("registration requires terminal") { try register() }
    require((try! main(["run"])) == 2, "usage")
    print("Tailscale Swift tests passed.")
}
