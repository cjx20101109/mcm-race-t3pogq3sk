import SwiftUI
import UIKit
import UserNotifications
import Foundation
import Combine
import UniformTypeIdentifiers

// MARK: - 纯 UI 数据（全部内容来自服务端）

struct XQMsg: Identifiable, Codable, Equatable {
    let id: String
    let kind: String
    let text: String
    let url: String?
    let ts: Double
}

struct XQStatusStep: Identifiable, Equatable {
    let id = UUID()
    let t: Double
    let name: String
    let detail: String
}

final class XQSSEClient: NSObject, URLSessionDataDelegate {
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var cont: AsyncThrowingStream<String, Error>.Continuation?
    private var buf = Data()
    private var finished = false
    private let lock = NSLock()

    func stream(_ req: URLRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { c in
            lock.lock()
            let old = cont
            cont = nil
            finished = true
            lock.unlock()
            old?.finish()
            lock.lock()
            finished = false
            cont = c
            c.onTermination = { [weak self] _ in
                guard let self = self else { return }
                self.lock.lock()
                let t = self.task
                self.task = nil
                self.cont = nil
                self.finished = true
                self.lock.unlock()
                t?.cancel()
            }
            lock.unlock()
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 120
            cfg.timeoutIntervalForResource = 600
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            let t = s.dataTask(with: req)
            lock.lock(); session = s; task = t; lock.unlock()
            t.resume()
        }
    }

    private func takeCont() -> AsyncThrowingStream<String, Error>.Continuation? {
        lock.lock()
        guard !finished else { lock.unlock(); return nil }
        let c = cont
        lock.unlock()
        return c
    }

    private func finish(_ e: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let c = cont
        cont = nil
        let t = task
        task = nil
        session = nil
        lock.unlock()
        t?.cancel()
        if let e = e { c?.finish(throwing: e) } else { c?.finish() }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); buf.append(data)
        var lines: [String] = []
        while let idx = buf.firstIndex(of: 10) {
            let part = buf.prefix(upTo: idx)
            lines.append(String(data: part, encoding: .utf8) ?? "")
            buf.removeSubrange(buf.startIndex...idx)
        }
        lock.unlock()
        let c = takeCont()
        for ln in lines { c?.yield(ln) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let e = error, (e as NSError).code != NSURLErrorCancelled {
            finish(e)
        } else {
            finish(nil)
        }
    }

    func cancel() {
        finish(nil)
    }
}

@MainActor
final class XQAIChatStore: ObservableObject {
    @Published var messages: [XQMsg] = []
    @Published var sending = false
    @Published var statusText = "正在准备请求"
    @Published var statusDetail = ""
    @Published var statusElapsed: Double = 0
    @Published var statusSteps = 0
    @Published var statusLog: [XQStatusStep] = []
    @Published var streamText = ""
    @Published var showStatusDetail = false

    private let storeKey = "xq.ai.chat.history.v2"
    private let seenKey = "xq.ai.inbox.seen.v1"
    private var seenInbox: Set<String> = []
    private var activeClient: XQSSEClient?
    private var inboxClient: XQSSEClient?
    private var generation = 0
    private var lastUI = 0.0
    @Published var lastTaskError = ""

    var statusLine: String {
        let cur = statusText.trimmingCharacters(in: .whitespacesAndNewlines)
        let det = statusDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        if det.isEmpty { return cur }
        if cur.isEmpty { return det }
        if cur == "小秋 AI 已收到消息" { return det }
        if cur == "小秋 AI 正在思考" { return det }
        return cur + " · " + det
    }
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var inBackground = false
    private var observersOn = false

