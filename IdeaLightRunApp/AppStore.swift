import Combine
import Foundation
import IdeaLightRunCore

struct ProjectEntry: Identifiable, Equatable {
    let url: URL
    var result: ScanResult?
    var projectJDK: JDKResolution?
    var errorText: String?
    var isScanning: Bool

    var name: String { url.lastPathComponent }
    var id: String { url.standardizedFileURL.path }

    /// Maven / Gradle 都缺失时才不能构建；两者共存仍可构建（由 Core 选择）。
    var hasBuildSystem: Bool {
        guard let result else { return false }
        return result.buildSystem.maven != nil || result.buildSystem.gradle != nil
    }
}

/// 右栏模式是项目级 UI 状态：每个项目各自记住上次停在配置页还是命令行页。
/// 只持久化 `commandLine`；没有记录即配置模式，默认行为保持简单。
enum ProjectDetailMode: String, Codable, Sendable {
    case configuration
    case commandLine
}

/// §98: 用户数据用 Codable + JSON，存 ~/Library/Application Support/IdeaLightRun/。
/// 不写数据库，不修改用户项目目录。
@MainActor
final class AppStore: ObservableObject {
    /// 全应用共用一个 store：窗口可以被关掉再重开（Dock 图标唤回），
    /// 每个窗口各建一份的话，重开的那份看不到正在跑的会话，
    /// 既按不了 Stop，退出时 `applicationShouldTerminate` 也漏停子进程。
    static let shared = AppStore()

    @Published private(set) var projects: [ProjectEntry] = []
    @Published var selectedProjectID: String?
    /// 每个项目各自记住的中间启动项（键 = 项目路径，值 = 配置 uniqueKey）。
    /// 切换项目时按项目恢复选中，且写盘持久化；配置被删或改名时回退到第一项。
    @Published private(set) var configurationSelections: [String: String] = [:]
    @Published var alertMessage: String?
    /// 待确认移除的项目。移除会停掉该项目正在跑的服务，属于不可逆操作：
    /// 顶栏垃圾桶与侧栏右键菜单都先置这里，由 RootView 统一弹确认，
    /// 不在各视图各写一份（避免两条入口行为不一致）。
    @Published var projectPendingRemoval: ProjectEntry?
    /// 运行会话（含构建阶段），键 = 项目 + 配置 + 实例（§P0-1）。
    /// 以前键只是 configKey，两个项目里的同名配置会互相覆盖会话。
    @Published private(set) var sessions: [RunSessionID: RunningProcessModel] = [:]
    /// projectID → 最近一次项目级构建（IDEA 的 Build / Rebuild Project）
    @Published private(set) var builds: [String: ProjectBuildModel] = [:]
    /// 每次开始构建自增，UI 据此切到"构建"页看输出
    @Published private(set) var buildRevision = 0
    /// 每配置的热更新设置，键 = `项目路径|配置 uniqueKey`。
    /// 单独存文件，不改 IDEA 的 .run.xml，也不把开发 Agent 带到别的项目里。
    @Published private(set) var hotReloadSettings: [String: HotReloadConfiguration] = [:]
    /// 命令行模式的项目级设置。它不是 Run Configuration，而是用户手写的命令，
    /// 因此不进中栏配置列表，只挂在当前项目右侧的「命令行」页签上。
    private var commandLineSettings: [String: CommandLineSettings] = [:]
    /// 每个项目右侧停在配置页还是命令行页。键 = 项目路径。
    @Published private(set) var detailModes: [String: ProjectDetailMode] = [:]
    /// 在线更新（§64 例外：仅用户主动点「检查更新…」时联网）
    let updater: SoftwareUpdater

    private static let persistenceURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IdeaLightRun/projects.json")
    private static let hotReloadURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IdeaLightRun/hot-reload.json")
    private static let commandLineURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IdeaLightRun/command-line.json")
    private static let detailModesURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IdeaLightRun/detail-modes.json")
    private static let configurationSelectionsURL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("IdeaLightRun/config-selections.json")

    private var cancellables: Set<AnyCancellable> = []

