import Foundation

// Pick-up specialist (prepared 2026-12-26, not yet built/installed).
// Re-ranks search candidates so official pages surface: search rank as
// the base, lightly corrected by a feature model + rule demotion.
// Measured on 15 facilities / 150 candidates (xs_search_proto):
// search-rank-only best-official 1.27, feature-corrected 1.13,
// rule demotion 1.20. Plain reranker and on-device LLM judging lost.
//
// Request:  {"task":"pick_up","facility":"阪急西宮ガーデンズ","top":5,
//            "candidates":[{"title":"...","url":"...","snippet":"...",
//                           "search_rank":1}, ...]}
// Response: {"ok":true,"task":"pick_up","count":N,
//            "ranked":[{"rank":1,"search_rank":1,"url":"...","title":"...",
//                       "prob":0.83,"score":1.33,"rule_score":-1.0}, ...]}
// score = prob + 0.5/search_rank (weak search-rank prior).
// rule_score = -search_rank with blog/SNS/aggregator/matome demotion,
// returned alongside so the caller can compare orderings.

enum PickUp {
    // Logistic regression trained on explore_dataset.json
    // (15 facilities, 150 candidates, no rank / no reranker features,
    // L2=1.0). Weights are in raw feature space; see
    // xs_search_proto/pickup_coefficients.json for provenance.
    private static let bias = 1.5693
    private static let weights: [(String, Double)] = [
        ("is_blog_sns", -3.7047),
        ("is_aggregator", -1.3601),
        ("tld_jp", -0.5374),
        ("tld_co_jp", 1.6836),
        ("host_len", 0.7549),
        ("host_dots", -1.1159),
        ("host_hyphen", -1.0279),
        ("title_has_official", -0.3111),
        ("title_has_matome", -1.4252),
        ("title_has_year", -1.7963),
        ("title_has_question", -2.4165),
        ("title_len", -1.2351),
        ("title_facility", 1.3731),
        ("snip_len", -1.6656),
        ("snip_polite", 0.8419),
        ("snip_casual", -0.8172),
        ("snip_has_time", -3.8538),
        ("snip_has_date", 0.4672),
        ("url_depth", 0.7459),
        ("url_has_year", -1.4679),
        ("title_is_filename", 1.6727),
    ]

    private static let blogSns = ["instagram.com", "facebook.com", "x.com",
        "twitter.com", "ameblo.jp", "hatenablog", "blogspot", "wordpress",
        "note.com", "youtube.com", "tiktok.com", "livedoor", "fc2.com",
        "seesaa", "jugem", "exblog"]
    private static let aggregators = ["goguynet", "jalan.net", "retty",
        "tabelog", "hotpepper", "tripadvisor", "navitime", "mapion",
        "itp.ne.jp", "ekiten"]

