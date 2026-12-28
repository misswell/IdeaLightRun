import SwiftUI
import AppKit
import IdeaLightRunCore

/// §66: 退出时默认 Stop services and quit。
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 更新移交触发的退出：更新面板里已说明会停掉服务，`applicationShouldTerminate`
    /// 不再弹退出确认，直接走 §66 收尾。
    static var isTerminatingForInstallation = false

    /// 关掉最后一个窗口后进程仍然活着（窗口只是没了，App 没退），此时点 Dock 图标
    /// 默认只做「激活」，SwiftUI 不会重建窗口——看上去就是「点了没反应」。
    /// 这里补上：没有可见窗口时走 SwiftUI 自己注册的 New Window 菜单项，
    /// 和按 ⌘N 完全同一条路径，因此带回来的窗口状态与手动新开的一致。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        sender.activate(ignoringOtherApps: true)
        // 窗口只是被最小化：交给 AppKit 恢复原窗口，另开一个等于凭空多一份界面
        if sender.windows.contains(where: { $0.isMiniaturized }) { return true }
        return performNewWindowCommand(sender) ? false : true
    }

    private func performNewWindowCommand(_ sender: NSApplication) -> Bool {
        for top in sender.mainMenu?.items ?? [] {
            guard let submenu = top.submenu else { continue }
            for (index, item) in submenu.items.enumerated() {
                guard item.action != nil,
                      item.keyEquivalent == "n",
                      item.keyEquivalentModifierMask.contains(.command) else { continue }
                submenu.performActionForItem(at: index)
                return true
            }
        }
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.isTerminatingForInstallation {
            AppStore.shared.stopActiveWork()
            return .terminateNow
        }
        let services = AppStore.shared.activeSessionCount
        let builds = AppStore.shared.activeBuildCount
        guard services > 0 || builds > 0 else {
            return .terminateNow
        }
        return Self.confirmTerminate(services: services, builds: builds)
    }

    /// 有任务在跑时的退出确认。runModal 同步拿结果，不需要 terminateLater/reply 簿记。
    /// 更新移交路径不进这里：面板里已说明会停服务，而且更新助手只等本进程 60s。
    @MainActor
    private static func confirmTerminate(services: Int, builds: Int) -> NSApplication.TerminateReply {
        var subjects: [String] = []
        if services > 0 { subjects.append("\(services) 个运行中的服务") }
        if builds > 0 { subjects.append("\(builds) 个进行中的构建") }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "退出前还有任务未结束"
        alert.informativeText = "当前有 \(subjects.joined(separator: "、"))，退出会一并结束这些子进程。"
            + "「停止并退出」先正常终止（SIGTERM），最多等 2 秒再强制结束；「强制结束」立即杀掉，可能丢失未落盘的输出。"
        alert.addButton(withTitle: "停止并退出")
        alert.addButton(withTitle: "强制结束")
        alert.addButton(withTitle: "取消")
        alert.buttons[2].keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            AppStore.shared.stopActiveWork()
            return .terminateNow
        case .alertSecondButtonReturn:
            AppStore.shared.forceKillAllWork()
            return .terminateNow
        default:
            return .terminateCancel
        }
    }

    /// 在线更新移交后的退出：走一次正常的 terminate，让 §66 的收尾照常在
    /// `applicationShouldTerminate` 里跑；但它可能被静默吞掉（见
    /// `SoftwareUpdater.quitAfterHandoff`），而更新助手只等本进程 60s，
    /// 超时就不替换了。所以 terminate 一旦返回，自己收尾后强制退——
    /// 不允许留下「助手在等、进程却活着」的僵死状态。
    @MainActor static func terminateForInstallation() {
        isTerminatingForInstallation = true
        NSApp.terminate(nil)
        AppStore.shared.stopActiveWork()
        exit(0)
    }
}

@main
struct IdeaLightRunApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("IdeaLightRun") {
            RootView()
        }
        .windowToolbarStyle(.unified)
        .commands {
            BuildCommands()
            UpdateCommands()
        }
    }
}

/// IDEA 的 Build 菜单：Build Project（⌘F9）/ Rebuild Project（⇧⌘F9）+ Maven clean。
/// 菜单项不做置灰——不可用时点了要给原因（弹窗），而不是让人猜为什么不能点。
struct BuildCommands: Commands {
    /// AppKit 用私有码点表示功能键：F9 = 0xF70C。
    private static let f9 = KeyEquivalent(Character(UnicodeScalar(0xF70C)!))

    var body: some Commands {
        CommandMenu("构建") {
            Button("构建项目") { AppStore.fromMenu { $0.build(kind: .build) } }
                .keyboardShortcut(Self.f9, modifiers: .command)
            Button("重新构建项目") { AppStore.fromMenu { $0.build(kind: .rebuild) } }
                .keyboardShortcut(Self.f9, modifiers: [.command, .shift])
            Button("清理项目") { AppStore.fromMenu { $0.build(kind: .clean) } }
            Divider()
            Button("停止构建") { AppStore.fromMenu { $0.stopBuild() } }
            Button("强制结束构建") { AppStore.fromMenu { $0.forceKillBuild() } }
        }
    }
}

struct RootView: View {
    @ObservedObject private var store = AppStore.shared
    /// 移除确认的说明文字：有服务在跑时必须讲清会被一并停掉，
    /// 否则用户以为只是从列表里删掉一行。
    private var removalMessage: String {
        guard let project = store.projectPendingRemoval else { return "" }
        let running = store.sessions.values.filter { $0.projectPath == project.id && !$0.state.isTerminal }
        var text = "把「\(project.name)」从列表移除？\n\n这只会移除本应用里的项目记录，不会删除磁盘上的项目文件。"
        if !running.isEmpty {
            text += "\n\n该项目有 \(running.count) 个服务正在运行，移除会一并停止它们。"
        }
        return text
    }

