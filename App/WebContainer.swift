import SwiftUI
import WebKit

@MainActor final class WebTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id=UUID()
    let web:WKWebView
    @Published var address=""
    @Published var title="Nueva pestaña"
    @Published var canBack=false
    @Published var canForward=false
    @Published var loading=false
    var captured:((URL)->Void)?
    var unsupported:((String)->Void)?
    var visited:((URL)->Void)?
    init(url:URL?=nil) {
        web=WKWebView(frame:.zero,configuration:WKWebViewConfiguration())
        super.init()
        web.navigationDelegate=self;web.uiDelegate=self
        if let url {navigate(url)}
    }
    func navigate(_ url:URL) {address=url.absoluteString;web.load(URLRequest(url:url))}
    func update() {
        if let u=web.url {address=u.absoluteString}
        title=web.title?.isEmpty == false ? web.title! : (web.url?.host ?? "Nueva pestaña")
        canBack=web.canGoBack;canForward=web.canGoForward;loading=web.isLoading
    }
    func webView(_ webView:WKWebView,didStartProvisionalNavigation navigation:WKNavigation!) {loading=true}
    func webView(_ webView:WKWebView,didFinish navigation:WKNavigation!) {update();if let u=web.url {visited?(u)}}
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error) {update()}
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error) {update()}
    private func capture(_ u:URL?) {
        guard let u,["http","https"].contains(u.scheme?.lowercased() ?? "") else {unsupported?("Este archivo depende de la sesión del navegador y no tiene un enlace HTTP directo.");return}
        captured?(u)
    }
    func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void) {
        if action.shouldPerformDownload {
            if action.request.httpMethod=="GET" || action.request.httpMethod==nil {capture(action.request.url)}
            else{unsupported?("Este sitio requiere una petición autenticada; no se reenviará automáticamente al gestor.")}
            decisionHandler(.cancel);return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView:WKWebView,decidePolicyFor response:WKNavigationResponse,decisionHandler:@escaping(WKNavigationResponsePolicy)->Void) {
        let header=(response.response as? HTTPURLResponse)?.value(forHTTPHeaderField:"Content-Disposition")?.lowercased() ?? ""
        if !response.canShowMIMEType || header.contains("attachment") {
            capture(response.response.url);decisionHandler(.cancel);return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView:WKWebView,createWebViewWith configuration:WKWebViewConfiguration,for navigationAction:WKNavigationAction,windowFeatures:WKWindowFeatures)->WKWebView? {
        if navigationAction.targetFrame==nil {webView.load(navigationAction.request)}
        return nil
    }
}
#if os(iOS)
struct WebContainer:UIViewRepresentable {
    let tab:WebTab
    func makeUIView(context:Context)->WKWebView {tab.web}
    func updateUIView(_ uiView:WKWebView,context:Context){}
}
#else
struct WebContainer:NSViewRepresentable {
    let tab:WebTab
    func makeNSView(context:Context)->WKWebView {tab.web}
    func updateNSView(_ nsView:WKWebView,context:Context){}
}
#endif
@MainActor final class BrowserStore:ObservableObject {
    @Published var tabs:[WebTab]=[]
    @Published var selected:UUID?
    @Published var history=UserDefaults.standard.stringArray(forKey:"browserHistory") ?? []
    @Published var favorites=UserDefaults.standard.stringArray(forKey:"browserFavorites") ?? []
    var captured:((URL)->Void)?
    var unsupported:((String)->Void)?
    init(){add()}
    var active:WebTab? {tabs.first{$0.id==selected} ?? tabs.first}
    func add(_ url:URL?=nil) {
        let tab=WebTab(url:url)
        tab.captured={ [weak self] url in self?.captured?(url) }
        tab.unsupported={ [weak self] message in self?.unsupported?(message) }
        tab.visited={ [weak self] url in
            guard let self else{return}
            let value=url.absoluteString
            self.history.removeAll{$0==value};self.history.insert(value,at:0)
            if self.history.count>120 {self.history.removeLast()}
            UserDefaults.standard.set(self.history,forKey:"browserHistory")
        }
        tabs.append(tab);selected=tab.id
    }
    func close(_ id:UUID) {
        tabs.removeAll{$0.id==id}
        if tabs.isEmpty {add()}
        else if selected==id {selected=tabs.last?.id}
    }
    func favorite(_ url:URL) {
        let s=url.absoluteString
        if favorites.contains(s){favorites.removeAll{$0==s}}else{favorites.insert(s,at:0)}
        UserDefaults.standard.set(favorites,forKey:"browserFavorites")
    }
    func open(_ input:String) {
        let s=input.trimmingCharacters(in:.whitespacesAndNewlines)
        if let url=URL(string:s),["https","http"].contains(url.scheme?.lowercased() ?? "") {active?.navigate(url);return}
        if !s.contains(" "),s.contains("."),let url=URL(string:"https://"+s){active?.navigate(url);return}
        var c=URLComponents(string:"https://www.google.com/search")!
        c.queryItems=[URLQueryItem(name:"q",value:s)]
        if let url=c.url {active?.navigate(url)}
    }
}
