import Foundation
import SwiftData

struct JiraPullReport: Equatable {
    var inserted = 0
    var insertedTitles: [String] = []  // 本次插入任务的标题("[KEY] summary",含新建即完成)
    var updated = 0        // Jira 字段确有变化的既有任务
    var completed = 0      // 本次被标完成(新建即完成计 inserted)
    var reopened = 0       // 本次由完成恢复为未完成
    var skipped = 0        // 命中忽略清单(denylist)而未插入
    var truncated = false  // JQL 结果超分页上限(5×50),只拉了前一部分
    var failedMessage: String?
}

/// Jira → WorkPanel 单向拉取合并引擎。规则(设计定稿):
/// - 按 `jiraKey` 去重(同 key 多条本地记录取 `createdAt` 最早)
/// - 完全镜像:Jira 给的字段每次拉取都以远端为准,本地改过也不例外;只在真有变化时才写
/// - 完成与 Jira 对齐,可进可退
/// - 二段补查:滑出 JQL 的未完成已关联 issue 用 `issuekey IN` 补查,与主查询走同一个 sync
/// - denylist 只抑制插入
/// 时间统一用注入的 `now`;刻意用普通 `save()`(不用 saveTracking),打点由本服务显式控制。
@MainActor
struct JiraPullService {
    private let fetcher: any JiraFetching

    init(fetcher: any JiraFetching) { self.fetcher = fetcher }

    /// 状态→列映射里的保留值:映射到它即视为归档(= 本地完成),不是看板列名。
    static let archiveMappingValue = "归档"

    func pull(context: ModelContext, dismissedKeys: [String], now: Date = .now) async -> JiraPullReport {
        var report = JiraPullReport()
        let dismissed = Set(dismissedKeys)

        let remoteResult: JiraSearchResult
        do {
            remoteResult = try await fetcher.search(jql: AppSettings.jiraJQL)
        } catch {
            report.failedMessage = "拉取失败:\(error.localizedDescription)"
            return report
        }
        report.truncated = remoteResult.truncated
        let remote = remoteResult.issues

        // 本地 jiraKey 索引;同 key 多条取 createdAt 最早为目标。
        // fetch 失败若吞成空表,远端 issue 会被当新任务整批插入(fail-open)——中止本轮。
        let tasks: [TodoTask]
        do { tasks = try context.fetch(FetchDescriptor<TodoTask>()) }
        catch {
            report.failedMessage = "读取本地任务失败:\(error.localizedDescription)"
            return report
        }
        var targetByKey = Self.earliestByKey(tasks)

        var remoteKeys = Set<String>()
        for issue in remote {
            remoteKeys.insert(issue.key)
            if let local = targetByKey[issue.key] {
                let change = sync(issue, to: local, now: now, context: context)
                if change.fieldsChanged { report.updated += 1 }
                if change.completionChanged { Self.countFlip(of: local, into: &report) }
            } else {
                guard !dismissed.contains(issue.key) else { report.skipped += 1; continue }   // 删除过的不再插入
                let t = TodoTask(title: "")
                t.jiraKey = issue.key
                sync(issue, to: t, now: now, context: context)
                context.insert(t)
                targetByKey[issue.key] = t
                report.insertedTitles.append(t.title)
                report.inserted += 1
            }
        }

        // 二段补查:已关联、未完成、且不在本次结果的 key(不排除 dismissed,避免数据陈旧);
        // 单次补查上限 = 一页(pageSize),超出留待下轮
        let absent = targetByKey
            .filter { !$0.value.isCompleted && !remoteKeys.contains($0.key) }
            .keys.sorted().prefix(JiraClient.pageSize)
        var seenIssues = remote   // 主查询 ∪ 二段补查见过的 issue,用于状态发现
        if !absent.isEmpty {
            let jql = "issuekey IN (" + absent.joined(separator: ", ") + ")"
            if let result = try? await fetcher.search(jql: jql) {
                seenIssues += result.issues
                // await 期间用户可能删除过任务:重新 fetch,拿到的都是活实例(已删的自然不在)
                let live = Self.earliestByKey((try? context.fetch(FetchDescriptor<TodoTask>())) ?? [])
                for issue in result.issues {
                    guard let local = live[issue.key] else { continue }
                    let change = sync(issue, to: local, now: now, context: context)
                    if change.fieldsChanged { report.updated += 1 }
                    if change.completionChanged { Self.countFlip(of: local, into: &report) }
                }
            }
        }

        // 记录本次发现过的 (项目, 状态),整体替换,供设置面板渲染映射行
        AppSettings.jiraDiscoveredStatuses = Set(seenIssues.map {
            JiraDiscoveredStatus(project: $0.projectKey, status: $0.statusName)
        }).sorted { ($0.project, $0.status) < ($1.project, $1.status) }

        TagStore(context: context).reconcileFromTasks()
        do { try context.save() }
        catch { report.failedMessage = "拉取完成,但写入存储失败:\(error.localizedDescription)" }
        return report
    }

