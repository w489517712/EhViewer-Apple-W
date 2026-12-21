import Foundation
import EhCookie
import EhSettings

/// E 站反向代理改写器。
///
/// 对应 Netlify 反代的路径前缀：
///   /eh     -> e-hentai.org
///   /ex     -> exhentai.org
///   /ehgt   -> ehgt.org
///   /ehgth  -> *.ehgt.org
///   /hath   -> *.hath.network
///   /forums -> forums.e-hentai.org
///   /ehapi  -> api.e-hentai.org
///   /exapi  -> s.exhentai.org
///
/// 开启反代后，所有 E-Hentai 家族的 URL 都会改写到反代根地址下，
/// 并把原本会发给 E-Hentai 的 Cookie 手动带到反代请求上。
/// URLSession 只会按当前 URL 的 host 自动匹配 Cookie，发起请求到反代域名时
/// 需要这里显式补上；这也是里站 Cookie 能生效的关键。
public enum EhReverseProxy {

    /// 反代已开启且根地址有效。
    public static var isActive: Bool {
        AppSettings.shared.reverseProxyEnabled && baseURL != nil
    }

    /// 解析后的反代根地址；无效时返回 nil（此时请求保持原样）。
    public static var baseURL: URL? {
        let raw = AppSettings.shared.reverseProxyBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    /// E-Hentai 域名到反代路径前缀的映射。非 E-Hentai 域名返回 nil。
    ///
    /// H@H 节点常常监听非 443 端口（如 `xxx.hath.network:8686`），端口必须
    /// 一起放进反代路径，否则会连错节点/端口，拿到 502 而不是图片。
    private static func routePrefix(forHost host: String, port: Int?) -> String? {
        let h = host.lowercased()
        let portSuffix = port.map { ":\($0)" } ?? ""
        switch h {
        case "e-hentai.org", "www.e-hentai.org":
            return "/eh"
        case "exhentai.org", "www.exhentai.org":
            return "/ex"
        case "api.e-hentai.org":
            return "/ehapi"
        case "s.exhentai.org":
            return "/exapi"
        case "forums.e-hentai.org":
            return "/forums"
        case "ehgt.org":
            // 图片 CDN 一般没有端口；若遇到非默认端口，也走支持 host[:port] 的路由。
            return portSuffix.isEmpty ? "/ehgt" : "/ehgth/ehgt.org" + portSuffix
        default:
            if h.hasSuffix(".ehgt.org") {
                return "/ehgth/" + h + portSuffix
            }
            if h == "hath.network" || h.hasSuffix(".hath.network") {
                return "/hath/" + h + portSuffix
            }
            return nil
        }
    }

    /// 返回原始 E-Hentai URL 对应的反代 URL；未开启、地址无效或不是 E-Hentai 域名时返回 nil。
    ///
    /// 路径和 query 原样保留（包括 percent-encoding），host 换成反代根地址，
    /// path 前面拼上对应的路由前缀。
    public static func mappedURL(for original: URL) -> URL? {
        guard AppSettings.shared.reverseProxyEnabled,
              let base = baseURL,
              let originalComponents = URLComponents(url: original, resolvingAgainstBaseURL: false),
              let host = originalComponents.host?.lowercased(),
              let prefix = routePrefix(forHost: host, port: originalComponents.port),
              var baseComponents = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { return nil }

        var basePath = baseComponents.percentEncodedPath
        if basePath == "/" { basePath = "" }
        if basePath.hasSuffix("/") { basePath.removeLast() }

        let originalPath = originalComponents.percentEncodedPath.isEmpty
            ? "/"
            : originalComponents.percentEncodedPath

        baseComponents.percentEncodedPath = basePath + prefix + originalPath
        baseComponents.percentEncodedQuery = originalComponents.percentEncodedQuery
        baseComponents.fragment = originalComponents.fragment
        return baseComponents.url
    }

    /// 把请求改写到反代，并补上原 E-Hentai 域名的 Cookie。
    ///
    /// 非 E-Hentai 域名、反代未开启或地址无效时原样返回。
    /// 反代关闭时也会保留请求原样，不额外注入 Cookie。
    public static func rewrite(_ request: URLRequest) -> URLRequest {
        guard let original = request.url,
              let mapped = mappedURL(for: original)
        else { return request }

        // 确保 nw=1 等请求前 Cookie 已就绪（与正常直连路径一致）。
        EhCookieManager.shared.sanitizeCookiesForRequest(url: original)

        var outgoing = request
        outgoing.url = mapped

        let cookies = HTTPCookieStorage.shared.cookies(for: original) ?? []
        var cookieFields = HTTPCookie.requestHeaderFields(with: cookies)
        if let existing = outgoing.value(forHTTPHeaderField: "Cookie"), !existing.isEmpty,
           let extra = cookieFields["Cookie"], !extra.isEmpty {
            if !existing.contains(extra) {
                cookieFields["Cookie"] = existing + "; " + extra
            } else {
                cookieFields["Cookie"] = existing
            }
        }
        for (name, value) in cookieFields {
            outgoing.setValue(value, forHTTPHeaderField: name)
        }
        return outgoing
    }
}