    @State private var showImporter = false

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store, showImporter: $showImporter)
                // 项目列表是导航入口，必须保留最小宽度；不能让右栏内容
                // 在窄窗口下把整列挤到折叠/空白状态。
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
        } content: {
            ConfigurationListView(store: store)
                // 中栏留出「配置名 + 状态」都放得下的最小宽度：压到更窄时
                // 状态会被挤成 "R"、配置名从左侧被裁（§51）。
                .navigationSplitViewColumnWidth(min: 360, ideal: 460)
        } detail: {
            ConfigurationDetailView(store: store)
                // 顶栏操作行（Run/Stop/Restart/热更新）与标签页选择器、控制台工具条
                // 的最小宽度约 570；低于它会向右溢出被窗口裁掉。
                .navigationSplitViewColumnWidth(min: 580, ideal: 680)
        }
        // 窗口最小宽度必须盖住三栏最小宽度之和（190 + 360 + 580 + 分隔线），
        // 否则 NavigationSplitView 会把左栏压到 190 以下，列表左侧的图标和
        // 项目名开头被裁掉。
        .frame(minWidth: 1140, minHeight: 620)
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                store.addProject(url: url)
            }
        }
        .alert(
            "IdeaLightRun",
            isPresented: Binding(
                get: { store.alertMessage != nil },
                set: { if !$0 { store.alertMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(store.alertMessage ?? "")
        }
        .alert(
            "移除项目",
            isPresented: Binding(
                get: { store.projectPendingRemoval != nil },
                set: { if !$0 { store.projectPendingRemoval = nil } }
            )
        ) {
            Button("移除", role: .destructive) {
                if let project = store.projectPendingRemoval {
                    store.removeProject(id: project.id)
                }
                store.projectPendingRemoval = nil
            }
            Button("取消", role: .cancel) { store.projectPendingRemoval = nil }
        } message: {
            Text(removalMessage)
        }
        .sheet(
            isPresented: Binding(
                get: { store.updater.isPresented },
                set: { store.updater.isPresented = $0 }
            ),
            onDismiss: { store.updater.updateSheetDidDismiss() }
        ) {
            UpdateSheet(updater: store.updater, activeSessionCount: store.activeSessionCount)
        }
    }
}

// MARK: - 侧栏：项目列表（§50 第一栏）

/// 侧栏状态点：把 AppStore 的汇总活动翻译成颜色。
/// 颜色由 SwiftUI 层决定，AppStore 只负责汇总语义（不引 SwiftUI）。
extension AppStore.ProjectActivity {
    var presentation: (color: Color, title: String)? {
        switch self {
        case .none: return nil
        case .running: return (.green, "有服务正在运行")
        case .busy: return (.orange, "正在编译或启动")
        case .failed: return (.red, "最近一次运行失败")
        }
    }
}

struct SidebarView: View {
    @ObservedObject var store: AppStore
    @Binding var showImporter: Bool

    var body: some View {
        List(selection: $store.selectedProjectID) {
            Section("项目") {
                ForEach(store.projects) { project in
                    HStack(spacing: 8) {
                        // 有活动就把文件夹换成状态点：左栏是扫视用的，
                        // 「哪个项目在跑、哪个出过事」要一眼可见（§50）。
                        // 图标固定在 16pt 槽里且不参与压缩：左栏压到最小宽度时
                        // 只允许项目名截断，图标必须留在视野里。
                        Group {
                            if let activity = store.activity(forProject: project.id).presentation {
                                Circle()
                                    .fill(activity.color)
                                    .frame(width: 8, height: 8)
                                    .help(activity.title)
                            } else {
                                Image(systemName: "folder")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 16)
                        .fixedSize()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(project.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(project.name)
                            subtitle(for: project)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .tag(project.id)
                    .contextMenu {
                        Button("构建项目") { store.build(projectID: project.id, kind: .build) }
                            .disabled(!project.hasBuildSystem)
                        Button("重新构建项目") { store.build(projectID: project.id, kind: .rebuild) }
                            .disabled(!project.hasBuildSystem)
                        Button("清理项目") { store.build(projectID: project.id, kind: .clean) }
                            .disabled(!project.hasBuildSystem)
                        if store.builds[project.id]?.phase.isBusy == true {
                            Button("停止构建", role: .destructive) { store.stopBuild(projectID: project.id) }
                        }
                        Divider()
                        Button("重新扫描") { store.rescan(entryID: project.id) }
                        Divider()
                        Button("移除", role: .destructive) { store.projectPendingRemoval = project }
                    }
                }
                .onMove { source, destination in
                    store.moveProjects(fromOffsets: source, toOffset: destination)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                Button {
                    showImporter = true
                } label: {
                    Label("添加项目", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                Spacer()
            }
            .padding(.vertical, 8)
            .background(.bar)
        }
        .overlay {
            if store.projects.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "square.and.arrow.down.on.square")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text("拖入项目文件夹，或点击下方“添加项目”")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            store.addProject(url: url)
            return true
        }
    }

    @ViewBuilder
    private func subtitle(for project: ProjectEntry) -> some View {
        if project.isScanning {
            Text("扫描中…").font(.caption2)
        } else if let count = project.result?.configurations.count {
            Text(count == 0 ? "命令行可用" : "\(count) 个配置").font(.caption2)
        } else if project.errorText != nil {
            Text("扫描失败").font(.caption2).foregroundStyle(.red)
        } else {
            Text("待扫描").font(.caption2)
        }
    }
}

// MARK: - 中栏：配置列表（§50/§51）

struct ConfigurationListView: View {
    @ObservedObject var store: AppStore

    var body: some View {
        Group {
            if let project = store.selectedProject {
                VStack(spacing: 0) {
                    ProjectSummaryView(store: store, project: project)
                    Divider()
                    configList(project: project)
                }
                .toolbar {
                    ToolbarItemGroup {
                        Button {
                            store.rescan(entryID: project.id)
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .help("重新扫描")
                        .disabled(project.isScanning)

                        OpenWithMenu(projectURL: project.url)

                        Button(role: .destructive) {
                            store.projectPendingRemoval = project
                        } label: {
                            Image(systemName: "trash")
                        }
                        .help("移除项目")
                    }
                }
            } else {
                Text("选择一个项目")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func configList(project: ProjectEntry) -> some View {
        if let result = project.result {
            VStack(spacing: 0) {
                if !result.diagnostics.isEmpty {
                    ScanDiagnosticsBanner(diagnostics: result.diagnostics)
                    Divider()
                }
                if result.configurations.isEmpty {
                    emptyState(
                        icon: "tray",
                        text: "未发现 Run Configuration\n可在右侧切换命令行模式，输入命令启动（Java 与非 Java 项目都支持）"
                    )
                } else {
                    List(selection: $store.selectedConfigurationKey) {
                        ForEach(result.configurations) { config in
                            let model = store.displaySession(projectID: project.id, configKey: config.uniqueKey)
                            ConfigurationRow(
                                config: config,
                                readiness: store.capability(for: config, projectID: project.id).readiness,
                                runtimeState: model?.state,
                                ports: model?.listeningPorts ?? [],
                                instanceCount: store.activeSessions(projectID: project.id, configKey: config.uniqueKey).count
                            )
                            .tag(config.uniqueKey)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: true))
                    .contextMenu(forSelectionType: String.self) { keys in
                        if let key = keys.first {
                            // 可用性跟随运行态，避免点了没反应的菜单项
                            let model = store.displaySession(projectID: project.id, configKey: key)
                            let config = project.result?.configurations.first { $0.uniqueKey == key }
                            let launchable = config.map { store.canLaunch(projectID: project.id, config: $0) } ?? false
                            Button("运行 ▶") { store.run(configKey: key, projectID: project.id) }
                                .disabled(!launchable)
                            Button("重启 ↻") { store.restart(configKey: key, projectID: project.id) }
                                .disabled(model.map { $0.isBuilding || $0.state == .stopping } ?? false)
                            Button("停止 ■", role: .destructive) { store.stop(configKey: key, projectID: project.id) }
                                .disabled(model.map { !$0.state.isActive || $0.state == .stopping } ?? true)
                        }
                    } primaryAction: { keys in
                        if let key = keys.first {
                            store.selectedConfigurationKey = key
                        }
                    }
                }
            }
        } else if project.isScanning {
            VStack(spacing: 10) {
                ProgressView()
                Text("扫描中…").foregroundStyle(.secondary)
            }
        } else if let error = project.errorText {
            emptyState(icon: "exclamationmark.triangle", text: error)
        } else {
            emptyState(icon: "tray", text: "待扫描")
        }
    }

    private func emptyState(icon: String, text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 扫描诊断条：默认收起，展开后给出文件路径与「在访达中显示」。
/// 读不出来的配置文件不能让用户以为项目里本来就没有配置。
private struct ScanDiagnosticsBanner: View {
    let diagnostics: [ScanDiagnostic]
    @State private var expanded = false

    private var hasProblems: Bool {
        diagnostics.contains { $0.severity != .info }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: hasProblems ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .foregroundStyle(hasProblems ? Color.yellow : Color.gray)
                    Text("扫描诊断 · \(scanDiagnosticSummary(diagnostics))")
                        .font(.callout)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                ForEach(diagnostics) { diagnostic in
                    ScanDiagnosticRow(diagnostic: diagnostic)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background((hasProblems ? Color.yellow : Color.gray).opacity(0.10))
    }
}

/// 诊断行同时服务列表上方横幅与信息页：文件、原因、建议必须一起出现。
private struct ScanDiagnosticRow: View {
    let diagnostic: ScanDiagnostic

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(diagnostic.message)
                    .font(.caption)
                if let remediation = diagnostic.remediation, !remediation.isEmpty {
                    Text("建议：\(remediation)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(diagnostic.file.path)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            Button("显示") {
                NSWorkspace.shared.activateFileViewerSelecting([diagnostic.file])
            }
            .buttonStyle(.link)
            .font(.caption)
        }
    }

    private var iconName: String {
        switch diagnostic.severity {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var iconColor: Color {
        switch diagnostic.severity {
        case .error: return .red
        case .warning: return .yellow
        case .info: return .gray
        }
    }
}

private func scanDiagnosticSummary(_ diagnostics: [ScanDiagnostic]) -> String {
    let errors = diagnostics.filter { $0.severity == .error }.count
    let warnings = diagnostics.filter { $0.severity == .warning }.count
    let infos = diagnostics.filter { $0.severity == .info }.count
    var parts = ["\(diagnostics.count) 条"]
    if errors > 0 { parts.append("错误 \(errors)") }
    if warnings > 0 { parts.append("警告 \(warnings)") }
    if infos > 0 { parts.append("提示 \(infos)") }
    return parts.joined(separator: " · ")
}

struct ProjectSummaryView: View {
    @ObservedObject var store: AppStore
    let project: ProjectEntry

    /// 中栏可拖到 360pt 宽，摘要芯片与三个构建按钮不可能同时保持理想宽度。
    /// 按可用宽度依次退到更紧凑的一档；最窄的一档只留图标和悬浮说明，
    /// 而不是让按钮文字被压成「…」。
    private enum ActionDensity {
        case iconAndTitle
        case title
        case iconOnly
    }

    var body: some View {
        // 两行布局：信息芯片 + 构建按钮一行，git 分支/拉取独占一行。
        // git 的加载状态（进度圈 + 长错误信息）不再挤占信息行，高度也恒定。
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                summaryRow(jdkDetail: true, actionDensity: .iconAndTitle)
                summaryRow(jdkDetail: true, actionDensity: .title)
                summaryRow(jdkDetail: false, actionDensity: .title)
                summaryRow(jdkDetail: false, actionDensity: .iconOnly)
            }
            // .id 让切换项目时重建模型，重新读新项目的分支
            GitControls(project: project)
                .id(project.id)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func summaryRow(jdkDetail: Bool, actionDensity: ActionDensity) -> some View {
        HStack(spacing: 8) {
            summaryChips(jdkDetail: jdkDetail)
            Spacer(minLength: 6)
            buildControls(density: actionDensity)
        }
    }

    private func summaryChips(jdkDetail: Bool) -> some View {
        HStack(spacing: 8) {
            chip(icon: "wrench.and.screwdriver", text: buildSystemText, help: "构建系统：\(buildSystemText)")
            if let jdk = project.projectJDK?.installation {
                let shortText = "JDK \(jdk.majorVersion.map(String.init) ?? "?")"
                let fullText = "\(shortText) · \(jdk.displayName ?? jdk.home.lastPathComponent)"
                chip(icon: "cpu", text: jdkDetail ? fullText : shortText, help: "项目 JDK：\(fullText)")
            }
            if let result = project.result {
                let text = "\(result.modules.count) 模块"
                chip(icon: "square.stack.3d.up", text: text, help: "项目包含 \(result.modules.count) 个模块")
            }
        }
    }

    /// IDEA 的 Build Project / Rebuild Project 与 Maven clean：项目级、作用于整个 reactor。
    private func buildControls(density: ActionDensity) -> some View {
        let build = store.builds[project.id]
        let busy = build?.phase.isBusy ?? false
        let buildSystemReady = project.hasBuildSystem
        let unavailableHint = "项目根未找到 Maven 或 Gradle 构建文件"

        return HStack(spacing: 6) {
            if busy {
                ProgressView()
                    .controlSize(.small)
                Text(build?.statusText ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(build?.statusText ?? "")
                actionButton(
                    title: "停止构建",
                    systemImage: "stop.fill",
                    density: density,
                    help: "终止构建进程（SIGTERM）"
                ) {
                    store.stopBuild(projectID: project.id)
                }
                    .disabled(build?.phase == .stopping)
                if build?.phase == .stopping {
                    Button(role: .destructive) {
                        store.forceKillBuild(projectID: project.id)
                    } label: {
                        Image(systemName: "xmark.octagon.fill")
                    }
                    .help("强制结束（SIGKILL）")
                    .accessibilityLabel("强制结束构建")
                }
            } else {
                actionButton(
                    title: "构建",
                    systemImage: "hammer.fill",
                    density: density,
                    help: buildSystemReady ? "增量编译整个项目（IDEA 的 Build Project，⌘F9）" : unavailableHint
                ) {
                    store.build(projectID: project.id, kind: .build)
                }
                    .disabled(!buildSystemReady)
                actionButton(
                    title: "重建",
                    systemImage: "arrow.triangle.2.circlepath",
                    density: density,
                    help: buildSystemReady ? "清空产物后全量编译（IDEA 的 Rebuild Project，⇧⌘F9）" : unavailableHint
                ) {
                    store.build(projectID: project.id, kind: .rebuild)
                }
                    .disabled(!buildSystemReady)
                actionButton(
                    title: "清理",
                    systemImage: "trash",
                    density: density,
                    help: buildSystemReady ? "只清空各模块产物，不编译（Maven clean / Gradle clean）" : unavailableHint
                ) {
                    store.build(projectID: project.id, kind: .clean)
                }
                    .disabled(!buildSystemReady)
            }
        }
        .controlSize(.small)
    }

    private func actionButton(
        title: String,
        systemImage: String,
        density: ActionDensity,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            switch density {
            case .iconAndTitle:
                Label(title, systemImage: systemImage)
                    .labelStyle(.titleAndIcon)
            case .title:
                Text(title)
            case .iconOnly:
                Image(systemName: systemImage)
            }
        }
        .help(help)
        .accessibilityLabel(title)
    }

    private var buildSystemText: String {
        guard let result = project.result else { return "…" }
        var parts: [String] = []
        if result.buildSystem.maven != nil { parts.append("Maven") }
        if result.buildSystem.gradle != nil { parts.append("Gradle") }
        return parts.isEmpty ? "无构建系统" : parts.joined(separator: " + ")
    }

    private func chip(icon: String, text: String, help: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .lineLimit(1)
        }
        .help(help)
    }
}

struct ConfigurationRow: View {
    let config: RunConfiguration
    /// Core 计算的真实可运行性（含构建系统与 Before Launch），界面不再自行判断。
    let readiness: Readiness
    let runtimeState: ProcessState?
    /// 运行中探测到的监听端口；显示在状态文字左侧。
    var ports: [Int] = []
    /// 并行运行的活跃实例数（allowParallelRun 配置可以同时跑多个）。
    var instanceCount: Int = 0

    var body: some View {
        // 空间分配优先级：状态（最右，始终完整）＞ 标题/副标题 ＞ 端口 ＞ 空白。
        // 中栏被压窄时先牺牲端口与副标题，用省略号收尾并可悬浮看全称，
        // 而不是把状态文字挤成 "R"、把配置名裁掉（§51）。
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
                .help(statusLabel)
            VStack(alignment: .leading, spacing: 2) {
                Text(config.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(config.name)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(subtitle)
            }
            // maxWidth: .infinity —— 让文字区吃下剩余宽度并自己截断。
            // 少了这句，VStack 会按理想宽度（超长副标题）撑破行宽，List 从左侧裁切
            // 内容（截图里 "TgTenantApplication" 变成 "gTenantApplication"）。
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(2)
            if !ports.isEmpty {
                Text(portsText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    // 端口是运行期的关键信息，必须始终可见：v0.1.22 把它的优先级
                    // 排在副标题之下，而 Spring Boot 的全限定类名理想宽度普遍超过
                    // 列宽，端口每轮布局都被压成零宽——用户在「运行中」前面永远
                    // 看不到端口（探测本身是好的，lsof 21ms 就能探到）。
                    // 与状态同级最高优先 + 固定宽度，最多 140pt，超长部分悬停看全称。
                    .fixedSize()
                    .frame(maxWidth: 140, alignment: .trailing)
                    .layoutPriority(3)
                    .help("监听端口：\(ports.map(String.init).joined(separator: ", "))")
            }
            Text(statusLabel)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(statusColor)
                .lineLimit(1)
                // 状态是这一行最该看清的信息：固定理想宽度 + 最高优先级，绝不参与压缩
                .fixedSize()
                .layoutPriority(3)
                .help(statusLabel)
        }
        .padding(.vertical, 3)
    }

    private var portsText: String {
        ":" + ports.map(String.init).joined(separator: " :")
    }

    private var subtitle: String {
        var parts: [String] = [config.type.displayName]
        if config.type == .jar, let jarPath = config.jarPath {
            parts.append(jarPath)
        } else if let mavenOptions = config.mavenOptions, !mavenOptions.goals.isEmpty {
            parts.append(mavenOptions.goals.joined(separator: " "))
        } else if let junitOptions = config.junitOptions {
            parts.append(junitOptions.target.displayText)
        } else if let mainClass = config.mainClass {
            parts.append(mainClass)
        } else if !config.compoundMembers.isEmpty {
            parts.append(config.compoundMembers.map(\.name).joined(separator: ", "))
        }
        if !config.springProfiles.isEmpty {
            parts.append(config.springProfiles.joined(separator: ","))
        }
        return parts.joined(separator: " · ")
    }

    private var statusLabel: String {
        if let runtimeState {
            return runtimeState.displayText
        }
        switch readiness {
        case .ready: return "READY"
        case .warning: return "WARNING"
        case .planned: return "PLANNED"
        case .unsupported: return "UNSUPPORTED"
        }
    }

    /// §51: 状态颜色克制。
    private var statusColor: Color {
        if let runtimeState {
            switch runtimeState {
            case .running: return .green
            case .building, .resolvingClasspath, .preparing, .starting: return .orange
            case .stopping: return .yellow
            case .failed: return .red
            case .exited, .cancelled: return .secondary
            }
        }
        switch readiness {
        case .ready: return .green
        case .warning: return .orange
        case .planned: return .blue
        case .unsupported: return .secondary
        }
    }
}

// MARK: - 右栏：详情 + 运行操作 + 控制台

struct ConfigurationDetailView: View {
    @ObservedObject var store: AppStore
    @State private var revealSecrets = false
    @State private var resolvedJDK: JDKResolution?
    @State private var resolvedModuleDirectory: URL?
    @State private var resolvedWorkDir: String?
    @State private var detailTab: DetailTab = .info
    /// 多实例（P0-6 allowParallelRun）时控制台显示哪个会话；存 instanceID 字符串。
    @State private var consoleSessionInstanceID: String?
    /// Compound 控制台显示哪个成员；nil = 合并的全部日志。
    @State private var consoleMemberKey: String?
    /// 运行中打开热更新：Agent 只能启动时注入，确认是否立即重启生效。
    @State private var pendingHotReloadRestart = false

    enum DetailTab: String, CaseIterable {
        case info = "信息"
        case console = "控制台"
        case build = "构建"
    }

    /// 右栏模式按项目保存：切到别的项目时读取那个项目自己的模式，
    /// 不再让「命令行」像全局开关一样串到所有项目。
    private func detailMode(for project: ProjectEntry) -> ProjectDetailMode {
        store.detailMode(forProject: project.id)
    }

    private func switchDetailMode(_ mode: ProjectDetailMode, projectID: String) {
        store.setDetailMode(mode, forProject: projectID)
    }

    var body: some View {
        Group {
            if let project = store.selectedProject {
                VStack(spacing: 0) {
                    header(project: project)
                    Divider()
                    detailContent(project: project)
                }
                .task(id: store.selectedConfiguration?.uniqueKey) {
                    revealSecrets = false
                    consoleMemberKey = nil
                    if let config = store.selectedConfiguration, let result = project.result {
                        await resolveDetails(config: config, result: result)
                    }
                }
                // 开始构建后自动切到构建页，对齐 IDEA 弹出 Build 窗口的行为
                .onChange(of: store.buildRevision) { _ in detailTab = .build }
            } else {
                emptyPane(icon: "doc.text.magnifyingglass", text: "选择一个项目查看配置")
            }
        }
        .alert("启用热更新需要重启", isPresented: $pendingHotReloadRestart) {
            Button("立即重启") {
                if let project = store.selectedProject, let config = store.selectedConfiguration {
                    store.restart(configKey: config.uniqueKey, projectID: project.id)
                    detailTab = .console
                }
            }
            Button("稍后", role: .cancel) {}
        } message: {
            Text("Agent 只能在 JVM 启动时注入，当前实例启动时未启用热更新。设置已保存，下一次启动生效。")
        }
    }

    @ViewBuilder
    private func detailContent(project: ProjectEntry) -> some View {
        if detailMode(for: project) == .commandLine {
            CommandLineView(store: store, project: project)
        } else {
            switch detailTab {
            case .info:
                if let config = store.selectedConfiguration, let result = project.result {
                    infoDetail(project: project, config: config, result: result)
                } else {
                    let hasConfigurations = !(project.result?.configurations.isEmpty ?? true)
                    if hasConfigurations {
                        emptyPane(icon: "doc.text.magnifyingglass", text: "选择一个配置查看详情")
                    } else {
                        emptyPane(
                            icon: "terminal",
                            text: "未发现 Run Configuration\n可打开命令行模式，直接输入命令启动项目",
                            actionTitle: "打开命令行",
                            action: { switchDetailMode(.commandLine, projectID: project.id) }
                        )
                    }
                }
            case .console:
                if let config = store.selectedConfiguration {
                    consoleDetail(project: project, config: config)
                } else {
                    emptyPane(icon: "terminal", text: "尚未启动，无运行日志")
                }
            case .build:
                buildDetail(project: project)
            }
        }
    }

    private func emptyPane(
        icon: String,
        text: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 控制台（P0-6 多实例感知）

    @ViewBuilder
    private func consoleDetail(project: ProjectEntry, config: RunConfiguration) -> some View {
        let sessions = store.sessionModels(projectID: project.id, configKey: config.uniqueKey)
        if sessions.isEmpty {
            emptyPane(icon: "terminal", text: "尚未启动，无运行日志")
        } else if sessions.count == 1, let only = sessions.first {
            consoleView(for: only)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                instancePicker(sessions: sessions)
                Divider()
                if let selected = selectedConsoleSession(in: sessions) {
                    consoleView(for: selected)
                }
            }
        }
    }

    /// 单进程直接显示日志；Compound 先让用户选成员（或看合并日志）。
    @ViewBuilder
    private func consoleView(for model: RunningProcessModel) -> some View {
        if model.compoundMembers.isEmpty {
            LogConsoleView(model: model)
        } else {
            compoundConsole(model: model)
        }
    }

    private func compoundConsole(model: RunningProcessModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("", selection: Binding(
                get: { consoleMemberKey ?? "all" },
                set: { consoleMemberKey = $0 == "all" ? nil : $0 }
            )) {
                Text("全部").tag("all")
                ForEach(model.compoundMembers) { member in
                    Text(member.name).tag(member.id)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            if let key = consoleMemberKey, let console = model.consoleModel(for: key) {
                LogConsoleView(model: console)
            } else {
                LogConsoleView(model: model)
            }
        }
    }

    private func selectedConsoleSession(in sessions: [RunningProcessModel]) -> RunningProcessModel? {
        if let id = consoleSessionInstanceID, let match = sessions.first(where: { $0.id == id }) {
            return match
        }
        return sessions.first
    }

    private func instancePicker(sessions: [RunningProcessModel]) -> some View {
        Picker("", selection: Binding(
            get: { selectedConsoleSession(in: sessions)?.id ?? "" },
            set: { consoleSessionInstanceID = $0 }
        )) {
            ForEach(sessions, id: \.id) { session in
                Text(consoleInstanceLabel(session)).tag(session.id)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func consoleInstanceLabel(_ session: RunningProcessModel) -> String {
        let started = session.startedAt.formatted(date: .omitted, time: .standard)
        if let pid = session.pid {
            return "PID \(pid) · \(started)"
        }
        return "\(session.state.displayText) · \(started)"
    }

    // MARK: 构建页（IDEA 的 Build 窗口）

    private func buildDetail(project: ProjectEntry) -> some View {
        Group {
            if let model = store.builds[project.id] {
                VStack(alignment: .leading, spacing: 0) {
                    buildBanner(model: model, project: project)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    Divider()
                    LogConsoleView(model: model)
                }
            } else {
                emptyPane(
                    icon: project.hasBuildSystem ? "hammer" : "terminal",
                    text: project.hasBuildSystem
                        ? "尚未构建。用 ⌘F9 构建项目，或点项目摘要里的「构建」"
                        : "该项目没有 Maven / Gradle 构建文件，可切到命令行模式直接启动命令"
                )
            }
        }
    }

    private func buildBanner(model: ProjectBuildModel, project: ProjectEntry) -> some View {
        HStack(spacing: 10) {
            if model.phase.isBusy {
                ProgressView()
                    .controlSize(.small)
            }
            Text(model.statusText)
                .font(.callout.weight(.medium))
            Text(project.name)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("清空日志") { model.clearLogs() }
                .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    // MARK: 顶栏：操作按钮（§52）

    /// 顶栏分两行：标题独占一行，操作按钮与标签页在第二行。
    /// 挤成一行时窄窗口会把标题压成竖排（`TgTenantApplication (1)` 每字一行）。
    private func header(project: ProjectEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if detailMode(for: project) == .commandLine {
                    Text(project.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(project.name)
                    Text("命令行模式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let config = store.selectedConfiguration {
                    Text(config.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(config.name)
                    Text(config.type.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(project.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                if detailMode(for: project) == .configuration {
                    Button {
                        switchDetailMode(.commandLine, projectID: project.id)
                    } label: {
                        Label("命令行", systemImage: "terminal")
                    }
                    .help("把右侧切换成命令行，输入任意命令启动当前项目")
                } else {
                    Button {
                        switchDetailMode(.configuration, projectID: project.id)
                    } label: {
                        Label("返回配置", systemImage: "chevron.backward")
                    }
                    .help("回到 Run Configuration 的信息 / 控制台 / 构建")
                }
            }

            if detailMode(for: project) == .configuration {
                HStack(spacing: 10) {
                    if let config = store.selectedConfiguration {
                        configActions(config: config, project: project)
                    }
                    Spacer(minLength: 8)
                    Picker("", selection: $detailTab) {
                        ForEach(DetailTab.allCases, id: \.self) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func configActions(config: RunConfiguration, project: ProjectEntry) -> some View {
        let model = store.displaySession(projectID: project.id, configKey: config.uniqueKey)
        // §23: 只读 Core 声明的类型支持级别，不在这里判断构建系统——
        // 缺 Maven / 不支持的类型由 Core 在点击时给出明确错误。
        // P0-6: allowParallelRun=false 时同一配置同时只允许一个活动实例，
        // 由 AppStore.canLaunch 统一裁决，视图只消费结果。
        let launchable = store.canLaunch(projectID: project.id, config: config)
        // IDEA 行为：构建期与运行期 Stop 都可用
        let stopEnabled = model?.state.isActive == true && model?.state != .stopping

        HStack(spacing: 10) {
            Button {
                store.run(configKey: config.uniqueKey, projectID: project.id)
                detailTab = .console
            } label: {
                Label("Run", systemImage: "play.fill")
            }
            .keyboardShortcut("r", modifiers: .command)
            .help(launchable ? "编译并启动" : "IdeaLightRun 暂不能启动这类配置")
            .disabled(!launchable)

            Button {
                store.stop(configKey: config.uniqueKey, projectID: project.id)
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .keyboardShortcut(".", modifiers: .command)
            .help(model?.isActiveBuildPhase == true ? "终止 Maven 构建" : "发送 SIGTERM")
            .disabled(!stopEnabled)

            // 正在停止时 Restart 本来就禁用，让「强制结束」顶替它的位置：
            // 顶栏按钮数量不变，最小窗口宽度下不会把右栏撑出窗口。
            if model?.state == .stopping {
                Button(role: .destructive) {
                    store.forceKill(configKey: config.uniqueKey, projectID: project.id)
                } label: {
                    Label("Force Kill", systemImage: "xmark.octagon.fill")
                }
                .help("强制结束（SIGKILL）")
            } else {
                Button {
                    store.restart(configKey: config.uniqueKey, projectID: project.id)
                    detailTab = .console
                } label: {
                    Label("Restart", systemImage: "arrow.triangle.2.circlepath")
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .help("停止旧进程后重新编译启动")
                .disabled(model == nil || model?.isBuilding == true)
            }

            if config.type == .application || config.type == .springBoot {
                hotReloadHeaderToggle(config: config, project: project)
            }
        }
        // 不撑满宽度：按钮组左对齐，右侧留给标签页选择器（见 `header`）。
        .fixedSize()
    }

    /// 顶栏热更新开关：运行中关闭会立即停止监听；打开需要重新注入 Agent，
    /// 因此运行中启用时询问是否立即重启（设置本身已经保存）。
    private func hotReloadHeaderToggle(config: RunConfiguration, project: ProjectEntry) -> some View {
        let projectID = project.id
        let configKey = config.uniqueKey
        return Toggle("热更新", isOn: Binding(
            get: {
                store.hotReloadConfiguration(projectID: projectID, configKey: configKey).enabled
            },
            set: { enabled in
                var settings = store.hotReloadConfiguration(projectID: projectID, configKey: configKey)
                guard settings.enabled != enabled else { return }
                settings.enabled = enabled
                store.updateHotReloadConfiguration(settings, projectID: projectID, configKey: configKey)
                let active = store.activeSessions(projectID: projectID, configKey: configKey)
                if enabled {
                    if !active.isEmpty {
                        pendingHotReloadRestart = true
                    }
                } else {
                    for session in active {
                        session.disableHotReload()
                    }
                }
            }
        ))
        .toggleStyle(.checkbox)
        .help("保存源码后自动编译并替换类；关闭会立即停止监听，启用需重启当前实例")
    }

    // MARK: 信息页

    private func infoDetail(project: ProjectEntry, config: RunConfiguration, result: ScanResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let model = store.displaySession(projectID: project.id, configKey: config.uniqueKey) {
                    runtimeBanner(model: model)
                }

                let capability = store.capability(for: config, projectID: project.id)
                if !capability.issues.isEmpty {
                    section("可运行性 · \(capability.readiness.rawValue.uppercased())") {
                        ForEach(Array(capability.issues.enumerated()), id: \.offset) { _, issue in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: issue.kind == .blocking
                                    ? "xmark.octagon.fill"
                                    : "exclamationmark.triangle.fill")
                                    .foregroundStyle(issue.kind == .blocking ? .red : .yellow)
                                Text(issue.message)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !capability.missingFields.isEmpty {
                            keyRow("缺失字段", capability.missingFields.joined(separator: "、"))
                        }
                    }
                }

                hotReloadSection(project: project, config: config, result: result)

                if !result.diagnostics.isEmpty {
                    section("扫描诊断 · \(scanDiagnosticSummary(result.diagnostics))") {
                        ForEach(result.diagnostics) { diagnostic in
                            ScanDiagnosticRow(diagnostic: diagnostic)
                        }
                    }
                }

                section("运行信息") {
                    if config.type == .compound {
                        keyRow("成员", "\(config.compoundMembers.count) 个")
                        if !config.beforeLaunchTasks.isEmpty {
                            keyRow("Before Launch", "Compound 自身的任务暂不支持")
                        }
                    } else {
                        if config.type == .jar {
                            keyRow("JAR Path", config.jarPath, monospaced: true)
                        } else if config.type == .maven {
                            if let options = config.mavenOptions {
                                keyRow("Maven Goals", options.goals.joined(separator: " "), monospaced: true)
                                keyRow("Command Line", options.commandLineOptions, monospaced: true)
                                if !options.profiles.isEmpty {
                                    keyRow("Profiles", options.profiles.joined(separator: ", "))
                                }
                                if !options.selectedProjects.isEmpty {
                                    keyRow("Projects", options.selectedProjects.joined(separator: ", "), monospaced: true)
                                }
                                if !options.properties.isEmpty {
                                    keyRow(
                                        "Properties",
                                        options.properties.keys.sorted().map { "\($0)=\(options.properties[$0] ?? "")" }
                                            .joined(separator: "  "),
                                        monospaced: true
                                    )
                                }
                                keyRow("Maven JRE", options.jreName)
                                if !options.unsupportedOptions.isEmpty {
                                    keyRow("不支持的选项", options.unsupportedOptions.joined(separator: "、"))
                                }
                            }
                            keyRow("Module", config.moduleName)
                        } else if config.type == .junit {
                            if let options = config.junitOptions {
                                keyRow("测试目标", options.target.displayText, monospaced: true)
                            }
                            keyRow("Module", config.moduleName)
                        } else {
                            keyRow("Main Class", config.mainClass, monospaced: true)
                            keyRow("Module", config.moduleName)
                        }
                        if let directory = resolvedModuleDirectory {
                            keyRow("Module 目录", directory.path, monospaced: true)
                        }
                        keyRow("JDK", jdkText)
                        if config.type == .maven {
                            keyRow("Maven VM Options", config.mavenOptions?.vmOptions, monospaced: true)
                        } else {
                            keyRow("VM Options", config.vmOptions, monospaced: true)
                            keyRow("Program Arguments", config.programArguments, monospaced: true)
                        }
                        if !config.springProfiles.isEmpty {
                            keyRow("Spring Profiles", config.springProfiles.joined(separator: ", "))
                        }
                        keyRow("Working Directory", resolvedWorkDir ?? config.workingDirectory, monospaced: true)
                    }
                }

                if !config.compoundMembers.isEmpty {
                    let session = store.displaySession(projectID: project.id, configKey: config.uniqueKey)
                    section("Compound 成员") {
                        ForEach(config.compoundMembers, id: \.self) { member in
                            compoundMemberRow(member: member, session: session)
                        }
                    }
                }

                if !config.environmentVariables.isEmpty {
                    section("环境变量") {
                        HStack {
                            Text("默认隐藏取值（§28）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Toggle("显示明文", isOn: $revealSecrets)
                                .toggleStyle(.checkbox)
                                .font(.caption)
                        }
                        ForEach(config.environmentVariables.keys.sorted(), id: \.self) { key in
                            HStack(alignment: .top) {
                                Text(key)
                                    .font(.system(.callout, design: .monospaced))
                                    .frame(width: 200, alignment: .leading)
                                Text(revealSecrets ? (config.environmentVariables[key] ?? "") : "••••••••")
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                if !config.beforeLaunchTasks.isEmpty {
                    section("Before Launch") {
                        ForEach(config.beforeLaunchTasks, id: \.self) { task in
                            HStack(spacing: 6) {
                                Image(systemName: task.isEnabled ? "checkmark.circle" : "minus.circle")
                                    .foregroundStyle(.secondary)
                                Text(task.displayName)
                            }
                        }
                    }
                }

                if !config.warnings.isEmpty {
                    section("警告") {
                        ForEach(config.warnings, id: \.self) { warning in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(.yellow)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(warning.title).fontWeight(.medium)
                                    Text(warning.detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                section("来源") {
                    keyRow("配置来源", config.source.kind.displayName)
                    keyRow("文件", config.source.file.path, monospaced: true)
                    if let modified = config.source.modifiedAt {
                        keyRow("修改时间", modified.formatted(date: .abbreviated, time: .shortened))
                    }
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: 热更新

    private func hotReloadBinding(projectID: String, configKey: String) -> Binding<HotReloadConfiguration> {
        Binding(
            get: { store.hotReloadConfiguration(projectID: projectID, configKey: configKey) },
            set: { store.updateHotReloadConfiguration($0, projectID: projectID, configKey: configKey) }
        )
    }

    @ViewBuilder
    private func hotReloadSection(project: ProjectEntry, config: RunConfiguration, result: ScanResult) -> some View {
        if config.type == .compound {
            compoundHotReloadSection(project: project, config: config, result: result)
        } else if config.type == .application || config.type == .springBoot {
            singleHotReloadSection(project: project, config: config)
        } else {
            section("热更新") {
                Text("热更新只支持直接启动 JVM 的 Application / Spring Boot 配置；\(config.type.displayName) 配置不会注入开发 Agent。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func singleHotReloadSection(project: ProjectEntry, config: RunConfiguration) -> some View {
        let binding = hotReloadBinding(projectID: project.id, configKey: config.uniqueKey)
        let settings = binding.wrappedValue
        let model = store.displaySession(projectID: project.id, configKey: config.uniqueKey)
        let snapshot = model?.hotReload
        let settingsChanged = snapshot.map { $0.configuration != settings } ?? false
        let canRestart = model.map { !$0.isBuilding && $0.state != .stopping } ?? false

        return section("热更新") {
            HStack(spacing: 6) {
                Text(settings.enabled ? "热更新已启用" : "热更新未启用")
                    .font(.callout.weight(.medium))
                Text("在顶栏 Restart 后切换")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if settings.enabled {
                Text("启用与参数改动在下一次启动生效；关闭会立即停止监听。只注入当前配置，不修改 IDEA 的 .run.xml。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HotReloadSettingsForm(configuration: binding)
            } else {
                Text("默认关闭，不会向任何 JVM 注入 Agent。内置 HotSwap 只保证已加载类的方法体替换；"
                    + "结构变更、Spring Bean 变化会明确标为需要重启，不会报成成功。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let snapshot {
                Divider()
                if settings.enabled && snapshot.state == .closed {
                    Text("当前实例不会重新开始监听；再次启用需要重启应用。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if settingsChanged {
                    Text("当前运行实例使用启动时的设置；启用类改动需下次启动生效，关闭已立即停止监听。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HotReloadStatusView(
                    snapshot: snapshot,
                    canRestart: canRestart,
                    restartTitle: "重启应用",
                    onManual: { model?.requestHotReload() },
                    onRestart: { store.restart(configKey: config.uniqueKey, projectID: project.id) },
                    onDismiss: { model?.dismissHotReloadRestartPrompt() },
                    onRetryWatcher: { model?.retryHotReloadWatcher() }
                )
            } else if settings.enabled {
                Divider()
                if model?.state.isActive == true {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("当前实例启动时未启用热更新；重新启动后才会注入 Agent。")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("立即重启") {
                            store.restart(configKey: config.uniqueKey, projectID: project.id)
                        }
                        .controlSize(.small)
                        .disabled(!canRestart)
                    }
                } else {
                    Text(model == nil
                        ? "尚未启动；点击 Run 后开始监听。"
                        : "当前实例已结束；下一次 Run 时开始监听。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func compoundHotReloadSection(
        project: ProjectEntry,
        config: RunConfiguration,
        result: ScanResult
    ) -> some View {
        let session = store.displaySession(projectID: project.id, configKey: config.uniqueKey)
        return section("热更新") {
            Text("Compound 本身不启动 JVM。每个成员独立启用、独立监听与编译；共享模块的变化会分别应用到受影响的成员，"
                + "某个成员失败不影响其他成员。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("成员级自动重启不可用：需要重启时请重启整个组合，界面不会假装成员已被单独重启。")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(config.compoundMembers, id: \.self) { member in
                compoundMemberHotReload(
                    member: member,
                    project: project,
                    result: result,
                    session: session,
                    parentConfig: config
                )
            }
        }
    }

    @ViewBuilder
    private func compoundMemberHotReload(
        member: CompoundMember,
        project: ProjectEntry,
        result: ScanResult,
        session: RunningProcessModel?,
        parentConfig: RunConfiguration
    ) -> some View {
        switch ConfigurationReferenceResolver.resolve(
            name: member.name,
            type: member.type.isEmpty ? nil : member.type,
            in: result.configurations,
            allowNameFallback: true
        ) {
        case .found(let memberConfig):
            if memberConfig.type == .application || memberConfig.type == .springBoot {
                let snapshot = session?.compoundMembers.first { $0.id == memberConfig.uniqueKey }
                    ?? session?.compoundMembers.first { $0.name == member.name }
                let memberID = snapshot?.id ?? memberConfig.uniqueKey
                CompoundMemberHotReloadView(
                    name: member.name,
                    typeTitle: memberConfig.type.displayName,
                    configuration: hotReloadBinding(projectID: project.id, configKey: memberConfig.uniqueKey),
                    snapshot: snapshot?.hotReload,
                    memberRunning: snapshot != nil,
                    memberActive: snapshot.map { !$0.state.isTerminal } ?? false,
                    onManual: { session?.requestHotReload(memberID: memberID) },
                    onRestart: { store.restart(configKey: parentConfig.uniqueKey, projectID: project.id) },
                    onDismiss: { session?.dismissHotReloadRestartPrompt(memberID: memberID) },
                    onRetryWatcher: { session?.retryHotReloadWatcher(memberID: memberID) },
                    onDisableRuntime: { session?.disableHotReload(memberID: memberID) }
                )
            } else {
                Text("\(member.name)（\(memberConfig.type.displayName)）：该类型不启动可热更新的 JVM。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        case .notFound:
            Text("\(member.name)：当前项目里找不到这个配置，热更新设置不可用。")
                .font(.callout)
                .foregroundStyle(.secondary)
        case .typeMismatch:
            Text("\(member.name)：同名配置的类型与 Compound 引用不一致，热更新设置不可用。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// Compound 成员行：没有会话时只显示引用；启动后带上成员自己的状态/PID/端口。
    private func compoundMemberRow(member: CompoundMember, session: RunningProcessModel?) -> some View {
        // XML 里的 type 可能过期（IDEA 里配置类型改过）：运行时按唯一同名配置解析，
        // 快照 id 用的是解析后的类型，因此再按名字兜底匹配。
        let snapshot = session?.compoundMembers.first { $0.id == member.uniqueKey }
            ?? session?.compoundMembers.first { $0.name == member.name }
        return HStack(spacing: 8) {
            Image(systemName: "rectangle.stack")
                .foregroundStyle(.secondary)
            Text(member.name)
            if let snapshot {
                Text(snapshot.state.displayText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let pid = snapshot.pid {
                    Text("PID \(pid)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                if !snapshot.ports.isEmpty {
                    Text("端口 \(snapshot.ports.map(String.init).joined(separator: "、"))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Spacer(minLength: 0)
        }
    }

    private func runtimeBanner(model: RunningProcessModel) -> some View {
        HStack(spacing: 10) {
            if model.isBuilding {
                ProgressView()
                    .controlSize(.small)
            }
            Text(model.state.displayText)
                .font(.callout.weight(.medium))
            if !model.compoundMembers.isEmpty {
                Text("\(model.compoundMembers.count) 个成员")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let pid = model.pid {
                Text("PID \(pid)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !model.listeningPorts.isEmpty {
                Text("端口 \(model.listeningPorts.map(String.init).joined(separator: "、"))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .help("本机 lsof 探测到的 LISTEN TCP 端口")
            }
            Spacer()
            Button("清空日志") {
                model.clearLogs()
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var jdkText: String? {
        guard let jdk = resolvedJDK else { return nil }
        guard let installation = jdk.installation else {
            return jdk.warnings.first?.detail
        }
        let version = installation.majorVersion.map(String.init) ?? "?"
        let origin: String
        switch jdk.origin {
        case .runConfigurationSpecified: origin = "Run Configuration 指定"
        case .projectSDK: origin = "IDEA 项目 SDK"
        case .javaHome: origin = "JAVA_HOME"
        case .systemInstalled: origin = "系统默认"
        case .notResolved: origin = "未解析"
        }
        return "\(installation.displayName ?? installation.home.lastPathComponent) (major \(version)) — \(origin)"
    }

    /// §100: JDK/宏/模块解析不进主线程。
    private func resolveDetails(config: RunConfiguration, result: ScanResult) async {
        resolvedJDK = nil
        resolvedModuleDirectory = nil
        resolvedWorkDir = nil

        let configJDKName = config.jreReference
        let projectJDKName = result.projectJDKName
        let moduleName = config.moduleName
        // JUnit 的 MAIN_CLASS_NAME 是测试类，不是应用入口，不能拿来定位模块。
        let mainClass = config.type == .junit ? nil : config.mainClass
        let projectRoot = result.projectRoot
        let knownModules = result.modules
        let rawWorkDir = config.workingDirectory
        let defaultsToProjectRoot = config.type == .jar || config.type == .maven

        let (jdk, moduleDir, workDir) = await Task.detached(priority: .userInitiated) { () -> (JDKResolution, URL?, String?) in
            let resolution = ModuleResolver.resolveModule(
                named: moduleName,
                mainClass: mainClass,
                projectRoot: projectRoot,
                knownModules: knownModules
            )
            let jdk = JDKResolver().resolve(configJDKName: configJDKName, projectJDKName: projectJDKName)
            let workDir = rawWorkDir.map {
                MacroResolver(projectDir: projectRoot, moduleDir: resolution.module?.directory).resolve($0).value
            } ?? (defaultsToProjectRoot ? projectRoot.path : nil)
            return (jdk, resolution.module?.directory, workDir)
        }.value

        resolvedJDK = jdk
        resolvedModuleDirectory = moduleDir
        resolvedWorkDir = workDir
    }

    // MARK: - 布局小件

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content()
        }
    }

    @ViewBuilder
    private func keyRow(_ title: String, _ value: String?, monospaced: Bool = false) -> some View {
        if let value, !value.isEmpty {
            HStack(alignment: .top) {
                Text(title)
                    .foregroundStyle(.secondary)
                    .frame(width: 150, alignment: .trailing)
                Text(value)
                    .font(monospaced ? .system(.callout, design: .monospaced) : .callout)
                    .textSelection(.enabled)
            }
        }
    }
}

// MARK: - 热更新设置与状态

private struct HotReloadSettingsForm: View {
    @Binding var configuration: HotReloadConfiguration

    private var externalAgentPath: Binding<String> {
        Binding(
            get: { configuration.externalAgentPath ?? "" },
            set: { newValue in
                let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                configuration.externalAgentPath = trimmed.isEmpty ? nil : trimmed
            }
        )
    }

    private var ignoredPaths: Binding<String> {
        Binding(
            get: { configuration.ignoredPaths.joined(separator: "\n") },
            set: { newValue in
                configuration.ignoredPaths = newValue
                    .split(whereSeparator: \.isNewline)
                    .map(String.init)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("后端", selection: $configuration.provider) {
                ForEach(HotReloadProviderKind.allCases, id: \.self) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            .frame(maxWidth: 400, alignment: .leading)

            HStack(spacing: 16) {
                Toggle("保存后自动编译", isOn: $configuration.autoCompileOnChange)
                Toggle("监听外部编译输出", isOn: $configuration.watchCompiledOutputs)
                Toggle("监听资源", isOn: $configuration.watchResources)
            }
            .toggleStyle(.checkbox)
            .font(.callout)

            Picker("需要重启时", selection: $configuration.restartPolicy) {
                ForEach(HotReloadRestartPolicy.allCases, id: \.self) { policy in
                    Text(policy.displayName).tag(policy)
                }
            }
            .frame(maxWidth: 400, alignment: .leading)

            Stepper(value: $configuration.debounceMilliseconds, in: 200...10_000, step: 100) {
                Text("去抖 \(configuration.debounceMilliseconds) ms")
                    .monospacedDigit()
            }

            TextField("忽略路径（每行一个，绝对路径或相对项目根）", text: ignoredPaths, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)

            if configuration.provider.isExternalAgent {
                TextField("Agent Jar / 安装目录（绝对路径或相对项目根）", text: externalAgentPath)
                    .textFieldStyle(.roundedBorder)
                TextField(
                    "追加参数（例如 -javaagent:/path/agent.jar，按空白分词，不经过 shell）",
                    text: $configuration.externalAgentArguments,
                    axis: .vertical
                )
                .lineLimit(1...3)
                .textFieldStyle(.roundedBorder)
                Text("IdeaLightRun 不捆绑、不下载商业或 GPL Agent；请自行确认许可与版本兼容性。外部后端是否真正替换了类，由它自己决定。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            capabilityMatrix
        }
    }

    private var capabilityMatrix: some View {
        let capability = configuration.provider.staticCapability
        return VStack(alignment: .leading, spacing: 4) {
            Text("能力边界（Core 声明）")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(capability.rows) { row in
                HStack(alignment: .top, spacing: 8) {
                    Text(row.name)
                        .font(.caption)
                        .frame(width: 180, alignment: .leading)
                    Text(row.level.displayText)
                        .font(.caption)
                        .foregroundStyle(hotReloadLevelColor(row.level))
                }
            }
            Text(capability.note)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if configuration.provider == .automatic {
                Text("自动选择在启动时决定：runtime classpath 含 spring-boot-devtools 时交给 DevTools，否则使用内置 HotSwap。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct CompoundMemberHotReloadView: View {
    let name: String
    let typeTitle: String
    @Binding var configuration: HotReloadConfiguration
    let snapshot: HotReloadSnapshot?
    let memberRunning: Bool
    let memberActive: Bool
    let onManual: () -> Void
    let onRestart: () -> Void
    let onDismiss: () -> Void
    let onRetryWatcher: () -> Void
    let onDisableRuntime: () -> Void
    @State private var pendingRestart = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.stack")
                    .foregroundStyle(.secondary)
                Text(name)
                    .fontWeight(.medium)
                Text(typeTitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Toggle("热更新", isOn: Binding(
                    get: { configuration.enabled },
                    set: { enabled in
                        guard configuration.enabled != enabled else { return }
                        configuration.enabled = enabled
                        if enabled {
                            if memberActive { pendingRestart = true }
                        } else {
                            onDisableRuntime()
                        }
                    }
                ))
                .toggleStyle(.checkbox)
                .help("关闭会立即停止该成员的监听；启用需重启整个组合")
            }

            if configuration.enabled {
                DisclosureGroup("成员设置") {
                    HotReloadSettingsForm(configuration: $configuration)
                        .padding(.top, 6)
                }
            }

            if let snapshot {
                if configuration.enabled && snapshot.state == .closed {
                    Text("该成员不会重新开始监听；再次启用需要重启整个组合。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if snapshot.configuration != configuration {
                    Text("当前实例使用启动时的设置；下方状态与新设置可能不一致。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                HotReloadStatusView(
                    snapshot: snapshot,
                    canRestart: memberRunning,
                    restartTitle: "重启整个组合",
                    onManual: onManual,
                    onRestart: onRestart,
                    onDismiss: onDismiss,
                    onRetryWatcher: onRetryWatcher
                )
            } else if configuration.enabled {
                Text(memberActive
                    ? "当前成员启动时未启用热更新；重启整个组合后生效。"
                    : "成员尚未启动；启用后下一次启动生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .alert("启用热更新需要重启", isPresented: $pendingRestart) {
            Button("重启整个组合") { onRestart() }
            Button("稍后", role: .cancel) {}
        } message: {
            Text("Agent 只能在成员 JVM 启动时注入；设置已保存，重启整个组合后生效。")
        }
    }
}

private struct HotReloadStatusView: View {
    let snapshot: HotReloadSnapshot
    let canRestart: Bool
    let restartTitle: String
    let onManual: () -> Void
    let onRestart: () -> Void
    let onDismiss: () -> Void
    let onRetryWatcher: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if snapshot.state.isBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Circle()
                    .fill(hotReloadStateColor(snapshot.state))
                    .frame(width: 8, height: 8)
                Text(snapshot.state.displayText)
                    .font(.callout.weight(.semibold))
                if let provider = snapshot.provider {
                    Text(provider.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if snapshot.isWatching {
                    Label("监听中", systemImage: "eye")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(snapshot.lastUpdated.formatted(date: .omitted, time: .standard))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }

            if !snapshot.detail.isEmpty {
                Text(snapshot.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let issue = snapshot.watcherIssue, !issue.isEmpty, !snapshot.isWatching {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("立即编译并热更新", action: onManual)
                    .controlSize(.small)
                    .disabled(!snapshot.canManualTrigger)
                if snapshot.canRetryWatcher {
                    Button("重试监听", action: onRetryWatcher)
                        .controlSize(.small)
                }
                if snapshot.awaitingRestartConfirmation {
                    Button("立即重启", action: onRestart)
                        .controlSize(.small)
                        .disabled(!canRestart)
                    Button("暂不重启", action: onDismiss)
                        .controlSize(.small)
                } else {
                    Button(restartTitle, action: onRestart)
                        .controlSize(.small)
                        .disabled(!canRestart)
                }
            }

            if let summary = snapshot.summary {
                summaryView(summary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(nsColor: .separatorColor))
        )
    }

    @ViewBuilder
    private func summaryView(_ summary: HotReloadSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            HStack(spacing: 8) {
                Text("最近一次处理")
                    .font(.caption.weight(.semibold))
                Text(summary.consoleLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(String(format: "%.2f s", summary.duration))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            if !summary.sourceChanges.isEmpty {
                summaryList("源文件", summary.sourceChanges)
            }
            if !summary.resourceChanges.isEmpty {
                summaryList("资源", summary.resourceChanges)
            }
            if !summary.compiledModules.isEmpty {
                summaryList("编译模块", summary.compiledModules)
            }
            if !summary.classChanges.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("class 变更")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(Array(summary.classChanges.prefix(10).enumerated()), id: \.offset) { _, change in
                        Text("\(change.kind.displayText)  \(change.className)")
                            .font(.system(.caption2, design: .monospaced))
                    }
                    if summary.classChanges.count > 10 {
                        Text("另有 \(summary.classChanges.count - 10) 个")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if !summary.appliedClasses.isEmpty {
                summaryList("已替换", summary.appliedClasses)
            }
            if !summary.failedClasses.isEmpty {
                failureList("失败", summary.failedClasses, color: .red)
            }
            if !summary.skippedClasses.isEmpty {
                failureList("跳过", summary.skippedClasses, color: .orange)
            }
            ForEach(Array(summary.notes.prefix(6).enumerated()), id: \.offset) { _, note in
                Label(note, systemImage: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if summary.didCompile, summary.appliedClasses.isEmpty,
               summary.failedClasses.isEmpty, summary.skippedClasses.isEmpty {
                Text("本次没有类被替换。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func summaryList(_ title: String, _ values: [String]) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 64, alignment: .leading)
            Text(values.prefix(8).joined(separator: "、") + (values.count > 8 ? " 等 \(values.count) 个" : ""))
                .font(.system(.caption2, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(2)
        }
    }

    private func failureList(_ title: String, _ failures: [HotReloadClassFailure], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            ForEach(Array(failures.prefix(8).enumerated()), id: \.offset) { _, failure in
                Text("\(failure.className) · \(failure.kind.displayText) — \(failure.message)")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(color)
                    .lineLimit(2)
                    .help(failure.message)
            }
            if failures.count > 8 {
                Text("另有 \(failures.count - 8) 个")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private func hotReloadLevelColor(_ level: HotReloadSupportLevel) -> Color {
    switch level {
    case .supported: return .green
    case .limited: return .yellow
    case .restart: return .orange
    case .delegated: return .blue
    case .unsupported: return .red
    }
}

private func hotReloadStateColor(_ state: HotReloadState) -> Color {
    switch state {
    case .succeeded: return .green
    case .listening, .compiling, .applying, .restarted: return .blue
    case .partial, .attention, .delegated, .disabling: return .orange
    case .compileFailed, .failed, .unsupported, .requiresRestart, .agentUnavailable,
         .watcherUnavailable:
        return .red
    case .disabled, .closed, .stopped: return .gray
    }
}

// MARK: - 控制台（§38: NSTextView，不用 SwiftUI List 渲染日志）

/// 控制台 = 查找条（搜索高亮 + 行筛选）+ NSTextView。运行会话与项目构建共用。
/// 搜索与筛选语义不同：搜索只高亮、可在匹配间跳转，不改显示的行；
/// 筛选把未命中的行从显示里过滤掉。
struct LogConsoleView: View {
    let model: LogViewModel

    var body: some View {
        // 重跑会换一个日志模型。按模型重建控制台，避免沿用上次的行号、文本和筛选草稿。
        LogConsoleContent(model: model)
            .id(ObjectIdentifier(model))
    }
}

private struct LogConsoleContent: View {
    @ObservedObject var model: LogViewModel
    @State private var searchDraft = ""
    @State private var filterDraft = ""
    @State private var searchCommitTask: Task<Void, Never>?
    @State private var filterCommitTask: Task<Void, Never>?
    /// 自动换行偏好：全局共享并跨启动记忆，默认不换行（长行横向滚动查看）。
    @AppStorage("consoleWrapText") private var wrapText = false

    /// 匹配总次数：按缓冲里的行统计；高亮与跳转在 NSTextView 侧按已渲染内容算。
    private var searchMatchCount: Int {
        LogTextView.matchCount(of: model.searchText, in: model.lines)
    }

    var body: some View {
        VStack(spacing: 0) {
            filterBar
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            Divider()
            LogTextView(model: model, wrapText: wrapText)
        }
        .onAppear {
            searchDraft = model.searchText
            filterDraft = model.displayFilter.filterText
        }
        .onChange(of: searchDraft) { newValue in
            // 每敲一个字就全量重扫一遍太重（缓冲上限 2 万行），稍微攒一下再提交
            searchCommitTask?.cancel()
            searchCommitTask = Task {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                model.searchCurrentIndex = 0
                model.searchText = newValue
            }
        }
        .onChange(of: filterDraft) { newValue in
            filterCommitTask?.cancel()
            filterCommitTask = Task {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                model.displayFilter.filterText = newValue
            }
        }
        .onChange(of: searchMatchCount) { newCount in
            // 匹配数变少后索引可能越界
            if model.searchCurrentIndex >= max(newCount, 1) {
                model.searchCurrentIndex = max(newCount - 1, 0)
            }
        }
    }

    /// 工具条分两行：第一行搜索与跳转，第二行筛选与显示选项。
    /// 挤成一行时窄窗口会把两个输入框都截成「筛选：过滤…」。
    private var filterBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                searchField
                navigationControls
                Spacer(minLength: 0)
            }
            HStack(spacing: 10) {
                filterField
                streamPicker
                Toggle("换行", isOn: $wrapText)
                    .toggleStyle(.checkbox)
                    .help("开启后长行自动折行；默认关闭，长行横向滚动查看")
                if model.displayFilter.isActive {
                    Text("\(model.visibleLineCount) / \(model.lines.count) 行")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer(minLength: 0)
                Button {
                    model.clearLogs()
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut("k", modifiers: .command)
                .help("清空当前控制台日志（⌘K）")
            }
        }
        .controlSize(.small)
    }

    private var searchField: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("搜索（只高亮）", text: $searchDraft)
                .textFieldStyle(.plain)
                .font(.callout)
            if !searchDraft.isEmpty {
                Button {
                    searchCommitTask?.cancel()
                    searchDraft = ""
                    model.searchCurrentIndex = 0
                    model.searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
        .frame(minWidth: 120, maxWidth: 260)
        .help("高亮匹配内容，不改变显示的行")
    }

    @ViewBuilder
    private var navigationControls: some View {
        let count = searchMatchCount
        HStack(spacing: 2) {
            Button {
                stepMatch(-1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(count == 0)
            .help("上一个匹配")
            Button {
                stepMatch(1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(count == 0)
            .help("下一个匹配")
        }
        if !model.searchText.isEmpty {
            Text(count == 0 ? "0/0" : "\(model.searchCurrentIndex + 1)/\(count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .help(count == 0 ? "无匹配" : "当前匹配 / 匹配总数")
        }
    }

    private func stepMatch(_ delta: Int) {
        let count = searchMatchCount
        guard count > 0 else { return }
        model.searchCurrentIndex = (model.searchCurrentIndex + delta + count) % count
    }

    private var filterField: some View {
        HStack(spacing: 4) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("筛选：过滤掉未匹配的行", text: $filterDraft)
                .textFieldStyle(.plain)
                .font(.callout)
            if !filterDraft.isEmpty {
                Button {
                    filterCommitTask?.cancel()
                    filterDraft = ""
                    model.displayFilter.filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除筛选")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor)))
        .frame(minWidth: 120, maxWidth: 260)
        .help("只显示包含关键词的行（可与来源筛选叠加）")
    }

    private var streamPicker: some View {
        Picker("筛选", selection: $model.displayFilter.stream) {
            ForEach(ConsoleStreamFilter.allCases, id: \.self) { option in
                Text(option.title).tag(option)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.small)
        .frame(width: 170)
        .help("按日志来源筛选")
    }
}

/// 日志文本的滚动容器。`NSTextView` 的 `maxSize.width` 会被 NSScrollView 钉在视口宽度上，
/// 不换行时长行永远撑不出横向滚动条；这里在每次布局时把文档视图按内容宽度撑开，
/// 换行模式下交还给文本视图自己跟随视口。
private final class ConsoleScrollView: NSScrollView {
    var managesDocumentWidth = false
    var documentWidth: CGFloat = 0
    private var isAdjustingDocumentWidth = false

    override func tile() {
        super.tile()
        guard !isAdjustingDocumentWidth, managesDocumentWidth, let documentView else { return }
        let target = max(documentWidth, contentSize.width)
        guard abs(documentView.frame.width - target) > 0.5 else { return }
        isAdjustingDocumentWidth = true
        documentView.setFrameSize(NSSize(width: target, height: documentView.frame.height))
        isAdjustingDocumentWidth = false
    }
}

/// 回看历史时的阅读锚点：视口顶部那一行的行首字符 + 该行顶部到视口顶部的距离。
/// 头部回收会把前面的字符整块删掉，只还原滚动点内容仍会上移；按字符找回才能让同一行留在原处。
private struct LogScrollAnchor {
    var characterIndex: Int
    var offset: CGFloat

    static func capture(textView: NSTextView, visibleTop: CGFloat) -> LogScrollAnchor? {
        guard let layoutManager = textView.layoutManager,
              let container = textView.textContainer,
              let storage = textView.textStorage,
              storage.length > 0 else { return nil }
        let inset = textView.textContainerOrigin
        let point = NSPoint(x: 1, y: visibleTop + 2 - inset.y)
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        var fragmentRange = NSRange()
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &fragmentRange)
        let characters = layoutManager.characterRange(forGlyphRange: fragmentRange, actualGlyphRange: nil)
        return LogScrollAnchor(
            characterIndex: min(characters.location, storage.length - 1),
            offset: visibleTop - (fragment.origin.y + inset.y)
        )
    }

    func restore(textView: NSTextView, scrollView: ConsoleScrollView, headDeleted: Int) {
        guard let layoutManager = textView.layoutManager,
              let storage = textView.textStorage,
              storage.length > 0 else { return }
        // 锚点所在的行也被回收掉了，没有可对齐的内容，留在原处就是最好的
        let shifted = characterIndex - headDeleted
        guard shifted >= 0 else { return }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(shifted, storage.length - 1))
        var fragmentRange = NSRange()
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &fragmentRange)
        let inset = textView.textContainerOrigin
        let clipView = scrollView.contentView
        let target = max(fragment.origin.y + inset.y + offset, 0)
        clipView.scroll(to: NSPoint(x: clipView.bounds.origin.x, y: target))
        scrollView.reflectScrolledClipView(clipView)
    }
}

private struct LogTextView: NSViewRepresentable {
    @ObservedObject var model: LogViewModel
    var wrapText: Bool

    /// NSTextStorage 的字符水位：涨过上限就一次回收到下水位。
    /// 与 LogViewModel.maxViewLines（行数）互为兜底——超长单行也可能撑爆字符数。
    /// 600k 字符约等于 5 千行 × 120 字，足够显示启动日志和异常堆栈。
    static let storageHighWaterMark = 600_000
    static let storageLowWaterMark = 450_000

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> ConsoleScrollView {
        let textView = NSTextView()
        textView.isEditable = false
        textView.isRichText = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.backgroundColor = NSColor.textBackgroundColor
        textView.autoresizingMask = [.width]
        // 大文本的关键开关：默认排版管理器会把整篇文档都算好行盒，
        // 200 万字符时追加一行就要重排全文，滚动也跟着卡。
        // 打开后只排可见区域（懒排版），与前面的分块回收配合，十万行级别才谈得上流畅。
        textView.layoutManager?.allowsNonContiguousLayout = true

        let scrollView = ConsoleScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        context.coordinator.wrap = wrapText
        Self.configureWrap(wrapText, textView: textView, scrollView: scrollView)
        return scrollView
    }

    func updateNSView(_ scrollView: ConsoleScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
              let storage = textView.textStorage else { return }
        let coordinator = context.coordinator
        if coordinator.wrap != wrapText {
            coordinator.wrap = wrapText
            Self.configureWrap(wrapText, textView: textView, scrollView: scrollView)
        }
        // 新日志到达时只有原本停在底部才继续跟随；向上回看历史时不打断阅读。
        // 在写入新内容之前判断，避免追加导致的文档变高把自己误判成“已离开底部”。
        // 页签不可见时视图可能还没有有效高度，此时保留上一次的跟随状态。
        let clipView = scrollView.contentView
        if clipView.bounds.height > 0 {
            coordinator.follow = LogScrollFollow.isAtBottom(
                originY: Double(clipView.bounds.origin.y),
                visibleHeight: Double(clipView.bounds.height),
                documentHeight: Double(textView.frame.height)
            )
        }
        // 回看历史时记下阅读位置：原滚动点 + 顶部行的字符锚点。
        // 头部回收会整块删字符，只有滚动点还原不够——内容整体上移，
        // 看上去就是“页面自己跳了”，所以还要按字符把同一行找回原处。
        let savedOrigin = clipView.bounds.origin
        let anchor = coordinator.follow
            ? nil
            : LogScrollAnchor.capture(textView: textView, visibleTop: savedOrigin.y)
        var headDeleted = 0
        var contentChanged = false

        let filter = model.displayFilter
        let searchChanged = coordinator.appliedSearchText != model.searchText

        if coordinator.generation != model.clearGeneration || coordinator.filter != filter {
            // 清空或筛选条件变化：从当前缓冲按筛选全量重渲染
            let cleared = coordinator.generation != model.clearGeneration
            coordinator.generation = model.clearGeneration
            coordinator.filter = filter
            coordinator.nextAbsolute = model.firstLineIndex + model.lines.count
            let attributed = NSMutableAttributedString()
            for line in model.lines where filter.matches(line) {
                attributed.append(Self.attributed(line))
            }
            storage.setAttributedString(attributed)
            contentChanged = true
            if cleared {
                // 内容清光了，文档宽度从视口重新起算
                scrollView.documentWidth = 0
                scrollView.needsLayout = true
            }
            // 渲染内容整个换掉了，搜索高亮从头重扫
            coordinator.searchRanges = []
            coordinator.scannedLength = 0
            coordinator.appliedCurrentIndex = -1
            coordinator.needsHighlightScan = true
            textView.needsDisplay = true
        } else {
            // 增量渲染：用绝对行号对齐（model.lines 有环形截断，firstLineIndex 会前移）。
            // 不匹配筛选的行只跳过渲染，绝对行号照常推进；筛选条件一变就走上面的全量重渲染。
            let firstAbsolute = model.firstLineIndex
            var startOffset = coordinator.nextAbsolute - firstAbsolute
            if startOffset < 0 {
                // 早期行已被截断丢弃，跳过
                coordinator.nextAbsolute = firstAbsolute
                startOffset = 0
            }
            if startOffset < model.lines.count {
                let newLines = model.lines[startOffset...]
                coordinator.nextAbsolute = firstAbsolute + model.lines.count

                let attributed = NSMutableAttributedString()
                for line in newLines where filter.matches(line) {
                    attributed.append(Self.attributed(line))
                }
                if attributed.length > 0 {
                    // 不换行时文档宽度跟着最长行长——NSTextView 的 maxSize 默认被钉在
                    // 视口宽度上，不主动撑开就永远撑不出横向滚动条，长行直接被裁掉。
                    if scrollView.managesDocumentWidth {
                        scrollView.documentWidth = max(
                            scrollView.documentWidth,
                            Self.requiredWidth(of: attributed, textView: textView)
                        )
                        scrollView.needsLayout = true
                    }
                    storage.append(attributed)
                    // TextStorage 自身也设上限，防止无限膨胀。
                    // 分块回收：越过上限时一次删到下水位，而不是「删到刚好等于上限」。
                    // 后者意味着缓冲满了以后每个 100ms 批次都对整个 200 万字符做一次
                    // 头部删除 + 全量重排，十万行级别的日志足以把主线程压死；
                    // 分块后这笔代价按「每新增约 40 万字符付一次」摊薄一百倍。
                    if storage.length > Self.storageHighWaterMark {
                        headDeleted = storage.length - Self.storageLowWaterMark
                        storage.deleteCharacters(in: NSRange(location: 0, length: headDeleted))
                        coordinator.noteFrontDeletion(headDeleted)
                    }
                    coordinator.needsHighlightScan = true
                    textView.needsDisplay = true
                    contentChanged = true
                }
            }
        }

        // —— 滚动位置：跟随时贴底，回看时原样留在原处（任何写入都不许抢滚动） ——
        if contentChanged {
            if coordinator.follow {
                textView.scrollToEndOfDocument(nil)
                if !wrapText {
                    // 纵向跟到底；不换行时横向留在原地，不跳到最长行的末尾
                    clipView.scroll(to: NSPoint(x: savedOrigin.x, y: clipView.bounds.origin.y))
                    scrollView.reflectScrolledClipView(clipView)
                }
            } else if headDeleted > 0, let anchor {
                anchor.restore(textView: textView, scrollView: scrollView, headDeleted: headDeleted)
            } else {
                clipView.scroll(to: savedOrigin)
                scrollView.reflectScrolledClipView(clipView)
            }
        }

        // —— 搜索：只高亮 + 上一个/下一个，不动显示的行 ——
        if searchChanged {
            coordinator.recomputeAllHighlights(storage, needle: model.searchText, currentIndex: model.searchCurrentIndex)
        } else if coordinator.needsHighlightScan {
            coordinator.scanNewRanges(storage, currentIndex: model.searchCurrentIndex)
        }
        if coordinator.appliedCurrentIndex != model.searchCurrentIndex {
            coordinator.applyCurrentIndex(storage, index: model.searchCurrentIndex, textView: textView)
        }
    }

    /// 自动换行开关：换行时文本视图宽度跟随容器；不换行时容器宽度无限、
    /// 文本视图按内容宽度撑开（见 `ConsoleScrollView`），靠水平滚动条查看长行。
    private static func configureWrap(_ wrap: Bool, textView: NSTextView, scrollView: ConsoleScrollView) {
        if wrap {
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.managesDocumentWidth = false
            scrollView.documentWidth = 0
            textView.isHorizontallyResizable = false
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
            // 把不换行时已经撑开的宽度收回来
            if scrollView.contentSize.width > 0 {
                textView.frame.size.width = scrollView.contentSize.width
            }
            // 折行后横向位置没有意义，回到最左
            scrollView.contentView.scroll(
                to: NSPoint(x: 0, y: scrollView.contentView.bounds.origin.y)
            )
            scrollView.reflectScrolledClipView(scrollView.contentView)
        } else {
            scrollView.hasHorizontalScroller = true
            // 不换行时横向滚动条常驻：长行能不能看全，取决于底部这条滚动条
            scrollView.autohidesScrollers = false
            scrollView.managesDocumentWidth = true
            scrollView.documentWidth = max(
                scrollView.documentWidth,
                requiredWidth(of: textView.attributedString(), textView: textView)
            )
            textView.isHorizontallyResizable = true
            textView.autoresizingMask = []
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            // 默认 maxSize 被钉在视口宽度，放开才能横向生长
            textView.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        scrollView.needsLayout = true
    }

    /// 这批内容需要的文档宽度：按等宽字体实际量一遍（懒排版下 `usedRect` 只反映已排区域，
    /// 拿不到整批的宽度），再加上文本容器两侧留白。
    private static func requiredWidth(of text: NSAttributedString, textView: NSTextView) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let measured = NSMutableAttributedString(attributedString: text)
        measured.addAttribute(
            .font,
            value: textView.font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            range: NSRange(location: 0, length: measured.length)
        )
        let bounds = measured.boundingRect(
            with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin]
        )
        return bounds.width + textView.textContainerInset.width * 2
    }

    /// 每行都新建 NSMutableParagraphStyle / Date.FormatStyle 在大流量下是纯浪费：
    /// 段落样式按流只有三种，格式化器完全可复用。十万行级别时这两处是渲染侧的主要开销。
    private static let paragraphStyle: NSParagraphStyle = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1
        return paragraph
    }()

    private static let timeStyle = Date.FormatStyle(date: .omitted, time: .standard)

    /// 堆栈帧的链接蓝，与 IDEA 一致（新 UI 暗色 #548AF7 / 亮色 #2470B8）。
    private static let frameColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0x54/255, green: 0x8A/255, blue: 0xF7/255, alpha: 1)
            : NSColor(srgbRed: 0x24/255, green: 0x70/255, blue: 0xB8/255, alpha: 1)
    }

    /// Maven [WARNING] 的黄：暗色用柔和金（照抄会太暗看不清），亮色用深橄榄。
    private static let warningColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0xD6/255, green: 0xBC/255, blue: 0x71/255, alpha: 1)
            : NSColor(srgbRed: 0x9A/255, green: 0x7B/255, blue: 0x00/255, alpha: 1)
    }

    /// 正文按 `LogLine.kind` 着色（IDEA 语义）：异常红、堆栈帧蓝、stderr 红；
    /// 时间戳淡化成次要色，避免把堆栈缩进视觉上顶平。
    private static func attributed(_ line: LogLine) -> NSAttributedString {
        let timeText = line.timestamp.formatted(Self.timeStyle)
        let result = NSMutableAttributedString(
            string: "\(timeText) ",
            attributes: [
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: Self.paragraphStyle,
            ]
        )
        let color: NSColor
        switch line.kind {
        case .error: color = .systemRed
        case .warning: color = Self.warningColor
        case .frame: color = Self.frameColor
        case .normal:
            color = line.stream == .system ? .secondaryLabelColor : .textColor
        }
        result.append(NSAttributedString(
            string: Self.displayText(line.text) + "\n",
            attributes: [
                .foregroundColor: color,
                .paragraphStyle: Self.paragraphStyle,
            ]
        ))
        return result
    }

    /// Java 堆栈帧的缩进是制表符，跟在时间戳后面视觉上只是一个空格；
    /// 渲染时把行首制表符换成 4 空格，帧的层级一眼可见（文本内容不变，搜索不受影响）。
    private static func displayText(_ text: String) -> String {
        guard text.hasPrefix("\t") else { return text }
        var index = text.startIndex
        var indent = ""
        while index < text.endIndex, text[index] == "\t" {
            indent += "    "
            index = text.index(after: index)
        }
        return indent + String(text[index...])
    }

    // MARK: 搜索匹配

    /// 统计关键词在所有缓冲行里的出现次数（忽略大小写）。
    static func matchCount(of needle: String, in lines: [LogLine]) -> Int {
        guard !needle.isEmpty else { return 0 }
        var total = 0
        for line in lines {
            total += occurrenceRanges(of: needle, in: line.text as NSString).count
        }
        return total
    }

    /// 关键词在指定区间内的全部出现位置（忽略大小写、互不重叠、按出现顺序）。
    static func occurrenceRanges(of needle: String, in haystack: NSString, range limit: NSRange? = nil) -> [NSRange] {
        guard !needle.isEmpty else { return [] }
        let domain = limit ?? NSRange(location: 0, length: haystack.length)
        var ranges: [NSRange] = []
        var location = domain.location
        let end = domain.location + domain.length
        while location < end {
            let found = haystack.range(
                of: needle,
                options: [.caseInsensitive],
                range: NSRange(location: location, length: end - location)
            )
            guard found.location != NSNotFound, found.length > 0 else { break }
            ranges.append(found)
            location = found.location + found.length
        }
        return ranges
    }

    final class Coordinator {
        var nextAbsolute = 0
        var generation = 0
        var follow = true
        var filter = ConsoleFilter()
        var wrap = false

        // 搜索高亮状态：只作用于 NSTextView 已渲染的内容
        var searchRanges: [NSRange] = []
        var scannedLength = 0
        var appliedSearchText = ""
        var appliedCurrentIndex = -1
        var needsHighlightScan = false

        static let normalHighlight = NSColor.systemYellow.withAlphaComponent(0.4)
        static let currentHighlight = NSColor.systemOrange.withAlphaComponent(0.8)

        /// 搜索词变化：清掉全部旧高亮，从头重扫（输入有 200ms 防抖，可承受）。
        func recomputeAllHighlights(_ storage: NSTextStorage, needle: String, currentIndex: Int) {
            searchRanges = []
            scannedLength = 0
            appliedCurrentIndex = -1
            needsHighlightScan = false
            if storage.length > 0 {
                storage.beginEditing()
                storage.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: storage.length))
                storage.endEditing()
            }
            appliedSearchText = needle
            guard !needle.isEmpty else { return }
            scanNewRanges(storage, currentIndex: currentIndex)
        }

        /// 增量：只扫 [scannedLength, length) 的新增区域，把新命中追加到 searchRanges。
        func scanNewRanges(_ storage: NSTextStorage, currentIndex: Int) {
            let total = storage.length
            guard total > scannedLength else { return }
            let domain = NSRange(location: scannedLength, length: total - scannedLength)
            scannedLength = total
            guard !appliedSearchText.isEmpty else { return }
            let newRanges = LogTextView.occurrenceRanges(of: appliedSearchText, in: storage.string as NSString, range: domain)
            guard !newRanges.isEmpty else { return }
            let normal = Self.normalHighlight
            let current = Self.currentHighlight
            storage.beginEditing()
            for (offset, range) in newRanges.enumerated() {
                let index = searchRanges.count + offset
                storage.addAttribute(.backgroundColor, value: index == currentIndex ? current : normal, range: range)
            }
            storage.endEditing()
            searchRanges.append(contentsOf: newRanges)
            if currentIndex < searchRanges.count {
                appliedCurrentIndex = currentIndex
            }
        }

        /// 当前匹配切换：把旧「当前」染回普通色、新「当前」染色并滚动到它。
        func applyCurrentIndex(_ storage: NSTextStorage, index: Int, textView: NSTextView) {
            storage.beginEditing()
            if searchRanges.indices.contains(appliedCurrentIndex) {
                storage.addAttribute(.backgroundColor, value: Self.normalHighlight, range: searchRanges[appliedCurrentIndex])
            }
            if searchRanges.indices.contains(index) {
                let range = searchRanges[index]
                storage.addAttribute(.backgroundColor, value: Self.currentHighlight, range: range)
                textView.scrollRangeToVisible(range)
            }
            storage.endEditing()
            appliedCurrentIndex = index
        }

        /// 环形截断删掉头部字符后，所有命中位置整体前移。
        /// 注意 `scannedLength` 也必须减：扫描游标是相对 storage 的绝对偏移，
        /// 头部一删就全部失效。原来的 `shiftRangesAfterDeletion` 在没有命中时
        /// 直接 return，游标却照旧指着旧位置，下一次增量扫描会漏掉一段（甚至
        /// 因为 `scannedLength > total` 而永远不再扫）。所以这里无条件调整游标。
        func noteFrontDeletion(_ deleted: Int) {
            scannedLength = max(scannedLength - deleted, 0)
            guard !searchRanges.isEmpty else { return }
            searchRanges = searchRanges.compactMap { range in
                let end = range.location + range.length
                guard end > deleted else { return nil }
                let newLocation = max(range.location - deleted, 0)
                let newLength = end - deleted - newLocation
                return newLength > 0 ? NSRange(location: newLocation, length: newLength) : nil
            }
            appliedCurrentIndex = -1
        }
    }
}