    // MARK: - 字段映射

    /// Jira → 任务的单点同步(插入与更新共用):字段逐个比较后赋值,再对齐完成状态。
    /// columnID 由「项目×状态→列名」映射解析;未映射或列名不存在 → nil(显示回退第一列)。
    /// 返回是否有字段赋值、完成状态是否翻转;两者皆否时不碰任务对象
    /// (无变化的自动拉取若抬高 modifiedAt,导入导出合并会压掉另一台机器的本地改动)。
    /// 不触碰 startDate/recurrence/snoozedUntil/urgencyOverride/planOrder/boardOrder。
    private func sync(_ issue: JiraIssue, to t: TodoTask, now: Date, context: ModelContext)
        -> (fieldsChanged: Bool, completionChanged: Bool) {
        // 相同值赋值也会让 SwiftData 标记对象已变更,所以逐个先比再写
        var changed = false
        let title = "[\(issue.key)] \(issue.summary)"
        if t.title != title { t.title = title; changed = true }
        let notes = issue.descriptionText ?? ""
        if t.notes != notes { t.notes = notes; changed = true }
        let deadline = Self.deadline(fromDay: issue.duedateDay)
        if t.deadline != deadline { t.deadline = deadline; changed = true }
        let priorityRaw = Self.priority(from: issue.priorityName).rawValue
        if t.priorityRaw != priorityRaw { t.priorityRaw = priorityRaw; changed = true }
        var tags = ["jira"]
        if let epic = issue.epicName, epic != "jira" { tags.append(epic) }
        if t.tags != tags { t.tags = tags; changed = true }
        let columnID = Self.mappedColumnID(for: issue, in: context)
        if t.columnID != columnID { t.columnID = columnID; changed = true }
        if t.jiraAssignee != issue.assigneeName { t.jiraAssignee = issue.assigneeName; changed = true }
        if t.jiraReporter != issue.reporterName { t.jiraReporter = issue.reporterName; changed = true }

        // 完成与 Jira 对齐(远端 Done 或状态映射到归档);不动 snoozedUntil/recurrence,
        // 故不复用 TodoStore.reopen(它会清 snoozedUntil)
        let done = issue.isDone || Self.isMappedToArchive(issue)
        let flipped = done != t.isCompleted
        if flipped {
            t.isCompleted = done
            t.completedAt = done ? now : nil
        }
        if changed || flipped {
            t.modifiedAt = now
            t.jiraSyncedAt = now
        }
        return (changed, flipped)
    }

    /// 该 issue 的状态被映射到「归档」;判定先于列名查找(真有列叫「归档」也走归档)。
    private static func isMappedToArchive(_ issue: JiraIssue) -> Bool {
        AppSettings.jiraColumnMapping[issue.projectKey]?[issue.statusName] == archiveMappingValue
    }

    /// 项目×状态 → 列名 → 本地列 id;归档映射或任一环节缺失返回 nil。
    private static func mappedColumnID(for issue: JiraIssue, in context: ModelContext) -> UUID? {
        guard !isMappedToArchive(issue),
              let columnName = AppSettings.jiraColumnMapping[issue.projectKey]?[issue.statusName]
        else { return nil }
        let columns = (try? context.fetch(FetchDescriptor<BoardColumn>())) ?? []
        return columns.first { $0.name == columnName }?.id
    }