    static func run(facility: String, candidates: [[String: Any]],
                    top: Int) -> [String: Any] {
        let started = Date()
        var scored: [[String: Any]] = []
        for (i, cand) in candidates.enumerated() {
            let title = cand["title"] as? String ?? ""
            let url = cand["url"] as? String ?? ""
            let snippet = cand["snippet"] as? String ?? ""
            let searchRank = (cand["search_rank"] as? NSNumber)?.intValue
                ?? (i + 1)
            let prob = probability(facility: facility, title: title,
                                   url: url, snippet: snippet)
            var score = prob + 0.5 / Double(max(searchRank, 1))
            // DuckDuckGo ad slots leak into extraction as
            // duckduckgo.com links (measured 2026-12-26: akippa at
            // rank 1 in 3 of 12 queries). Always demote them.
            let host = URLComponents(string: url)?.host?.lowercased() ?? ""
            if host.hasSuffix("duckduckgo.com") { score -= 10 }
            scored.append([
                "search_rank": searchRank,
                "url": url,
                "title": title,
                "prob": prob,
                "score": score,
                "rule_score": ruleScore(title: title, url: url,
                                        searchRank: searchRank),
            ])
        }
        scored.sort {
            (($0["score"] as? Double) ?? 0) > (($1["score"] as? Double) ?? 0)
        }
        var ranked: [[String: Any]] = []
        for (i, entry) in scored.prefix(max(top, 1)).enumerated() {
            var e = entry
            e["rank"] = i + 1
            ranked.append(e)
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        return ["ok": true, "count": candidates.count,
                "ranked": ranked, "elapsed_ms": ms]
    }

    // MARK: - Feature model (mirrors xs_search_proto/explore_model.py)

    private static func probability(facility: String, title: String,
                                    url: String, snippet: String) -> Double {
        let f = features(facility: facility, title: title,
                         url: url, snippet: snippet)
        var z = bias
        for (name, w) in weights { z += w * (f[name] ?? 0) }
        return 1.0 / (1.0 + exp(-z))
    }

    private static func features(facility: String, title: String,
                                 url: String,
                                 snippet: String) -> [String: Double] {
        let host = URLComponents(string: url)?.host?.lowercased() ?? ""
        var f: [String: Double] = [:]
        f["is_blog_sns"] = blogSns.contains { host.contains($0) } ? 1 : 0
        f["is_aggregator"] = aggregators.contains { host.contains($0) } ? 1 : 0
        f["tld_jp"] = host.hasSuffix(".jp") ? 1 : 0
        f["tld_co_jp"] = host.hasSuffix(".co.jp") ? 1 : 0
        f["host_len"] = Double(host.count) / 30.0
        f["host_dots"] = Double(host.filter { $0 == "." }.count)
        f["host_hyphen"] = host.contains("-") ? 1 : 0
        f["title_has_official"] = title.contains("公式") ? 1 : 0
        f["title_has_matome"] =
            matches("まとめ|最新|完全版|徹底|必見|チェック", in: title) ? 1 : 0
        f["title_has_year"] = matches("20\\d\\d", in: title) ? 1 : 0
        f["title_has_question"] =
            matches("[？?]|は？|営業してる|開いてる", in: title) ? 1 : 0
        f["title_len"] = Double(title.count) / 60.0
        let head = String(facility.split(separator: "（").first ?? "")
        f["title_facility"] =
            (!head.isEmpty && title.contains(String(head.prefix(4)))) ? 1 : 0
        f["snip_len"] = Double(snippet.count) / 200.0
        f["snip_polite"] = Double(countMatches(
            "ます|ください|ございます|いたします", in: snippet)) / 3.0
        f["snip_casual"] = Double(countMatches(
            "だよ|だね|じゃん|よね|かな|おすすめ|チェックして",
            in: snippet)) / 3.0
        f["snip_has_time"] = matches("\\d{1,2}[:：]\\d{2}", in: snippet) ? 1 : 0
        f["snip_has_date"] =
            matches("12月31日|1月1日|元日|大晦日", in: snippet) ? 1 : 0
        f["url_depth"] = Double(url.filter { $0 == "/" }.count) / 6.0
        f["url_has_year"] = matches("20\\d\\d", in: url) ? 1 : 0
        f["title_is_filename"] =
            matches("^[\\w\\-]+$", in: title.trimmingCharacters(
                in: .whitespaces)) ? 1 : 0
        return f
    }

    // MARK: - Rule demotion (learning-free variant, measured 1.20)

    private static func ruleScore(title: String, url: String,
                                  searchRank: Int) -> Double {
        let host = URLComponents(string: url)?.host?.lowercased() ?? ""
        var s = -Double(searchRank)
        if host.hasSuffix("duckduckgo.com") { s -= 10 } // ad slot
        if blogSns.contains(where: { host.contains($0) }) { s -= 5 }
        if aggregators.contains(where: { host.contains($0) }) { s -= 3 }
        if matches("まとめ|最新|完全版", in: title) { s -= 2 }
        if matches("20\\d\\d[-〜~]20\\d\\d|20\\d\\d年", in: title) { s -= 1 }
        return s
    }

    // MARK: - Regex helpers

    private static func matches(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private static func countMatches(_ pattern: String,
                                     in text: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return 0
        }
        return regex.numberOfMatches(
            in: text, range: NSRange(text.startIndex..., in: text))
    }
}
