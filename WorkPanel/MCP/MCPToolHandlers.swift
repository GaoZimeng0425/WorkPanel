// WorkPanel/MCP/MCPToolHandlers.swift
import Foundation
import SwiftData

enum ToolError: Error, CustomStringConvertible {
    case notFound(String)
    case badArgument(String)

    var description: String {
        switch self {
        case .notFound(let m): return m
        case .badArgument(let m): return m
        }
    }
}

struct UpdateResult: Codable {
    let task: TaskDTO
    let next: TaskDTO?
}

/// pull_jira 的返回:成功时 pulled=true + 全量计数与新增明细;
/// 未配置/防重入时 pulled=false + reason(不抛错,让客户端能自解释)。
struct PullJiraResult: Codable {
    let pulled: Bool
    let reason: String?
    var inserted = 0
    var insertedTitles: [String] = []
    var updated = 0
    var completed = 0
    var reopened = 0
    var skipped = 0
    var truncated = false
    var failedMessage: String?

    init(pulled: Bool, reason: String?) {
        self.pulled = pulled
        self.reason = reason
    }

    init(report: JiraPullReport) {
        pulled = true
        reason = nil
        inserted = report.inserted
        insertedTitles = report.insertedTitles
        updated = report.updated
        completed = report.completed
        reopened = report.reopened
        skipped = report.skipped
        truncated = report.truncated
        failedMessage = report.failedMessage
    }
}

@MainActor
final class MCPToolHandlers {
    private let context: ModelContext
    private let todo: TodoStore
    private let board: BoardStore
    private let tags: TagStore
    private let scheduler: ReminderScheduler
    private let jiraFetcher: (any JiraFetching)?

    init(context: ModelContext, scheduler: ReminderScheduler = ReminderScheduler(),
         jiraFetcher: (any JiraFetching)? = nil) {
        self.context = context
        self.todo = TodoStore(context: context)
        self.board = BoardStore(context: context)
        self.tags = TagStore(context: context)
        self.scheduler = scheduler
        self.jiraFetcher = jiraFetcher
    }

    /// Routes an MCP tool name + arguments object to its handler, returning a JSON text payload.
    func call(_ name: String, _ args: JSONValue) async throws -> String {
        switch name {
        case "list_tasks":   return try listTasks(args)
        case "get_task":     return try getTask(args)
        case "list_columns": return try listColumns()
        case "list_jira_tasks": return try listJiraTasks(args)
        case "create_task":  return try await createTask(args)
        case "update_task":  return try await updateTask(args)
        case "delete_task":   return try deleteTask(args)
        case "move_task":     return try moveTask(args)
        case "pull_jira":     return try await pullJira()
        default: throw ToolError.badArgument("Unknown tool: \(name)")
        }
    }

    // MARK: - Read tools

    private func listTasks(_ args: JSONValue) throws -> String {
        var tasks = (try? context.fetch(FetchDescriptor<TodoTask>())) ?? []
        if let completed = args["completed"]?.boolValue {
            tasks = tasks.filter { $0.isCompleted == completed }
        }
        if let s = args["columnID"]?.stringValue, let col = UUID(uuidString: s) {
            tasks = tasks.filter { $0.columnID == col }
        }
        if let tag = args["tag"]?.stringValue {
            tasks = tasks.filter { $0.tags.contains(tag) }
        }
        if let p = args["priority"]?.stringValue, let pr = Priority(apiName: p) {
            tasks = tasks.filter { $0.priority == pr }
        }
        if args.contains("dueBefore") {
            guard let s = args["dueBefore"]?.stringValue, let date = ISO8601Date.date(s) else {
                throw ToolError.badArgument("Invalid 'dueBefore'")
            }
            tasks = tasks.filter { ($0.deadline ?? .distantFuture) < date }
        }
        if args.contains("startAfter") {
            guard let s = args["startAfter"]?.stringValue, let date = ISO8601Date.date(s) else {
                throw ToolError.badArgument("Invalid 'startAfter'")
            }
            tasks = tasks.filter { ($0.startDate ?? .distantPast) >= date }
        }
        return try encode(tasks.map(dto))
    }