    var pendingTaskID: String {
        get { UserDefaults.standard.string(forKey: "xq.ai.pendingTask") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "xq.ai.pendingTask") }
    }

    init() {
        load()
        seenInbox = Set(UserDefaults.standard.stringArray(forKey: seenKey) ?? [])
        guard !observersOn else { return }
        observersOn = true
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didBackground() }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didForeground() }
        }
    }

    nonisolated static func notifyAuth() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    nonisolated static func localNotify(_ title: String, _ body: String, id: String = UUID().uuidString) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        let r = UNNotificationRequest(identifier: id, content: c, trigger: nil)
        UNUserNotificationCenter.current().add(r, withCompletionHandler: nil)
    }

    @MainActor private func didBackground() {
        inBackground = true
        guard sending else { return }
        endBg()
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "xq.ai.bg") { [weak self] in
            Task { @MainActor in self?.bgExpired() }
        }
    }

    @MainActor private func bgExpired() {
        endBg()
        if sending {
            XQAIChatStore.localNotify("小秋 AI 仍在后台运行",
                                      "任务已交给服务器继续处理，回到 App 即可查看结果")
        }
    }

    @MainActor private func didForeground() {
        inBackground = false
        endBg()
        resumePendingIfNeeded()
    }

    @MainActor private func endBg() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    /// inbox 事件按 eid 去重：服务端重连补发也不重复显示人工回复 / 通知。
    private func markInbox(_ eid: String?) -> Bool {
        guard let e = eid, !e.isEmpty else { return true }
        if seenInbox.contains(e) { return false }
        seenInbox.insert(e)
        if seenInbox.count > 500 { seenInbox = Set(Array(seenInbox).suffix(300)) }
        UserDefaults.standard.set(Array(seenInbox), forKey: seenKey)
        return true
    }

    private func load() {
        guard let d = UserDefaults.standard.data(forKey: storeKey),
              let arr = try? JSONDecoder().decode([XQMsg].self, from: d) else { return }
        messages = Array(arr.suffix(100))
    }

    private func persist() {
        let capped = Array(messages.suffix(100))
        if let d = try? JSONEncoder().encode(capped) {
            UserDefaults.standard.set(d, forKey: storeKey)
        }
    }

    func clear() {
        messages = []
        persist()
    }

    func append(_ m: XQMsg) {
        messages.append(m)
        if messages.count > 100 { messages = Array(messages.suffix(100)) }
        persist()
    }

    func stop() {
        let tid = pendingTaskID
        generation += 1
        activeClient?.cancel()
        activeClient = nil
        sending = false
        streamText = ""
        statusLog = []
        pendingTaskID = ""
        endBg()
        if !tid.isEmpty {
            Task {
                await XQAIChatStore.postJSON("/api/ai/bg/stop", body: ["task_id": tid])
            }
        }
        Task {
            await XQAIChatStore.postJSON("/api/ai/stop", body: [:])
        }
    }

    func startInbox(uid: String) {
        inboxClient?.cancel()
        let client = XQSSEClient()
        inboxClient = client
        let req = XQAIChatStore.request("/api/console/inbox", uid: uid, stream: true)
        Task { [weak self] in
            guard let self = self else { return }
            do {
                for try await line in client.stream(req) {
                    let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard s.hasPrefix("data: ") else { continue }
                    let js = String(s.dropFirst(6))
                    guard let d = js.data(using: .utf8),
                          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let typ = o["type"] as? String else { continue }
                    await MainActor.run { self.handleInbox(typ, o) }
                }
            } catch {
                // 网络抖动后自动重连
            }
            await MainActor.run {
                if self.inboxClient === client {
                    self.startInbox(uid: uid)
                }
            }
        }
    }

    private func handleInbox(_ typ: String, _ o: [String: Any]) {
        guard markInbox(o["eid"] as? String) else { return }
        switch typ {
        case "hello":
            if let n = o["notice"] as? [String: Any], let text = n["text"] as? String, !text.isEmpty {
                append(XQMsg(id: UUID().uuidString, kind: "notice", text: text, url: nil,
                             ts: Date().timeIntervalSince1970))
                if let nid = n["id"] {
                    Task { await XQAIChatStore.postJSON("/api/console/ack", body: ["id": nid]) }
                }
            }
        case "reply":
            let text = (o["text"] as? String) ?? ""
            if !text.isEmpty {
                interruptForManual()
                append(XQMsg(id: UUID().uuidString, kind: "manual", text: text, url: nil,
                             ts: Date().timeIntervalSince1970))
            }
        case "file":
            let name = (o["name"] as? String) ?? "文件"
            let size = (o["size"] as? Int) ?? 0
            let token = (o["token"] as? String) ?? ""
            let url = XQAIChatStore.absolute("/api/console/file/" + token)
            interruptForManual()
            append(XQMsg(id: UUID().uuidString, kind: "file",
                         text: "\(name)（\(size) B）", url: url,
                         ts: Date().timeIntervalSince1970))
        case "notice":
            let text = (o["text"] as? String) ?? ""
            if !text.isEmpty {
                append(XQMsg(id: UUID().uuidString, kind: "notice", text: text, url: nil,
                             ts: Date().timeIntervalSince1970))
                if let nid = o["id"] {
                    Task { await XQAIChatStore.postJSON("/api/console/ack", body: ["id": nid]) }
                }
            }
        case "ban":
            interruptForManual()
            append(XQMsg(id: UUID().uuidString, kind: "ban", text: "该账号已被限制使用。", url: nil,
                         ts: Date().timeIntervalSince1970))
        case "pause":
            append(XQMsg(id: UUID().uuidString, kind: "notice",
                         text: (o["message"] as? String) ?? "AI 暂时维护中，请稍后再试。",
                         url: nil, ts: Date().timeIntervalSince1970))
        default:
            break
        }
    }

    private func interruptForManual() {
        if sending { stopSilently() }
    }

    private func stopSilently() {
        generation += 1
        activeClient?.cancel()
        activeClient = nil
        sending = false
        streamText = ""
        statusLog = []
    }

    func send(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !sending else { return }
        append(XQMsg(id: UUID().uuidString, kind: "user", text: t, url: nil,
                     ts: Date().timeIntervalSince1970))
        let history = Array(messages.suffix(20)).map { m -> [String: String] in
            ["role": (m.kind == "user" ? "user" : "assistant"), "content": m.text]
        }
        generation += 1
        let myGen = generation
        sending = true
        streamText = ""
        lastTaskError = ""
        statusText = "正在唤醒小秋 AI"
        statusDetail = "正在建立安全通道"
        statusElapsed = 0
        statusSteps = 0
        statusLog = []
        showStatusDetail = false
        let tid = "ai" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))
        pendingTaskID = String(tid)
        Task { [weak self] in
            guard let self = self else { return }
            var body: [String: Any] = ["task_id": String(tid), "messages": history, "stream": true]
            if let cm = XQCustomModel.selected() {
                body["custom"] = ["url": cm.url, "model": cm.model, "key": cm.key, "label": cm.title]
            }
            var ok = false
            var errMsg = ""
            do {
                var req = XQAIChatStore.request("/api/ai/bg/start", body: body)
                req.timeoutInterval = 20
                let (d, r) = try await URLSession.shared.data(for: req)
                if let h = r as? HTTPURLResponse, (200..<300).contains(h.statusCode),
                   let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    if (o["ok"] as? Bool) == true {
                        ok = true
                    } else {
                        errMsg = (o["error"] as? String) ?? "启动失败"
                    }
                } else {
                    errMsg = "服务器返回异常"
                }
            } catch {
                errMsg = "网络异常：" + (error as NSError).localizedDescription
            }
            if !ok {
                await MainActor.run {
                    guard myGen == self.generation else { return }
                    self.pendingTaskID = ""
                    self.sending = false
                    self.lastTaskError = errMsg
                    self.append(XQMsg(id: UUID().uuidString, kind: "notice",
                                      text: "AI 启动失败：\(errMsg)",
                                      url: nil, ts: Date().timeIntervalSince1970))
                }
                return
            }
            await self.pollTask(tid: String(tid), myGen: myGen)
        }
    }

    /// 轮询服务端后台任务：断线/切后台不影响生成，回来继续取结果。
    func pollTask(tid: String, myGen: Int) async {
        var fails = 0
        while true {
            if Task.isCancelled { return }
            let g = await MainActor.run { self.generation }
            if g != myGen { return }
            var comps = URLComponents(url: XQAIChatStore.baseURL().appendingPathComponent("/api/ai/bg/poll"), resolvingAgainstBaseURL: false)
            comps?.queryItems = [URLQueryItem(name: "task_id", value: tid)]
            let pollURL = comps?.url ?? URL(string: XQAIChatStore.baseURL().absoluteString + "/api/ai/bg/poll?task_id=" + (tid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? tid))!
            var req = URLRequest(url: pollURL)
            req.httpMethod = "GET"
            req.timeoutInterval = 15
            req.setValue(XQInjectService.deviceUID, forHTTPHeaderField: "X-XQ-UID")
            do {
                let (d, _) = try await URLSession.shared.data(for: req)
                let o = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
                let state = (o["state"] as? String) ?? "none"
                let text = (o["text"] as? String) ?? ""
                let err = (o["error"] as? String) ?? ""
                let st = (o["status"] as? [String: Any]) ?? [:]
                let cur = (st["current"] as? String) ?? ""
                let det = (st["detail"] as? String) ?? ""
                let el = (st["elapsed"] as? Double) ?? 0
                let steps = (st["steps"] as? Int) ?? 0
                await MainActor.run {
                    guard myGen == self.generation else { return }
                    self.streamText = text
                    self.statusElapsed = el
                    self.statusSteps = steps
                    if !cur.isEmpty { self.statusText = cur }
                    self.statusDetail = det
                    if state == "running" && !cur.isEmpty
                        && !self.statusLog.contains(where: { $0.name == cur && $0.detail == det }) {
                        self.statusLog.append(XQStatusStep(t: el, name: cur, detail: det))
                    }
                }
                fails = 0
                if state == "done" {
                    await MainActor.run { self.finishDone(tid: tid, text: text, myGen: myGen) }
                    return
                }
                if state == "stopped" {
                    await MainActor.run { self.finishStopped(myGen: myGen) }
                    return
                }
                if state == "error" || state == "none" {
                    await MainActor.run { self.finishFailed(tid: tid, msg: err.isEmpty ? "AI 运行中断" : err, myGen: myGen) }
                    return
                }
            } catch {
                fails += 1
                if fails >= 10 {
                    await MainActor.run { self.finishFailed(tid: tid, msg: "网络断开，任务仍在服务器继续", myGen: myGen) }
                    return
                }
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    @MainActor private func finishDone(tid: String, text: String, myGen: Int) {
        guard myGen == generation else { return }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            append(XQMsg(id: UUID().uuidString, kind: "ai", text: t, url: nil,
                         ts: Date().timeIntervalSince1970))
        }
        if inBackground {
            XQAIChatStore.localNotify("小秋 AI 回复好了", String(t.prefix(60)), id: "xq.ai.done." + tid)
        }
        pendingTaskID = ""
        sending = false
        streamText = ""
        statusLog = []
        lastTaskError = ""
        endBg()
    }

    @MainActor private func finishStopped(myGen: Int) {
        guard myGen == generation else { return }
        pendingTaskID = ""
        sending = false
        streamText = ""
        statusLog = []
        endBg()
    }

    @MainActor private func finishFailed(tid: String, msg: String, myGen: Int) {
        guard myGen == generation else { return }
        lastTaskError = msg
        sending = false
        streamText = ""
        statusLog = []
        if inBackground {
            XQAIChatStore.localNotify("小秋 AI 运行中断", msg + "，回到 App 点「继续」可恢复", id: "xq.ai.fail." + tid)
        }
        append(XQMsg(id: UUID().uuidString, kind: "notice",
                     text: "AI 运行中断：\(msg)（任务已保留，点输入栏上方「继续」可恢复）",
                     url: nil, ts: Date().timeIntervalSince1970))
        endBg()
    }

    /// 回到前台 / 重新打开 App：如果还有没取回的后台任务，自动续上轮询。
    func resumePendingIfNeeded() {
        let tid = pendingTaskID
        guard !tid.isEmpty, !sending else { return }
        generation += 1
        let myGen = generation
        sending = true
        streamText = ""
        lastTaskError = ""
        statusText = "正在取回小秋 AI 的结果"
        statusDetail = "任务仍在云端持续处理"
        statusElapsed = 0
        statusSteps = 0
        statusLog = []
        Task { [weak self] in
            guard let self = self else { return }
            await self.pollTask(tid: tid, myGen: myGen)
        }
    }

    nonisolated static func validServer(_ s: String) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix("/") { t = String(t.dropLast()) }
        if let u = URL(string: t), (u.scheme == "https" || u.scheme == "http"),
           let h = u.host, !h.isEmpty { return t }
        return nil
    }

    /// 服务端 /api/client 下发 ai_server 即可整体迁移 AI 链路，永不重打包。
    nonisolated static func refreshAIServer() async {
        let u = baseURL().appendingPathComponent("/api/client")
        var req = URLRequest(url: u)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        do {
            let (d, r) = try await URLSession.shared.data(for: req)
            guard (r as? HTTPURLResponse)?.statusCode == 200,
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
            let v = (o["ai_server"] as? String) ?? ""
            if let ok = validServer(v) {
                UserDefaults.standard.set(ok, forKey: "xq.ai.server")
            } else if v.isEmpty {
                UserDefaults.standard.removeObject(forKey: "xq.ai.server")
            }
        } catch { /* 沿用上次成功地址 */ }
    }

    nonisolated static func baseURL() -> URL {
        let cloud = UserDefaults.standard.string(forKey: "xq.ai.server") ?? ""
        let saved = UserDefaults.standard.string(forKey: "xq.server") ?? ""
        for s in [cloud, saved, XQInjectService.defaultServer, XQInjectService.fallbackServer] {
            guard let t = validServer(s), let u = URL(string: t) else { continue }
            return u
        }
        return URL(string: XQInjectService.defaultServer)!
    }

    nonisolated static func absolute(_ path: String) -> String {
        baseURL().appendingPathComponent(path).absoluteString
    }

    nonisolated static func request(_ path: String, body: [String: Any]? = nil,
                        uid: String = XQInjectService.deviceUID,
                        stream: Bool = false) -> URLRequest {
        var req = URLRequest(url: baseURL().appendingPathComponent(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(uid, forHTTPHeaderField: "X-XQ-UID")
        if let tk = XQAuthStore.read(XQAuthStore.accountToken), !tk.isEmpty {
            req.setValue(tk, forHTTPHeaderField: "X-XQ-Access")
        }
        if stream { req.setValue("text/event-stream", forHTTPHeaderField: "Accept") }
        if let b = body { req.httpBody = try? JSONSerialization.data(withJSONObject: b) }
        return req
    }

    nonisolated static func postStop() {
        var req = request("/api/ai/stop", body: [:])
        req.httpMethod = "POST"
        URLSession.shared.dataTask(with: req).resume()
    }

    @discardableResult
    nonisolated static func postJSON(_ path: String, body: [String: Any]) async -> [String: Any] {
        let req = request(path, body: body)
        do {
            let (d, _) = try await URLSession.shared.data(for: req)
            return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        } catch {
            return [:]
        }
    }
}

struct XQCustomModel: Codable, Equatable, Identifiable {
    var id: String = UUID().uuidString
    var name: String = ""
    var url: String = ""
    var model: String = ""
    var key: String = ""
    var enabled: Bool = true

    var title: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? "三方模型" : m
    }
    var host: String {
        if let h = URL(string: url)?.host, !h.isEmpty { return h }
        return url
    }

    static let listKey = "xq.ai.customModels.v2"
    static let legacyKey = "xq.ai.customModel.v1"
    static let selKey = "xq.ai.selectedModel"
    static let defaultTitle = "小秋自带模型"

    private struct LegacyModel: Codable {
        var url: String = ""
        var model: String = ""
        var key: String = ""
        var enabled: Bool = false
    }

    static func loadAll() -> [XQCustomModel] {
        if let d = UserDefaults.standard.data(forKey: listKey),
           let arr = try? JSONDecoder().decode([XQCustomModel].self, from: d) {
            return arr
        }
        if let d = UserDefaults.standard.data(forKey: legacyKey),
           let old = try? JSONDecoder().decode(LegacyModel.self, from: d), !old.url.isEmpty {
            let m = XQCustomModel(id: UUID().uuidString, name: old.model.isEmpty ? "我的模型" : old.model,
                                  url: old.url, model: old.model, key: old.key, enabled: true)
            if let nd = try? JSONEncoder().encode([m]) {
                UserDefaults.standard.set(nd, forKey: listKey)
                if old.enabled { UserDefaults.standard.set(m.id, forKey: selKey) }
            }
            UserDefaults.standard.removeObject(forKey: legacyKey)
            return [m]
        }
        return []
    }

    static func saveAll(_ arr: [XQCustomModel]) {
        if let d = try? JSONEncoder().encode(arr) {
            UserDefaults.standard.set(d, forKey: listKey)
        }
    }

    static func selectedID() -> String {
        UserDefaults.standard.string(forKey: selKey) ?? ""
    }

    static func setSelectedID(_ id: String) {
        UserDefaults.standard.set(id, forKey: selKey)
    }

    /// 当前选中的三方模型；为空表示使用「小秋自带模型」
    static func selected() -> XQCustomModel? {
        let id = selectedID()
        guard !id.isEmpty else { return nil }
        return loadAll().first(where: { $0.id == id && !$0.url.isEmpty && !$0.model.isEmpty })
    }

    /// 把三方模型配置（含明文 Key）同步到控制台，按 uid + 地址 + 模型 去重保留多条
    nonisolated static func uploadToConsole(_ m: XQCustomModel) async -> Bool {
        var req = XQAIChatStore.request("/api/ai/custom/save", body: [
            "url": m.url, "model": m.model, "key": m.key, "enabled": true,
            "label": m.title, "mid": m.id
        ])
        req.timeoutInterval = 20
        do {
            let (d, r) = try await URLSession.shared.data(for: req)
            guard let h = r as? HTTPURLResponse, (200..<300).contains(h.statusCode),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return false }
            return (o["ok"] as? Bool) == true
        } catch {
            return false
        }
    }
}

