import SwiftUI
import AppKit
import UserNotifications

@MainActor final class AppModel: ObservableObject {
    let session: SessionController
    let recovery: SessionRecovery
    let dock: DockController
    let blocker: ApplicationBlocker
    let sync: SyncServer
    init() {
        session = SessionController(); recovery = SessionRecovery(controller: session); dock = DockController(controller: session); blocker = ApplicationBlocker(controller: session); sync = SyncServer(controller: session)
        session.onChange = { [weak self] in self?.objectWillChange.send(); self?.blocker.refresh(); self?.dock.refresh(); self?.recovery.refresh(); self?.sync.publish() }
        session.onShowChallenge = {
            NSApp.activate()
            NotificationCenter.default.post(name: Notification.Name("LockInShowChallenge"), object: nil)
        }
        AppDelegate.controller = session
        AppDelegate.sync = sync
        AppDelegate.dock = dock
        NuclearWatchdog.recordProcess()
        if !session.nuclearLocked { NuclearWatchdog.remove() }
        blocker.refresh(); dock.refresh(); recovery.refresh()
    }
}
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static weak var controller: SessionController?
    static weak var sync: SyncServer?
    static weak var dock: DockController?
    func application(_ application: NSApplication, open urls: [URL]) { urls.forEach { Self.sync?.handleURL($0) }; application.activate(); NotificationCenter.default.post(name: Notification.Name("LockInShowMain"), object: nil) }
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        if CommandLine.arguments.contains("--nuclear-background") || CommandLine.arguments.contains("--recovery-background") {
            DispatchQueue.main.async { NSApp.hide(nil) }
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.controller?.data.session != nil {
            Self.controller?.error = "End the session through LockIn or its extension before quitting. Closing the window keeps the session running."
            sender.hide(nil); return .terminateCancel
        }
        Self.dock?.restoreNow()
        // Give waiting browser connections time to receive the authoritative unlock.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) { completionHandler([.banner]) }
}
@main @MainActor struct LockInApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        Window("LockIn", id: "main") {
            MainView(controller: model.session).tint(Color(red: 0.424, green: 0.388, blue: 1))

        }.defaultSize(width: 650, height: 650).windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appTermination) {
                Button(model.session.data.session != nil ? "Hide LockIn (Session continues)" : "Quit LockIn") { if model.session.data.session != nil { NSApp.hide(nil) } else { NSApp.terminate(nil) } }.keyboardShortcut("q")
            }
        }
        Window("LockIn Browser", id: "browser") { FocusBrowser(controller:model.session) }.defaultSize(width:1000,height:720)
        Window("Exit Check", id: "exit-challenge") {
            ExitChallengeView(controller: model.session)
                .onDisappear { model.session.cancelChallenge() }
        }.defaultSize(width: 500, height: 500).windowResizability(.contentMinSize)
        Settings { SettingsView(controller: model.session, sync: model.sync, blocker: model.blocker).tint(Color(red: 0.424, green: 0.388, blue: 1)) }
        MenuBarExtra { MenuContent(controller: model.session) } label: {
            MenuLabel(controller: model.session)
        }.menuBarExtraStyle(.window)
    }
}
@MainActor struct MenuLabel: View {
    @ObservedObject var controller: SessionController
    @Environment(\.openWindow) var openWindow
    var body: some View {
        Label(controller.data.session == nil ? "LockIn" : controller.clock, systemImage: controller.active ? "lock.fill" : "timer")
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LockInShowMain"))) { _ in openWindow(id: "main"); NSApp.activate() }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LockInShowChallenge"))) { _ in openWindow(id: "exit-challenge"); NSApp.activate() }
    }
}

