import Foundation
import SwiftData

@Model
final class TodoTask {
    var id: UUID
    var title: String
    var notes: String
    var deadline: Date?
    var startDate: Date?
    var priorityRaw: Int
    var tags: [String]
    var isCompleted: Bool
    var completedAt: Date?
    var createdAt: Date
    var snoozedUntil: Date?
    var recurrenceRaw: String?
    var columnID: UUID?
    var boardOrder: Int
    var planOrder: Int = 0           // 开工规划页手动排序;仅 PlanningView 候选排序消费
    var urgencyOverride: Bool?
    var modifiedAt: Date = Date()    // 跨机器同步的最新者胜判定
    var jiraKey: String? = nil
    var jiraSyncedAt: Date? = nil      // 上次拉取实际改动这张卡的时刻(导出与 MCP 在用)
    var jiraAssignee: String? = nil   // Jira 经办人显示名;未分配或非 Jira 任务为 nil
    var jiraReporter: String? = nil   // Jira 报告人显示名;非 Jira 任务为 nil

    var priority: Priority {
        get { Priority(rawValue: priorityRaw) ?? .medium }
        set { priorityRaw = newValue.rawValue }
    }
    var recurrence: RecurrenceRule? {
        get { recurrenceRaw.flatMap(RecurrenceRule.init(rawValue:)) }
        set { recurrenceRaw = newValue?.rawValue }
    }

    static let urgentWindow: TimeInterval = 48 * 3600   // 48 小时内(含逾期)视为紧急

    var isImportant: Bool { priority != .low }          // 高/中 = 重要

    func isUrgent(asOf now: Date = .now) -> Bool {
        if let o = urgencyOverride { return o }
        guard let d = deadline else { return false }
        return d <= now.addingTimeInterval(Self.urgentWindow)
    }

    /// Jira 卡的人名行文案(卡片与详情共用):发起人 → 负责人。
    /// 两人相同只显示一个名字;未分配显示「未分配」;非 Jira 卡或两人皆无时为 nil。
    var jiraPeopleLine: String? {
        guard jiraKey != nil else { return nil }
        switch (jiraReporter, jiraAssignee) {
        case let (reporter?, assignee?) where reporter == assignee: return reporter
        case let (reporter?, assignee?): return "\(reporter) → \(assignee)"
        case let (reporter?, nil): return "\(reporter) → 未分配"
        case (nil, let assignee?): return assignee
        case (nil, nil): return nil
        }
    }

    init(title: String,
         notes: String = "",
         deadline: Date? = nil,
         priority: Priority = .medium,
         tags: [String] = [],
         recurrence: RecurrenceRule? = nil,
         urgencyOverride: Bool? = nil,
         createdAt: Date = .now,
         columnID: UUID? = nil,
         boardOrder: Int = 0) {
        self.id = UUID()
        self.title = title
        self.notes = notes
        self.deadline = deadline
        self.priorityRaw = priority.rawValue
        self.tags = tags
        self.isCompleted = false
        self.completedAt = nil
        self.createdAt = createdAt
        self.snoozedUntil = nil
        self.recurrenceRaw = recurrence?.rawValue
        self.columnID = columnID
        self.boardOrder = boardOrder
        self.urgencyOverride = urgencyOverride
    }
}

extension TodoTask: @preconcurrency Timestamped {}
