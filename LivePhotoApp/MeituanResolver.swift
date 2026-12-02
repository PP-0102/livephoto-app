import Foundation

// MARK: - Meituan hotel resolver
//
// Port of the PC app's meituan.js (v1.1.4 logic):
// - Hotel id is poiId: from id= / poiId= / /hotel/<digits>, or from a
//   dpurl.cn short link after following redirects (the redirect target
//   carries an encoded imeituan:// link; decode it once or twice).
// - Detail page: https://i.meituan.com/awp/h5/hotel/poi/deal.html?poiId=<id>
//   (/poi/detail is 404, /hotel/<id> jumps to search — only deal.html opens).
// - Meituan's web detail page NEEDS login. Direct fetch is tried first;
//   when it returns a login / verification page (or no photos) the app
//   opens the in-app WebView (HotelWebView) so the user logs in there,
//   then taps 抓取 — cookies stay in the WebView, nothing is sent anywhere.
// - Image host is *.meituan.net. /w.h/ in the URL is a size placeholder
//   that MUST be replaced (a literal /w.h/ request returns 400):
//   0.0 = original (no scaling), 200.0 = thumbnail, 750.0 = fallback.
//   Anything after @ is a processing suffix; stripping it gives the original.
// - Hotel name: prefer poiName / hotelName / shopName from API JSON.
//   The page h1 is literally "商家详情" and "酒店电话" was once picked
//   as the name — generic UI words are filtered out (isGenericHotelTitle).
// - Room groups: best-effort, from the order names and images appear in
//   the page/API text (rooms are listed sequentially with their photos).
//   Anything unassigned goes to "其他", exactly like the PC app.
// - iOS 15.0+ compatible: URLSession + NSRegularExpression only.

struct MeituanResolver {

    private static let mobileUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    /// Thrown when the page needs a login / verification. The UI turns
    /// this into opening the in-app WebView instead of a dead end.
    struct NeedsLoginError: LocalizedError {
        var errorDescription: String? {
            "美团需要登录后才能看这家酒店，请在打开的网页里登录，然后点「抓取图片」。"
        }
    }

    static func isMeituanLink(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("meituan.com") || lower.contains("dpurl.cn")
            || lower.contains("imeituan://")
    }