    /// 完成状态翻转的计数:按任务翻转后的状态计入 completed 或 reopened。
    private static func countFlip(of t: TodoTask, into report: inout JiraPullReport) {
        if t.isCompleted { report.completed += 1 } else { report.reopened += 1 }
    }

    /// 本地 jiraKey 索引;同 key 多条取 createdAt 最早为目标(主查询与二段补查共用)。
    private static func earliestByKey(_ tasks: [TodoTask]) -> [String: TodoTask] {
        var byKey: [String: TodoTask] = [:]
        for t in tasks {
            guard let k = t.jiraKey else { continue }
            if let existing = byKey[k], existing.createdAt <= t.createdAt { continue }
            byKey[k] = t
        }
        return byKey
    }

    /// Highest/Critical/High → high;Low/Lowest → low;其余(含 Medium、nil、站内自定义名)→ medium。
    private static func priority(from name: String?) -> Priority {
        switch name {
        case "Highest", "Critical", "High": .high
        case "Low", "Lowest": .low
        default: .medium
        }
    }

    /// "yyyy-MM-dd"(本地时区当日 00:00)折算为当日 23:59。
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func deadline(fromDay day: String?) -> Date? {
        guard let day, let start = dayFormatter.date(from: day) else { return nil }
        return Calendar.current.date(byAdding: DateComponents(hour: 23, minute: 59), to: start)
    }
}

/// 按钮与定时器共用的拉取入口:组装凭据、防重入、统一通知文案。
@MainActor
enum JiraPullRunner {
    private static var isRunning = false

    /// 返回 nil = 未配置凭据或已有一次拉取在进行。
    /// noticeOnSuccess: 手动拉取展示结果摘要;自动拉取只在失败时打扰。
    /// fetcher: 注入口(测试传脚本化替身);生产 nil → 按设置组装真 JiraClient。
    static func pullNow(context: ModelContext, noticeOnSuccess: Bool,
                        fetcher: (any JiraFetching)? = nil) async -> JiraPullReport? {
        guard AppSettings.jiraConfigured else {
            LogService.debug("pullNow skipped: not configured", category: "Jira")
            return nil
        }
        guard !isRunning else {
            LogService.debug("pullNow skipped: already running", category: "Jira")
            return nil
        }
        isRunning = true
        defer { isRunning = false }
        LogService.debug("pullNow start", category: "Jira")
        let report = await JiraPullService(
            fetcher: fetcher ?? JiraClient(domain: AppSettings.jiraDomain,
                                           email: AppSettings.jiraEmail,
                                           apiToken: AppSettings.jiraAPIToken)
        ).pull(context: context, dismissedKeys: AppSettings.jiraDismissedKeys)
        LogService.debug("pullNow done: \(summary(report))", category: "Jira")
        if noticeOnSuccess || report.failedMessage != nil {
            Notice.show(summary(report))
        }
        if let c = toastContent(report) {
            // bolt = Jira 的冲刺/闪电品牌意象;真 logo 需 NemoNotch 契约加 img: 前缀(待办)
            NemoNotchToast.show(app: "WorkPanel", title: c.title, body: c.body,
                                icon: "sf:bolt.fill", jumpBundleId: "com.nemo.BrightnessApp.WorkPanel")
        }
        return report
    }

    /// 有新任务时的 NemoNotch 卡片文案;失败或零新增返回 nil(不弹)。一次拉取只调一次 show。
    static func toastContent(_ r: JiraPullReport) -> (title: String, body: String)? {
        guard r.failedMessage == nil, r.inserted > 0 else { return nil }
        var body = r.insertedTitles.prefix(3).joined(separator: "；")
        if r.insertedTitles.count > 3 { body += "；等 \(r.insertedTitles.count) 项" }
        return (title: "Jira 新增 \(r.inserted) 个任务", body: body)
    }

    static func summary(_ r: JiraPullReport) -> String {
        if let msg = r.failedMessage { return msg }
        var text = "Jira 拉取:新增 \(r.inserted) · 更新 \(r.updated) · 完成 \(r.completed) · 重开 \(r.reopened) · 忽略 \(r.skipped)"
        if r.truncated {
            text += " · 结果超 \(JiraClient.maxPages * JiraClient.pageSize) 条已截断"
        }
        return text
    }
}