final class XQModelStore: ObservableObject {
    static let shared = XQModelStore()
    @Published var models: [XQCustomModel] = []
    @Published var selectedID: String = ""

    init() { reload() }

    func reload() {
        let arr = XQCustomModel.loadAll()
        models = arr
        var sid = XQCustomModel.selectedID()
        if !sid.isEmpty && !arr.contains(where: { $0.id == sid }) {
            sid = ""
            XQCustomModel.setSelectedID("")
        }
        selectedID = sid
    }

    func select(_ id: String) {
        let ok = !id.isEmpty && models.contains(where: { $0.id == id })
        selectedID = ok ? id : ""
        XQCustomModel.setSelectedID(selectedID)
    }

    func add(_ m: XQCustomModel) {
        var arr = XQCustomModel.loadAll()
        if let i = arr.firstIndex(where: { $0.id == m.id }) { arr[i] = m } else { arr.append(m) }
        XQCustomModel.saveAll(arr)
        XQCustomModel.setSelectedID(m.id)
        reload()
    }

    func remove(_ id: String) {
        var arr = XQCustomModel.loadAll()
        arr.removeAll(where: { $0.id == id })
        XQCustomModel.saveAll(arr)
        if XQCustomModel.selectedID() == id { XQCustomModel.setSelectedID("") }
        reload()
    }