    /// poiId from a direct link, a short link target, or an encoded
    /// imeituan:// link (decode up to twice, like the PC app).
    static func extractPoiId(_ text: String) -> String? {
        var tries: [String] = [text]
        if let d1 = text.removingPercentEncoding { tries.append(d1) }
        if let d2 = tries.last?.removingPercentEncoding { tries.append(d2) }
        for s in tries {
            if let m = CtripResolver.firstMatch(pattern: #"[?&](?:id|poiId|poiid)=(\d{6,})"#,
                                                in: s, options: .caseInsensitive) { return m }
            if let m = CtripResolver.firstMatch(pattern: #"/hotel/(\d{6,})"#, in: s) { return m }
            if let m = CtripResolver.firstMatch(pattern: #"hotel/poi\?id=(\d{6,})"#, in: s) { return m }
        }
        return nil
    }

    static func detailUrl(_ poiId: String) -> String {
        "https://i.meituan.com/awp/h5/hotel/poi/deal.html?poiId=" + poiId
    }

    /// Resolve a pasted Meituan hotel link. Direct fetch first; throws
    /// NeedsLoginError when Meituan answers with a login/verify page.
    static func resolve(link: String) async throws -> NoteMedia {
        let poiId: String
        let pageUrl: String
        if let url = ImageResolver.extractLinkURL(from: link) {
            let target = url.absoluteString
            if target.lowercased().contains("meituan.com"), let id = extractPoiId(target) {
                poiId = id
                // Old /detail links are 404; swap them for deal.html.
                // Match the PC app: /detail(.html)? -> /deal.html, so
                // /poi/detail.html?... becomes /poi/deal.html?... (not
                // /poi/deal.html.html?...).
                if target.lowercased().contains("/detail.html") {
                    pageUrl = target.replacingOccurrences(of: "/detail.html", with: "/deal.html",
                                                          options: .caseInsensitive)
                } else if target.lowercased().contains("/detail") {
                    pageUrl = target.replacingOccurrences(of: "/detail", with: "/deal.html",
                                                          options: .caseInsensitive)
                } else {
                    pageUrl = target
                }
            } else if let id = extractPoiId(target) {
                poiId = id
                pageUrl = detailUrl(id)
            } else {
                // Short link (dpurl.cn): follow redirects, read id from
                // the final URL (URLSession follows them automatically).
                let (_, response) = try await URLSession.shared.data(from: url)
                guard let final = response.url?.absoluteString,
                      let id = extractPoiId(final) else {
                    throw ResolverError.noteNotFound
                }
                poiId = id
                pageUrl = detailUrl(id)
            }
        } else if let id = extractPoiId(link) {
            poiId = id
            pageUrl = detailUrl(id)
        } else {
            throw ResolverError.invalidURL
        }
        let html = try await fetchHTML(urlString: pageUrl)
        return try parseHTML(html, poiId: poiId)
    }

    /// Parse photos out of page/API HTML. Also used by the WebView
    /// fallback, which supplies the rendered HTML after login.
    /// Throws NeedsLoginError on a login/verify page.
    static func parseHTML(_ html: String, poiId: String) throws -> NoteMedia {
        if html.contains("verify.meituan.com")
            || html.contains("请按语序") || html.contains("验证中心")
            || html.contains("spiderindefence") {
            throw NeedsLoginError()
        }
        let urls = extractImageUrls(from: html)
        if urls.isEmpty,
           (html.contains("请先登录") || html.contains("登录后查看") || html.contains("去登录")) {
            throw NeedsLoginError()
        }
        let items = buildImageItems(urls)
        guard !items.isEmpty else { throw ResolverError.noMedia }
        let name = extractHotelName(from: html)
        let hotelTitle = name.isEmpty ? "美团酒店 \(poiId)" : name
        let groups = buildRoomGroups(html: html, images: items)
        return NoteMedia(images: items, video: nil, title: hotelTitle, bodyText: "",
                        platform: .meituan, hotelTitle: hotelTitle, roomGroups: groups)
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

    static func extractImageUrls(from text: String) -> [String] {
        CtripResolver.allMatches(pattern: #"https?://[a-z0-9-]+\.meituan\.net/[^\s"'<>\\]+"#, in: text)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,;!?)]")) }
            .filter { u in
                let lower = u.lowercased()
                if lower.contains("smartvenus") || lower.contains("static") || lower.contains("knb")
                    || lower.contains("owl") || lower.contains("passport") || lower.contains("logo")
                    || lower.contains("icon") || lower.contains("avatar") {
                    return false
                }
                return lower.contains(".jpg") || lower.contains(".jpeg")
                    || lower.contains(".webp") || lower.contains(".png")
                    || lower.contains("imageview")
            }
    }

    /// Generic UI words that are never a hotel name (PC app list).
    static func isGenericHotelTitle(_ name: String) -> Bool {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        if t == "商家详情" || t == "酒店详情" || t == "商家" || t == "详情"
            || t == "美团" || t == "美团酒店" || t == "酒店" || t == "民宿" || t == "酒店预订" {
            return true
        }
        if t.contains("商家详情") || t.contains("酒店详情") { return true }
        let bad = ["电话", "地址", "评分", "条评", "好评", "预订", "已售", "取消", "早餐",
                   "入住", "退房", "押金", "发票", "优惠", "折扣", "满房", "可订", "剩余",
                   "立减", "已订", "免费", "接送", "停车", "房型", "房价", "价格", "居室",
                   "套房", "大床", "双床", "评价", "位置", "交通", "设施", "政策", "须知",
                   "提示", "查看", "更多", "全部", "展开", "收起", "元", "¥", "￥"]
        if bad.contains(where: { t.contains($0) }) { return true }
        if t.count <= 4 && (t.contains("房") || t.contains("服务")) { return true }
        return false
    }

    /// Hotel name: poiName / hotelName / shopName first (regex over the
    /// raw text, so it works even when the JSON will not parse as a whole).
    static func extractHotelName(from text: String) -> String {
        if let m = CtripResolver.firstMatch(
            pattern: #""(?:poiName|hotelName|shopName)"\s*:\s*"([^"]{2,40})""#, in: text),
           !isGenericHotelTitle(m) {
            return m
        }
        // Fallback: a "name" value that looks like a hotel name.
        for m in CtripResolver.allMatches(pattern: #""name"\s*:\s*"([^"]{2,40})""#, in: text) {
            // allMatches returns the whole match; re-extract group 1.
            if let name = CtripResolver.firstMatch(pattern: #""name"\s*:\s*"([^"]{2,40})""#, in: m),
               !isGenericHotelTitle(name),
               (name.contains("酒店") || name.contains("民宿") || name.contains("公寓")
                || name.contains("客栈") || name.contains("度假村") || name.contains("雅居")
                || name.contains("·") || name.contains("（") || name.contains("(")) {
                return name
            }
        }
        // Last fallback (WebView HTML often has no API JSON): the page
        // <title>, filtered the same way as the PC DOM candidates.
        if let title = CtripResolver.firstMatch(pattern: #"<title[^>]*>(.*?)</title>"#,
                                                in: text, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let t = title.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "-美团.*$", with: "", options: .regularExpression)
                .replacingOccurrences(of: "美团.*$", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, !isGenericHotelTitle(t) { return t }
        }
        return ""
    }

    /// /w.h/ -> /<size>/ ; 0.0 = original, 200.0 = thumbnail, 750.0 = fallback.
    static func sizeMeituanUrl(_ urlString: String, size: String) -> String {
        urlString.replacingOccurrences(of: "/w.h/", with: "/" + size + "/")
    }

    /// Dedup key: strip @ suffix and query, normalise the size segment.
    static func imageKey(_ urlString: String) -> String {
        var s = urlString
        if s.hasPrefix("//") { s = "https:" + s }
        if s.hasPrefix("http://") { s = "https://" + s.dropFirst("http://".count) }
        if let at = s.firstIndex(of: "@") { s = String(s[..<at]) }
        s = s.split(separator: "?").first.map(String.init) ?? s
        s = s.split(separator: "#").first.map(String.init) ?? s
        // Replace /w.h/ or /123.4/ after .meituan.net/ with /SIZE/.
        if let regex = try? NSRegularExpression(pattern: #"(\.meituan\.net/)(w\.h|\d+\.\d+)(/)"#) {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "$1SIZE$3")
        }
        return s
    }

    static func buildImageItems(_ urls: [String]) -> [ImageItem] {
        var seen = Set<String>()
        var out: [ImageItem] = []
        for raw in urls {
            var u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if u.isEmpty { continue }
            if u.hasPrefix("//") { u = "https:" + u }
            if u.hasPrefix("http://") { u = "https://" + u.dropFirst("http://".count) }
            guard u.hasPrefix("https://"), u.contains("meituan.net/") else { continue }
            let base = u.split(separator: "@").first.map(String.init) ?? u
            let originalString = sizeMeituanUrl(base, size: "0.0")
            guard let originalURL = URL(string: originalString) else { continue }
            let key = imageKey(originalString)
            if seen.contains(key) { continue }
            seen.insert(key)
            let thumbURL = URL(string: sizeMeituanUrl(base, size: "200.0"))
            let fallbackURL = URL(string: sizeMeituanUrl(u, size: "750.0")) ?? originalURL
            out.append(ImageItem(id: "\(out.count + 1)", imageURL: originalURL,
                                 fallbackURL: fallbackURL, width: 0, height: 0,
                                 livePhotoClipURL: nil, thumbURL: thumbURL))
        }
        return out
    }

    // MARK: - Room groups (best-effort, from text order)

    /// Room names look like 两居室 / 豪华大床房 / 亲子套房: short, contain
    /// a room word, and contain no price/booking word.
    private static func isRoomName(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count < 2 || t.count > 40 { return false }
        let roomWords = ["房", "居室", "套房", "大床", "双床", "公寓"]
        if !roomWords.contains(where: { t.contains($0) }) { return false }
        let bad = ["价", "元", "¥", "￥", "预订", "已售", "取消", "早餐", "入住", "退房",
                   "押金", "发票", "优惠", "折扣", "满房", "可订", "剩余", "立减", "已订",
                   "免费", "接送", "停车", "评分", "条评", "好评", "位置", "交通", "设施",
                   "服务", "政策", "须知", "提示", "查看", "更多", "全部", "展开", "收起"]
        if bad.contains(where: { t.contains($0) }) { return false }
        return true
    }

    private static func normalizeRoomName(_ name: String) -> String? {
        var n = name.split(separator: "·").first.map(String.init) ?? name
        n = n.split(separator: "(").first.map(String.init) ?? n
        n = n.split(separator: "（").first.map(String.init) ?? n
        n = n.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " ", with: "")
        if n.isEmpty || n.count > 40 { return nil }
        if !(n.contains("房") || n.contains("居室") || n.contains("套房")
             || n.contains("大床") || n.contains("双床") || n.contains("公寓")) { return nil }
        return n
    }

    /// Walk the HTML/API text in order: every time a room name appears,
    /// images after it belong to that room until the next room name.
    /// Images before any room name, and any group that ends up empty,
    /// fall into "其他" — same rule as the PC app.
    static func buildRoomGroups(html: String, images: [ImageItem]) -> [RoomGroup] {
        // Find room-name positions and image-URL positions in the text.
        struct Hit { let pos: Int; let name: String }
        var roomHits: [Hit] = []
        // Room names appear as JSON string values or plain text.
        let namePattern = #"["'“]([^"'“”]{2,40})["'”]"#
        guard let regex = try? NSRegularExpression(pattern: namePattern) else { return [] }
        let ns = html as NSString
        for m in regex.matches(in: html, options: [], range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges > 1 else { continue }
            let value = ns.substring(with: m.range(at: 1))
            if isRoomName(value), let norm = normalizeRoomName(value) {
                roomHits.append(Hit(pos: m.range.location, name: norm))
            }
        }
        if roomHits.isEmpty { return [] }
        // Image positions, in text order: locate each image's URL in the html.
        var imagePositions: [(pos: Int, key: String)] = []
        // (URLs in the text use the /w.h/ or sized form; match by key.)
        // We map by searching the html for the image's host path.
        for item in images {
            // The file name identifies the photo in the text: the URL in
            // the page uses a different size segment (/w.h/ or /750.0/)
            // from the original (/0.0/), so match by file name, not by
            // the full URL.
            let fileName = item.imageURL.lastPathComponent
            if !fileName.isEmpty, let range = html.range(of: fileName) {
                imagePositions.append((pos: html.distance(from: html.startIndex, to: range.lowerBound),
                                       key: imageKey(item.imageURL.absoluteString)))
            }
        }
        imagePositions.sort { $0.pos < $1.pos }
        var byName: [String: [ImageItem]] = [:]
        var order: [String] = []
        var usedKeys = Set<String>()
        // Defensive: duplicate keys would trap with
        // Dictionary(uniqueKeysWithValues:), so build it by hand.
        var byKey: [String: ImageItem] = [:]
        for item in images {
            byKey[imageKey(item.imageURL.absoluteString)] = item
        }
        for img in imagePositions {
            // Latest room name at or before this image.
            var current: String? = nil
            for hit in roomHits where hit.pos <= img.pos { current = hit.name }
            guard let name = current, let item = byKey[img.key], !usedKeys.contains(img.key) else { continue }
            usedKeys.insert(img.key)
            if byName[name] == nil { byName[name] = []; order.append(name) }
            byName[name]?.append(item)
        }
        var groups: [RoomGroup] = order.compactMap { name in
            guard let imgs = byName[name], !imgs.isEmpty else { return nil }
            return RoomGroup(name: name, images: imgs)
        }
        let rest = images.filter { !usedKeys.contains(imageKey($0.imageURL.absoluteString)) }
        if !rest.isEmpty {
            // A real room could itself be named 其他 — merge instead of
            // appending a second group with the same id.
            if let idx = groups.firstIndex(where: { $0.name == "其他" }) {
                groups[idx] = RoomGroup(name: "其他", images: groups[idx].images + rest)
            } else {
                groups.append(RoomGroup(name: "其他", images: rest))
            }
        }
        return groups
    }
}