    init() {
        updater = SoftwareUpdater()
        // updater 是嵌套的 ObservableObject，不转发就不会有人重绘。
        updater.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
        loadProjects()
        loadHotReloadSettings()
        loadCommandLineSettings()
        loadDetailModes()
        loadConfigurationSelections()
    }

    var selectedProject: ProjectEntry? {
        projects.first { $0.id == selectedProjectID }
    }

    /// 当前项目中间列表的选中项；没有记录或记录已失效时取第一项，使列表始终有可见选中。
    var selectedConfigurationKey: String? {
        get {
            guard let projectID = selectedProjectID,
                  let configurations = projects.first(where: { $0.id == projectID })?.result?.configurations else {
                return nil
            }
            if let saved = configurationSelections[projectID],
               configurations.contains(where: { $0.uniqueKey == saved }) {
                return saved
            }
            return configurations.first?.uniqueKey
        }
        set {
            guard let projectID = selectedProjectID else { return }
            setSelectedConfiguration(newValue, for: projectID)
        }
    }

    var selectedConfiguration: RunConfiguration? {
        guard let key = selectedConfigurationKey else { return nil }
        return selectedProject?.result?.configurations.first { $0.uniqueKey == key }
    }

    // MARK: - 会话查询（§P0-1）

    /// 某项目某配置的全部会话实例，最新在前。
    func sessionModels(projectID: String, configKey: String) -> [RunningProcessModel] {
        sessions.values
            .filter { $0.projectPath == projectID && $0.configKey == configKey }
            .sorted { $0.startedAt > $1.startedAt }
    }

    /// 仍在运行（未到终态）的实例。
    func activeSessions(projectID: String, configKey: String) -> [RunningProcessModel] {
        sessionModels(projectID: projectID, configKey: configKey).filter { !$0.state.isTerminal }
    }

    /// 界面单模型展示用：优先还在跑的实例，否则最近一次（含失败）。
    func displaySession(projectID: String, configKey: String) -> RunningProcessModel? {
        let models = sessionModels(projectID: projectID, configKey: configKey)
        return models.first { !$0.state.isTerminal } ?? models.first
    }

    /// 配置可运行性统一由 Core 计算（类型 + 构建系统 + 字段 + Before Launch），
    /// GUI 只消费结果，不再自己按类型判断。
    func capability(for config: RunConfiguration, projectID: String) -> ConfigurationCapability {
        guard let result = projects.first(where: { $0.id == projectID })?.result else {
            return ConfigurationCapabilityResolver.resolve(config)
        }
        return ConfigurationCapabilityResolver.resolve(config, scan: result)
    }

    /// 能否再启动一个实例：不并行运行的配置同一时刻只允许一个活跃实例（§P0-6）。
    func canLaunch(projectID: String, config: RunConfiguration) -> Bool {
        guard capability(for: config, projectID: projectID).isLaunchable else { return false }
        return config.allowParallelRun || activeSessions(projectID: projectID, configKey: config.uniqueKey).isEmpty
    }

    /// 侧栏标识：把该项目下所有配置会话与项目级构建汇总成一个颜色。
    /// 优先级 failed ＞ busy ＞ running —— 出事要盖过"还在跑"，
    /// 因为用户扫一眼左侧列表就是为了找需要处理的项。
    enum ProjectActivity: Equatable {
        case none
        case running
        case busy
        case failed

        var title: String? {
            switch self {
            case .none: return nil
            case .running: return "有服务正在运行"
            case .busy: return "正在编译或启动"
            case .failed: return "最近一次运行失败"
            }
        }
    }

    func activity(forProject projectID: String) -> ProjectActivity {
        var activity: ProjectActivity = .none
        for model in sessions.values where model.projectPath == projectID {
            switch model.state {
            case .failed:
                return .failed
            case .running:
                activity = .running
            case .exited, .cancelled:
                break
            default:
                // preparing / building / resolvingClasspath / starting / stopping
                if activity == .none { activity = .busy }
            }
        }
        if let build = builds[projectID] {
            switch build.phase {
            case .failed:
                return .failed
            case .running, .stopping:
                if activity == .none { activity = .busy }
            case .succeeded, .cancelled:
                break
            }
        }
        return activity
    }

