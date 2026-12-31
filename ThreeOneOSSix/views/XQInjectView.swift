import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct XQInjectView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var service = XQInjectService()
    @State private var accessReady = false
    @State private var checkingAccess = false

    @State private var selectedPresetID: String?
    @State private var tuneIDs: Set<String> = []          // 参数修改页：广角 / 加速 可同时勾选
    @State private var fovMulDraft = "1.1"
    @State private var speedMulDraft = "1.5"
    @State private var selectedColorID: Int = 3
    @State private var serverDraft: String = ""
    @State private var showServerEdit = false
    @State private var showAdvanced = false
    @State private var rgbaDraft = ""
    @State private var brightDraft = "1"
    @State private var thickDraft = "5"
    @State private var alphaDraft = "1"
    @State private var selectedPakID = ""
    @State private var selectedGroup = "vision"
    @State private var authCode = ""
    @State private var selectedConfigFile: String?
    @State private var selectedConfigZone = ""
    @State private var showConfigPicker = false
    @State private var showLocalPakSheet = false
    @State private var configPickMsg = ""
    @State private var showInjectProgress = false
    @State private var showScanHint = false
    @State private var injectTask: Task<Void, Never>?
    @State private var injectSeq = 0

    // MARK: - Palette

    private let accent = Color(red: 1.0, green: 0.45, blue: 0.18)
    private let accentDeep = Color(red: 0.96, green: 0.26, blue: 0.36)

    private var presets: [XQPreset] {
        (service.clientConfig?.presets ?? []).filter { $0.hidden != true }
    }
    private var colors: [XQColor] {
        service.clientConfig?.colors ?? []
    }
    private var library: [XQLibItem] {
        service.clientConfig?.library ?? []
    }
    private var selectedPreset: XQPreset? {
        if isTuneContext || isTestContext { return nil }
        return presets.first { $0.id == selectedPresetID }
    }
    private var isTuneContext: Bool { activeGroup?.id == "tune" }
    private var isTestContext: Bool { selectedGroup == "__test__" }
    private var tunePresets: [XQPreset] { presets.filter { groupKey(for: $0) == "tune" } }
    private var pickedTunePresets: [XQPreset] { tunePresets.filter { tuneIDs.contains($0.id) } }
    private var fovMulValue: Double { Double(fovMulDraft.trimmingCharacters(in: .whitespaces)) ?? 1.1 }
    private var speedMulValue: Double { Double(speedMulDraft.trimmingCharacters(in: .whitespaces)) ?? 1.5 }
    private var injectablePresets: [XQPreset] {
        if isTestContext { return [] }
        if isTuneContext { return pickedTunePresets }
        return selectedPreset.map { [$0] } ?? []
    }
    private var heroTitle: String {
        if isTuneContext {
            let names = pickedTunePresets.map { $0.name }
            return names.isEmpty ? "点下面任意功能" : names.joined(separator: " + ")
        }
        return selectedPreset?.name ?? "点下面任意功能"
    }
    private var heroDesc: String? {
        if isTuneContext {
            var parts: [String] = []
            if tuneIDs.contains("fov") { parts.append("广角 \(String(format: "%g", fovMulValue)) 倍") }
            if tuneIDs.contains("speed") { parts.append("加速 \(String(format: "%g", speedMulValue)) 倍") }
            return parts.isEmpty ? "广角和加速可以一起勾选，同时生效" : parts.joined(separator: " · ")
        }
        return selectedPreset?.desc
    }
    private var heroIcon: String {
        if isTuneContext { return "slider.horizontal.3" }
        return selectedPreset.map { iconName(for: $0) } ?? "bolt.fill"
    }
    private var selectedColor: XQColor? {
        let pid = selectedPreset?.page ?? ""
        let colorPage = pid == "nertou" || pid == "beauty" || selectedPreset?.color != nil
        return colorPage ? colors.first { $0.id == selectedColorID } : nil
    }
    private var isBeautyContext: Bool {
        activeGroup?.id == "beauty" || selectedPreset?.page == "beauty"
    }
    private var serverConfigs: [String] {
        service.clientConfig?.configs ?? []
    }
    private var myServerConfigs: [String] {
        service.clientConfig?.myConfigs ?? []
    }
    private var configPickTypes: [UTType] {
        [UTType.data, UTType.plainText, UTType.sourceCode]
    }

    // MARK: - Grouping

    private struct PresetGroup: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let icon: String
        let tint: Color
        let items: [XQPreset]
    }

    private func groupKey(for p: XQPreset) -> String {
        // 全显内透（allshow_nertou）与局内透视同属 nertou 页，统一放进第一个分组「透视与上色」
        if p.id.hasPrefix("nertou") || p.id == "allshow_nertou" || p.page == "nertou" { return "vision" }
        if p.tune != nil || p.id == "fov" || p.id == "speed" { return "tune" }
        return "beauty"
    }

    private var groups: [PresetGroup] {
        guard !presets.isEmpty else { return [] }
        let buckets: [(String, String, String, String, Color)] = [
            ("vision", "透视与上色", "写透视数据 · 自定义颜色", "eye.fill", Color(red: 0.20, green: 0.52, blue: 1.0)),
            ("beauty", "美化与换色", "皮肤 / 天线 / 播报 / 地铁 / 品质", "sparkles", Color(red: 0.62, green: 0.36, blue: 0.98)),
            ("tune", "参数修改", "广角 · 加速（可同时选）", "slider.horizontal.3", Color(red: 1.0, green: 0.55, blue: 0.13)),
        ]
        var out: [PresetGroup] = []
        for b in buckets {
            let items = presets.filter { groupKey(for: $0) == b.0 }
            if !items.isEmpty {
                out.append(PresetGroup(id: b.0, title: b.1, subtitle: b.2, icon: b.3, tint: b.4, items: items))
            }
        }
        let known = Set(["vision", "beauty", "tune"])
        let rest = presets.filter { !known.contains(groupKey(for: $0)) }
        if !rest.isEmpty {
            out.append(PresetGroup(id: "other", title: "其他功能", subtitle: "更多可注入项", icon: "square.grid.2x2.fill",
                                   tint: Color(red: 0.20, green: 0.70, blue: 0.56), items: rest))
        }
        return out
    }

    private var activeGroup: PresetGroup? {
        if selectedGroup == "__test__" { return nil }
        return groups.first { $0.id == selectedGroup } ?? groups.first
    }

    private func iconName(for p: XQPreset) -> String {
        switch p.id {
        case "nertou": return "eye.fill"
        case "nertou_toushi": return "eye"
        case "nertou_erji": return "headphones"
        case "classic": return "wand.and.stars"
        case "weishiti": return "cube.transparent"
        case "antenna": return "antenna.radiowaves.left.and.right"
        case "broadcast": return "megaphone.fill"
        case "metro_white": return "tram.fill"
        case "metro_gold": return "crown.fill"
        case "quality": return "square.stack.3d.up.fill"
        case "cover": return "shield.lefthalf.filled"
        case "fov": return "viewfinder"
        case "speed": return "bolt.fill"
        default:
            switch p.page {
            case "nertou": return "eye.fill"
            case "beauty": return "sparkles"
            case "func": return "slider.horizontal.3"
            default: return "cube.fill"
            }
        }
    }

    // MARK: - Body

    var body: some View {
        NavigationStack {
            ZStack {
                backgroundLayer
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        statusCard
                        announcementLine
                        if service.authRequired && !service.authorized { authCard }
                        if !presets.isEmpty {
                            groupTabs
                            if isTestContext {
                                testSandboxCard
                            } else {
                                heroSummary
                                activePresetGrid
                                if isTuneContext { tuneCard }
                                if isBeautyContext { beautyConfigCard }
                            }
                        } else {
                            loadingCard
                        }
                        if selectedPreset != nil { colorRow }
                        if showAdvanced { advancedCard }
                        if !isTestContext { fastCheckCard }
                        if !isTestContext { injectButton }
                        logCard
                        footNote
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                }
            }
            .navigationTitle("小秋一键注入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showAdvanced.toggle()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .tint(accent)
                }
            }
            .task {
                if let s = UserDefaults.standard.string(forKey: "xq.fovMul"), !s.isEmpty { fovMulDraft = s }
                if let s = UserDefaults.standard.string(forKey: "xq.speed"), !s.isEmpty { speedMulDraft = s }
                if selectedPresetID == nil { selectedPresetID = presets.first?.id }
                await service.loadConfig()
                if selectedPresetID == nil { selectedPresetID = presets.first?.id }
                await refreshAccess()
                await service.fastCheckOriginal()
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    await service.autoSyncOriginalIfNeeded()
                }
            }
            .refreshable {
                await service.loadConfig()
                await refreshAccess()
            }
            .onChange(of: scenePhase) { phase in
                // 回前台重新校验授权状态：被禁卡 / 换票 / 解封后不用重装 App 就能立刻生效
                if phase == .active {
                    Task {
                        await service.loadConfig()
                    }
                }
            }
            .fileImporter(isPresented: $showConfigPicker,
                          allowedContentTypes: configPickTypes,
                          allowsMultipleSelection: false) { result in
                handleConfigPick(result)
            }
            .fullScreenCover(isPresented: $showInjectProgress) {
                XQInjectProgressView(service: service, onClose: {
                    // 只收起进度页：注入任务继续在后台跑
                    showInjectProgress = false
                }, onCancel: {
                    // 取消注入：中止任务 + 重置状态 + 收起
                    injectTask?.cancel()
                    injectSeq += 1
                    service.cancelInject()
                    showInjectProgress = false
                })
            }
        }
    }

    private var backgroundLayer: some View {
        ZStack {
            Color(.systemGroupedBackground).ignoresSafeArea()
            LinearGradient(
                colors: [accent.opacity(0.20), Color.clear],
                startPoint: .topTrailing,
                endPoint: .center
            )
            .ignoresSafeArea()
            Circle()
                .fill(Color(red: 0.62, green: 0.36, blue: 0.98).opacity(0.14))
                .frame(width: 280, height: 280)
                .blur(radius: 80)
                .offset(x: -150, y: 220)
        }
    }

    // MARK: - Status

    private func refreshAccess() async {
        checkingAccess = true
        let ok = await Task.detached(priority: .userInitiated) { SandboxAccess.probe() }.value
        accessReady = ok
        checkingAccess = false
    }

    private var permissionHint: String {
        let backend = SandboxAccess.backend
        if let code = SandboxDiagnostics.lastGrant?.code, code < 0 {
            if backend == .badQuery {
                if code == -4 {
                    return "后端：bad_query，授权失败码 -4（系统未发沙箱令牌）。请用带 App Group 的签名（AltStore/Sideloadly 免费 Apple ID）重装"
                }
                return "后端：bad_query，授权失败码 \(code)。点右侧重新检测"
            }
            return "后端：\(backend.displayName)，授权失败码 \(code)（\(GrantRetry.failureKey(for: code))）。点右侧重新检测"
        }
        return "后端：\(backend.displayName)。刚安装请重开 App，或点右侧重新检测"
    }

    private var statusCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(accessReady
                          ? Color(red: 0.18, green: 0.72, blue: 0.45).opacity(0.16)
                          : Color.orange.opacity(0.18))
                    .frame(width: 42, height: 42)
                Image(systemName: accessReady ? "checkmark.seal.fill" : "lock.shield.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(accessReady ? Color(red: 0.16, green: 0.68, blue: 0.42) : Color.orange)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(accessReady ? "文件权限已就绪" : (checkingAccess ? "正在检测文件权限…" : "文件权限暂不可用"))
                    .font(.system(size: 15, weight: .bold))
                Text(accessReady ? "可以直接点下方功能一键注入" : permissionHint)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(3)
            }
            Spacer(minLength: 4)
            if !accessReady {
                Button {
                    Task { await refreshAccess() }
                } label: {
                    Text(checkingAccess ? "检测中…" : "重新检测")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            LinearGradient(colors: [Color.orange, Color(red: 1.0, green: 0.42, blue: 0.16)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing)
                        )
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                .disabled(checkingAccess)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(accessReady ? Color.green.opacity(0.22) : Color.orange.opacity(0.25), lineWidth: 1)
        )
        .cornerRadius(18)
        .shadow(color: Color.black.opacity(0.05), radius: 10, x: 0, y: 4)
    }

    /// 公告改为页面内常驻一行，不弹窗、不会被其他遮罩顶掉；内容由云端 client.json announce 下发。
    private var announcementLine: some View {
        let raw = (service.clientConfig?.announce ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = raw.isEmpty ? "已更新全显内透" : raw
        return HStack(spacing: 6) {
            Image(systemName: "megaphone.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(accent)
            Text(msg)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Auth (only shown when server switches licensing on)

    private var authCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(accent)
                Text("卡密授权")
                    .font(.system(size: 14, weight: .bold))
                Spacer()
            }
            Text(service.authHint)
                .font(.caption2)
                .foregroundColor(.secondary)
            HStack(spacing: 8) {
                TextField("输入卡密", text: $authCode)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(Color(.tertiarySystemGroupedBackground))
                    .cornerRadius(10)
                Button {
                    Task { await service.redeem(code: authCode) }
                } label: {
                    Text(service.accessBusy ? "…" : "解锁")
                        .font(.caption.bold())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(accent)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                .disabled(service.accessBusy || authCode.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.22), lineWidth: 1)
        )
        .cornerRadius(16)
    }

    // MARK: - Origin sync

    private var originBadge: (text: String, color: Color) {
        if service.localPakScanBusy { return ("扫描中…", Color(red: 0.20, green: 0.52, blue: 1.0)) }
        switch service.originalHealth {
        case .ok: return ("已校验", Color(red: 0.05, green: 0.60, blue: 0.32))
        case .tampered: return ("被改过", Color.red)
        case .updated: return ("需重扫", Color.orange)
        case .none: return ("未扫描", Color.secondary)
        }
    }

    private var originLine: String {
        if service.localPakScanBusy && !service.localPakScanStatus.isEmpty { return service.localPakScanStatus }
        if service.originBusy { return service.originStatus }
        let st = service.originStatus
        let idleText = st.isEmpty || st == "点右侧可把本机原版保存到服务器" || st.hasPrefix("服务器已有")
        if !idleText { return st }
        switch service.originalHealth {
        case .tampered:
            return "原版已被改过（和谐），注入已停用 · 点「清除记录」后进游戏重新更新，再点「扫描原版」"
        case .updated:
            return "原版未通过校验或已更新 · 进游戏重新更新后再点「扫描原版」"
        case .ok:
            if let v = service.verifiedOriginal {
                if FileManager.default.fileExists(atPath: v.path) {
                    let inApp = v.path.contains("/xq_original/")
                    return "已存\(inApp ? "App 文件" : "本机")：\(v.name)（v\(v.gamever) · \(String(v.sha256.prefix(8)))…）· 注入直接用"
                }
                return "原版已更新（\(v.name) 不在了），请重新扫描最新原版"
            }
            return "已校验 · 注入直接用"
        case .none:
            return "还没扫描过原版 · 点「扫描原版」把最新干净原版存到本机"
        }
    }

    private var originCard: some View {
        VStack(spacing: 8) {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill((service.originalHealth == .tampered ? Color.red : Color(red: 0.20, green: 0.52, blue: 1.0)).opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: service.originalHealth == .tampered ? "exclamationmark.triangle.fill"
                      : (service.originalHealth == .ok ? "checkmark.seal.fill" : "arrow.up.to.line.circle.fill"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(service.originalHealth == .tampered ? .red : Color(red: 0.20, green: 0.52, blue: 1.0))
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("本机原版")
                        .font(.system(size: 13, weight: .bold))
                    Text(originBadge.text)
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(originBadge.color.opacity(0.14))
                        .foregroundColor(originBadge.color)
                        .cornerRadius(5)
                }
                Text(originLine)
                    .font(.caption2)
                    .foregroundColor(service.originalHealth == .tampered ? .red : .secondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            VStack(spacing: 6) {
                Button {
                    showLocalPakSheet = true
                } label: {
                    Text("扫描原版")
                        .font(.caption2.bold())
                        .frame(width: 76)
                        .padding(.vertical, 5)
                        .background(accent.opacity(0.16))
                        .foregroundColor(accentDeep)
                        .cornerRadius(8)
                }
                Button {
                    Task { await service.syncLocalOriginal() }
                } label: {
                    Group {
                        if service.originBusy {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Text("上传原版")
                                .font(.caption2.bold())
                                .frame(width: 76)
                                .padding(.vertical, 5)
                                .background(Color(red: 0.20, green: 0.52, blue: 1.0))
                                .foregroundColor(.white)
                                .cornerRadius(8)
                        }
                    }
                }
                .disabled(service.originBusy || service.busy)
            }
        }
        if service.originalHealth == .tampered || service.tamperedBackupReady {
            HStack(spacing: 8) {
                Button {
                    Task { @MainActor in service.clearTamperedRecord() }
                } label: {
                    Label("清除记录", systemImage: "trash")
                        .font(.caption2.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .foregroundColor(.secondary)
                        .cornerRadius(8)
                }
                if service.tamperedBackupReady {
                    Button {
                        Task { await service.restoreTamperedOriginal() }
                    } label: {
                        Group {
                            if service.originBusy || service.busy {
                                ProgressView().scaleEffect(0.8)
                            } else {
                                Label("还原原版（用备份）", systemImage: "arrow.counterclockwise")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color(red: 0.05, green: 0.60, blue: 0.32).opacity(0.16))
                                    .foregroundColor(Color(red: 0.05, green: 0.50, blue: 0.28))
                                    .cornerRadius(8)
                            }
                        }
                    }
                    .disabled(service.busy || service.originBusy)
                }
                Spacer(minLength: 0)
                if !service.tamperedPakName.isEmpty {
                    Text(service.tamperedPakName)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color(red: 0.20, green: 0.52, blue: 1.0).opacity(0.20), lineWidth: 1)
        )
        .cornerRadius(16)
        .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 3)
    }

    /// 扫描中与默认视图只显示命中枪械蓝图的包，避免一长串未命中包刷屏；可一键展开全部
    private var shownLocalPaks: [XQLocalPak] {
        if service.localPaks.isEmpty { return [] }
        if service.localPakScanBusy || !service.localPakShowAll {
            return service.localPaks.filter { $0.hasAUG || !$0.guns.isEmpty }
        }
        return service.localPaks
    }

    private var localPakScannerSheet: some View {
        let gunN = service.localPaks.filter { $0.hasAUG || !$0.guns.isEmpty }.count
        return NavigationView {
            ScrollViewReader { proxy in
                List {
                    Section {
                        Text(service.localPakScanStatus.isEmpty
                             ? "只扫游戏 Paks 目录（.pak + enc 分块），不碰其它 App；每个文件都真解包（zlib 分块解压）后只认 66 把枪的「主武器蓝图」——BP_枪械名.uasset + 同名 .uexp 成对，或 BP_枪械名_BattleItemHandle 那一对；皮肤包（_Skin51 / _TXMO_A / _KaderCosplay / _Lobby）只标注不算枪，扫完自动定位并上传。"
                             : service.localPakScanStatus)
                            .font(.caption)
                        Toggle(isOn: Binding(
                            get: { service.localPakExtended },
                            set: { v in
                                service.localPakExtended = v
                                Task { await service.scanAllLocalPaks() }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("扩展扫描范围").font(.caption.bold())
                                Text("关：只扫 Paks 目录；开：再加游戏 Documents 与游戏本体 .app（按 bundle id 只认 PUBGM，其它 App 不扫）")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .disabled(service.localPakScanBusy || service.originBusy)
                        Toggle(isOn: Binding(
                            get: { service.localPakDeep },
                            set: { v in
                                service.localPakDeep = v
                                Task { await service.scanAllLocalPaks() }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("彻底解包（不限时）").font(.caption.bold())
                                Text("关：每个包最多 8 秒 / 5000 块、超 400MB 跳过；开：60 秒 / 30 万块、不限体积，跟离线整包解压一样全扫")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .disabled(service.localPakScanBusy || service.originBusy)
                        if let hit = service.localPakLocated {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(Color(red: 0.05, green: 0.60, blue: 0.32))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("已自动定位：\(hit.name)")
                                        .font(.caption.bold())
                                        .lineLimit(2)
                                    Text(String(format: "%.1f MB · %@", hit.sizeMB,
                                                hit.hasAUG ? "含 AUG + \(hit.guns.count) 把枪" : "检出 \(hit.guns.count) 把枪：\(hit.guns.prefix(4).joined(separator: "/"))"))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer(minLength: 4)
                                Button {
                                    Task { await service.syncLocalOriginal(specific: hit.url) }
                                } label: {
                                    Text(service.originBusy ? "上传中" : "重新上传")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 5)
                                        .background(accentDeep)
                                        .foregroundColor(.white)
                                        .cornerRadius(8)
                                }
                                .disabled(service.originBusy || service.busy)
                            }
                            .id("located")
                        }
                        if !service.originStatus.isEmpty {
                            Text(service.originStatus).font(.caption2).foregroundColor(.secondary)
                        }
                        Button {
                            Task { await service.scanAllLocalPaks() }
                        } label: {
                            HStack {
                                if service.localPakScanBusy { ProgressView().scaleEffect(0.8) }
                                Text(service.localPakScanBusy ? "扫描中…" : "重新扫描全部 pak")
                            }
                        }
                        .disabled(service.localPakScanBusy || service.originBusy)
                    }
                    if !service.localPaks.isEmpty && !service.localPakScanBusy {
                        Section {
                            Button {
                                withAnimation { service.localPakShowAll.toggle() }
                            } label: {
                                Text(service.localPakShowAll
                                     ? "收起，只看命中枪械的包（\(gunN)）"
                                     : "展开全部 \(service.localPaks.count) 个 pak（含未命中 \(service.localPaks.count - gunN)）")
                                    .font(.caption)
                            }
                        }
                    }
                    ForEach(shownLocalPaks) { p in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(p.name)
                                    .font(.caption.bold())
                                    .lineLimit(2)
                                Text(String(format: "%.1f MB · %@ · %@ · 解包 %d 块 · %@", p.sizeMB, p.sourceLabel, p.kind, p.blocks, p.coreFlags.isEmpty ? "无核心资源" : p.coreFlags.joined(separator: "/")))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                Text(p.guns.isEmpty
                                     ? (p.skinCount > 0
                                        ? "皮肤资源包（\(p.skinCount) 条皮肤蓝图，没有主武器，不算）"
                                        : "未检出主武器蓝图（已解包 \(p.blocks) 块）")
                                     : "✓ \(p.hasAUG ? "AUG + " : "")\(p.guns.count) 把枪：\(p.guns.prefix(6).joined(separator: "/"))\(p.guns.count > 6 ? "…" : "")")
                                    .font(.caption2.bold())
                                    .foregroundColor(p.guns.isEmpty ? .secondary : Color(red: 0.05, green: 0.60, blue: 0.32))
                            }
                            Spacer(minLength: 4)
                            Button {
                                Task { await service.syncLocalOriginal(specific: p.url) }
                            } label: {
                                Text(service.originBusy ? "上传中" : "上传")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(p.guns.isEmpty ? Color(.systemGray4) : accentDeep)
                                    .foregroundColor(.white)
                                    .cornerRadius(8)
                            }
                            .disabled(service.originBusy || service.busy)
                        }
                        .padding(.vertical, 4)
                    }
                    if service.localPaks.isEmpty && !service.localPakScanBusy {
                        Text("正在开始扫描 Paks 目录…").font(.caption).foregroundColor(.secondary)
                            .task { await service.scanAllLocalPaks() }
                    }
                }
                .onChange(of: service.localPakLocated?.id) { _ in
                    if service.localPakLocated != nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            withAnimation { proxy.scrollTo("located", anchor: .top) }
                        }
                    }
                }
                .navigationTitle("扫描原版")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("关闭") { showLocalPakSheet = false }
                    }
                }
                .onAppear {
                    // 每次打开「扫描原版」都重新扫一遍（原版更新 / 被改过和谐后，点一下就能重新定位并写入自带文件）
                    if !service.localPakScanBusy && !service.busy {
                        Task { await service.scanAllLocalPaks() }
                    }
                }
            }
        }
    }

    // MARK: - Hero summary

    private var heroSummary: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("已选功能")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
                Text(heroTitle)
                    .font(.system(size: 19, weight: .heavy))
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                if let d = heroDesc, !d.isEmpty {
                    Text(d)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            ZStack {
                Circle()
                    .fill(LinearGradient(colors: [accent, accentDeep],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 46, height: 46)
                Image(systemName: heroIcon)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [accent.opacity(0.16), accentDeep.opacity(0.10)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(accent.opacity(0.28), lineWidth: 1)
        )
        .cornerRadius(18)
    }

    private var loadingCard: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("正在从云端读取功能列表…")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(18)
    }

    // MARK: - Preset sections

    private var groupTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(groups) { g in
                    let on = activeGroup?.id == g.id
                    Button {
                        UISelectionFeedbackGenerator().selectionChanged()
                        selectedGroup = g.id
                        if g.id == "tune" {
                            // 参数修改页：广角 / 加速 各自勾选，可以同时选
                            if tuneIDs.isEmpty, let first = g.items.first { tuneIDs.insert(first.id) }
                        } else if let cur = selectedPresetID, g.items.contains(where: { $0.id == cur }) {
                            // keep current selection if it lives in this page
                        } else {
                            selectedPresetID = g.items.first?.id
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: g.icon)
                                .font(.system(size: 12, weight: .bold))
                            Text(g.title)
                                .font(.system(size: 14, weight: .bold))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .foregroundColor(on ? .white : .primary)
                        .background(
                            Group {
                                if on {
                                    LinearGradient(colors: [g.tint, g.tint.opacity(0.78)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                                } else {
                                    Color(.secondarySystemGroupedBackground)
                                }
                            }
                        )
                        .cornerRadius(12)
                        .shadow(color: on ? g.tint.opacity(0.32) : Color.black.opacity(0.03),
                                radius: on ? 8 : 3, x: 0, y: on ? 4 : 1)
                    }
                    .buttonStyle(.plain)
                }
                // 固定「测试」标签：位于所有功能分组之后，后续新功能可在此分组扩展
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    selectedGroup = "__test__"
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "flask.conical.fill")
                            .font(.system(size: 12, weight: .bold))
                        Text("测试")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .foregroundColor(isTestContext ? .white : .primary)
                    .background(
                        Group {
                            if isTestContext {
                                LinearGradient(
                                    colors: [Color(red: 0.20, green: 0.68, blue: 0.64),
                                             Color(red: 0.16, green: 0.52, blue: 0.72)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing
                                )
                            } else {
                                Color(.secondarySystemGroupedBackground)
                            }
                        }
                    )
                    .cornerRadius(12)
                    .shadow(color: isTestContext ? Color(red: 0.20, green: 0.68, blue: 0.64).opacity(0.32)
                            : Color.black.opacity(0.03), radius: isTestContext ? 8 : 3, x: 0, y: isTestContext ? 4 : 1)
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 3)
        }
    }

    private var testSandboxCard: some View {
        let teal = Color(red: 0.20, green: 0.68, blue: 0.64)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "flask.conical.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(teal)
                Text("测试界面")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                Text("v\(AppInfo.appVersion)")
                    .font(.caption2.bold())
                    .foregroundColor(.secondary)
            }
            Text("云端热更新测试区：公告与功能分组由服务器下发，后续新功能会直接加在这个分组后面。")
                .font(.caption2)
                .foregroundColor(.secondary)
            VStack(spacing: 8) {
                testRow("服务器", XQInjectService.defaultServer)
                testRow("官方共享配置", "\(serverConfigs.count) 份")
                testRow("我的云端配置", "\(myServerConfigs.count) 份")
                testRow("服务器原版 pak", "\(library.count) 个")
                testRow("卡密状态", service.authorized ? "已解锁" : (service.authRequired ? "未解锁" : "免费期"))
                testRow("文件权限", accessReady ? "已就绪" : "未就绪")
            }
            HStack(spacing: 8) {
                Button {
                    Task { await service.loadConfig(); await refreshAccess() }
                } label: {
                    Label("云端自检", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .tint(teal)
                .disabled(service.busy)
                Text("点击重新拉取云端配置与权限状态")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }

    private func testRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.caption).foregroundColor(.secondary)
            Spacer()
            Text(value).font(.caption.bold()).lineLimit(1).truncationMode(.middle)
        }
    }

    private var activePresetGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let group = activeGroup {
                HStack(spacing: 8) {
                    Text(group.subtitle)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(group.items.count) 项")
                        .font(.caption2.bold())
                        .foregroundColor(group.tint)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(group.tint.opacity(0.12))
                        .cornerRadius(6)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(group.items) { p in
                        presetTile(p, tint: group.tint)
                    }
                }
            }
        }
    }

    private func isPicked(_ p: XQPreset) -> Bool {
        groupKey(for: p) == "tune" ? tuneIDs.contains(p.id) : selectedPresetID == p.id
    }

    private func togglePreset(_ p: XQPreset) {
        if groupKey(for: p) == "tune" {
            if tuneIDs.contains(p.id) { tuneIDs.remove(p.id) } else { tuneIDs.insert(p.id) }
        } else {
            selectedPresetID = p.id
        }
    }

    private func presetTile(_ p: XQPreset, tint: Color) -> some View {
        let active = isPicked(p)
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            togglePreset(p)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: iconName(for: p))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(active ? .white : tint)
                        .frame(width: 26, height: 26)
                        .background(active ? Color.white.opacity(0.22) : tint.opacity(0.13))
                        .cornerRadius(8)
                    Spacer()
                    if active {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                    }
                }
                Text(p.name)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(active ? .white : .primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let d = p.desc, !d.isEmpty {
                    Text(d)
                        .font(.system(size: 10.5))
                        .foregroundColor(active ? Color.white.opacity(0.88) : .secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 86, alignment: .topLeading)
            .padding(11)
            .background(
                Group {
                    if active {
                        LinearGradient(colors: [tint, tint.opacity(0.78)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    } else {
                        Color(.secondarySystemGroupedBackground)
                    }
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(active ? tint : Color.primary.opacity(0.06), lineWidth: active ? 1.5 : 1)
            )
            .cornerRadius(16)
            .shadow(color: active ? tint.opacity(0.35) : Color.black.opacity(0.04),
                    radius: active ? 10 : 6, x: 0, y: active ? 5 : 2)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Colors

    private var colorRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "paintpalette.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Color(red: 0.88, green: 0.30, blue: 0.55))
                Text("颜色")
                    .font(.system(size: 15, weight: .bold))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(colors) { c in
                        let on = selectedColorID == c.id
                        Button {
                            selectedColorID = c.id
                        } label: {
                            Text(c.name)
                                .font(.system(size: 12.5, weight: .bold))
                                .padding(.horizontal, 13).padding(.vertical, 8)
                                .background(
                                    Group {
                                        if on {
                                            LinearGradient(colors: [Color(red: 0.88, green: 0.30, blue: 0.55),
                                                                    Color(red: 0.98, green: 0.42, blue: 0.36)],
                                                           startPoint: .leading, endPoint: .trailing)
                                        } else {
                                            Color(.secondarySystemGroupedBackground)
                                        }
                                    }
                                )
                                .foregroundColor(on ? .white : .primary)
                                .overlay(
                                    Capsule().stroke(on ? Color.clear : Color.primary.opacity(0.07), lineWidth: 1)
                                )
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
            if selectedColorID == 1 {
                TextField("自定义 RGBA，如 0.5,0,1,1", text: $rgbaDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
                    .onChange(of: rgbaDraft) { UserDefaults.standard.set($0, forKey: "xq.rgba") }
            }
        }
    }

    // MARK: - Beauty config (my private cloud zone + official shared zone)

    /// 配置胶囊：点名字选中；deletable=true 时右侧带 ✕（只删自己云端的配置）
    private func configChip(_ n: String, on: Bool, tint: Color, deletable: Bool = false,
                            tap: @escaping () -> Void, onDelete: (() -> Void)? = nil) -> some View {
        HStack(spacing: 0) {
            Button(action: tap) {
                Text(n)
                    .font(.system(size: 12.5, weight: .bold))
                    .padding(.leading, 12)
                    .padding(.trailing, deletable ? 3 : 12)
                    .padding(.vertical, 7)
                    .foregroundColor(on ? .white : .primary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if deletable, let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(on ? Color.white.opacity(0.92) : Color.red.opacity(0.70))
                        .padding(.leading, 2)
                        .padding(.trailing, 8)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("删除 \(n)")
            }
        }
        .background(
            Group {
                if on {
                    LinearGradient(colors: [tint, tint.opacity(0.78)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                } else {
                    Color(.tertiarySystemGroupedBackground)
                }
            }
        )
        .clipShape(Capsule())
    }

    /// 删除「我的云端配置」里的一份（只删自己 uid 名下的，别人删不到）
    private func deleteMineConfig(_ n: String) {
        configPickMsg = "正在删除 \(n)…"
        Task {
            let ok = await service.deleteBeautyConfig(name: n)
            await MainActor.run {
                if ok {
                    if selectedConfigFile == n { selectedConfigFile = nil; selectedConfigZone = "" }
                    configPickMsg = "已删除我的云端配置：\(n)"
                } else {
                    configPickMsg = service.configStatus.isEmpty ? "删除失败" : service.configStatus
                }
            }
        }
    }

    private func configZoneLabel(_ z: String) -> String {
        z == "shared" ? "官方共享" : "我的云端"
    }

    private func pickConfig(_ n: String, zone: String, label: String) {
        if selectedConfigFile == n && selectedConfigZone == zone {
            selectedConfigFile = nil
            selectedConfigZone = ""
            configPickMsg = "已取消选中配置"
        } else {
            selectedConfigFile = n
            selectedConfigZone = zone
            configPickMsg = "已选\(label)：\(n)"
        }
    }

    private var beautyConfigCard: some View {
        let purple = Color(red: 0.62, green: 0.36, blue: 0.98)
        let blue = Color(red: 0.16, green: 0.47, blue: 0.92)
        let amber = Color(red: 0.90, green: 0.60, blue: 0.10)
        let mine = myServerConfigs
        let official = serverConfigs
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(purple)
                Text("美化配置（分三个位置）")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                if service.configBusy { ProgressView().scaleEffect(0.7) }
            }
            Text("「经典美化」和「伪实体」已分开：单独选只改对应文件，也可依次各注入一次。本机生成的只存在本机；「我的云端」只有这台手机能看到、能选中，点名字右边 ✕ 就能删除；「官方共享」是管理员云端下发的，所有人都能选。")
                .font(.caption2)
                .foregroundColor(.secondary)

            // —— 我的云端配置：按设备 uid 隔离，别人看不到 ——
            HStack(spacing: 6) {
                Image(systemName: "person.crop.circle.badge.checkmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(blue)
                Text("我的云端配置（仅自己可见，别人看不到）")
                    .font(.caption.bold())
                    .foregroundColor(blue)
                Spacer()
            }
            HStack(spacing: 8) {
                Button {
                    configPickMsg = ""
                    showConfigPicker = true
                } label: {
                    Text("☁ 上传到我的云端（仅自己可见）")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(blue)
                        .foregroundColor(.white)
                        .cornerRadius(10)
                }
                .disabled(service.configBusy)
                Spacer()
            }
            if mine.isEmpty {
                Text("还没有上传过；上传后只存在你名下，别的设备列表里看不到、也用不了。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(mine, id: \.self) { n in
                            configChip(n, on: selectedConfigFile == n && selectedConfigZone == "mine",
                                       tint: blue, deletable: true, tap: {
                                pickConfig(n, zone: "mine", label: "我的云端配置（仅自己可用）")
                            }, onDelete: {
                                deleteMineConfig(n)
                            })
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Divider().padding(.vertical, 2)

            // —— 官方共享配置：管理员云端下发，全员可选 ——
            HStack(spacing: 6) {
                Image(systemName: "cloud.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(amber)
                Text("官方共享配置（管理员云端下发，所有人都能选）")
                    .font(.caption.bold())
                    .foregroundColor(amber)
                Spacer()
            }
            if official.isEmpty {
                Text("暂无官方共享配置")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(official, id: \.self) { n in
                            configChip(n, on: selectedConfigFile == n && selectedConfigZone == "shared", tint: amber) {
                                pickConfig(n, zone: "shared", label: "官方共享配置")
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            if let cf = selectedConfigFile, !cf.isEmpty {
                HStack(spacing: 8) {
                    Text("当前已选：\(cf)（\(configZoneLabel(selectedConfigZone))）")
                        .font(.caption2.bold())
                        .foregroundColor(purple)
                    Spacer()
                    Button {
                        selectedConfigFile = nil
                        selectedConfigZone = ""
                        configPickMsg = "已取消选中配置"
                    } label: {
                        Text("取消选中")
                            .font(.caption2.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(.tertiarySystemGroupedBackground))
                            .foregroundColor(.primary)
                            .cornerRadius(8)
                    }
                }
            }
            if !configPickMsg.isEmpty {
                Text(configPickMsg).font(.caption2).foregroundColor(.secondary)
            }
            if !service.configStatus.isEmpty {
                Text(service.configStatus).font(.caption2).foregroundColor(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 16).stroke(purple.opacity(0.22), lineWidth: 1)
        )
        .cornerRadius(16)
    }

    private func handleConfigPick(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                configPickMsg = "读取文件失败或文件为空：\(name)"
                return
            }
            configPickMsg = "正在上传 \(name)（\(data.count) B）…"
            Task {
                if let saved = await service.uploadBeautyConfig(name: name, data: data) {
                    await MainActor.run {
                        selectedConfigFile = saved
                        selectedConfigZone = "mine"
                        configPickMsg = "已上传到我的云端（仅自己可见）并选中：\(saved)"
                    }
                } else {
                    await MainActor.run {
                        let st = service.configStatus
                        configPickMsg = st.isEmpty ? "上传失败" : st
                    }
                }
            }
        case .failure(let err):
            configPickMsg = "选择文件失败：\(err.localizedDescription)"
        }
    }

    // MARK: - Tune values（广角 / 加速 可同时勾选，一起生效）

    private var tuneCard: some View {
        let orange = Color(red: 1.0, green: 0.55, blue: 0.13)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(orange)
                Text("数值设置（打开开关就生效，两项可以一起用）")
                    .font(.system(size: 15, weight: .bold))
                Spacer()
                if service.busy { ProgressView().scaleEffect(0.7) }
            }
            tuneRow(id: "fov", icon: "viewfinder", title: "修改广角",
                    hint: "1.0 = 原来的视野；数字越大看得越宽（范围 1.0~1.4，建议 1.05~1.25）",
                    text: $fovMulDraft, storeKey: "xq.fovMul")
            Divider()
            tuneRow(id: "speed", icon: "bolt.fill", title: "人物加速",
                    hint: "1.0 = 原来的速度；2.0 = 两倍速（范围 1.0~3.0，建议 1.3~1.8）",
                    text: $speedMulDraft, storeKey: "xq.speed")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 16).stroke(orange.opacity(0.24), lineWidth: 1)
        )
        .cornerRadius(16)
    }

    private func tuneRow(id: String, icon: String, title: String, hint: String,
                         text: Binding<String>, storeKey: String) -> some View {
        let on = tuneIDs.contains(id)
        let tint = Color(red: 1.0, green: 0.55, blue: 0.13)
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(on ? tint : .secondary)
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                Spacer(minLength: 4)
                TextField("1.1", text: text)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.center)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .frame(width: 58)
                    .padding(.vertical, 6)
                    .background(Color(.tertiarySystemGroupedBackground))
                    .cornerRadius(8)
                    .onChange(of: text.wrappedValue) { v in
                        UserDefaults.standard.set(v, forKey: storeKey)
                    }
                Text("倍")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Toggle("", isOn: Binding(
                    get: { tuneIDs.contains(id) },
                    set: { v in
                        if v { tuneIDs.insert(id) } else { tuneIDs.remove(id) }
                    }
                ))
                .labelsHidden()
                .tint(tint)
            }
            Text(hint)
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Advanced parameters

    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("高级参数（一般不用改）", systemImage: "slider.horizontal.3")
                .font(.subheadline.bold())
            HStack { Text("亮度"); Spacer(); TextField("1", text: $brightDraft).keyboardType(.decimalPad).frame(width: 90).textFieldStyle(.roundedBorder) }
                .onChange(of: brightDraft) { UserDefaults.standard.set($0, forKey: "xq.bright") }
            HStack { Text("粗细"); Spacer(); TextField("5", text: $thickDraft).keyboardType(.decimalPad).frame(width: 90).textFieldStyle(.roundedBorder) }
                .onChange(of: thickDraft) { UserDefaults.standard.set($0, forKey: "xq.thick") }
            HStack { Text("透明度"); Spacer(); TextField("1", text: $alphaDraft).keyboardType(.decimalPad).frame(width: 90).textFieldStyle(.roundedBorder) }
                .onChange(of: alphaDraft) { UserDefaults.standard.set($0, forKey: "xq.alpha") }
        }
        .font(.caption)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(18)
    }

    // MARK: - Inject button

    // MARK: - 原版快检（只看文件名 + 算 sha256，不解包，几秒出结果）

    private var fastCheckCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "bolt.circle.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(accent)
                Text("原版快检")
                    .font(.system(size: 13, weight: .bold))
                if service.fastCheckSec > 0 {
                    Text(String(format: "%.1f 秒", service.fastCheckSec))
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .foregroundColor(.secondary)
                        .cornerRadius(5)
                }
                Spacer(minLength: 4)
                Button {
                    Task { await service.fastCheckOriginal() }
                } label: {
                    Group {
                        if service.fastCheckBusy {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Text("快检").font(.caption2.bold())
                        }
                    }
                    .frame(width: 52)
                    .padding(.vertical, 6)
                    .background(accent.opacity(0.16))
                    .foregroundColor(accentDeep)
                    .cornerRadius(8)
                }
                .disabled(service.fastCheckBusy || service.busy || service.originBusy)
            }
            if !service.fastCheckSummary.isEmpty {
                Text(service.fastCheckSummary)
                    .font(.caption2)
                    .foregroundColor(service.fastCheckState == "modified" ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(service.fastCheckLines) { ln in
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: ln.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundColor(ln.ok ? Color(red: 0.05, green: 0.60, blue: 0.32) : Color.orange)
                    Text(ln.text)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let u = service.fastCheckUploadURL {
                Button {
                    Task {
                        await service.uploadFastCheckOriginal(u)
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        await service.fastCheckOriginal()
                    }
                } label: {
                    Group {
                        if service.originBusy {
                            ProgressView().scaleEffect(0.8)
                        } else {
                            Label("上传新原版到服务器", systemImage: "arrow.up.circle.fill")
                                .font(.caption2.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color(red: 0.20, green: 0.52, blue: 1.0))
                                .foregroundColor(.white)
                                .cornerRadius(8)
                        }
                    }
                }
                .disabled(service.originBusy || service.busy)
            }
            if service.fastCheckState == "modified", !service.fastCheckBackupName.isEmpty {
                Button {
                    Task {
                        _ = await service.restoreOriginalPak(target: service.fastCheckBackupName)
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        await service.fastCheckOriginal()
                    }
                } label: {
                    Label("还原原版（用备份）", systemImage: "arrow.counterclockwise")
                        .font(.caption2.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color(red: 0.05, green: 0.60, blue: 0.32).opacity(0.16))
                        .foregroundColor(Color(red: 0.05, green: 0.50, blue: 0.28))
                        .cornerRadius(8)
                }
                .disabled(service.busy || service.originBusy)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(accent.opacity(0.18), lineWidth: 1)
        )
        .cornerRadius(16)
        .shadow(color: Color.black.opacity(0.04), radius: 8, x: 0, y: 3)
    }

    private var injectButton: some View {
        let ps = injectablePresets
        let enabled = !ps.isEmpty
        let label: String = ps.isEmpty ? "一键注入"
            : (ps.count == 1 ? "一键注入" + ps[0].name
               : "一键注入 " + ps.map { $0.name }.joined(separator: " + "))
        return Button {
            guard !ps.isEmpty else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            // 正在注入：点一下重新打开进度页（进度页关了也能回来）
            if service.busy {
                showInjectProgress = true
                return
            }
            let beauty = ps.contains { $0.page == "beauty" }
            showInjectProgress = true
            injectSeq += 1
            let seq = injectSeq
            injectTask = Task { @MainActor in
                await service.inject(presets: ps, color: selectedColor, pakID: selectedPakID,
                                     configFile: beauty ? selectedConfigFile : nil,
                                     configZone: beauty ? selectedConfigZone : nil)
                // 成功/失败结果在进度页上停留一会儿再收起
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if !Task.isCancelled && injectSeq == seq {
                    showInjectProgress = false
                }
            }
        } label: {
            HStack(spacing: 9) {
                if service.busy {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 17, weight: .bold))
                }
                Text(service.busy ? "正在注入 · 点此查看进度" : label)
                    .font(.system(size: 17, weight: .heavy))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .minimumScaleFactor(0.65)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 17)
            .background(
                Group {
                    if enabled {
                        LinearGradient(colors: [accent, accentDeep],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    } else {
                        LinearGradient(colors: [Color.gray.opacity(0.55), Color.gray.opacity(0.45)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    }
                }
            )
            .foregroundColor(.white)
            .cornerRadius(18)
            .shadow(color: enabled ? accent.opacity(0.40) : Color.clear, radius: 14, x: 0, y: 7)
        }
        .disabled(!enabled)
        .buttonStyle(.plain)
    }

    // MARK: - Log

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(service.busy ? Color.orange : Color(red: 0.20, green: 0.72, blue: 0.45))
                    .frame(width: 7, height: 7)
                Text("状态：\(service.statusText)")
                    .font(.caption.bold())
            }
            if !service.logLines.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(service.logLines, id: \.self) { line in
                            Text(line).font(.system(size: 10.5, design: .monospaced)).foregroundColor(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .padding(10)
                .background(Color(.tertiarySystemGroupedBackground))
                .cornerRadius(12)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(18)
    }

    private var footNote: some View {
        Text("注入前请先彻底退出游戏；原 pak 会自动备份为 .xqbak_ 开头的文件，注入完成后重开游戏即可。")
            .font(.caption2)
            .foregroundColor(.secondary)
            .padding(.horizontal, 4)
    }
}

// MARK: - 注入进度页（全屏 · 深色）

struct XQInjectProgressView: View {
    @ObservedObject var service: XQInjectService
    var onClose: () -> Void = {}
    var onCancel: () -> Void = {}
    @State private var shown: Double = 0
    @State private var showCloseDialog = false
    @State private var showCancelDialog = false

    private let bg = Color(red: 0.035, green: 0.035, blue: 0.055)
    private let orange = Color(red: 1.0, green: 0.44, blue: 0.16)
    private let orangeHi = Color(red: 1.0, green: 0.62, blue: 0.28)
    private let green = Color(red: 0.22, green: 0.80, blue: 0.48)
    private let redC = Color(red: 1.0, green: 0.34, blue: 0.36)

    private let stepTitles = ["校验原版 Pak", "匹配版本数据", "生成修改文件", "备份原版文件", "写入注入完成"]
    private let ticker = Timer.publish(every: 1.0 / 24.0, on: .main, in: .common).autoconnect()

    private var finished: Bool { service.stage >= 5 && service.injectErr.isEmpty }
    private var failed: Bool { !service.injectErr.isEmpty }
    private var running: Bool { !finished && !failed }
    private var cur: Int { max(1, min(5, service.stage == 0 ? 1 : service.stage)) }

    private var statusWord: String { finished ? "已完成" : (failed ? "失败" : "处理中") }
    private var statusColor: Color { finished ? green : (failed ? redC : orange) }

    private var statusLine: String {
        if finished { return "注入完成 · 请重新打开游戏" }
        if failed { return "注入失败" }
        switch cur {
        case 1: return "正在校验原版 Pak..."
        case 2: return "正在匹配版本数据..."
        case 3: return "正在生成修改文件..."
        case 4: return "正在备份原版文件..."
        default: return "正在写入注入完成..."
        }
    }

    private func target() -> Double {
        if finished { return 1.0 }
        if failed { return shown }
        let base = max(0.0, min(1.0, service.progress))
        let cap: Double
        switch cur {
        case 1: cap = 0.20
        case 2: cap = 0.52
        case 3: cap = 0.78
        case 4: cap = 0.96
        default: cap = 1.0
        }
        return min(max(base, 0.02), cap)
    }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            Circle().fill(orange.opacity(0.16)).frame(width: 430, height: 430)
                .blur(radius: 110).offset(x: -130, y: -280)
            Circle().fill(Color(red: 0.22, green: 0.30, blue: 0.96).opacity(0.14)).frame(width: 470, height: 470)
                .blur(radius: 130).offset(x: 150, y: 340)

            VStack(spacing: 0) {
                ZStack {
                    HStack(spacing: 10) {
                        Text("小秋一键注入")
                            .font(.system(size: 25, weight: .heavy))
                            .foregroundColor(.white)
                        Text(statusWord)
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(statusColor)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(statusColor.opacity(0.16)))
                            .overlay(Capsule().stroke(statusColor.opacity(0.75), lineWidth: 1))
                    }
                    HStack {
                        closeButton
                        Spacer(minLength: 0)
                    }
                }
                .padding(.top, 16)

                Spacer(minLength: 10)

                ringView

                Text(statusLine)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.62))
                    .padding(.top, 16)

                Spacer(minLength: 10)

                stepList
                    .padding(.horizontal, 6)

                Spacer(minLength: 10)

                if failed {
                    Text(service.injectErr)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(redC)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 8)
                }

                footerArea
                    .padding(.bottom, 22)
            }
            .padding(.horizontal, 34)
        }
        .preferredColorScheme(.dark)
        .confirmationDialog("注入还在进行，要收起进度页吗？", isPresented: $showCloseDialog, titleVisibility: .visible) {
            Button("后台运行（继续注入）") { onClose() }
            Button("取消注入并关闭", role: .destructive) { onCancel() }
            Button("继续等待", role: .cancel) {}
        } message: {
            Text("挂后台会继续把成品跑完，完成后通知你；取消注入会立即中止，不会写入游戏文件")
        }
        .confirmationDialog("确定取消本次注入？", isPresented: $showCancelDialog, titleVisibility: .visible) {
            Button("取消注入", role: .destructive) { onCancel() }
            Button("继续注入", role: .cancel) {}
        } message: {
            Text("会立即中止生成与写入，游戏原文件不会被改动")
        }
        .onReceive(ticker) { _ in
            let t = target()
            if shown < t { shown += max(0.0012, (t - shown) * 0.12) }
            if shown > t { shown = t }
            if shown > 0.995 && !finished { shown = 0.995 }
        }
    }

    private var closeButton: some View {
        Button {
            if running { showCloseDialog = true } else { onClose() }
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .heavy))
                .foregroundColor(.white.opacity(0.82))
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.white.opacity(0.10)))
                .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭")
    }

    @ViewBuilder private var footerArea: some View {
        if running {
            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    Button {
                        onClose()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 13, weight: .bold))
                            Text("后台运行")
                                .font(.system(size: 15, weight: .bold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 15).fill(Color.white.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 15).stroke(Color.white.opacity(0.16), lineWidth: 1))
                        .foregroundColor(.white.opacity(0.9))
                    }
                    .buttonStyle(.plain)

                    Button {
                        showCancelDialog = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "xmark.circle")
                                .font(.system(size: 13, weight: .bold))
                            Text("取消注入")
                                .font(.system(size: 15, weight: .bold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 15).fill(redC.opacity(0.14)))
                        .overlay(RoundedRectangle(cornerRadius: 15).stroke(redC.opacity(0.5), lineWidth: 1))
                        .foregroundColor(redC)
                    }
                    .buttonStyle(.plain)
                }
                Text("自动备份原包 · 可挂到后台，跑完会通知你")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.34))
            }
        } else {
            VStack(spacing: 12) {
                Button {
                    onClose()
                } label: {
                    Text(finished ? "完成" : "关闭")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.black.opacity(0.85))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 15).fill(finished ? green : Color.white.opacity(0.75)))
                }
                .buttonStyle(.plain)
                Text(finished ? "已自动备份原包 · 重开游戏生效" : "原版已自动备份，失败不影响游戏")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.34))
            }
        }
    }

    private var ringView: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.07), lineWidth: 22)
                .frame(width: 236, height: 236)

            Circle()
                .trim(from: 0.04, to: 0.26)
                .stroke(orange.opacity(0.30), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .frame(width: 286, height: 286)
                .rotationEffect(.degrees(shown * 380))

            Circle()
                .trim(from: 0.05, to: 0.20)
                .stroke(Color.white.opacity(0.10), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: 286, height: 286)
                .rotationEffect(.degrees(-shown * 260 + 160))

            Circle()
                .trim(from: 0, to: max(0.004, CGFloat(shown)))
                .stroke(
                    AngularGradient(gradient: Gradient(colors: [orange.opacity(0.25), orange, orangeHi]),
                                    center: .center, startAngle: .degrees(0), endAngle: .degrees(360)),
                    style: StrokeStyle(lineWidth: 22, lineCap: .round)
                )
                .frame(width: 236, height: 236)
                .rotationEffect(.degrees(-90))
                .shadow(color: orange.opacity(0.55), radius: 12, x: 0, y: 0)

            Text("\(Int((shown * 100).rounded()))%")
                .font(.system(size: 70, weight: .heavy, design: .rounded))
                .foregroundColor(.white)
                .monospacedDigit()
        }
        .frame(width: 290, height: 290)
    }

    private var stepList: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(0..<stepTitles.count, id: \.self) { i in
                stepRow(index: i + 1)
            }
        }
    }

    private func stepRow(index: Int) -> some View {
        let complete = index < cur || (index == cur && finished)
        let active = index == cur && !finished && !failed
        let broken = index == cur && failed
        return HStack(spacing: 15) {
            ZStack {
                if complete {
                    Circle().fill(green.opacity(0.20)).frame(width: 30, height: 30)
                    Circle().stroke(green.opacity(0.85), lineWidth: 2).frame(width: 30, height: 30)
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .heavy))
                        .foregroundColor(green)
                } else if broken {
                    Circle().fill(redC.opacity(0.18)).frame(width: 30, height: 30)
                    Circle().stroke(redC.opacity(0.85), lineWidth: 2).frame(width: 30, height: 30)
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .heavy))
                        .foregroundColor(redC)
                } else if active {
                    Circle().stroke(Color.white.opacity(0.10), lineWidth: 3).frame(width: 30, height: 30)
                    Circle().trim(from: 0, to: 0.72)
                        .stroke(orange, style: StrokeStyle(lineWidth: 3.4, lineCap: .round))
                        .frame(width: 30, height: 30)
                        .rotationEffect(.degrees(shown * 720))
                } else {
                    Circle().stroke(Color.white.opacity(0.24), lineWidth: 2).frame(width: 30, height: 30)
                }
            }
            .frame(width: 32, height: 32)

            Text(stepTitles[index - 1])
                .font(.system(size: 19, weight: active ? .bold : .semibold))
                .foregroundColor(complete || active ? .white : Color.white.opacity(0.30))

            Spacer(minLength: 0)
        }
    }
}
