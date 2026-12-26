import Foundation
import UIKit
import WebKit

// WKWebView search-result extraction probe (build 13).
// Opens a search engine results page in a visible WKWebView overlay
// (so a human can see/solve CAPTCHA), extracts title/url/snippet via
// JavaScript, and returns structured results to the task server.
// One search at a time; caller thread blocks up to 30s.

enum WebSearchProbe {
    private static let lock = NSLock()

    static func run(query: String, engine: String) -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let started = Date()
        guard let url = searchURL(query: query, engine: engine) else {
            return ["ok": false, "error": "invalid_engine_or_query"]
        }
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: [String: Any] = ["ok": false, "error": "no_result"]
        DispatchQueue.main.async {
            let session = Session(engine: engine) { result in
                outcome = result
                semaphore.signal()
            }
            session.start(url: url)
            // Keep the session alive until it finishes or times out.
            DispatchQueue.main.asyncAfter(deadline: .now() + 35) {
                _ = session
            }
        }
        let wait = semaphore.wait(timeout: .now() + 30)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        if wait == .timedOut {
            return ["ok": false, "error": "timeout_30s",
                    "engine": engine, "query": query, "elapsed_ms": ms]
        }
        outcome["engine"] = engine
        outcome["query"] = query
        outcome["elapsed_ms"] = ms
        return outcome
    }

    private static func searchURL(query: String, engine: String) -> URL? {
        var components: URLComponents
        switch engine {
        case "bing":
            components = URLComponents(string: "https://www.bing.com/search")!
            components.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "count", value: "20"),
                URLQueryItem(name: "cc", value: "JP"),
                URLQueryItem(name: "setlang", value: "ja-JP"),
            ]
        case "duckduckgo":
            components = URLComponents(string: "https://html.duckduckgo.com/html/")!
            components.queryItems = [URLQueryItem(name: "q", value: query)]
        case "google":
            components = URLComponents(string: "https://www.google.com/search")!
            components.queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "hl", value: "ja"),
                URLQueryItem(name: "num", value: "20"),
            ]
        default:
            return nil
        }
        return components.url
    }

    private final class Session: NSObject, WKNavigationDelegate {
        private let engine: String
        private let completion: ([String: Any]) -> Void
        private var webView: WKWebView?
        private var finished = false
        private var extractAttempts = 0

        init(engine: String, completion: @escaping ([String: Any]) -> Void) {
            self.engine = engine
            self.completion = completion
        }

        func start(url: URL) {
            guard let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows })
                .first(where: { $0.isKeyWindow }) ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap({ $0.windows }).first else {
                finish(["ok": false, "error": "no_window"])
                return
            }
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .default()
            let view = WKWebView(frame: window.bounds, configuration: config)
            view.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
            view.navigationDelegate = self
            view.backgroundColor = .white
            window.addSubview(view)
            webView = view
            view.load(URLRequest(url: url))
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // Give client-side rendering a moment, then extract.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.extract()
            }
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!, withError error: Error) {
            finish(["ok": false, "error": "navigation_failed",
                    "detail": error.localizedDescription,
                    "final_url": webView.url?.absoluteString ?? ""])
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            finish(["ok": false, "error": "navigation_failed",
                    "detail": error.localizedDescription,
                    "final_url": webView.url?.absoluteString ?? ""])
        }

        private func extract() {
            guard !finished, let webView else { return }
            extractAttempts += 1
            webView.evaluateJavaScript(Self.extractorJS(engine: engine)) { [weak self] value, error in
                guard let self, !self.finished else { return }
                if let text = value as? String,
                   let data = text.data(using: .utf8),
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    let results = obj["results"] as? [[String: Any]] ?? []
                    let captcha = obj["captcha"] as? Bool ?? false
                    // One retry if the page looks still-rendering.
                    if results.isEmpty && !captcha && self.extractAttempts < 2 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                            self?.extract()
                        }
                        return
                    }
                    var out: [String: Any] = [
                        "ok": true,
                        "final_url": obj["url"] as? String ?? webView.url?.absoluteString ?? "",
                        "page_title": obj["title"] as? String ?? "",
                        "captcha": captcha,
                        "count": results.count,
                        "results": results,
                    ]
                    if let hint = obj["hint"] as? String { out["hint"] = hint }
                    self.finish(out)
                } else {
                    self.finish(["ok": false, "error": "extract_failed",
                                 "detail": error?.localizedDescription ?? "no_value",
                                 "final_url": webView.url?.absoluteString ?? ""])
                }
            }
        }

        private func finish(_ result: [String: Any]) {
            guard !finished else { return }
            finished = true
            // Leave the page visible briefly if CAPTCHA, so a human can see it.
            let captcha = result["captcha"] as? Bool ?? false
            let delay = captcha ? 10.0 : 0.3
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.webView?.stopLoading()
                self?.webView?.removeFromSuperview()
                self?.webView = nil
            }
            completion(result)
        }

        private static func extractorJS(engine: String) -> String {
            """
            (function(){
              function txt(el){return el? (el.innerText||el.textContent||'').replace(/\\s+/g,' ').trim() : '';}
              function clean(u){
                try{
                  var url=new URL(u, location.href);
                  if(url.hostname.indexOf('duckduckgo.com')>=0 && url.searchParams.get('uddg')){
                    return url.searchParams.get('uddg');
                  }
                  if(url.hostname.indexOf('bing.com')>=0 && url.pathname.indexOf('/ck/a')===0){
                    var p=url.searchParams.get('u');
                    if(p && p.length>2){
                      try{ return atob(p.substring(2).replace(/-/g,'+').replace(/_/g,'/')); }catch(e){}
                    }
                  }
                  if(url.hostname.indexOf('google.')>=0 && url.pathname==='/url' && url.searchParams.get('q')){
                    return url.searchParams.get('q');
                  }
                  return url.href;
                }catch(e){ return u; }
              }
              var results=[];
              var seen={};
              function push(title,url,snippet){
                title=(title||'').trim(); url=clean(url||''); snippet=(snippet||'').trim().substring(0,300);
                if(!title || !url || url.indexOf('http')!==0) return;
                if(seen[url]) return; seen[url]=1;
                results.push({title:title,url:url,snippet:snippet});
              }
              var engine='\(engine)';
              if(engine==='bing'){
                document.querySelectorAll('li.b_algo').forEach(function(li){
                  var a=li.querySelector('h2 a')||li.querySelector('a');
                  var sn=li.querySelector('.b_caption p')||li.querySelector('p');
                  if(a) push(txt(a), a.href, txt(sn));
                });
              } else if(engine==='duckduckgo'){
                document.querySelectorAll('.result').forEach(function(r){
                  var a=r.querySelector('.result__a');
                  var sn=r.querySelector('.result__snippet');
                  if(a) push(txt(a), a.href, txt(sn));
                });
              } else if(engine==='google'){
                document.querySelectorAll('a[href]').forEach(function(a){
                  var h=a.querySelector('h3');
                  if(!h) return;
                  var box=a.closest('div');
                  var sn='';
                  var parent=a.parentElement;
                  for(var i=0;i<4 && parent;i++){ if(txt(parent).length>txt(h).length+20){ sn=txt(parent); break; } parent=parent.parentElement; }
                  push(txt(h), a.href, sn);
                });
              }
              if(results.length===0){
                document.querySelectorAll('h2 a, h3 a, a h2, a h3').forEach(function(el){
                  var a=el.tagName==='A'? el : el.closest('a');
                  if(a) push(txt(el), a.href, '');
                });
              }
              var body=txt(document.body).substring(0,4000);
              var lower=(location.href+' '+document.title+' '+body).toLowerCase();
              var captcha=/captcha|unusual traffic|are you a robot|verify you are human|ロボット|異常なトラフィック|anomaly|challenge/.test(lower)
                || location.href.indexOf('/sorry/')>=0;
              return JSON.stringify({title:document.title,url:location.href,captcha:captcha,
                hint:body.substring(0,200),results:results.slice(0,20)});
            })()
            """
        }
    }
}
