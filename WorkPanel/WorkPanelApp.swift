import SwiftUI
import SwiftData

enum SharedModel {
    /// UI 测试启动参数:用内存库 + 注入确定性数据,并自动打开看板,以便 XCUITest 可达。
    @MainActor static var isUITesting: Bool {
        ProcessInfo.processInfo.arguments.contains("--uitest")
    }

    /// 显式固定的 store 路径,开发与生产共用同一个文件(沙盒已关闭,可访问全局路径)。
    @MainActor static let storeURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WorkPanel", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("WorkPanel.store")
    }()

    @MainActor static let container: ModelContainer = {
        let schema = Schema([TodoTask.self, BoardColumn.self, DayPlan.self, Tag.self])
        let config = isUITesting
            ? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            : ModelConfiguration(schema: schema, url: storeURL)
        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            if isUITesting { seedUITestData(into: container.mainContext) }
            return container
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()

    /// 三列 + 计划中列里 任务A/B/C,供拖拽 UI 测试使用。
    @MainActor private static func seedUITestData(into context: ModelContext) {
        let columns = ["计划中", "开发中", "测试中"].enumerated().map {
            BoardColumn(name: $1, order: $0)
        }
        columns.forEach { context.insert($0) }
        for (i, title) in ["任务A", "任务B", "任务C"].enumerated() {
            let task = TodoTask(title: title)
            task.columnID = columns[0].id
            task.boardOrder = i
            context.insert(task)
        }
        try? context.saveTracking()
    }
}

@main
struct WorkPanelApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra("WorkPanel", systemImage: "checklist") {
            TaskListView()
                .modelContainer(SharedModel.container)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let panel = PanelController(frameAutosaveName: "WorkPanelTaskEditorFrame")
    private let allEdit = PanelController(frameAutosaveName: "WorkPanelAllEditFrame")
    private let board = BoardPanelController()
    private let settings = SettingsPanelController()
    private let scheduler = ReminderScheduler()
    private var mcpServer: MCPServer?
    private var jiraAutoPullTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppSettings.registerDefaults()
        AppSettings.appearance.apply()
        HotkeyManager.register { [weak self] in self?.toggleCapture() }
        HotkeyManager.registerBoard { [weak self] in self?.toggleBoard() }
        HotkeyManager.registerAllEdit { [weak self] in self?.toggleAllEdit() }
        NotificationCenter.default.addObserver(forName: .openSettings, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.toggleSettings() }
        }
        NotificationCenter.default.addObserver(forName: .openTaskEditor, object: nil, queue: .main) { [weak self] note in
            guard let mode = note.object as? TaskEditorView.Mode else { return }
            MainActor.assumeIsolated { self?.showEditor(mode) }
        }
        NotificationCenter.default.addObserver(forName: .mcpSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartMCP() }
        }
        NotificationCenter.default.addObserver(forName: .boardWidthChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.board.applyWidth() }
        }
        startOrStopMCP()
        NotificationCenter.default.addObserver(forName: .jiraSettingsChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restartJiraAutoPull() }
        }
        restartJiraAutoPull()
        Task { _ = await scheduler.requestAuthorization() }

        if SharedModel.isUITesting {
            NSApp.activate(ignoringOtherApps: true)
            toggleBoard()
        }
    }

    private func toggleCapture() {
        if panel.isVisible { panel.hide(); return }
        showEditor(.create(columnID: nil))
    }

    private func showEditor(_ mode: TaskEditorView.Mode) {
        panel.show {
            TaskEditorView(mode: mode, onClose: { [weak self] in self?.panel.hide() })
                .modelContainer(SharedModel.container)
        }
    }

    private func toggleBoard() {
        if board.isVisible { board.hide(); return }
        showBoard()
    }

    private func showBoard() {
        board.show {
            BoardView(onClose: { [weak self] in self?.board.hide() })
                .modelContainer(SharedModel.container)
        }
    }

    /// 「重新打开」应用时要不要开看板(NemoNotch 提醒卡点击、Finder 再次打开应用都会触发)。
    enum ReopenAction { case showBoard, none }

    /// 看板不可见才打开;已可见不收起。
    static func reopenAction(boardVisible: Bool) -> ReopenAction {
        boardVisible ? .none : .showBoard
    }

    /// 不以 hasVisibleWindows 作判据:看板面板不是常规窗口,该值不可靠。
    /// 返回 false,不让 AppKit 再去重开常规窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Self.reopenAction(boardVisible: board.isVisible) == .showBoard { showBoard() }
        return false
    }

    private func toggleAllEdit() {
        if allEdit.isVisible { allEdit.hide(); return }
        allEdit.show {
            AllTasksEditorView(onClose: { [weak self] in self?.allEdit.hide() })
                .modelContainer(SharedModel.container)
        }
    }

    private func toggleSettings() {
        settings.toggle {
            SettingsView(onClose: { [weak self] in self?.settings.hide() })
                .modelContainer(SharedModel.container)
        }
    }

    /// Jira 定时自动拉取:间隔改变(通知)或启动时(重)建;0 = 关闭。
    private func restartJiraAutoPull() {
        jiraAutoPullTimer?.invalidate()
        jiraAutoPullTimer = nil
        let minutes = AppSettings.jiraAutoPullMinutes
        LogService.debug("autoPull minutes=\(minutes) configured=\(AppSettings.jiraConfigured)", category: "Jira")
        guard minutes > 0, AppSettings.jiraConfigured else { return }
        jiraAutoPullTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: true) { _ in
            Task { @MainActor in
                _ = await JiraPullRunner.pullNow(context: SharedModel.container.mainContext,
                                                 noticeOnSuccess: false)
            }
        }
    }

    private func startOrStopMCP() {
        if AppSettings.mcpEnabled {
            let handlers = MCPToolHandlers(context: SharedModel.container.mainContext)
            let server = MCPServer(port: UInt16(AppSettings.mcpPort),
                                   token: AppSettings.mcpToken, handlers: handlers)
            server.start()
            mcpServer = server
        } else {
            mcpServer?.stop()
            mcpServer = nil
        }
    }

    private func restartMCP() {
        mcpServer?.stop()
        mcpServer = nil
        startOrStopMCP()
    }
}
