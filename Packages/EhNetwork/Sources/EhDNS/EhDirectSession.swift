import Foundation
import Security

/// SXJ 裸连模式直连回退会话。
///
/// 对应 Android EhViewer_CN_SXJ 的「内置 hosts + 域名前置」思路：
/// 主请求失败后，用内置 IP（或 DoH 解析出的 IP）直接连服务器，HTTP `Host` 头保留原始域名，
/// TLS 证书再按原始域名做校验。iOS 的 URLSession 无法像 OkHttp 那样在 socket 层替换 IP，
/// 这里通过「URL 换 IP + Host 头 + 自定义证书校验」尽量接近。
public final class EhDirectSession: @unchecked Sendable {
    public static let shared = EhDirectSession()

    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.connectionProxyDictionary = [:]   // 绕过 App 内手动代理，与 EhAPI.directSession 一致
        config.httpCookieStorage = .shared
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        session = URLSession(configuration: config, delegate: EhDirectTLSDelegate(), delegateQueue: nil)
    }

    /// 用直连方式发请求；拿不到任何 IP 时抛 URLError.cannotFindHost，由调用方决定是否吞掉。
    public func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        var fronted = EhDNS.shared.forceDomainFronting(to: request)
        if let host = request.url?.host {
            let ips = await EhDNS.shared.resolveForDirect(host: host)
            if let ip = ips.first {
                fronted = EhDNS.shared.forceDomainFronting(to: request, ip: ip)
            }
        }
        guard fronted.url != request.url else {
            throw URLError(.cannotFindHost)
        }
        return try await session.data(for: fronted)
    }
}

/// 域名前置时的 TLS 校验：URL 已被换成 IP，但证书要按原始 Host 域名验证。
private final class EhDirectTLSDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let originalHost = task.originalRequest?.value(forHTTPHeaderField: "Host")
            ?? task.currentRequest?.value(forHTTPHeaderField: "Host")
            ?? challenge.protectionSpace.host

        if originalHost == challenge.protectionSpace.host {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let policy = SecPolicyCreateSSL(true, originalHost as CFString)
        SecTrustSetPolicies(serverTrust, policy)

        var error: CFError?
        if SecTrustEvaluateWithError(serverTrust, &error) {
            completionHandler(.useCredential, URLCredential(trust: serverTrust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
