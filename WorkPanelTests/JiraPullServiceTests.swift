import Testing
import Foundation
import SwiftData
@testable import WorkPanel

/// JiraPullService 合并规则测试:in-memory 容器 + 脚本化 fake fetcher,不发网络。
/// .serialized:多个用例共享 UserDefaults 的映射键,必须串行避免互踩。
@Suite(.serialized)
@MainActor
struct JiraPullServiceTests {

    // MARK: - 基座

    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: TodoTask.self, BoardColumn.self, Tag.self, DayPlan.self,
                                           configurations: config)
        return ModelContext(container)
    }

    private func issue(key: String,
                       summary: String = "远端标题",
                       statusCategoryKey: String = "indeterminate",
                       statusName: String = "待办",
                       priorityName: String? = "Medium",
                       duedateDay: String? = nil,
                       descriptionText: String? = nil,
                       epicName: String? = nil,
                       assigneeName: String? = nil,
                       reporterName: String? = nil) -> JiraIssue {
        JiraIssue(key: key, summary: summary, statusName: statusName,
                  statusCategoryKey: statusCategoryKey,
                  projectKey: String(key.split(separator: "-").first ?? ""),
                  priorityName: priorityName, duedateDay: duedateDay, descriptionText: descriptionText,
                  epicName: epicName, assigneeName: assigneeName, reporterName: reporterName)
    }

    private func seedColumns(_ names: [String], in ctx: ModelContext) throws -> [BoardColumn] {
        let cols = names.enumerated().map { BoardColumn(name: $1, order: $0) }
        cols.forEach { ctx.insert($0) }
        try ctx.save()
        return cols
    }

    /// 按脚本逐次返回;记录每次收到的 jql。首查可配置抛错;可设截断标志与第 2 次调用钩子。
    actor FakeFetcher: JiraFetching {
        private var scripts: [[JiraIssue]] = []
        private var _calls: [String] = []
        private var firstThrows: Error?
        private var truncationFlag = false
        private var secondCallHook: (@MainActor @Sendable () -> Void)?

        init(scripts: [[JiraIssue]] = [], firstThrows: Error? = nil) {
            self.scripts = scripts
            self.firstThrows = firstThrows
        }

        var calls: [String] { _calls }

        /// 追加后续各次调用的返回脚本。
        func schedules(_ pages: [JiraIssue]...) {
            scripts.append(contentsOf: pages)
        }

        func setTruncation(_ flag: Bool) { truncationFlag = flag }

        /// 第 2 次 search 返回前在 MainActor 执行(模拟拉取途中用户操作)。
        func onSecondCall(_ hook: @escaping @MainActor @Sendable () -> Void) {
            secondCallHook = hook
        }

        func search(jql: String) async throws -> JiraSearchResult {
            _calls.append(jql)
            if let e = firstThrows { firstThrows = nil; throw e }
            let page = scripts.isEmpty ? [] : scripts.removeFirst()
            if _calls.count == 2, let hook = secondCallHook { await hook() }
            return JiraSearchResult(issues: page, truncated: truncationFlag)
        }
    }

    private struct TestError: LocalizedError {
        var errorDescription: String? { "邮箱/API Token 无效(401)" }
    }

    private func pull(_ fetcher: FakeFetcher, into ctx: ModelContext,
                      dismissed: [String] = [], now: Date = Date(timeIntervalSince1970: 1000)) async -> JiraPullReport {
        await JiraPullService(fetcher: fetcher).pull(context: ctx, dismissedKeys: dismissed, now: now)
    }

    private func allTasks(_ ctx: ModelContext) throws -> [TodoTask] {
        try ctx.fetch(FetchDescriptor<TodoTask>())
    }

    // MARK: - 插入

    @Test func newIssueInsertsTaskWithKeyPrefixAndJiraTag() async throws {
        let ctx = try makeContext()
        let r = await pull(FakeFetcher(scripts: [[issue(key: "PROJ-1", summary: "修复登录",
                                                        priorityName: "High", duedateDay: "2026-11-20",
                                                        descriptionText: "描述")]]), into: ctx)
        #expect(r == JiraPullReport(inserted: 1, insertedTitles: ["[PROJ-1] 修复登录"]))
        let tasks = try allTasks(ctx)
        #expect(tasks.count == 1)
        let t = try #require(tasks.first)
        #expect(t.title == "[PROJ-1] 修复登录")
        #expect(t.notes == "描述")
        #expect(t.tags == ["jira"])
        #expect(t.jiraKey == "PROJ-1")
        #expect(t.columnID == nil)
        #expect(t.priority == .high)
        #expect(t.isCompleted == false)
        #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 1000))
    }

    @Test func newDoneIssueInsertsAsCompleted() async throws {
        let ctx = try makeContext()
        let now = Date(timeIntervalSince1970: 2000)
        let r = await pull(FakeFetcher(scripts: [[issue(key: "A-1", statusCategoryKey: "done")]]),
                           into: ctx, now: now)
        #expect(r == JiraPullReport(inserted: 1, insertedTitles: ["[A-1] 远端标题"]))   // 新建即 Done 也计入
        let t = try #require(try allTasks(ctx).first)
        #expect(t.isCompleted == true)
        #expect(t.completedAt == now)
    }

    // MARK: - 更新

    @Test func secondPullUpdatesUnchangedLocalTask() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1", summary: "旧标题")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        await fetcher.schedules([issue(key: "A-1", summary: "新标题")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(updated: 1))
        let t = try #require(try allTasks(ctx).first)
        #expect(t.title == "[A-1] 新标题")
        #expect(t.modifiedAt == Date(timeIntervalSince1970: 2000))
        #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 2000))
    }

    @Test func remoteFieldsOverwriteLocalEdits() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1", summary: "旧标题")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        // 本地改过:modifiedAt > jiraSyncedAt
        let t = try #require(try allTasks(ctx).first)
        t.title = "我的本地改"
        t.modifiedAt = Date(timeIntervalSince1970: 1500)
        await fetcher.schedules([issue(key: "A-1", summary: "远端新标题")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(updated: 1))
        #expect(t.title == "[A-1] 远端新标题")
        #expect(t.modifiedAt == Date(timeIntervalSince1970: 2000))
        #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 2000))
    }

    @Test func unchangedIssueLeavesTaskUntouched() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        await fetcher.schedules([issue(key: "A-1")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport())
        let t = try #require(try allTasks(ctx).first)
        #expect(t.modifiedAt == Date(timeIntervalSince1970: 1000))   // 无变化不抬修改时间
        #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 1000))
    }

    @Test func duplicateKeyInOnePageCountsOnce() async throws {
        let ctx = try makeContext()
        let r = await pull(FakeFetcher(scripts: [[issue(key: "A-1"), issue(key: "A-1")]]), into: ctx)
        #expect(r == JiraPullReport(inserted: 1, insertedTitles: ["[A-1] 远端标题"]))
        #expect(try allTasks(ctx).count == 1)
    }

    // MARK: - 完成同步

    @Test func openIssueReopensCompletedTask() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1", summary: "本地任务", priorityName: nil)]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        let t = try #require(try allTasks(ctx).first)
        t.isCompleted = true                        // 本地勾了完成,Jira 里仍是开放状态
        t.completedAt = Date(timeIntervalSince1970: 1500)
        t.snoozedUntil = Date(timeIntervalSince1970: 9000)
        try ctx.save()
        await fetcher.schedules([issue(key: "A-1", summary: "本地任务", priorityName: nil)])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(reopened: 1))  // 字段全同,只有完成翻转
        #expect(t.isCompleted == false)
        #expect(t.completedAt == nil)
        #expect(t.snoozedUntil == Date(timeIntervalSince1970: 9000))   // 不动
        #expect(t.modifiedAt == Date(timeIntervalSince1970: 2000))
        #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 2000))
    }

    @Test func remoteDoneCompletesLocalTask() async throws {
        let ctx = try makeContext()
        let t = TodoTask(title: "[A-1] 本地任务")
        t.jiraKey = "A-1"
        t.jiraSyncedAt = Date(timeIntervalSince1970: 1000)
        t.modifiedAt = Date(timeIntervalSince1970: 1000)
        ctx.insert(t)
        try ctx.save()
        let now = Date(timeIntervalSince1970: 2000)
        let r = await pull(FakeFetcher(scripts: [[issue(key: "A-1", statusCategoryKey: "done")]]),
                           into: ctx, now: now)
        #expect(r == JiraPullReport(updated: 1, completed: 1))   // 标题也跟远端
        #expect(t.isCompleted == true)
        #expect(t.completedAt == now)
        #expect(t.modifiedAt == now)
        #expect(t.jiraSyncedAt == now)
    }

    @Test func remoteDoneFlipsCompletionOnly() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        let t = try #require(try allTasks(ctx).first)
        await fetcher.schedules([issue(key: "A-1", statusCategoryKey: "done")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(completed: 1))
        #expect(t.isCompleted == true)
        #expect(t.completedAt == Date(timeIntervalSince1970: 2000))
        #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 2000))
    }

    // MARK: - 二段闭单

    @Test func absentClosedIssueGetsCompletedViaSecondQuery() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1", statusCategoryKey: "indeterminate")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        // 第二轮:主 JQL 已不返回该 issue(默认 JQL 排除 Done),二段查询返回其 Done 状态
        await fetcher.schedules([], [issue(key: "A-1", statusCategoryKey: "done")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(completed: 1))
        let t = try #require(try allTasks(ctx).first)
        #expect(t.isCompleted == true)
        let calls = await fetcher.calls
        #expect(calls.count == 3)   // 首轮 1 次(主查询命中,无二段);第二轮主查询 + 二段各 1 次
        #expect(try #require(calls.last).contains("issuekey IN"))
    }

    @Test func secondQueryAppliesRemoteFields() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1", assigneeName: "赵振华")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        // 第二轮:issue 滑出主 JQL(如被取消分配),二段查询带回未 Done 的最新字段
        await fetcher.schedules([], [issue(key: "A-1", summary: "新标题")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(updated: 1))
        let t = try #require(try allTasks(ctx).first)
        #expect(t.title == "[A-1] 新标题")
        #expect(t.jiraAssignee == nil)
        #expect(t.isCompleted == false)
    }

    // MARK: - denylist

    @Test func dismissedKeyIsNotReinserted() async throws {
        let ctx = try makeContext()
        let r = await pull(FakeFetcher(scripts: [[issue(key: "D-1")]]),
                           into: ctx, dismissed: ["D-1"])
        #expect(r == JiraPullReport(skipped: 1))
        #expect(try allTasks(ctx).isEmpty)
    }

    // MARK: - 重复任务与失败

    @Test func duplicateLocalTasksPickEarliest() async throws {
        let ctx = try makeContext()
        let old = TodoTask(title: "本地旧", createdAt: Date(timeIntervalSince1970: 100))
        old.jiraKey = "A-1"
        old.jiraSyncedAt = Date(timeIntervalSince1970: 1000)
        old.modifiedAt = Date(timeIntervalSince1970: 1000)
        let new = TodoTask(title: "本地新", createdAt: Date(timeIntervalSince1970: 200))
        new.jiraKey = "A-1"
        new.jiraSyncedAt = Date(timeIntervalSince1970: 1000)
        new.modifiedAt = Date(timeIntervalSince1970: 1000)
        ctx.insert(old); ctx.insert(new)
        try ctx.save()
        let r = await pull(FakeFetcher(scripts: [[issue(key: "A-1", summary: "远端")]]), into: ctx)
        #expect(r == JiraPullReport(updated: 1))
        #expect(old.title == "[A-1] 远端")   // 较早一条被更新
        #expect(new.title == "本地新")        // 另一条不动
    }

    @Test func authFailureLeavesStoreUntouchedAndReports() async throws {
        let ctx = try makeContext()
        let existing = TodoTask(title: "已有任务")
        ctx.insert(existing)
        try ctx.save()
        let r = await pull(FakeFetcher(firstThrows: TestError()), into: ctx)
        #expect(r.failedMessage?.contains("401") == true)
        #expect(r.inserted == 0 && r.updated == 0 && r.completed == 0 && r.skipped == 0)
        let tasks = try allTasks(ctx)
        #expect(tasks.count == 1 && tasks.first?.title == "已有任务")
        #expect(existing.title == "已有任务")
    }

    // MARK: - 截止日映射

    @Test func deadlineMapsToEndOfDay() async throws {
        let ctx = try makeContext()
        _ = await pull(FakeFetcher(scripts: [[issue(key: "A-1", duedateDay: "2026-11-20")]]), into: ctx)
        let t = try #require(try allTasks(ctx).first)
        let cal = Calendar.current
        let dayStart = cal.date(from: DateComponents(year: 2026, month: 11, day: 20))!
        #expect(t.deadline == cal.date(byAdding: DateComponents(hour: 23, minute: 59), to: dayStart))
    }

    // MARK: - 截断反馈

    @Test func truncatedFetchPropagatesToReport() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1")]])
        await fetcher.setTruncation(true)
        let r = await pull(fetcher, into: ctx)
        #expect(r.truncated == true)
        #expect(r.inserted == 1)
    }

    // MARK: - 拉取途中的并发删除

    /// 二段查询 await 期间任务被删除:不得复活、不得改写已删除模型、completed == 0。
    @Test func secondQuerySkipsTaskDeletedDuringPull() async throws {
        let ctx = try makeContext()
        let t = TodoTask(title: "[A-1] 本地任务")
        t.jiraKey = "A-1"
        ctx.insert(t)
        try ctx.save()
        let fetcher = FakeFetcher(scripts: [[], [issue(key: "A-1", statusCategoryKey: "done")]])
        await fetcher.onSecondCall {
            ctx.delete(t)
            try? ctx.save()
        }
        let r = await pull(fetcher, into: ctx)
        #expect(r.completed == 0)
        #expect(try allTasks(ctx).isEmpty)
    }

    // MARK: - Epic 标签

    @Test func epicNameBecomesTag() async throws {
        let ctx = try makeContext()
        _ = await pull(FakeFetcher(scripts: [[issue(key: "AAA-1", epicName: "1.5")]]), into: ctx)
        let t = try #require(try allTasks(ctx).first)
        #expect(t.tags == ["jira", "1.5"])
    }

    @Test func taskWithoutEpicKeepsOnlyJiraTag() async throws {
        let ctx = try makeContext()
        _ = await pull(FakeFetcher(scripts: [[issue(key: "AAA-1")]]), into: ctx)
        #expect(try allTasks(ctx).first?.tags == ["jira"])
    }

    // MARK: - 状态→列映射(按项目)

    @Test func insertWithMappingLandsInColumn() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses)
        defer {
            AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
            AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses)
        }
        let ctx = try makeContext()
        let cols = try seedColumns(["计划中", "开发中", "测试中"], in: ctx)
        AppSettings.jiraColumnMapping = ["OC": ["正在进行": "开发中"]]
        _ = await pull(FakeFetcher(scripts: [[issue(key: "OC-1", statusName: "正在进行")]]), into: ctx)
        let t = try #require(try allTasks(ctx).first)
        #expect(t.columnID == cols[1].id)
    }

    @Test func unmappedOrMissingColumnFallsBackToNil() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses)
        defer {
            AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
            AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses)
        }
        let ctx = try makeContext()
        _ = try seedColumns(["计划中"], in: ctx)
        AppSettings.jiraColumnMapping = ["OC": ["待办": "计划中", "正在进行": "不存在的列"]]
        let r = await pull(FakeFetcher(scripts: [[issue(key: "OC-1", statusName: "待办"),
                                                  issue(key: "OC-2", statusName: "正在进行")]]), into: ctx)
        #expect(r.inserted == 2)
        #expect(r.insertedTitles == ["[OC-1] 远端标题", "[OC-2] 远端标题"])   // 按远端返回顺序收集
        let byKey = Dictionary(uniqueKeysWithValues: try allTasks(ctx).map { ($0.jiraKey!, $0) })
        #expect(byKey["OC-1"]?.columnID != nil)          // 命中映射
        #expect(byKey["OC-2"]?.columnID == nil)          // 列名不存在 → nil(显示回退第一列)
        // 未映射状态(AAA 项目无映射)→ nil
        _ = await pull(FakeFetcher(scripts: [[issue(key: "AAA-1", statusName: "REVIEWING")]]), into: ctx)
        #expect(try allTasks(ctx).first { $0.jiraKey == "AAA-1" }?.columnID == nil)
    }

    @Test func statusChangeMovesUnmodifiedTask() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        defer { AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping) }
        let ctx = try makeContext()
        let cols = try seedColumns(["计划中", "开发中"], in: ctx)
        AppSettings.jiraColumnMapping = ["OC": ["待办": "计划中", "正在进行": "开发中"]]
        let fetcher = FakeFetcher(scripts: [[issue(key: "OC-1", statusName: "待办")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        let t = try #require(try allTasks(ctx).first)
        #expect(t.columnID == cols[0].id)
        await fetcher.schedules([issue(key: "OC-1", statusName: "正在进行")])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(t.columnID == cols[1].id)   // Jira 状态变化 → 挪列
    }

    @Test func pullMovesLocallyDraggedCardBackToMappedColumn() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        defer { AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping) }
        let ctx = try makeContext()
        let cols = try seedColumns(["计划中", "开发中", "测试中"], in: ctx)
        AppSettings.jiraColumnMapping = ["OC": ["待办": "计划中", "正在进行": "开发中"]]
        let fetcher = FakeFetcher(scripts: [[issue(key: "OC-1", statusName: "待办")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        let t = try #require(try allTasks(ctx).first)
        t.columnID = cols[2].id                       // 用户手动拖到「测试中」
        t.modifiedAt = Date(timeIntervalSince1970: 1500)
        try ctx.save()
        await fetcher.schedules([issue(key: "OC-1", statusName: "正在进行")])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(t.columnID == cols[1].id)   // 拖到「测试中」也被搬回映射列「开发中」
    }

    @Test func pullRecordsDiscoveredStatuses() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses)
        defer { AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses) }
        let ctx = try makeContext()
        _ = await pull(FakeFetcher(scripts: [[issue(key: "OC-1", statusName: "正在进行"),
                                              issue(key: "AAA-2", statusName: "待办")]]), into: ctx)
        let discovered = Set(AppSettings.jiraDiscoveredStatuses.map { "\($0.project)|\($0.status)" })
        #expect(discovered == ["OC|正在进行", "AAA|待办"])
    }

    // MARK: - 归档映射

    @Test func statusMappedToArchiveInsertsAsCompleted() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        defer { AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping) }
        let ctx = try makeContext()
        _ = try seedColumns(["计划中", "开发中"], in: ctx)
        AppSettings.jiraColumnMapping = ["AAA": ["已拒绝": JiraPullService.archiveMappingValue]]
        let r = await pull(FakeFetcher(scripts: [[issue(key: "AAA-1", statusName: "已拒绝")]]), into: ctx)
        #expect(r == JiraPullReport(inserted: 1, insertedTitles: ["[AAA-1] 远端标题"]))
        let t = try #require(try allTasks(ctx).first)
        #expect(t.isCompleted == true)   // statusCategory 非 done,靠归档映射完成
        #expect(t.columnID == nil)
    }

    @Test func removingArchiveMappingReopensTaskIntoMappedColumn() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        defer { AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping) }
        let ctx = try makeContext()
        let cols = try seedColumns(["计划中", "开发中"], in: ctx)
        AppSettings.jiraColumnMapping = ["AAA": ["已拒绝": JiraPullService.archiveMappingValue]]
        let fetcher = FakeFetcher(scripts: [[issue(key: "AAA-1", statusName: "已拒绝")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        AppSettings.jiraColumnMapping = ["AAA": ["已拒绝": "开发中"]]   // 用户把归档改回某一列
        await fetcher.schedules([issue(key: "AAA-1", statusName: "已拒绝")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(updated: 1, reopened: 1))
        let t = try #require(try allTasks(ctx).first)
        #expect(t.isCompleted == false)
        #expect(t.columnID == cols[1].id)
    }

    @Test func archiveMappingValueBeatsColumnNamedArchive() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        defer { AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping) }
        let ctx = try makeContext()
        _ = try seedColumns(["计划中", "归档"], in: ctx)
        AppSettings.jiraColumnMapping = ["AAA": ["已拒绝": JiraPullService.archiveMappingValue]]
        _ = await pull(FakeFetcher(scripts: [[issue(key: "AAA-1", statusName: "已拒绝")]]), into: ctx)
        let t = try #require(try allTasks(ctx).first)
        #expect(t.isCompleted == true)   // 走归档,不是名为「归档」的那一列
        #expect(t.columnID == nil)
    }

    @Test func missingMappedColumnClearsColumnOnUpdate() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        defer { AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping) }
        let ctx = try makeContext()
        let cols = try seedColumns(["计划中", "开发中"], in: ctx)
        AppSettings.jiraColumnMapping = ["OC": ["正在进行": "开发中"]]
        let fetcher = FakeFetcher(scripts: [[issue(key: "OC-1", statusName: "正在进行")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        BoardStore(context: ctx).delete(cols[1])   // 映射指向的列被删除,列内任务移到第一列
        try ctx.save()
        await fetcher.schedules([issue(key: "OC-1", statusName: "正在进行")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(updated: 1))
        #expect(try allTasks(ctx).first?.columnID == nil)   // 列名不存在 → nil(显示回退第一列)
    }

    @Test func secondQueryStatusesJoinDiscoveredStatuses() async throws {
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses)
        AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        defer {
            AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraDiscoveredStatuses)
            AppSettings.defaults.removeObject(forKey: AppSettings.Key.jiraColumnMapping)
        }
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        // 第二轮:A-1 滑出主 JQL,二段补查带回它的新状态
        await fetcher.schedules([], [issue(key: "A-1", statusName: "已暂停")])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        let discovered = Set(AppSettings.jiraDiscoveredStatuses.map { "\($0.project)|\($0.status)" })
        #expect(discovered == ["A|已暂停"])   // 整体替换为主查询 ∪ 二段补查
    }

    // MARK: - 发起人 / 负责人

    @Test func assigneeAndReporterAreStoredOnTask() async throws {
        let ctx = try makeContext()
        _ = await pull(FakeFetcher(scripts: [[issue(key: "A-1", assigneeName: "赵振华",
                                                    reporterName: "马金龙")]]), into: ctx)
        let t = try #require(try allTasks(ctx).first)
        #expect(t.jiraAssignee == "赵振华")
        #expect(t.jiraReporter == "马金龙")
    }

    @Test func clearedRemoteAssigneeClearsLocalAssignee() async throws {
        let ctx = try makeContext()
        let fetcher = FakeFetcher(scripts: [[issue(key: "A-1", assigneeName: "赵振华")]])
        _ = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 1000))
        await fetcher.schedules([issue(key: "A-1")])
        let r = await pull(fetcher, into: ctx, now: Date(timeIntervalSince1970: 2000))
        #expect(r == JiraPullReport(updated: 1))
        #expect(try allTasks(ctx).first?.jiraAssignee == nil)
    }

    // MARK: - 拉取摘要文案

    @Test func summaryMentionsReopenedAndDismissed() {
        #expect(JiraPullRunner.summary(
            JiraPullReport(inserted: 1, updated: 2, completed: 3, reopened: 4, skipped: 5))
            == "Jira 拉取:新增 1 · 更新 2 · 完成 3 · 重开 4 · 忽略 5")
    }

    // MARK: - 新任务 NemoNotch 提示文案

    @Test func toastContentNilWhenFailedOrNothingInserted() {
        #expect(JiraPullRunner.toastContent(JiraPullReport()) == nil)
        #expect(JiraPullRunner.toastContent(
            JiraPullReport(inserted: 2, insertedTitles: ["[A-1] 一", "[A-2] 二"],
                           failedMessage: "拉取失败")) == nil)
    }

    @Test func toastContentListsUpToThreeTitles() {
        let c = JiraPullRunner.toastContent(
            JiraPullReport(inserted: 3, insertedTitles: ["[A-1] 一", "[A-2] 二", "[A-3] 三"]))
        #expect(c?.title == "Jira 新增 3 个任务")
        #expect(c?.body == "[A-1] 一；[A-2] 二；[A-3] 三")
        let single = JiraPullRunner.toastContent(
            JiraPullReport(inserted: 1, insertedTitles: ["[A-1] 一"]))
        #expect(single?.title == "Jira 新增 1 个任务")
        #expect(single?.body == "[A-1] 一")
    }

    @Test func toastContentTruncatesBeyondThreeTitles() {
        let c = JiraPullRunner.toastContent(
            JiraPullReport(inserted: 5,
                           insertedTitles: ["[A-1] 一", "[A-2] 二", "[A-3] 三", "[A-4] 四", "[A-5] 五"]))
        #expect(c?.title == "Jira 新增 5 个任务")
        #expect(c?.body == "[A-1] 一；[A-2] 二；[A-3] 三；等 5 项")
    }
}