    /// 当前项目的最近一次构建（菜单项"停止构建"用）
    var currentBuild: ProjectBuildModel? {
        selectedProjectID.flatMap { builds[$0] }
    }

    /// 仍在运行的服务数：更新面板据此说明「安装会把它们停掉」。
    var activeSessionCount: Int {
        sessions.values.filter { !$0.state.isTerminal }.count
    }

    /// 进行中的项目级构建数：退出确认弹窗用。
    var activeBuildCount: Int {
        builds.values.filter { $0.phase.isBusy }.count
    }

    /// §66: 退出前把本应用拉起的所有子进程停干净（先 Stop，等不动就强杀）。
    /// 只有 `applicationShouldTerminate` 一个调用方时它长在 delegate 里；
    /// 在线更新的退出路径会被 AppKit 的模态规则挡掉，需要一个不依赖 delegate 的
    /// 收尾入口，所以收在这里由两处共用。
    func stopActiveWork() {
        let active = sessions.values.filter { !$0.state.isTerminal }
        for model in active {
            model.buildHandle?.terminate()
            model.runtime?.stop()
        }
        // 项目级构建（Build/Rebuild Project）的 Maven 子进程同样要停，否则退出后留下孤儿 mvn
        let building = builds.values.filter { $0.phase.isBusy }
        for model in building {
            model.handle?.terminate()
        }
        // 这里阻塞了主线程，model.state 由 Task { @MainActor } 写入、永远不会更新；
        // 必须轮询后台线程直接维护的 ExecutionRuntime / Process 状态。
        func stillAlive(_ model: RunningProcessModel) -> Bool {
            if let runtime = model.runtime { return !runtime.state.isTerminal }
            return model.buildHandle?.hasLiveProcess ?? false
        }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if !active.contains(where: stillAlive) && !building.contains(where: { $0.handle?.hasLiveProcess ?? false }) { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        for model in active {
            if let runtime = model.runtime {
                if !runtime.state.isTerminal { runtime.forceKill() }
            } else {
                model.buildHandle?.forceKill()
            }
        }
        for model in building {
            model.handle?.forceKill()
        }
    }

    /// 「强制结束并退出」：跳过 SIGTERM 的宽限期，直接 SIGKILL 所有子进程。
    func forceKillAllWork() {
        for model in sessions.values where !model.state.isTerminal {
            model.runtime?.forceKill()
            model.buildHandle?.forceKill()
        }
        for model in builds.values where model.phase.isBusy {
            model.handle?.forceKill()
        }
    }

    /// 菜单命令的入口。`Commands.body` 在旧 SDK（CI 的 Xcode 15 / Swift 5.10）上不是
    /// `@MainActor`，闭包没法直接调主 actor 方法；显式走这里，两种工具链都成立。
    nonisolated static func fromMenu(_ action: @escaping @MainActor (AppStore) -> Void) {
        Task { @MainActor in
            action(shared)
        }
    }

    // MARK: - 运行管理（§32–§35）

    /// 启动一个新实例。
    /// - `allowParallelRun=false`（IDEA 默认）：该配置已有活跃实例时拒绝再次启动，
    ///   UI 的 ▶ 也会禁用；要换代码重启请用 Restart。
    /// - `allowParallelRun=true`：每次调用都创建新实例，各自拥有 PID / 日志 / 端口。
    func run(configKey: String, projectID: String? = nil) {
        let project = projectID.flatMap { id in projects.first { $0.id == id } } ?? selectedProject
        guard let project,
              let config = project.result?.configurations.first(where: { $0.uniqueKey == configKey }) else {
            return
        }
        // §23: 这里不再判断配置类型与构建系统——能不能跑由 Core 决定，
        // 跑不了的配置会以 unsupportedConfiguration 明确报出来。
        if !canLaunch(projectID: project.id, config: config) {
            return
        }
        // 新实例启动时清掉同配置的历史终态模型，字典不无界增长；
        // 活跃实例（并行运行时）不受影响。
        for (sessionID, model) in sessions
        where model.projectPath == project.id && model.configKey == configKey && model.state.isTerminal {
            sessions.removeValue(forKey: sessionID)
        }

        let sessionID = RunSessionID(projectID: project.id, configurationID: configKey)
        let model = RunningProcessModel(sessionID: sessionID, configName: config.name)
        model.onChange = { [weak self] in
            self?.objectWillChange.send()
        }
        // 重启可能发生在用户切换项目之后，必须锁定发起时的项目而不是当时的 selectedProject。
        model.onRestartNeeded = { [weak self] in
            self?.run(configKey: configKey, projectID: project.id)
        }
        sessions[sessionID] = model
        setSelectedConfiguration(configKey, for: project.id)

        let projectRoot = project.url
        let coordinator = ExecutionCoordinator()
        let handle = ProcessHandle()
        model.buildHandle = handle
        // 配置快照在启动那一刻固化：运行中改设置不注入半边参数，下次启动才生效。
        let hotReloadSnapshot = hotReloadSettings
        let projectID = project.id
        Task.detached(priority: .userInitiated) {
            do {
                let execution = try await coordinator.prepare(
                    config: config,
                    projectRoot: projectRoot,
                    hotReloadConfigurationFor: { config in
                        let key = "\(projectID)|\(config.uniqueKey)"
                        return hotReloadSnapshot[key].flatMap { $0.isActive ? $0 : nil }
                    },
                    log: { line in
                        Task { @MainActor in model.appendLog(line) }
                    },
                    progress: { state in
                        Task { @MainActor in model.setPipelineState(state) }
                    },
                    processHandle: handle
                )
                // Stop 在构建期按下：终止构建，不再启动 Java（IDEA 行为）
                if handle.isCancelled {
                    await model.setPipelineState(.cancelled)
                    return
                }
                let runtime = try ExecutionRuntime(
                    configKey: configKey,
                    configName: config.name,
                    execution: execution,
                    logBuffer: model.logBuffer
                )
                await model.attach(runtime: runtime)
                // attach 与 start 之间的 Stop 由会话内部登记（stopRequested），
                // 进程跑起来后立即终止，不会漏停（§P0-3）。
                runtime.start()
            } catch let error as IdeaLightRunError {
                if case .launchCancelled = error {
                    await model.setPipelineState(.cancelled)
                } else {
                    await model.pipelineFailed(error.localizedDescription)
                    // §23: 类型 / 构建系统的判断搬进 Core 之后，「这个配置根本跑不了」
                    // 仍然要像以前一样弹窗，而不是只在控制台留一行小字。
                    switch error {
                    case .unsupportedConfiguration, .buildToolNotFound:
                        let message = error.localizedDescription
                        await MainActor.run { [weak self] in self?.alertMessage = message }
                    default:
                        break
                    }
                }
            } catch {
                await model.pipelineFailed(error.localizedDescription)
            }
        }
    }

    /// §33: 构建期 Stop → 终止 Maven 构建；运行期 Stop → SIGTERM 整棵进程树，
    /// 3 秒后仍有幸存者自动升级 SIGKILL。作用于该配置的全部活跃实例。
    func stop(configKey: String, projectID: String? = nil) {
        let id = projectID ?? selectedProjectID
        guard let id else { return }
        for model in activeSessions(projectID: id, configKey: configKey) {
            // model.state 经主线程异步投递，构建期/运行期的边界上可能仍是旧值；
            // 两个通道都发一次，避免 Stop 落空（已结束的句柄是 no-op）。
            model.buildHandle?.terminate()
            model.runtime?.stop()
        }
    }

    func forceKill(configKey: String, projectID: String? = nil) {
        let id = projectID ?? selectedProjectID
        guard let id else { return }
        for model in sessionModels(projectID: id, configKey: configKey) where !model.state.isTerminal {
            model.runtime?.forceKill()
            model.buildHandle?.forceKill()
        }
    }

    /// §34: 等旧实例退出后再重新走完整流水线。多实例时针对最新的活跃实例。
    func restart(configKey: String, projectID: String? = nil) {
        let id = projectID ?? selectedProjectID
        guard let id else { return }
        if let model = activeSessions(projectID: id, configKey: configKey).first {
            if model.isRunning {
                model.pendingRestart = true
                model.runtime?.stop()
            }
            // 构建期不允许重启（Stop 后可重新 Run）
            return
        }
        run(configKey: configKey, projectID: id)
    }

    // MARK: - 命令行模式（项目级，手写命令）

    func commandLineSettings(forProject projectID: String) -> CommandLineSettings {
        commandLineSettings[projectID] ?? .empty
    }

    func updateCommandLineSettings(_ settings: CommandLineSettings, projectID: String) {
        guard commandLineSettings[projectID] != settings else { return }
        if settings.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && settings.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && settings.environmentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            commandLineSettings.removeValue(forKey: projectID)
        } else {
            commandLineSettings[projectID] = settings
        }
        persistCommandLineSettings()
    }

