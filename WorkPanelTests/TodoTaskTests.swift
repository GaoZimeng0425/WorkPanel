import Foundation
import Testing
import SwiftData
@testable import WorkPanel

@MainActor
struct TodoTaskTests {
    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: TodoTask.self, configurations: config)
        return ModelContext(container)
    }

    @Test func defaultsAreSane() {
        let task = TodoTask(title: "写周报")
        #expect(task.title == "写周报")
        #expect(task.notes == "")
        #expect(task.priority == .medium)
        #expect(task.deadline == nil)
        #expect(task.tags.isEmpty)
        #expect(task.isCompleted == false)
        #expect(task.recurrence == nil)
    }

    @Test func priorityAndRecurrenceRoundTripThroughStorage() throws {
        let context = try makeContext()
        let task = TodoTask(title: "回邮件", priority: .high,
                            tags: ["客户A"], recurrence: .weekly)
        context.insert(task)
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<TodoTask>())
        #expect(fetched.count == 1)
        #expect(fetched.first?.priority == .high)
        #expect(fetched.first?.recurrence == .weekly)
        #expect(fetched.first?.tags == ["客户A"])
    }

    @Test func isImportantFollowsPriority() {
        #expect(TodoTask(title: "a", priority: .high).isImportant)
        #expect(TodoTask(title: "a", priority: .medium).isImportant)
        #expect(!TodoTask(title: "a", priority: .low).isImportant)
    }

    @Test func isUrgentDerivesFromDeadlineWhenNoOverride() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(!TodoTask(title: "无截止").isUrgent(asOf: now))
        #expect(TodoTask(title: "1小时后", deadline: now.addingTimeInterval(3600)).isUrgent(asOf: now))
        #expect(TodoTask(title: "已逾期", deadline: now.addingTimeInterval(-3600)).isUrgent(asOf: now))
        #expect(!TodoTask(title: "72小时后", deadline: now.addingTimeInterval(72 * 3600)).isUrgent(asOf: now))
    }

    @Test func urgencyOverrideWinsOverDeadline() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(TodoTask(title: "无截止但强制紧急", urgencyOverride: true).isUrgent(asOf: now))
        #expect(!TodoTask(title: "逾期但强制不紧急", deadline: now.addingTimeInterval(-3600),
                          urgencyOverride: false).isUrgent(asOf: now))
    }

    @Test func startDateDefaultsNilAndIsSettable() {
        let t = TodoTask(title: "带开始")
        #expect(t.startDate == nil)
        let d = Date(timeIntervalSince1970: 1000)
        t.startDate = d
        #expect(t.startDate == d)
    }

    // MARK: - Jira 人名行

    private func jiraTask(reporter: String?, assignee: String?) -> TodoTask {
        let t = TodoTask(title: "x")
        t.jiraKey = "AAA-1"
        t.jiraReporter = reporter
        t.jiraAssignee = assignee
        return t
    }

    @Test func jiraPeopleLineMergesWhenReporterIsAssignee() {
        #expect(jiraTask(reporter: "高子蒙", assignee: "高子蒙").jiraPeopleLine == "高子蒙")
    }

    @Test func jiraPeopleLineShowsReporterThenAssignee() {
        #expect(jiraTask(reporter: "马金龙", assignee: "赵振华").jiraPeopleLine == "马金龙 → 赵振华")
    }

    @Test func jiraPeopleLineMarksUnassigned() {
        #expect(jiraTask(reporter: "马金龙", assignee: nil).jiraPeopleLine == "马金龙 → 未分配")
    }

    @Test func jiraPeopleLineShowsAssigneeAloneWhenNoReporter() {
        #expect(jiraTask(reporter: nil, assignee: "赵振华").jiraPeopleLine == "赵振华")
    }

    @Test func jiraPeopleLineNilWithoutPeopleOrJiraKey() {
        #expect(jiraTask(reporter: nil, assignee: nil).jiraPeopleLine == nil)
        let plain = TodoTask(title: "x")          // 非 Jira 卡即使带名字也不显示
        plain.jiraAssignee = "赵振华"
        #expect(plain.jiraPeopleLine == nil)
    }

    @Test func jiraPeopleLineKeepsLongNamesIntact() {
        #expect(jiraTask(reporter: "juhao.pan 潘炬豪", assignee: "WanLi 宋万里").jiraPeopleLine
                == "juhao.pan 潘炬豪 → WanLi 宋万里")
    }
}
