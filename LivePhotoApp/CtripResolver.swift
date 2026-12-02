import Foundation

// MARK: - Ctrip hotel resolver
//
// Port of the PC app's ctrip.js (verified logic, 2026-11-21):
// - Ctrip hotel pages need NO login, images need no Referer.
// - Image host is dimg*.c-ctrip.com/images/<id>_<size>.jpg.
// - Stripping the size suffix (e.g. _W_1280_853_R5_Q70) gives the
//   original (measured 2048x1257). Do NOT invent a size parameter:
//   _R_1920_1280_Q90 returns 400.
// - The _Z_ size variants carry a small "携程旅行" watermark in the
//   corner; _W_ variants do not. Thumbnails therefore use the _W_
//   version when the page gave one, otherwise the original, so the
//   grid never shows a watermark. Saving always uses the original.
// - iOS 15.0+ compatible: URLSession + NSRegularExpression only.

struct CtripResolver {

    private static let mobileUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    static func isCtripLink(_ text: String) -> Bool {
        text.lowercased().contains("ctrip.com")
    }

    /// Hotel id from a desktop / H5 / ?hotelid= link.
    static func extractHotelId(_ text: String) -> String? {
        let s = text
        if let m = firstMatch(pattern: #"hotels/(\d{5,})"#, in: s) { return m }
        if let m = firstMatch(pattern: #"hoteldetail/(\d{5,})"#, in: s, options: .caseInsensitive) { return m }
        if let m = firstMatch(pattern: #"[?&]hotelid=(\d{5,})"#, in: s, options: .caseInsensitive) { return m }
        return nil
    }

    static func detailUrl(_ hotelId: String) -> String {
        "https://m.ctrip.com/webapp/hotels/xtaro/detail?hotelid=" + hotelId
    }

    static func albumUrl(_ hotelId: String) -> String {
        "https://m.ctrip.com/webapp/hotel/album?hotelid=" + hotelId + "&tab=0"
    }

    /// Resolve a pasted Ctrip hotel link into its photos.
    /// Fetches the H5 detail page AND the album page (all photos are
    /// on the album page, grouped by category) and merges them.
    static func resolve(link: String) async throws -> NoteMedia {
        let hotelId: String
        if let id = extractHotelId(link) {
            hotelId = id
        } else if let url = ImageResolver.extractLinkURL(from: link) {
            // Short link: follow redirects (URLSession follows them and
            // response.url is the final URL) and read the id from there.
            let (_, response) = try await URLSession.shared.data(from: url)
            guard let final = response.url?.absoluteString,
                  let id = extractHotelId(final) else {
                throw ResolverError.noteNotFound
            }
            hotelId = id
        } else {
            throw ResolverError.invalidURL
        }

        var htmls: [String] = []
        var title = ""
        for page in [detailUrl(hotelId), albumUrl(hotelId)] {
            if let html = try? await fetchHTML(urlString: page) {
                htmls.append(html)
                if title.isEmpty { title = extractTitle(from: html) }
            }
        }
        let combined = htmls.joined(separator: "\n")
        if combined.contains("verify.ctrip.com") || combined.contains("验证中心")
            || combined.contains("请完成验证") || combined.contains("滑动验证") {
            throw ResolverError.stateNotFound
        }
        let urls = extractImageUrls(from: combined)
        let items = buildImageItems(urls)
        guard !items.isEmpty else { throw ResolverError.noMedia }
        let hotelTitle = title.isEmpty ? "携程酒店 \(hotelId)" : title
        return NoteMedia(images: items, video: nil, title: hotelTitle, bodyText: "",
                        platform: .ctrip, hotelTitle: hotelTitle, roomGroups: [])
    }

    /// Parse photos out of already-fetched HTML (also used by the
    /// in-app WebView fallback, which supplies rendered HTML).
    static func parseHTML(_ html: String, hotelId: String) -> NoteMedia? {
        let title = extractTitle(from: html)
        let items = buildImageItems(extractImageUrls(from: html))
        guard !items.isEmpty else { return nil }
        let hotelTitle = title.isEmpty ? "携程酒店 \(hotelId)" : title
        return NoteMedia(images: items, video: nil, title: hotelTitle, bodyText: "",
                        platform: .ctrip, hotelTitle: hotelTitle, roomGroups: [])
    }

    // MARK: - Fetch

    private static func fetchHTML(urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else { throw ResolverError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue(mobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                         forHTTPHeaderField: "Accept")
        request.setValue("en-us,en;q=0.5", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw ResolverError.emptyResponse
        }
        guard let html = String(data: data, encoding: .utf8), !html.isEmpty else {
            throw ResolverError.emptyResponse
        }
        return html
    }

    // MARK: - Parse helpers

    static func extractTitle(from html: String) -> String {
        guard let raw = firstMatch(pattern: #"<title[^>]*>(.*?)</title>"#,
                                   in: html, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return ""
        }
        var t = raw
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: "^携程酒店-", with: "", options: .regularExpression)
        // Cut off the trailing booking/price boilerplate.
        for sep in ["预订", "价格", "携程"] {
            if let r = t.range(of: sep) { t = String(t[..<r.lowerBound]) }
        }
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// All Ctrip image URLs in a text blob (page HTML or API JSON).
    static func extractImageUrls(from text: String) -> [String] {
        allMatches(pattern: #"https?://dimg[0-9]+\.c-ctrip\.com/images/[^\s"'<>\\]+"#, in: text)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?)]")) }
            .filter { u in
                let lower = u.lowercased()
                if lower.contains("logo") || lower.contains("icon") || lower.contains("avatar")
                    || lower.contains("static") || lower.contains("sprite") || lower.contains("placeholder") {
                    return false
                }
                return lower.contains(".jpg") || lower.contains(".jpeg")
                    || lower.contains(".webp") || lower.contains(".png")
            }
    }

    /// Strip the size suffix: _W_1280_853_R5_Q70 / _Z_1280_853_R50_Q90
    /// -> bare .jpg, which is the original. Only strip, never rebuild.
    static func stripSizeSuffix(_ urlString: String) -> String {
        let pattern = #"_[A-Z]_[^/\?]*?(\.(?:jpe?g|png|webp))(\?|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else {
            return urlString
        }
        let range = NSRange(urlString.startIndex..., in: urlString)
        return regex.stringByReplacingMatches(in: urlString, options: [], range: range, withTemplate: "$1$2")
    }

    static func buildImageItems(_ urls: [String]) -> [ImageItem] {
        var seen = Set<String>()
        var out: [ImageItem] = []
        for raw in urls {
            var u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if u.isEmpty { continue }
            if u.hasPrefix("//") { u = "https:" + u }
            if u.hasPrefix("http://") { u = "https://" + u.dropFirst("http://".count) }
            guard u.hasPrefix("https://"), let _ = URL(string: u) else { continue }
            let pathOnly = u.split(separator: "?").first.map(String.init) ?? u
            let originalString = stripSizeSuffix(pathOnly)
            guard let originalURL = URL(string: originalString) else { continue }
            if seen.contains(originalString) { continue }
            seen.insert(originalString)
            // Thumbnail: _W_ version has no watermark; anything else
            // would show the watermark, so use the original as thumb.
            // Match the PC app: _W_ must be in the last path segment.
            let thumbURL: URL?
            if pathOnly.range(of: "_W_[^/]*$", options: [.regularExpression, .caseInsensitive]) != nil,
               let t = URL(string: u) {
                thumbURL = t
            } else {
                thumbURL = originalURL
            }
            let fallbackURL = URL(string: u) ?? originalURL
            out.append(ImageItem(id: "\(out.count + 1)", imageURL: originalURL,
                                 fallbackURL: fallbackURL, width: 0, height: 0,
                                 livePhotoClipURL: nil, thumbURL: thumbURL))
        }
        return out
    }

    // MARK: - Regex helpers (iOS 15 safe)

    static func firstMatch(pattern: String, in text: String,
                           options: NSRegularExpression.Options = []) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let m = regex.firstMatch(in: text, options: [], range: range),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    static func allMatches(pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { m in
            guard let r = Range(m.range, in: text) else { return nil }
            return String(text[r])
        }
    }
}