    /// 右侧「命令行」页签展示的会话：优先活跃实例，否则显示最近一次结果。
    func commandLineSession(projectID: String) -> RunningProcessModel? {
        displaySession(
            projectID: projectID,
            configKey: CommandLineSettings.sessionConfigurationKey
        )
    }

    func commandLineActiveSessions(projectID: String) -> [RunningProcessModel] {
        activeSessions(
            projectID: projectID,
            configKey: CommandLineSettings.sessionConfigurationKey
        )
    }

    /// 命令行模式不依赖 Maven / Gradle / Run Configuration，任何项目目录都能跑；
    /// 同一项目同时只允许一个活跃命令，避免两条命令抢同一份日志与端口。
    func canRunCommandLine(projectID: String) -> Bool {
        commandLineSettings(forProject: projectID).isRunnable
            && commandLineActiveSessions(projectID: projectID).isEmpty
    }

    func runCommandLine(projectID: String) {
        guard let project = projects.first(where: { $0.id == projectID }) else { return }
        let settings = commandLineSettings(forProject: projectID)
        guard settings.isRunnable else {
            alertMessage = "请先在「命令行」页签里输入要执行的命令。"
            return
        }
        guard commandLineActiveSessions(projectID: projectID).isEmpty else { return }

        for (sessionID, model) in sessions
        where model.projectPath == projectID
            && model.configKey == CommandLineSettings.sessionConfigurationKey
            && model.state.isTerminal {
            sessions.removeValue(forKey: sessionID)
        }

        let sessionID = RunSessionID(
            projectID: projectID,
            configurationID: CommandLineSettings.sessionConfigurationKey
        )
        let model = RunningProcessModel(sessionID: sessionID, configName: "命令行")
        model.onChange = { [weak self] in
            self?.objectWillChange.send()
        }
        model.onRestartNeeded = { [weak self] in
            self?.runCommandLine(projectID: projectID)
        }
        sessions[sessionID] = model

        let plan: ExecutableLaunchPlan
        do {
            plan = try CommandLineLaunchPlanner.plan(settings: settings, projectRoot: project.url)
        } catch let error as IdeaLightRunError {
            model.pipelineFailed(error.localizedDescription)
            alertMessage = error.localizedDescription
            return
        } catch {
            model.pipelineFailed(error.localizedDescription)
            alertMessage = error.localizedDescription
            return
        }

        model.appendLog(LogLine(
            stream: .system,
            text: "[IdeaLightRun] 在 \(plan.workingDirectory.path) 执行：\(settings.trimmedCommand)"
        ))
        model.appendLog(LogLine(
            stream: .system,
            text: "[IdeaLightRun] 命令通过登录 zsh 运行，支持管道、&&、变量与别名；不支持需要终端输入的命令。"
        ))
        model.setPipelineState(.starting)

        do {
            let runtime = try ExecutionRuntime(
                configKey: CommandLineSettings.sessionConfigurationKey,
                configName: "命令行",
                execution: .process(plan),
                logBuffer: model.logBuffer
            )
            // model 已放进 sessions；先 attach 再 start，从这一刻起 Stop / 退出收尾
            // 都能拿到 runtime。
            // ExecutionRuntime.stop() 在 start() 之前调用也会登记 pending stop，
            // 进程随后跑起来会立刻终止（§P0-3），不会留下孤儿。
            model.attach(runtime: runtime)
            Task.detached(priority: .userInitiated) {
                runtime.start()
            }
        } catch let error as IdeaLightRunError {
            model.pipelineFailed(error.localizedDescription)
            alertMessage = error.localizedDescription
        } catch {
            model.pipelineFailed(error.localizedDescription)
            alertMessage = error.localizedDescription
        }
    }

