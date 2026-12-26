import CFNetwork
import XCTest
@testable import AgentSwitchMacCore

final class SystemProxyEnvironmentTests: XCTestCase {
    func testEmptyWhenNoProxyEnabled() {
        let settings: [String: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 7897,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesSOCKSEnable as String: 0,
            kCFNetworkProxiesExceptionsList as String: ["*.local", "169.254/16"],
        ]
        XCTAssertEqual(SystemProxyEnvironment.variables(from: settings), [:])
        let base = ["HOME": "/Users/demo", "PATH": "/usr/bin"]
        XCTAssertEqual(SystemProxyEnvironment.merging(into: base, settings: settings), base)
    }

    func testClashMixedHTTPHTTPSSOCKSAndExceptions() {
        let settings: [String: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 7897,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: 7897,
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: "127.0.0.1",
            kCFNetworkProxiesSOCKSPort as String: 7898,
            kCFNetworkProxiesExceptionsList as String: ["localhost", "127.0.0.1", "*.local", "169.254/16", "  ", "LOCALHOST"],
        ]
        let vars = SystemProxyEnvironment.variables(from: settings)
        XCTAssertEqual(vars["HTTP_PROXY"], "http://127.0.0.1:7897")
        XCTAssertEqual(vars["http_proxy"], "http://127.0.0.1:7897")
        XCTAssertEqual(vars["HTTPS_PROXY"], "http://127.0.0.1:7897")
        XCTAssertEqual(vars["https_proxy"], "http://127.0.0.1:7897")
        XCTAssertEqual(vars["ALL_PROXY"], "socks5://127.0.0.1:7898")
        XCTAssertEqual(vars["all_proxy"], "socks5://127.0.0.1:7898")
        XCTAssertEqual(vars["NO_PROXY"], "127.0.0.1,localhost,*.local,169.254/16")
        XCTAssertEqual(vars["no_proxy"], "127.0.0.1,localhost,*.local,169.254/16")
    }

    func testPartialProxyEmitsOnlyEnabledProtocolsAndDefaultBypass() {
        let settings: [String: Any] = [
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "proxy.corp.local",
            kCFNetworkProxiesHTTPSPort as String: 8443,
        ]
        let vars = SystemProxyEnvironment.variables(from: settings)
        XCTAssertNil(vars["HTTP_PROXY"])
        XCTAssertNil(vars["ALL_PROXY"])
        XCTAssertEqual(vars["HTTPS_PROXY"], "http://proxy.corp.local:8443")
        XCTAssertEqual(vars["https_proxy"], "http://proxy.corp.local:8443")
        XCTAssertEqual(vars["NO_PROXY"], "127.0.0.1,localhost")
        XCTAssertEqual(vars["no_proxy"], "127.0.0.1,localhost")
    }

    func testIPv6BracketedAndInvalidHostOrPortRejected() {
        let ipv6: [String: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "::1",
            kCFNetworkProxiesHTTPPort as String: 7890,
        ]
        XCTAssertEqual(SystemProxyEnvironment.variables(from: ipv6)["HTTP_PROXY"], "http://[::1]:7890")

        let invalidPort: [String: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 0,
        ]
        XCTAssertEqual(SystemProxyEnvironment.variables(from: invalidPort), [:])

        let invalidHost: [String: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1/bad path",
            kCFNetworkProxiesHTTPPort as String: 7890,
        ]
        XCTAssertEqual(SystemProxyEnvironment.variables(from: invalidHost), [:])
    }

    func testMergingPreservesBaseAndChildEnvironmentBaseStaysClean() {
        let base = ChildEnvironment.base(from: [
            "HOME": "/Users/demo",
            "HTTP_PROXY": "http://stale:9999",
            "HTTPS_PROXY": "http://stale:9999",
            "ALL_PROXY": "socks5://stale:9999",
        ], userHome: URL(fileURLWithPath: "/Users/demo"))
        XCTAssertNil(base["HTTP_PROXY"], "ChildEnvironment.base must remain free of proxy variables")
        XCTAssertNil(base["HTTPS_PROXY"])
        XCTAssertNil(base["ALL_PROXY"])

        let merged = SystemProxyEnvironment.merging(into: base, settings: [
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: 7897,
        ])
        XCTAssertEqual(merged["HOME"], "/Users/demo")
        XCTAssertEqual(merged["HTTPS_PROXY"], "http://127.0.0.1:7897")
        XCTAssertEqual(merged["NO_PROXY"], "127.0.0.1,localhost")
    }
}