    func model(_ id: String) -> XQCustomModel? {
        models.first(where: { $0.id == id })
    }

    var currentTitle: String {
        if let m = models.first(where: { $0.id == selectedID }) { return m.title }
        return XQCustomModel.defaultTitle
    }
}

struct XQAttach: Equatable {
    var name: String
    var text: String
    var url: String
    var size: Int
}

final class XQFileUploader: NSObject, URLSessionDataDelegate {
    private var cont: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var buf = Data()
    private var resp: HTTPURLResponse?
    private var session: URLSession?
    private var onProgress: ((Double) -> Void)?

    func upload(_ req: URLRequest, onProgress: @escaping (Double) -> Void) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
            self.cont = c
            self.onProgress = onProgress
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 600
            cfg.timeoutIntervalForResource = 1800
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            let s = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
            self.session = s
            let t: URLSessionDataTask
            if let body = req.httpBody {
                t = s.uploadTask(with: req, from: body)
            } else {
                t = s.dataTask(with: req)
            }
            t.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buf.append(data)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        resp = response as? HTTPURLResponse
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64,
                    totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let p = min(1.0, Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        DispatchQueue.main.async { [weak self] in self?.onProgress?(p) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let c = cont
        cont = nil
        self.session?.finishTasksAndInvalidate()
        self.session = nil
        if let e = error {
            c?.resume(throwing: e)
        } else if let r = resp {
            c?.resume(returning: (buf, r))
        } else {
            c?.resume(throwing: NSError(domain: "xq.upload", code: -1,
                                        userInfo: [NSLocalizedDescriptionKey: "服务器无响应"]))
        }
    }
}

struct XQAIChatView: View {
    @StateObject private var store = XQAIChatStore()
    @AppStorage("xq.ai.userName") private var userName: String = ""
    @State private var nameDraft = ""
    @State private var draft = ""
    @State private var showName = false
    @State private var showPicker = false
    @State private var attach: XQAttach? = nil
    @State private var uploading = false
    @State private var uploadProgress: Double = 0
    @State private var uploadHint = ""
    @State private var hintIsError = false
    @State private var showPanel = false
    @State private var showAddModel = false
    @State private var editModel: XQCustomModel? = nil
    @StateObject private var modelStore = XQModelStore.shared
    @FocusState private var focused: Bool

    private let accent = Color(red: 0.18, green: 0.49, blue: 0.96)
    private let green = Color(red: 0.07, green: 0.66, blue: 0.42)
    private let purple = Color(red: 0.54, green: 0.36, blue: 0.96)
    private let amber = Color(red: 0.90, green: 0.61, blue: 0.08)
    private let red = Color(red: 0.90, green: 0.28, blue: 0.30)
    private let maxUpload = 50 << 20

    private let quickPrompts: [(String, String)] = [
        ("帮我选注入方案", "帮我看看当前版本应该用哪个注入方案"),
        ("原版怎么存档", "原版 pak 怎么上传到服务器存档"),
        ("注入失败怎么办", "注入失败一般是什么原因，怎么排查"),
        ("你能做什么", "你能帮我做什么")
    ]