    private func getTask(_ args: JSONValue) throws -> String {
        try encode(dto(fetchTask(requireID(args))))
    }

    private func listColumns() throws -> String {
        try encode(board.columns().map(ColumnDTO.init))
    }

    private func listJiraTasks(_ args: JSONValue) throws -> String {
        var tasks = ((try? context.fetch(FetchDescriptor<TodoTask>())) ?? [])
            .filter { $0.jiraKey != nil }
        if let completed = args["completed"]?.boolValue {
            tasks = tasks.filter { $0.isCompleted == completed }
        }
        return try encode(tasks.map(dto))
    }

    // MARK: - Create / update

    private func createTask(_ args: JSONValue) async throws -> String {
        guard let title = args["title"]?.stringValue, !title.isEmpty else {
            throw ToolError.badArgument("Missing 'title'")
        }
        var parsed = ParsedInput()
        parsed.title = title
        parsed.priority = args["priority"]?.stringValue.flatMap(Priority.init(apiName:)) ?? .medium
        parsed.tags = args["tags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if let s = args["recurrence"]?.stringValue {
            guard let rule = RecurrenceRule(rawValue: s) else {
                throw ToolError.badArgument("Invalid 'recurrence'")
            }
            parsed.recurrence = rule
        }
        if let u = args["urgent"]?.boolValue { parsed.urgencyOverride = u }
        if args.contains("deadline"), args["deadline"]?.isNull != true {
            guard let s = args["deadline"]?.stringValue, let date = ISO8601Date.date(s) else {
                throw ToolError.badArgument("Invalid 'deadline'")
            }
            parsed.deadline = date
        }
        var startDate: Date? = nil
        if args.contains("startDate"), args["startDate"]?.isNull != true {
            guard let s = args["startDate"]?.stringValue, let date = ISO8601Date.date(s) else {
                throw ToolError.badArgument("Invalid 'startDate'")
            }
            startDate = date
        }
        // validate columnID (if provided) before mutating anything
        var targetColumn: UUID? = nil
        if let s = args["columnID"]?.stringValue {
            guard let col = UUID(uuidString: s),
                  board.columns().contains(where: { $0.id == col }) else {
                throw ToolError.badArgument("Unknown columnID")
            }
            targetColumn = col
        }
        let notes = args["notes"]?.stringValue ?? ""
        let task = todo.add(parsed, notes: notes)
        task.startDate = startDate
        if let targetColumn { board.setColumn(task, to: targetColumn) }
        tags.register(names: task.tags)
        try context.saveTracking()
        await scheduler.schedule(for: task)
        return try encode(dto(task))
    }

    private func updateTask(_ args: JSONValue) async throws -> String {
        let task = try fetchTask(requireID(args))
        // validate before mutating(同 createTask 纪律):校验晚于落盘会让被拒的请求部分生效
        if args.contains("completed"),
           args["completed"]?.boolValue == nil,
           args["completed"]?.isNull != true {
            throw ToolError.badArgument("Invalid 'completed'")
        }
        if let v = args["title"]?.stringValue { task.title = v }
        if let v = args["notes"]?.stringValue { task.notes = v }
        if args.contains("deadline") {
            if args["deadline"]?.isNull == true { task.deadline = nil }
            else if let s = args["deadline"]?.stringValue, let d = ISO8601Date.date(s) { task.deadline = d }
            else { throw ToolError.badArgument("Invalid 'deadline'") }
        }
        if args.contains("startDate") {
            if args["startDate"]?.isNull == true { task.startDate = nil }
            else if let s = args["startDate"]?.stringValue, let d = ISO8601Date.date(s) { task.startDate = d }
            else { throw ToolError.badArgument("Invalid 'startDate'") }
        }
        if let v = args["priority"]?.stringValue, let p = Priority(apiName: v) { task.priority = p }
        if let arr = args["tags"]?.arrayValue { task.tags = arr.compactMap(\.stringValue) }
        if args.contains("recurrence") {
            if args["recurrence"]?.isNull == true { task.recurrence = nil }
            else if let s = args["recurrence"]?.stringValue, let r = RecurrenceRule(rawValue: s) { task.recurrence = r }
            else { throw ToolError.badArgument("Invalid 'recurrence'") }
        }
        if args.contains("urgent") {
            if args["urgent"]?.isNull == true { task.urgencyOverride = nil }
            else if let b = args["urgent"]?.boolValue { task.urgencyOverride = b }
            else { throw ToolError.badArgument("Invalid 'urgent'") }
        }
        tags.register(names: task.tags)
        try context.saveTracking()

        if args["completed"]?.boolValue == true {
            var next: TodoTask? = nil
            if !task.isCompleted {
                next = todo.complete(task)
                try context.saveTracking()
                scheduler.cancel(for: task)
                if let next { await scheduler.schedule(for: next) }
            }
            return try encode(UpdateResult(task: dto(task), next: next.map(dto)))
        }
        if args["completed"]?.boolValue == false, task.isCompleted {
            todo.reopen(task)
            try context.saveTracking()
        }
        scheduler.cancel(for: task)
        await scheduler.schedule(for: task)
        return try encode(UpdateResult(task: dto(task), next: nil))
    }