import WebKit
@MainActor final class BrowserPage:NSObject,ObservableObject,Identifiable,WKNavigationDelegate,WKUIDelegate {
    let id=UUID(), web=WKWebView()
    let controller:SessionController
    @Published var address=""
    @Published var title="New Tab"
    @Published var notice=""
    var denied:URL?
    var newTab:((URL)->Void)?
    var observations:[NSKeyValueObservation]=[]
    init(_ c:SessionController) {
        controller=c;super.init(); web.navigationDelegate=self;web.uiDelegate=self;web.allowsBackForwardNavigationGestures=true
        observations=[web.observe(\.title,options:[.new]) { [weak self] _,_ in DispatchQueue.main.async { self?.title=self?.web.title ?? "New Tab" } },web.observe(\.url,options:[.new]) { [weak self] _,_ in DispatchQueue.main.async { guard let self,let url=self.web.url else{return};self.address=url.absoluteString;self.enforce() } }]
    }
    func target(_ url:URL)->URL? {
        guard ["https","http"].contains(url.scheme?.lowercased() ?? ""),let raw=url.host else{return nil}
        let host=raw.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:".")),p=controller.preset
        let never=controller.data.preferences.neverDomains
        guard FocusRuleEngine.allowsDomain(host,active:controller.active,mode:p.mode,selected:p.domains,never:never) else{return nil}
        guard controller.active,p.blockAI==true,!never.contains(where:{FocusRuleEngine.matches(host,$0)}) else{return url}
        if (["chatgpt.com","chat.openai.com","claude.ai","gemini.google.com","aistudio.google.com","notebooklm.google.com","notebook.google","copilot.microsoft.com","copilot.com","perplexity.ai","grok.com","poe.com","chat.deepseek.com","chat.mistral.ai","lechat.mistral.ai","meta.ai","character.ai","pi.ai","you.com","phind.com","suno.com","udio.com","midjourney.com","ideogram.ai","leonardo.ai","runwayml.com","pika.art","luma.ai","lumalabs.ai","krea.ai","gamma.app"]+(p.extraAIDomains ?? [])).contains(where:{FocusRuleEngine.matches(host,$0)}) {return nil}
        if ["x.com","twitter.com","bing.com","huggingface.co"].contains(where:{FocusRuleEngine.matches(host,$0)}) && ["/i/grok","/chat","/copilot"].contains(where:{url.path==$0 || url.path.hasPrefix($0+"/")}) {return nil}
        if ["google.com","google.co.uk","google.ca","google.com.au","google.co.nz","google.de","google.fr","google.es","google.it","google.nl","google.pl","google.hu","google.co.jp","google.co.in","google.com.br","google.com.mx","google.co.za","google.com.sg","google.com.hk","google.ie","google.ch","google.at","google.be","google.dk","google.se","google.no","google.fi","google.pt","google.co.kr"].contains(where:{host==$0 || host=="www."+$0}),url.path=="/search",var parts=URLComponents(url:url,resolvingAgainstBaseURL:false) {
            var items=parts.queryItems ?? []
            if items.contains(where:{$0.name=="udm" && $0.value=="50"}) {return nil}
            if items.contains(where:{$0.name=="q"}) && !items.contains(where:{$0.name=="tbm" || ($0.name=="udm" && !["","0"].contains($0.value ?? ""))}) {
                items.removeAll{$0.name=="udm"};items.append(URLQueryItem(name:"udm",value:"14"));parts.queryItems=items;return parts.url
            }
        }
        return url
    }
    func enforce(){if let denied {if target(denied) != nil {visit(denied)};return};guard let url=web.url else{return};guard let next=target(url) else{denied=url;web.stopLoading();notice="Blocked by your Focus rules";return};if next != url {visit(next)} }
    func visit(_ url:URL){guard let next=target(url) else{denied=url;notice="Blocked by your Focus rules";return};denied=nil;notice="";address=next.absoluteString;web.load(URLRequest(url:next))}
    func go(){let t=address.trimmingCharacters(in:.whitespacesAndNewlines);guard !t.isEmpty else{return};if !t.contains(" "),t.contains(".") || t.contains("://"),let u=URL(string:t.contains("://") ? t : "https://"+t){visit(u)}else{var p=URLComponents(string:"https://www.google.com/search")!;p.queryItems=[URLQueryItem(name:"q",value:t)];if let u=p.url{visit(u)}}}
    func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping (WKNavigationActionPolicy)->Void){
        guard let url=action.request.url,let next=target(url) else{if action.targetFrame?.isMainFrame != false{denied=action.request.url;notice="Blocked by your Focus rules"};decisionHandler(.cancel);return}
        if action.targetFrame==nil {decisionHandler(.cancel);newTab?(next);return}
        if next != url {decisionHandler(.cancel);if action.targetFrame?.isMainFrame==true{visit(next)};return}
        if action.targetFrame?.isMainFrame==true{denied=nil;notice=""};decisionHandler(.allow)
    }
}
private struct WebSurface:NSViewRepresentable {let web:WKWebView;func makeNSView(context:Context)->WKWebView{web};func updateNSView(_ view:WKWebView,context:Context){}}
private struct TabLabel:View {@ObservedObject var page:BrowserPage;var body:some View {Text(page.title).lineLimit(1)}}
private struct PageBody:View {@ObservedObject var page:BrowserPage;var body:some View {
    VStack {HStack {Button("‹"){page.web.goBack()}.help("Back");Button("›"){page.web.goForward()}.help("Forward");Button("↻"){if let u=page.web.url{page.visit(u)}}.help("Reload");TextField("Search or enter a website",text:$page.address).onSubmit{page.go()};Button("Go"){page.go()}}
    if !page.notice.isEmpty {Spacer();Label(page.notice,systemImage:"lock.fill").font(.title2);Text("Choose another site in the address bar.").foregroundStyle(.secondary);Spacer()}else{WebSurface(web:page.web).id(page.id)} }
}}
@MainActor private struct FocusBrowser:View {
    @ObservedObject var controller:SessionController
    @State private var pages:[BrowserPage]=[]
    @State private var selected:UUID?
    func add(_ url:URL?=nil){let p=BrowserPage(controller);p.newTab={u in add(u)};pages.append(p);selected=p.id;if let url{p.visit(url)}}
    var body:some View {VStack {HStack {ScrollView(.horizontal){HStack {ForEach(pages){p in HStack{Button{selected=p.id} label:{TabLabel(page:p)}.foregroundStyle(selected==p.id ? Color.accentColor : Color.primary);Button("×"){p.newTab=nil;p.web.stopLoading();pages.removeAll{$0.id==p.id};if selected==p.id{selected=pages.last?.id};if pages.isEmpty{add()}}.help("Close tab")}}}};Button("+"){add()}.keyboardShortcut("t")}
    if let p=pages.first(where:{$0.id==selected}){PageBody(page:p)} }.padding().frame(minWidth:540,minHeight:360).onAppear{if pages.isEmpty{add()}}.onChange(of:controller.data.revision){_,_ in pages.forEach{$0.enforce()}}
    }
}