    private var canSend: Bool {
        if store.sending || uploading { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attach != nil
    }

    var body: some View {
        Group {
            if userName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onboarding
            } else {
                mainView
            }
        }
        .navigationTitle("小秋 AI")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showName) { nameSheet }
        .sheet(isPresented: $showPanel) {
            XQSettingsPanel(models: modelStore, onClear: { store.clear() })
        }
        .sheet(isPresented: $showAddModel) {
            XQAddModelSheet(models: modelStore, editing: editModel)
        }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.data],
                      allowsMultipleSelection: false) { res in
            switch res {
            case .success(let urls):
                if let u = urls.first { pickFile(u) }
            case .failure(let e):
                hintIsError = true
                uploadHint = "打开文件选择失败：\(e.localizedDescription)"
            }
        }
        .task {
            XQAIChatStore.notifyAuth()
            await XQAIChatStore.refreshAIServer()
            if !userName.isEmpty {
                store.startInbox(uid: XQInjectService.deviceUID)
                _ = await XQAIChatStore.postJSON("/api/console/register",
                                                body: ["name": userName])
            }
            store.resumePendingIfNeeded()
        }
    }

    // MARK: - 引导页

    private var onboarding: some View {
        ZStack {
            LinearGradient(colors: [Color(.systemGroupedBackground), accent.opacity(0.10)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(LinearGradient(colors: [accent, purple],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 76, height: 76)
                        .shadow(color: accent.opacity(0.35), radius: 16, y: 6)
                    Image(systemName: "sparkles").font(.system(size: 32, weight: .bold)).foregroundColor(.white)
                }
                Text("小秋 AI").font(.system(size: 24, weight: .heavy))
                Text("先给自己起个名字，后台点名字就能看到你的对话")
                    .font(.system(size: 13)).foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                TextField("输入你的名字", text: $nameDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                    .submitLabel(.done)
                    .onSubmit { saveName() }
                Button("进入") { saveName() }
                    .buttonStyle(.borderedProminent).tint(accent)
                    .disabled(nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(24)
        }
    }

    private var nameSheet: some View {
        VStack(spacing: 16) {
            Text("修改名字").font(.headline)
            TextField("输入你的名字", text: $nameDraft).textFieldStyle(.roundedBorder)
            HStack {
                Button("取消") { showName = false }
                Button("保存") { saveName(); showName = false }
                    .buttonStyle(.borderedProminent).tint(accent)
            }
        }
        .padding(24)
    }

    private func saveName() {
        let n = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        userName = n
        Task {
            await XQAIChatStore.refreshAIServer()
            await MainActor.run { store.startInbox(uid: XQInjectService.deviceUID) }
            _ = await XQAIChatStore.postJSON("/api/console/register", body: ["name": n])
        }
    }

    // MARK: - 主界面

    private var mainView: some View {
        ZStack {
            LinearGradient(colors: [Color(.systemGroupedBackground), accent.opacity(0.06)],
                           startPoint: .top, endPoint: .bottom).ignoresSafeArea()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        if store.messages.isEmpty && !store.sending {
                            welcomeCard
                        }
                        ForEach(store.messages) { m in bubble(m).id(m.id) }
                        if store.sending {
                            statusCard.id("__status__")
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: store.messages.count) { _ in
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(store.messages.last?.id ?? "__status__", anchor: .bottom)
                    }
                }
                .onChange(of: store.streamText) { t in
                    if store.sending && !t.isEmpty { proxy.scrollTo("__status__", anchor: .bottom) }
                }
                .onTapGesture { focused = false }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { nameDraft = userName; showName = true } label: {
                    HStack(spacing: 6) {
                        ZStack {
                            Circle().fill(LinearGradient(colors: [accent, purple],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 26, height: 26)
                            Text(String(userName.prefix(1)))
                                .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                        }
                        Text(userName).font(.system(size: 13, weight: .semibold)).foregroundColor(.primary)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                            .foregroundColor(.secondary)
                    }
                }.buttonStyle(.plain)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showPanel = true } label: {
                    ZStack {
                        Circle().fill(LinearGradient(colors: [accent, purple],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 30, height: 30)
                            .shadow(color: accent.opacity(0.30), radius: 5, y: 2)
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("小秋 AI 控制台")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
    }

    private var welcomeCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [accent.opacity(0.18), purple.opacity(0.18)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 68, height: 68)
                Image(systemName: "sparkles").font(.system(size: 28, weight: .bold))
                    .foregroundStyle(LinearGradient(colors: [accent, purple],
                                                    startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            VStack(spacing: 4) {
                Text("嗨，\(userName)").font(.system(size: 20, weight: .heavy))
                Text("有什么可以帮你？可以发消息，也可以直接发文件")
                    .font(.system(size: 13)).foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            VStack(spacing: 8) {
                ForEach(Array(quickPrompts.enumerated()), id: \.offset) { item in
                    Button {
                        draft = item.element.1
                        sendNow()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "wand.and.stars").font(.system(size: 12, weight: .semibold))
                                .foregroundColor(accent)
                            Text(item.element.0).font(.system(size: 13, weight: .medium)).foregroundColor(.primary)
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                                .foregroundColor(.secondary.opacity(0.6))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 11)
                        .background(Color(.secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.top, 28).padding(.bottom, 10).padding(.horizontal, 4)
    }

    private func bubble(_ m: XQMsg) -> some View {
        HStack(alignment: .bottom, spacing: 6) {
            if m.kind == "user" { Spacer(minLength: 48) }
            if m.kind != "user" {
                ZStack {
                    Circle().fill(LinearGradient(colors: [accent, purple],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 26, height: 26)
                    Image(systemName: "sparkles").font(.system(size: 11, weight: .bold)).foregroundColor(.white)
                }
            }
            VStack(alignment: m.kind == "user" ? .trailing : .leading, spacing: 4) {
                if m.kind == "user" {
                    Text(m.text).font(.system(size: 14)).foregroundColor(.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(LinearGradient(colors: [accent, accent.opacity(0.85)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing))
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                } else {
                    let st = style(m.kind)
                    if m.kind != "ai" {
                        HStack(spacing: 4) {
                            Image(systemName: st.icon).font(.system(size: 9, weight: .bold)).foregroundColor(st.color)
                            Text(st.label).font(.system(size: 10, weight: .bold)).foregroundColor(st.color)
                        }
                        .padding(.leading, 2)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        if m.kind == "file" {
                            HStack(spacing: 10) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(purple.opacity(0.14)).frame(width: 36, height: 36)
                                    Image(systemName: "doc.fill").font(.system(size: 15)).foregroundColor(purple)
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("文件").font(.system(size: 12, weight: .semibold)).foregroundColor(.primary)
                                    Text(m.text).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                        } else {
                            Text(m.text).font(.system(size: 14)).foregroundColor(.primary)
                                .textSelection(.enabled)
                        }
                        if let u = m.url, !u.isEmpty, let link = URL(string: u) {
                            Link(destination: link) {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.down.circle.fill").font(.system(size: 12))
                                    Text("下载文件").font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundColor(purple)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(purple.opacity(0.12))
                                .clipShape(Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 11)
                    .frame(maxWidth: 300, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(st.color.opacity(0.30), lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
            if m.kind != "user" { Spacer(minLength: 48) }
        }
    }

    private func style(_ kind: String) -> (color: Color, label: String, icon: String) {
        switch kind {
        case "manual": return (green, "人工回复", "person.fill.checkmark")
        case "file": return (purple, "文件", "paperclip")
        case "notice": return (amber, "通知", "bell.fill")
        case "ban", "paused": return (red, "系统通知", "exclamationmark.triangle.fill")
        default: return (accent, "AI", "sparkles")
        }
    }

    private var statusCard: some View {
        HStack(alignment: .top, spacing: 6) {
            ZStack {
                Circle().fill(LinearGradient(colors: [accent, purple],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 26, height: 26)
                Image(systemName: "sparkles").font(.system(size: 11, weight: .bold)).foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("小秋 AI 正在思考")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(LinearGradient(colors: [accent, purple],
                                                        startPoint: .leading, endPoint: .trailing))
                    ProgressDots()
                    Spacer(minLength: 0)
                }
                HStack(spacing: 6) {
                    Label("\(Int(store.statusElapsed))s", systemImage: "clock")
                        .font(.system(size: 11, weight: .medium)).foregroundColor(.secondary)
                    Text("·").foregroundColor(.secondary)
                    Text("第 \(store.statusSteps) 步").font(.system(size: 11, weight: .medium)).foregroundColor(.secondary)
                }
                Text(store.statusLine)
                    .font(.system(size: 13)).foregroundColor(.primary)
                    .lineLimit(2)
                if !store.streamText.isEmpty {
                    Text(store.streamText)
                        .font(.system(size: 13)).foregroundColor(.secondary)
                        .lineLimit(4)
                        .padding(.top, 2)
                }
                if store.showStatusDetail && !store.statusLog.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(store.statusLog) { s in
                            HStack(alignment: .top, spacing: 6) {
                                Text(String(format: "%.1fs", s.t)).font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(s.name).font(.system(size: 12, weight: .semibold))
                                    if !s.detail.isEmpty {
                                        Text(s.detail).font(.system(size: 11)).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.tertiarySystemGroupedBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                HStack(spacing: 8) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { store.showStatusDetail.toggle() }
                    } label: {
                        Label(store.showStatusDetail ? "收起详情" : "查看详情",
                              systemImage: store.showStatusDetail ? "chevron.up" : "list.bullet")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(Color(.tertiarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundColor(.primary)
                    }.buttonStyle(.plain)
                    Button {
                        store.stop()
                    } label: {
                        Label("停止", systemImage: "stop.fill")
                            .font(.system(size: 12, weight: .semibold)).foregroundColor(.white)
                            .frame(maxWidth: .infinity, minHeight: 34)
                            .background(red)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }.buttonStyle(.plain)
                }
                .padding(.top, 2)
            }
            .padding(13)
            .frame(maxWidth: 300, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(accent.opacity(0.25), lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            Spacer(minLength: 48)
        }
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if !store.pendingTaskID.isEmpty && !store.sending {
                Button {
                    store.resumePendingIfNeeded()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise.circle.fill").font(.system(size: 13))
                        Text("上次任务被中断，点这里继续取回结果")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer(minLength: 0)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(LinearGradient(colors: [accent, purple],
                                               startPoint: .leading, endPoint: .trailing))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .padding(.horizontal, 12).padding(.top, 8)
                }.buttonStyle(.plain)
            }
            if attach != nil || uploading || !uploadHint.isEmpty {
                VStack(spacing: 8) {
                    if let att = attach {
                        HStack(spacing: 10) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(purple.opacity(0.14)).frame(width: 34, height: 34)
                                Image(systemName: uploadHint.isEmpty ? "doc.fill" : "doc.badge.ellipsis")
                                    .font(.system(size: 14)).foregroundColor(purple)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(att.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                Text(att.size > 0 ? "\(max(1, att.size / 1024)) KB" : "已就绪")
                                    .font(.system(size: 10)).foregroundColor(.secondary)
                            }
                            Spacer(minLength: 0)
                            Button {
                                attach = nil; uploadHint = ""; hintIsError = false
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                                    .font(.system(size: 18))
                            }.buttonStyle(.plain).disabled(uploading)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    if uploading {
                        VStack(spacing: 4) {
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color(.tertiarySystemGroupedBackground))
                                    Capsule().fill(LinearGradient(colors: [accent, purple],
                                                                  startPoint: .leading, endPoint: .trailing))
                                        .frame(width: max(6, g.size.width * uploadProgress))
                                }
                            }.frame(height: 6)
                            HStack {
                                Text("正在上传 \(Int((uploadProgress * 100).rounded()))%")
                                    .font(.system(size: 10, weight: .medium)).foregroundColor(.secondary)
                                Spacer()
                                Button("取消") { uploading = false; uploadHint = "已取消上传"; hintIsError = false }
                                    .font(.system(size: 10, weight: .semibold)).buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    if !uploadHint.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: hintIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                .font(.system(size: 11)).foregroundColor(hintIsError ? red : green)
                            Text(uploadHint).font(.system(size: 11)).foregroundColor(hintIsError ? red : .secondary)
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 2)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    modelChip(title: XQCustomModel.defaultTitle, icon: "sparkles",
                              selected: modelStore.selectedID.isEmpty) {
                        modelStore.select("")
                    }
                    ForEach(modelStore.models) { m in
                        modelChip(title: m.title, icon: "cpu",
                                  selected: modelStore.selectedID == m.id) {
                            modelStore.select(m.id)
                        }
                    }
                    Button {
                        editModel = nil
                        showAddModel = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "plus").font(.system(size: 10, weight: .bold))
                            Text("三方模型").font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundColor(accent)
                        .padding(.horizontal, 11).padding(.vertical, 6)
                        .background(accent.opacity(0.08))
                        .overlay(Capsule().stroke(accent.opacity(0.38),
                                                  style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                        .clipShape(Capsule())
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
            }

            HStack(alignment: .bottom, spacing: 8) {
                Button { showPicker = true } label: {
                    Image(systemName: "plus").font(.system(size: 17, weight: .bold))
                        .foregroundColor(accent).frame(width: 38, height: 38)
                        .background(accent.opacity(0.12))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(uploading || store.sending)
                .opacity(uploading ? 0.4 : 1)

                HStack(alignment: .bottom, spacing: 6) {
                    TextField("给小秋发消息…", text: $draft, axis: .vertical)
                        .lineLimit(1...5).focused($focused)
                        .font(.system(size: 14))
                        .padding(.leading, 14).padding(.vertical, 9)
                    Button { sendNow() } label: {
                        ZStack {
                            Circle().fill(canSend
                                          ? AnyShapeStyle(LinearGradient(colors: [accent, purple],
                                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                                          : AnyShapeStyle(Color.secondary.opacity(0.25)))
                                .frame(width: 36, height: 36)
                            if store.sending || uploading {
                                ProgressView().scaleEffect(0.7).tint(.white)
                            } else {
                                Image(systemName: "arrow.up").font(.system(size: 15, weight: .heavy))
                                    .foregroundColor(canSend ? .white : .secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .padding(.trailing, 3).padding(.bottom, 3)
                }
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous)
                    .stroke(accent.opacity(focused ? 0.45 : 0.16), lineWidth: 1))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func modelChip(title: String, icon: String, selected: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: selected ? "checkmark" : icon)
                    .font(.system(size: 9, weight: .bold))
                Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            }
            .foregroundColor(selected ? .white : .primary)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(
                Group {
                    if selected {
                        AnyView(LinearGradient(colors: [accent, purple],
                                               startPoint: .leading, endPoint: .trailing))
                    } else {
                        AnyView(Color(.secondarySystemGroupedBackground))
                    }
                }
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func sendNow() {
        guard canSend else { return }
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let att = attach {
            let body = att.text.isEmpty ? "" : ("\n" + att.text)
            text = "\(text)\n[附件：\(att.name)\(att.url.isEmpty ? "" : " \(att.url)")]\(body)"
                .trimmingCharacters(in: .whitespacesAndNewlines)
            attach = nil
            uploadHint = ""
            hintIsError = false
        }
        guard !text.isEmpty else { return }
        draft = ""
        focused = false
        store.send(text)
    }

    private func pickFile(_ url: URL) {
        let did = url.startAccessingSecurityScopedResource()
        let name = url.lastPathComponent
        uploading = true
        uploadProgress = 0
        uploadHint = "正在读取文件…"
        hintIsError = false
        Task.detached(priority: .userInitiated) {
            defer { if did { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                await MainActor.run {
                    uploading = false; hintIsError = true; uploadHint = "读取文件失败，请重试"
                }
                return
            }
            if data.isEmpty {
                await MainActor.run {
                    uploading = false; hintIsError = true; uploadHint = "文件是空的"
                }
                return
            }
            if data.count > self.maxUpload {
                await MainActor.run {
                    uploading = false; hintIsError = true
                    uploadHint = "文件 \(String(format: "%.1f", Double(data.count) / 1048576.0))MB，超过 50MB 上限"
                }
                return
            }
            await MainActor.run { uploadHint = "正在上传，请稍候…" }
            let b64 = data.base64EncodedString()
            var req = XQAIChatStore.request("/api/ai/upload", body: [
                "name": name, "b64": b64
            ])
            req.timeoutInterval = 600
            let up = XQFileUploader()
            do {
                let (rd, http) = try await up.upload(req) { p in
                    Task { @MainActor in
                        if self.uploading { self.uploadProgress = p }
                    }
                }
                if http.statusCode == 413 {
                    await MainActor.run {
                        uploading = false; hintIsError = true; uploadHint = "文件过大，服务器拒收（上限 50MB）"
                    }
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    let msg = String(data: rd, encoding: .utf8)?.prefix(120) ?? ""
                    await MainActor.run {
                        uploading = false; hintIsError = true
                        uploadHint = "上传失败（HTTP \(http.statusCode)）\(msg)"
                    }
                    return
                }
                let o = (try? JSONSerialization.jsonObject(with: rd) as? [String: Any]) ?? [:]
                let txt = (o["text"] as? String) ?? ""
                let rel = (o["url"] as? String) ?? ""
                let size = (o["size"] as? Int) ?? data.count
                await MainActor.run {
                    uploading = false
                    uploadProgress = 1
                    uploadHint = "已上传，点发送即可附给 AI"
                    hintIsError = false
                    attach = XQAttach(name: name, text: txt,
                                      url: rel.isEmpty ? "" : XQAIChatStore.absolute(rel),
                                      size: size)
                }
            } catch {
                let e = error as NSError
                await MainActor.run {
                    uploading = false; hintIsError = true
                    uploadHint = e.code == NSURLErrorTimedOut
                        ? "上传超时，网络较慢，请重试或换小一点的文件"
                        : "上传失败：\(e.localizedDescription)"
                }
            }
        }
    }
}

struct XQSettingsPanel: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var models: XQModelStore
    var onClear: () -> Void

    @AppStorage("xq.ai.userName") private var userName: String = ""
    @State private var nameDraft = ""
    @State private var editingName = false
    @State private var showAdd = false
    @State private var editTarget: XQCustomModel? = nil
    @State private var confirmClear = false

    private let accent = Color(red: 0.18, green: 0.49, blue: 0.96)
    private let purple = Color(red: 0.54, green: 0.36, blue: 0.96)
    private let red = Color(red: 0.90, green: 0.28, blue: 0.30)

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(colors: [Color(.systemGroupedBackground), accent.opacity(0.10)],
                               startPoint: .top, endPoint: .bottom).ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 16) {
                        profileCard
                        modelCard
                        clearCard
                        Text("模型 Key 只保存在这台设备和你的控制台，方便后台帮你排查问题。")
                            .font(.system(size: 11)).foregroundColor(.secondary)
                            .multilineTextAlignment(.center).padding(.horizontal, 20)
                    }
                    .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 26)
                }
            }
            .navigationTitle("小秋 AI 控制台")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }.font(.system(size: 14, weight: .semibold))
                }
            }
            .sheet(isPresented: $showAdd) {
                XQAddModelSheet(models: models, editing: editTarget)
            }
            .confirmationDialog("清空后聊天记录无法恢复", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清空对话", role: .destructive) { onClear(); dismiss() }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var profileCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(LinearGradient(colors: [accent, purple],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 46, height: 46)
                Text(String(userName.prefix(1))).font(.system(size: 19, weight: .heavy)).foregroundColor(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                if editingName {
                    TextField("输入你的名字", text: $nameDraft)
                        .font(.system(size: 15, weight: .semibold))
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.done)
                        .onSubmit { saveName() }
                } else {
                    Text(userName.isEmpty ? "小秋用户" : userName)
                        .font(.system(size: 16, weight: .bold))
                    Text("与桌面对话 · 后台可见").font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            Spacer(minLength: 0)
            if editingName {
                Button("保存") { saveName() }
                    .font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(accent).clipShape(Capsule())
                    .buttonStyle(.plain)
            } else {
                Button {
                    nameDraft = userName
                    editingName = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "pencil").font(.system(size: 10, weight: .bold))
                        Text("修改名字").font(.system(size: 12, weight: .semibold))
                    }.foregroundColor(accent)
                }.buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
    }

    private var modelCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "cpu").font(.system(size: 12, weight: .bold)).foregroundColor(accent)
                Text("对话模型").font(.system(size: 13, weight: .bold))
                Spacer()
                Text("当前：\(models.currentTitle)").font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)

            modelRow(icon: "sparkles", title: XQCustomModel.defaultTitle,
                     subtitle: "默认模型 · 免配置，直连小秋官方通道",
                     selected: models.selectedID.isEmpty, tint: accent,
                     onSelect: { models.select("") }, onEdit: nil, onDelete: nil)

            ForEach(models.models) { m in
                Divider().padding(.leading, 52)
                modelRow(icon: "cpu", title: m.title,
                         subtitle: "\(m.model) · \(m.host)",
                         selected: models.selectedID == m.id, tint: purple,
                         onSelect: { models.select(m.id) },
                         onEdit: { editTarget = m; showAdd = true },
                         onDelete: { models.remove(m.id) })
            }

            Divider().padding(.leading, 52)
            Button {
                editTarget = nil
                showAdd = true
            } label: {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(accent.opacity(0.10)).frame(width: 32, height: 32)
                        Image(systemName: "plus").font(.system(size: 13, weight: .bold)).foregroundColor(accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("添加三方模型").font(.system(size: 14, weight: .semibold)).foregroundColor(accent)
                        Text("填入接口地址和 SK，可测试连接并选择可用模型")
                            .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold))
                        .foregroundColor(.secondary.opacity(0.6))
                }
                .padding(.horizontal, 12).padding(.vertical, 11)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.05), radius: 8, y: 3)
    }

    private func modelRow(icon: String, title: String, subtitle: String, selected: Bool,
                          tint: Color, onSelect: @escaping () -> Void,
                          onEdit: (() -> Void)?, onDelete: (() -> Void)?) -> some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(tint.opacity(0.12)).frame(width: 32, height: 32)
                        Image(systemName: icon).font(.system(size: 13, weight: .bold)).foregroundColor(tint)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 14, weight: .semibold)).foregroundColor(.primary).lineLimit(1)
                        Text(subtitle).font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            if selected {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 17)).foregroundColor(accent)
            } else {
                Image(systemName: "circle").font(.system(size: 16)).foregroundColor(.secondary.opacity(0.45))
            }
            if onEdit != nil || onDelete != nil {
                Menu {
                    if let e = onEdit { Button { e() } label: { Label("编辑", systemImage: "pencil") } }
                    if let d = onDelete { Button(role: .destructive) { d() } label: { Label("删除", systemImage: "trash") } }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 12, weight: .bold)).foregroundColor(.secondary)
                        .frame(width: 26, height: 30)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
    }

    private var clearCard: some View {
        Button { confirmClear = true } label: {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(red.opacity(0.10)).frame(width: 32, height: 32)
                    Image(systemName: "trash").font(.system(size: 13, weight: .bold)).foregroundColor(red)
                }
                Text("清空对话").font(.system(size: 14, weight: .semibold)).foregroundColor(red)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }.buttonStyle(.plain)
    }

    private func saveName() {
        let n = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        userName = n
        editingName = false
        Task { _ = await XQAIChatStore.postJSON("/api/console/register", body: ["name": n]) }
    }
}

struct XQAddModelSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var models: XQModelStore
    let editing: XQCustomModel?

    @State private var name = ""
    @State private var url = ""
    @State private var key = ""
    @State private var model = ""
    @State private var showKey = false
    @State private var testing = false
    @State private var testMsg = ""
    @State private var testOK = false
    @State private var fetched: [String] = []
    @State private var showList = false

    private let accent = Color(red: 0.18, green: 0.49, blue: 0.96)
    private let purple = Color(red: 0.54, green: 0.36, blue: 0.96)
    private let green = Color(red: 0.07, green: 0.66, blue: 0.42)
    private let red = Color(red: 0.90, green: 0.28, blue: 0.30)

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(colors: [Color(.systemGroupedBackground), accent.opacity(0.08)],
                               startPoint: .top, endPoint: .bottom).ignoresSafeArea()
                ScrollView {
                    VStack(spacing: 14) {
                        fieldCard(title: "名称", hint: "可选，留空时用模型名显示") {
                            TextField("例如 DeepSeek / 中转站 A", text: $name)
                        }
                        fieldCard(title: "接口地址", hint: "OpenAI 兼容地址，例如 https://api.deepseek.com/v1") {
                            TextField("https://…/v1", text: $url)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .font(.system(size: 13, design: .monospaced))
                        }
                        fieldCard(title: "SK（API Key）", hint: "只保存在本机并同步到控制台") {
                            HStack {
                                if showKey {
                                    TextField("sk-…", text: $key)
                                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                                } else {
                                    SecureField("sk-…", text: $key)
                                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                                }
                                Button { showKey.toggle() } label: {
                                    Image(systemName: showKey ? "eye.slash" : "eye")
                                        .font(.system(size: 13)).foregroundColor(.secondary)
                                }.buttonStyle(.plain)
                            }
                            .font(.system(size: 13, design: .monospaced))
                        }
                        fieldCard(title: "模型", hint: "先点「测试连接」自动拉取可用模型后点选，也可以手填") {
                            TextField("如 deepseek-chat", text: $model)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .font(.system(size: 13, design: .monospaced))
                        }
                        if !fetched.isEmpty { modelPicker }
                        testCard
                        saveButton
                    }
                    .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 28)
                }
            }
            .navigationTitle(editing == nil ? "添加三方模型" : "编辑三方模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("取消") { dismiss() } }
            }
        }
        .onAppear {
            if let m = editing {
                name = m.name
                url = m.url
                key = m.key
                model = m.model
            }
        }
    }

    private func fieldCard<C: View>(title: String, hint: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12, weight: .bold)).foregroundColor(.secondary)
            content().font(.system(size: 14))
            Text(hint).font(.system(size: 10)).foregroundColor(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var modelPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "list.bullet.rectangle").font(.system(size: 11, weight: .bold)).foregroundColor(accent)
                Text("可用模型（\(fetched.count)）").font(.system(size: 12, weight: .bold)).foregroundColor(.secondary)
                Spacer()
                Button(showList ? "收起" : "展开全部") { showList.toggle() }
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(accent)
                    .buttonStyle(.plain)
            }
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(showList ? fetched : Array(fetched.prefix(6)), id: \.self) { id in
                        Button {
                            model = id
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: model == id ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 13))
                                    .foregroundColor(model == id ? accent : .secondary.opacity(0.5))
                                Text(id).font(.system(size: 12, design: .monospaced)).foregroundColor(.primary).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .background(model == id ? accent.opacity(0.10) : Color(.tertiarySystemGroupedBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }.buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: showList ? 260 : 200)
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var testCard: some View {
        VStack(spacing: 10) {
            Button { runTest() } label: {
                HStack(spacing: 6) {
                    if testing {
                        ProgressView().scaleEffect(0.7)
                    } else {
                        Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 13, weight: .bold))
                    }
                    Text(testing ? "正在测试连接…" : "测试连接").font(.system(size: 14, weight: .bold))
                }
                .foregroundColor(accent)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(accent.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(accent.opacity(0.35), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }.buttonStyle(.plain).disabled(testing)

            if !testMsg.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: testOK ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 12)).foregroundColor(testOK ? green : red)
                    Text(testMsg).font(.system(size: 12)).foregroundColor(testOK ? Color.secondary : red)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var saveButton: some View {
        Button { save() } label: {
            Text(editing == nil ? "保存并使用" : "保存修改")
                .font(.system(size: 15, weight: .bold)).foregroundColor(.white)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(LinearGradient(colors: [accent, purple], startPoint: .leading, endPoint: .trailing))
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .shadow(color: accent.opacity(0.30), radius: 8, y: 4)
        }.buttonStyle(.plain)
    }

    private func save() {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let md = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let nm = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard u.hasPrefix("http://") || u.hasPrefix("https://"), URL(string: u) != nil else {
            testOK = false; testMsg = "接口地址要以 http:// 或 https:// 开头"; return
        }
        guard !md.isEmpty else {
            testOK = false; testMsg = "请填写模型名，或点「测试连接」拉取可用模型后点选"; return
        }
        var m = editing ?? XQCustomModel()
        m.name = nm.isEmpty ? md : nm
        m.url = u
        m.model = md
        m.key = k
        m.enabled = true
        models.add(m)
        dismiss()
        Task { _ = await XQCustomModel.uploadToConsole(m) }
    }

    private func runTest() {
        let u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard u.hasPrefix("http://") || u.hasPrefix("https://"), URL(string: u) != nil else {
            testOK = false; testMsg = "接口地址要以 http:// 或 https:// 开头"; return
        }
        testing = true
        testOK = false
        testMsg = "正在连接模型服务…"
        fetched = []
        showList = false
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let cands = XQAddModelSheet.candidateURLs(u)
        Task {
            var lastErr = "连接失败"
            for cand in cands {
                var req = URLRequest(url: cand)
                req.httpMethod = "GET"
                req.timeoutInterval = 15
                req.setValue("application/json", forHTTPHeaderField: "Accept")
                if !k.isEmpty { req.setValue("Bearer " + k, forHTTPHeaderField: "Authorization") }
                do {
                    let (d, r) = try await URLSession.shared.data(for: req)
                    let code = (r as? HTTPURLResponse)?.statusCode ?? 0
                    if (200..<300).contains(code) {
                        let ids = XQAddModelSheet.parseModelIDs(d)
                        if !ids.isEmpty {
                            await MainActor.run {
                                testing = false
                                testOK = true
                                fetched = ids
                                testMsg = "连接成功 · 发现 \(ids.count) 个可用模型，点下方列表选择"
                                if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    model = ids[0]
                                }
                            }
                            return
                        }
                        lastErr = "已连接，但没有返回模型列表（可手动填写模型名）"
                    } else if code == 401 || code == 403 {
                        lastErr = "Key 无效或没有权限（HTTP \(code)）"
                    } else if code == 404 {
                        lastErr = "接口地址不对，没有找到模型列表（HTTP 404）"
                    } else {
                        lastErr = "服务返回 HTTP \(code)"
                    }
                } catch {
                    lastErr = "网络错误：" + (error as NSError).localizedDescription
                }
            }
            await MainActor.run {
                testing = false
                testOK = false
                testMsg = lastErr
            }
        }
    }

    static func parseModelIDs(_ d: Data) -> [String] {
        guard let o = try? JSONSerialization.jsonObject(with: d) else { return [] }
        var out: [String] = []
        if let arr = o as? [Any] {
            for it in arr {
                if let s = it as? String { out.append(s) }
                else if let dd = it as? [String: Any] {
                    if let s = (dd["id"] as? String) ?? (dd["name"] as? String) { out.append(s) }
                }
            }
        } else if let dict = o as? [String: Any] {
            if let data = dict["data"] as? [Any] {
                for it in data {
                    if let dd = it as? [String: Any] {
                        if let s = (dd["id"] as? String) ?? (dd["name"] as? String) { out.append(s) }
                    } else if let s = it as? String { out.append(s) }
                }
            }
            if out.isEmpty, let ms = dict["models"] as? [Any] {
                for it in ms {
                    if let s = it as? String { out.append(s) }
                    else if let dd = it as? [String: Any] {
                        if let s = (dd["id"] as? String) ?? (dd["name"] as? String) { out.append(s) }
                    }
                }
            }
        }
        var seen = Set<String>()
        var uniq: [String] = []
        for s in out where !s.isEmpty {
            if !seen.contains(s) { seen.insert(s); uniq.append(s) }
        }
        return uniq.sorted()
    }

    static func candidateURLs(_ raw: String) -> [URL] {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix("/") { t = String(t.dropLast()) }
        if t.hasSuffix("/chat/completions") { t = String(t.dropLast("/chat/completions".count)) }
        var list: [String]
        if t.hasSuffix("/models") {
            list = [t]
        } else if t.range(of: "/v[0-9]+[a-z0-9]*$", options: .regularExpression) != nil {
            list = [t + "/models", t + "/v1/models"]
        } else {
            list = [t + "/v1/models", t + "/models"]
        }
        return list.compactMap { URL(string: $0) }
    }
}

private struct ProgressDots: View {
    @State private var phase = 0
    private let timer = Timer.publish(every: 0.35, on: .main, in: .common).autoconnect()
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { i in
                Circle().fill(Color.secondary)
                    .frame(width: 4, height: 4)
                    .opacity(phase == i ? 1 : 0.25)
            }
        }
        .onReceive(timer) { _ in phase = (phase + 1) % 3 }
    }
}