    /// 触发一次 Jira 拉取(与看板按钮/定时器同走 JiraPullRunner:防重入、日志、Notice 共用)。
    /// noticeOnSuccess=true 沿手动按钮形态(用户拍板);未配置/已在拉取不抛错,reason 自解释。
    /// 副作用:测试进程里 Notice 面板会闪现 1.8s(不抢 key、忽略鼠标),见 plan 文档已接受项。
    private func pullJira() async throws -> String {
        guard AppSettings.jiraConfigured else {
            return try encode(PullJiraResult(pulled: false, reason: "Jira not configured"))
        }
        guard let report = await JiraPullRunner.pullNow(context: context, noticeOnSuccess: true,
                                                        fetcher: jiraFetcher) else {
            return try encode(PullJiraResult(pulled: false, reason: "a pull is already running"))
        }
        return try encode(PullJiraResult(report: report))
    }

    private func deleteTask(_ args: JSONValue) throws -> String {
        let id = try requireID(args)
        let task = try fetchTask(id)
        scheduler.cancel(for: task)
        todo.delete(task)
        try context.saveTracking()
        return try encode(["deleted": id.uuidString])
    }

    private func moveTask(_ args: JSONValue) throws -> String {
        let task = try fetchTask(requireID(args))
        if args.contains("columnID"), args["columnID"]?.isNull == true {
            board.setColumn(task, to: nil)
        } else if let s = args["columnID"]?.stringValue, let col = UUID(uuidString: s) {
            guard board.columns().contains(where: { $0.id == col }) else {
                throw ToolError.badArgument("Unknown columnID")
            }
            if let index = args["index"]?.intValue {
                board.move(task, to: col, at: index)
            } else {
                board.setColumn(task, to: col)
            }
        } else {
            throw ToolError.badArgument("Missing 'columnID'")
        }
        try context.saveTracking()
        return try encode(dto(task))
    }

    // MARK: - Helpers

    private func encode<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private func columnName(for id: UUID?) -> String? {
        guard let id else { return nil }
        return board.columns().first { $0.id == id }?.name
    }

    private func dto(_ task: TodoTask) -> TaskDTO {
        TaskDTO(task, columnName: columnName(for: task.columnID))
    }

    private func requireID(_ args: JSONValue) throws -> UUID {
        guard let s = args["id"]?.stringValue, let id = UUID(uuidString: s) else {
            throw ToolError.badArgument("Missing or invalid 'id'")
        }
        return id
    }

    private func fetchTask(_ id: UUID) throws -> TodoTask {
        let all = (try? context.fetch(FetchDescriptor<TodoTask>())) ?? []
        guard let task = all.first(where: { $0.id == id }) else {
            throw ToolError.notFound("No task with id \(id.uuidString)")
        }
        return task
    }
}