    func stopCommandLine(projectID: String) {
        for model in commandLineActiveSessions(projectID: projectID) {
            model.runtime?.stop()
        }
    }

    func forceKillCommandLine(projectID: String) {
        for model in commandLineActiveSessions(projectID: projectID) {
            model.runtime?.forceKill()
        }
    }

    func restartCommandLine(projectID: String) {
        if let model = commandLineActiveSessions(projectID: projectID).first {
            if model.isRunning {
                model.pendingRestart = true
                model.runtime?.stop()
            }
            return
        }
        runCommandLine(projectID: projectID)
    }

    // MARK: - 右栏模式（按项目记录）

    func detailMode(forProject projectID: String) -> ProjectDetailMode {
        detailModes[projectID] ?? .configuration
    }

    func setDetailMode(_ mode: ProjectDetailMode, forProject projectID: String) {
        if mode == .configuration {
            guard detailModes.removeValue(forKey: projectID) != nil else { return }
        } else {
            guard detailModes[projectID] != mode else { return }
            detailModes[projectID] = mode
        }
        persistDetailModes()
    }

    // MARK: - 项目级构建（IDEA 的 Build / Rebuild Project）

    /// Build Project = 增量 `compile`；Rebuild Project = `clean compile` 全量；
    /// Clean = 只 `clean`（清空产物，不编译）。
    /// 构建中重复触发直接忽略：同项目已由 BuildGate 串行（§42），排队只会让 UI 看起来卡住。
    func build(projectID: String? = nil, kind: ProjectBuildKind) {
        guard let id = projectID ?? selectedProjectID,
              let project = projects.first(where: { $0.id == id }) else { return }
        guard project.hasBuildSystem else {
            alertMessage = "项目根未找到 Maven 或 Gradle 构建文件，无法\(kind.actionName)。"
            return
        }
        guard builds[id]?.phase.isBusy != true else { return }

        let model = ProjectBuildModel(projectPath: id, kind: kind)
        let handle = ProcessHandle()
        model.handle = handle
        model.onChange = { [weak self] in
            self?.objectWillChange.send()
        }
        builds[id] = model
        buildRevision += 1

        let projectRoot = project.url
        let builder = ProjectBuilder()
        Task.detached(priority: .userInitiated) {
            do {
                try await builder.build(
                    projectRoot: projectRoot,
                    kind: kind,
                    log: { line in
                        Task { @MainActor in model.appendLog(line) }
                    },
                    processHandle: handle
                )
                await model.succeed()
            } catch let error as IdeaLightRunError {
                if case .launchCancelled = error {
                    await model.cancel()
                } else {
                    await model.fail(error.localizedDescription)
                }
            } catch {
                await model.fail(error.localizedDescription)
            }
        }
    }

    /// 停止构建 = SIGTERM Maven 进程（对齐 IDEA 的 Stop Build）；已结束的句子进程是 no-op。
    func stopBuild(projectID: String? = nil) {
        guard let id = projectID ?? selectedProjectID,
              let model = builds[id], model.phase.isBusy else { return }
        model.markStopping()
        model.handle?.terminate()
    }

    func forceKillBuild(projectID: String? = nil) {
        guard let id = projectID ?? selectedProjectID,
              let model = builds[id], model.phase.isBusy else { return }
        model.handle?.forceKill()
    }

    // MARK: - 项目管理（§48）

    func addProject(url: URL) {
        let standardized = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            alertMessage = "“\(standardized.lastPathComponent)” 不是有效文件夹。"
            return
        }
        if projects.contains(where: { $0.id == standardized.path }) {
            selectedProjectID = standardized.path
            return
        }
        let entry = ProjectEntry(url: standardized, result: nil, projectJDK: nil, errorText: nil, isScanning: true)
        projects.append(entry)
        selectedProjectID = entry.id
        persistProjects()
        rescan(entryID: entry.id)
    }

    /// 左栏拖动排序。`destination` 是移动前数组里的插入位置（SwiftUI onMove 语义），
    /// 先摘出被拖动的行，再按删除后的偏移落位；顺序直接写回 projects.json。
    func moveProjects(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.compactMap { index in
            projects.indices.contains(index) ? projects[index] : nil
        }
        guard !moving.isEmpty else { return }
        let remaining = projects.enumerated()
            .filter { !source.contains($0.offset) }
            .map(\.element)
        let insertAt = min(max(destination - source.filter { $0 < destination }.count, 0), remaining.count)
        projects = remaining
        projects.insert(contentsOf: moving, at: insertAt)
        persistProjects()
    }

    /// §P0-5: 移除项目前必须先停干净该项目拉起的所有进程：
    /// Stop 全部会话与项目级构建 → 等待落终态 → 仍存活则强杀 → 确认后再删除。
    /// 绝不能出现"项目删了、后台进程还在跑"。
    func removeProject(id: String) {
        let owned = sessions.values.filter { $0.projectPath == id }
        for model in owned {
            model.buildHandle?.terminate()
            model.runtime?.stop()
        }
        builds[id]?.handle?.terminate()

        // model.state 由 Task { @MainActor } 异步投递，阻塞等待期间不会更新；
        // 与 stopActiveWork 一样轮询后台线程直接维护的会话状态。
        func allStopped() -> Bool {
            let sessionAlive = owned.contains { model in
                if let runtime = model.runtime { return !runtime.state.isTerminal }
                return model.buildHandle?.hasLiveProcess ?? false
            }
            let buildAlive = builds[id]?.handle?.hasLiveProcess ?? false
            return !sessionAlive && !buildAlive
        }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, !allStopped() {
            Thread.sleep(forTimeInterval: 0.05)
        }
        // 等不动的强杀
        for model in owned {
            if let runtime = model.runtime {
                if !runtime.state.isTerminal { runtime.forceKill() }
            } else {
                model.buildHandle?.forceKill()
            }
        }
        if builds[id]?.handle?.hasLiveProcess == true {
            builds[id]?.handle?.forceKill()
        }
        let killDeadline = Date().addingTimeInterval(1)
        while Date() < killDeadline, !allStopped() {
            Thread.sleep(forTimeInterval: 0.05)
        }

        for (sessionID, model) in sessions where model.projectPath == id {
            sessions.removeValue(forKey: sessionID)
        }
        builds.removeValue(forKey: id)
        commandLineSettings.removeValue(forKey: id)
        detailModes.removeValue(forKey: id)
        configurationSelections.removeValue(forKey: id)
        projects.removeAll { $0.id == id }
        if selectedProjectID == id {
            selectedProjectID = projects.first?.id
        }
        persistProjects()
        persistCommandLineSettings()
        persistDetailModes()
        persistConfigurationSelections()
    }

    func rescan(entryID: String) {
        guard let index = projects.firstIndex(where: { $0.id == entryID }) else { return }
        projects[index].isScanning = true
        projects[index].errorText = nil
        let url = projects[index].url

        // §100: 扫描不进主线程。
        Task.detached(priority: .userInitiated) { [weak self] in
            let scanner = IntelliJProjectScanner()
            do {
                let result = try scanner.scan(projectRoot: url)
                let jdk = JDKResolver().resolve(configJDKName: nil, projectJDKName: result.projectJDKName)
                await self?.applyScan(path: url.path, result: result, jdk: jdk)
            } catch {
                await self?.applyScanError(path: url.path, message: Self.describe(error))
            }
        }
    }

    nonisolated static func describe(_ error: Error) -> String {
        if let lightRunError = error as? IdeaLightRunError {
            return "\(lightRunError.title)：\(lightRunError.reason)"
        }
        return error.localizedDescription
    }

    private func applyScan(path: String, result: ScanResult, jdk: JDKResolution) {
        guard let index = projects.firstIndex(where: { $0.id == path }) else { return }
        projects[index].result = result
        projects[index].projectJDK = jdk
        projects[index].isScanning = false

        if selectedProjectID == nil {
            selectedProjectID = path
        }
    }

    private func applyScanError(path: String, message: String) {
        guard let index = projects.firstIndex(where: { $0.id == path }) else { return }
        projects[index].isScanning = false
        projects[index].errorText = message
    }

    // MARK: - 热更新设置

    /// 未保存过的配置一律视为关闭：默认不向任何 JVM 注入开发 Agent。
    func hotReloadConfiguration(projectID: String, configKey: String) -> HotReloadConfiguration {
        hotReloadSettings["\(projectID)|\(configKey)"] ?? .disabled
    }

    func updateHotReloadConfiguration(
        _ configuration: HotReloadConfiguration,
        projectID: String,
        configKey: String
    ) {
        let key = "\(projectID)|\(configKey)"
        let normalized = configuration.normalized
        guard hotReloadSettings[key] != normalized else { return }
        hotReloadSettings[key] = normalized
        persistHotReloadSettings()
    }

    // MARK: - 持久化

    private func loadProjects() {
        guard let data = try? Data(contentsOf: Self.persistenceURL),
              let paths = try? JSONDecoder().decode([String].self, from: data) else {
            return
        }
        for path in paths {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            guard url.hasDirectoryPath else { continue }
            let entry = ProjectEntry(url: url, result: nil, projectJDK: nil, errorText: nil, isScanning: false)
            projects.append(entry)
            rescan(entryID: entry.id)
        }
        selectedProjectID = projects.first?.id
    }

    private func persistProjects() {
        let directory = Self.persistenceURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(projects.map { $0.id }) else { return }
        try? data.write(to: Self.persistenceURL, options: .atomic)
    }

    private func loadHotReloadSettings() {
        guard let data = try? Data(contentsOf: Self.hotReloadURL),
              let decoded = try? JSONDecoder().decode([String: HotReloadConfiguration].self, from: data) else {
            return
        }
        hotReloadSettings = decoded
    }

    private func persistHotReloadSettings() {
        let directory = Self.hotReloadURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(hotReloadSettings) else { return }
        try? data.write(to: Self.hotReloadURL, options: .atomic)
    }

    private func loadCommandLineSettings() {
        guard let data = try? Data(contentsOf: Self.commandLineURL),
              let decoded = try? JSONDecoder().decode([String: CommandLineSettings].self, from: data) else {
            return
        }
        commandLineSettings = decoded
    }

    private func persistCommandLineSettings() {
        let directory = Self.commandLineURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(commandLineSettings) else { return }
        try? data.write(to: Self.commandLineURL, options: .atomic)
    }

    private func loadDetailModes() {
        guard let data = try? Data(contentsOf: Self.detailModesURL),
              let decoded = try? JSONDecoder().decode([String: ProjectDetailMode].self, from: data) else {
            return
        }
        detailModes = decoded
    }

    private func persistDetailModes() {
        let directory = Self.detailModesURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(detailModes) else { return }
        try? data.write(to: Self.detailModesURL, options: .atomic)
    }

    private func setSelectedConfiguration(_ key: String?, for projectID: String) {
        var updated = configurationSelections
        if let key {
            guard updated[projectID] != key else { return }
            updated[projectID] = key
        } else {
            guard updated.removeValue(forKey: projectID) != nil else { return }
        }
        configurationSelections = updated
        persistConfigurationSelections()
    }

    private func loadConfigurationSelections() {
        guard let data = try? Data(contentsOf: Self.configurationSelectionsURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return
        }
        configurationSelections = decoded
    }

    private func persistConfigurationSelections() {
        let directory = Self.configurationSelectionsURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(configurationSelections) else { return }
        try? data.write(to: Self.configurationSelectionsURL, options: .atomic)
    }
}
