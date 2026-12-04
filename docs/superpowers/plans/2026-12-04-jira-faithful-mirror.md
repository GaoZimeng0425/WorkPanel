# Jira 卡忠实镜像 + 发起人/负责人 + 归档映射 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Jira 卡每次拉取都忠实反映 Jira(字段无条件跟远端、完成可进可退),卡片与详情显示发起人/负责人,详情可跳转 Jira 页面,状态→列映射可选「归档」。

**Architecture:** `JiraClient` 多拉 `assignee`/`reporter` 并落到 `JiraIssue` 与 `TodoTask` 的两个新属性;`JiraPullService` 的合并逻辑收敛为单点 `sync`(字段逐个比较后赋值 + 完成状态对齐),主循环与二段查询共用;归档是映射表里的保留值「归档」。展示层只读两个属性,文案规则是 `TodoTask` 上的纯计算属性。

**Tech Stack:** Swift 6、SwiftUI、SwiftData(`@Model` 轻量迁移)、Swift Testing。

**Spec:** docs/superpowers/specs/2026-12-04-jira-faithful-mirror-design.md

## Global Constraints

- 测试只跑单元包,不跑、不新增任何 UI 测试。全量命令:`xcodebuild test -project WorkPanel.xcodeproj -scheme WorkPanel -destination 'platform=macOS' -only-testing:WorkPanelTests CODE_SIGNING_ALLOWED=NO`,用 `rtk test` 包一层只看失败。只跑单个套件时在 `WorkPanelTests` 后接 `/<Suite>`。下文 `$TEST` 指全量命令,`$TEST/<Suite>` 指接了套件名的形式。
- 提交用 Conventional Commits 带 scope;`git add` 只加明确路径,不带 `.zcode/`、`skills-lock.json`
- `TodoTask` 新属性必须是带默认值的可选属性(轻量迁移)
- 摘要文案逐字:`Jira 拉取:新增 N · 更新 N · 完成 N · 重开 N · 忽略 N`
- 映射保留值逐字:`"归档"`;人名行分隔符逐字:`" → "`;未分配文案逐字:`"未分配"`
- 完成与恢复都不动 `snoozedUntil` 与 `recurrence`
- 代码注释用简体中文,密度与风格匹配周边

## Review Focus

1. `displayName` 是纯空白(非空串)→ 视作无人,否则卡片显示一个空白名字。Task 1 `parseTreatsBlankDisplayNameAsMissing`
2. 两个长英文名并列 → 文案完整拼出,截断只发生在视图层。Task 4 `jiraPeopleLineKeepsLongNamesIntact`
3. 无变化的自动拉取(每 5 分钟)抬高 `modifiedAt` → 导出合并时压掉另一台机器的本地改动。Task 2 `unchangedIssueLeavesTaskUntouched`
4. 同一页里 key 重复 → 只插一张、只计一次新增。Task 2 `duplicateKeyInOnePageCountsOnce`
5. 映射指向的列被删除后,既有卡下次拉取 → 回到第一列而不是留在孤儿列。Task 3 `missingMappedColumnClearsColumnOnUpdate`

---

### Task 1: 人名数据链路(JiraClient → JiraIssue → TodoTask → SyncTaskDTO)

**Files:**
- Modify: `WorkPanel/Sync/Jira/JiraClient.swift:49`(请求字段)、`:4-17`(`JiraIssue`)、`:107-123`(`parseIssues`)、`:169-176`(`FieldsDTO`)
- Modify: `WorkPanel/Models/TodoTask.swift:23-24`
- Modify: `WorkPanel/Sync/SyncDocument.swift:21-22,30,41`
- Test: `WorkPanelTests/JiraClientTests.swift`、`WorkPanelTests/SyncDocumentTests.swift`

**Interfaces:**
- Produces: `JiraIssue.assigneeName: String?`、`JiraIssue.reporterName: String?`(末尾可选属性,现有构造调用不必改);`TodoTask.jiraAssignee: String?`、`TodoTask.jiraReporter: String?`

- [ ] **Step 1: 写失败的测试**

`JiraClientTests` 末尾加一节:

```swift
// MARK: - 发起人 / 负责人

@Test func parseExtractsAssigneeAndReporterNames() throws {
    var j = issueJSON(key: "OC-1")
    var f = j["fields"] as! [String: Any]
    f["assignee"] = ["displayName": "赵振华"]
    f["reporter"] = ["displayName": "马金龙"]
    j["fields"] = f
    let (issues, _) = try JiraClient.parseIssues(try responseData(issues: [j]))
    #expect(issues.first?.assigneeName == "赵振华")
    #expect(issues.first?.reporterName == "马金龙")
}

@Test func parseTreatsUnassignedAndMissingAsNil() throws {
    var j = issueJSON(key: "OC-2")
    var f = j["fields"] as! [String: Any]
    f["assignee"] = NSNull()
    j["fields"] = f
    let (issues, _) = try JiraClient.parseIssues(try responseData(issues: [j]))
    #expect(issues.first?.assigneeName == nil)     // assignee 为 null
    #expect(issues.first?.reporterName == nil)     // 字段缺失
}

@Test func parseTreatsBlankDisplayNameAsMissing() throws {
    var j = issueJSON(key: "OC-3")
    var f = j["fields"] as! [String: Any]
    f["assignee"] = ["displayName": "  "]
    f["reporter"] = ["displayName": ""]
    j["fields"] = f
    let (issues, _) = try JiraClient.parseIssues(try responseData(issues: [j]))
    #expect(issues.first?.assigneeName == nil)
    #expect(issues.first?.reporterName == nil)
}
```

`SyncDocumentTests` 末尾加:

```swift
@Test func taskDTORoundTripsJiraPeople() throws {
    let t = TodoTask(title: "x")
    t.jiraAssignee = "赵振华"
    t.jiraReporter = "马金龙"
    let back = try SyncDocument.decoder.decode(
        SyncTaskDTO.self, from: try SyncDocument.encoder.encode(SyncTaskDTO(t)))
    let restored = TodoTask(title: "新模型")
    back.apply(to: restored)
    #expect(restored.jiraAssignee == "赵振华")
    #expect(restored.jiraReporter == "马金龙")
}

@Test func taskDTOMissingJiraPeopleDecodesAsNil() throws {
    // 升级前导出的文档没有人名键 → 解码回 nil
    let t = TodoTask(title: "x")
    let data = try SyncDocument.encoder.encode(SyncTaskDTO(t))
    #expect(!(String(data: data, encoding: .utf8) ?? "").contains("jiraAssignee"))
    let back = try SyncDocument.decoder.decode(SyncTaskDTO.self, from: data)
    #expect(back.jiraAssignee == nil && back.jiraReporter == nil)
}
```

- [ ] **Step 2: 跑测试,确认失败**

Run: `rtk test $TEST/JiraClientTests`
Expected: 构建失败,`JiraIssue` 没有 `assigneeName`、`TodoTask` 没有 `jiraAssignee`

- [ ] **Step 3: 实现**

- `JiraClient.fields` 追加 `"assignee"`、`"reporter"`。
- `private nonisolated struct UserDTO: Codable { var displayName: String? }`,带计算属性 `name: String?`:`displayName` 去首尾空白后为空则 nil。
- `FieldsDTO` 加 `assignee: UserDTO?`、`reporter: UserDTO?`;`parseIssues` 里映射到 `JiraIssue` 新属性。
- `TodoTask` 在 `jiraSyncedAt` 之后加 `jiraAssignee: String? = nil`、`jiraReporter: String? = nil`。
- `SyncTaskDTO` 加同名两个可选属性,`init(_:)` 与 `apply(to:)` 各带一行。

- [ ] **Step 4: 跑测试,确认通过**

Run: `rtk test $TEST/JiraClientTests` 与 `rtk test $TEST/SyncDocumentTests`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add WorkPanel/Sync/Jira/JiraClient.swift WorkPanel/Models/TodoTask.swift WorkPanel/Sync/SyncDocument.swift WorkPanelTests/JiraClientTests.swift WorkPanelTests/SyncDocumentTests.swift
git commit -m "feat(jira): parse assignee and reporter into task fields"
```

---

### Task 2: 合并规则——完全镜像、完成双向、报告

**Files:**
- Modify: `WorkPanel/Sync/Jira/JiraPullService.swift:4-12`(`JiraPullReport`)、`:27-114`(`pull`)、`:116-147`(`apply` / `mappedColumnID` / `markCompleted`)、`:218-225`(`summary`)
- Modify: `WorkPanel/MCP/MCPToolHandlers.swift:23-50`(`PullJiraResult`)
- Modify: `WorkPanel/Models/TodoTask.swift:24`(`jiraSyncedAt` 注释)
- Test: `WorkPanelTests/JiraPullServiceTests.swift`、`WorkPanelTests/MCPToolHandlersTests.swift`

**Interfaces:**
- Consumes: Task 1 的 `JiraIssue.assigneeName` / `reporterName`、`TodoTask.jiraAssignee` / `jiraReporter`
- Also produces: `private static func earliestByKey(_ tasks: [TodoTask]) -> [String: TodoTask]`(同 key 多条取 `createdAt` 最早)
- Produces: `JiraPullReport.reopened: Int`(默认 0,位于 `completed` 之后);`PullJiraResult.reopened: Int`;`JiraPullReport.skipped` 语义改为「命中忽略清单而未插入」;Task 3 复用 `private func sync(_:to:now:context:) -> (fieldsChanged: Bool, completionChanged: Bool)`

- [ ] **Step 1: 改写与新增测试**

`issue()` 夹具加参数 `assigneeName: String? = nil, reporterName: String? = nil` 并透传。

改写现有用例:

```swift
@Test func remoteFieldsOverwriteLocalEdits() async throws {   // 原 locallyModifiedTaskWinsOnPull
    // 夹具同原用例
    #expect(r == JiraPullReport(updated: 1))
    #expect(t.title == "[A-1] 远端新标题")
    #expect(t.modifiedAt == Date(timeIntervalSince1970: 2000))
    #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 2000))
}

@Test func openIssueReopensCompletedTask() async throws {     // 原 completedLocalTaskStaysCompleted
    // 先用 issue(key: "A-1", summary: "本地任务", priorityName: nil) 拉取插入,再本地完成并设 snoozedUntil = 9000
    // 用同一 issue 再拉取(now: 2000)
    #expect(r == JiraPullReport(reopened: 1))                // 字段全同,只有完成翻转
    #expect(t.isCompleted == false && t.completedAt == nil)
    #expect(t.snoozedUntil == Date(timeIntervalSince1970: 9000))
    #expect(t.modifiedAt == Date(timeIntervalSince1970: 2000))
    #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 2000))
}

@Test func remoteDoneCompletesLocalTask() async throws {      // 断言更新
    // 夹具同原用例
    #expect(r == JiraPullReport(updated: 1, completed: 1))   // 标题也跟远端
    #expect(t.modifiedAt == now && t.jiraSyncedAt == now)
}

@Test func pullMovesLocallyDraggedCardBackToMappedColumn() async throws {   // 原 locallyMovedTaskNotRelocatedByPull
    // 夹具同原用例
    #expect(t.columnID == cols[1].id)   // 拖到「测试中」也被搬回映射列「开发中」
}

@Test func dismissedKeyIsNotReinserted() async throws {
    #expect(r == JiraPullReport(skipped: 1))
}
```

删除 `remoteDoneOnLocallyModifiedTaskCompletesWithoutLosingProtection`(其情形已由 `remoteDoneCompletesLocalTask` 覆盖)。

新增用例:

```swift
@Test func unchangedIssueLeavesTaskUntouched() async throws {
    // 两次拉取同一个 issue(key: "A-1"),now 分别为 1000、2000
    #expect(r == JiraPullReport())
    #expect(t.modifiedAt == Date(timeIntervalSince1970: 1000))
    #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 1000))
}

@Test func duplicateKeyInOnePageCountsOnce() async throws {
    // 一页里两个 issue(key: "A-1")
    #expect(r == JiraPullReport(inserted: 1, insertedTitles: ["[A-1] 远端标题"]))
    #expect(try allTasks(ctx).count == 1)
}

@Test func remoteDoneFlipsCompletionOnly() async throws {
    // 先插入 issue(key: "A-1"),再用 statusCategoryKey: "done" 拉取(now: 2000)
    #expect(r == JiraPullReport(completed: 1))
    #expect(t.isCompleted == true && t.completedAt == Date(timeIntervalSince1970: 2000))
    #expect(t.jiraSyncedAt == Date(timeIntervalSince1970: 2000))
}

@Test func assigneeAndReporterAreStoredOnTask() async throws {
    // issue(key: "A-1", assigneeName: "赵振华", reporterName: "马金龙")
    #expect(t.jiraAssignee == "赵振华" && t.jiraReporter == "马金龙")
}

@Test func clearedRemoteAssigneeClearsLocalAssignee() async throws {
    // 先带 assigneeName: "赵振华" 插入,再用 assigneeName: nil 拉取
    #expect(r == JiraPullReport(updated: 1))
    #expect(try allTasks(ctx).first?.jiraAssignee == nil)
}

@Test func secondQueryAppliesRemoteFields() async throws {
    // 先带 assigneeName: "赵振华" 插入;第二轮主查询空,二段返回 issue(key: "A-1", summary: "新标题") 且非 done
    #expect(r == JiraPullReport(updated: 1))
    #expect(t.title == "[A-1] 新标题" && t.jiraAssignee == nil && t.isCompleted == false)
}

@Test func summaryMentionsReopenedAndDismissed() {
    #expect(JiraPullRunner.summary(
        JiraPullReport(inserted: 1, updated: 2, completed: 3, reopened: 4, skipped: 5))
        == "Jira 拉取:新增 1 · 更新 2 · 完成 3 · 重开 4 · 忽略 5")
}
```

`MCPToolHandlersTests.pullJiraPullsAndReports` 加一行 `#expect(r.reopened == 0)`。

- [ ] **Step 2: 跑测试,确认失败**

Run: `rtk test $TEST/JiraPullServiceTests`
Expected: 构建失败(`reopened` 参数不存在);或构建通过后本地优先相关用例失败

- [ ] **Step 3: 实现合并规则**

`JiraPullReport`:在 `completed` 之后加 `var reopened = 0`;`skipped` 注释改为「命中忽略清单而未插入」。

`pull` 主循环,对每个远端 issue:
- 已有同 key 任务 → 调 `sync`;`fieldsChanged` 则 `updated += 1`;`completionChanged` 则按任务当前 `isCompleted` 计 `completed` 或 `reopened`。
- 没有 → 命中 denylist 则 `skipped += 1` 并跳过;否则新建、`sync`、插入、计 `inserted`。

二段查询:返回的 issue 对重新 fetch 后仍存活的任务走同一个 `sync` 并同样计数(不再只取 `isDone`)。同 key 多条取 `createdAt` 最早的逻辑抽成 `earliestByKey`,主循环与二段共用。

`TodoTask.jiraSyncedAt` 的注释改为「上次拉取实际改动这张卡的时刻」。

```swift
/// Jira → 任务的单点同步:字段逐个比较后赋值,再对齐完成状态。
/// 返回是否有字段赋值、完成状态是否翻转;两者皆否时不碰任务对象。
private func sync(_ issue: JiraIssue, to t: TodoTask, now: Date, context: ModelContext)
    -> (fieldsChanged: Bool, completionChanged: Bool)
```

- 比较的字段:`title`、`notes`、`deadline`、`priorityRaw`、`tags`、`columnID`、`jiraAssignee`、`jiraReporter`,目标值算法沿用现有 `apply` / `mappedColumnID`。
- 完成对齐:`issue.isDone` 与 `t.isCompleted` 不同才改;完成写 `completedAt = now`,恢复写 `completedAt = nil`。
- 有任一改动则写 `modifiedAt = now` 与 `jiraSyncedAt = now`。
- 删除旧的 `apply` 与 `markCompleted`。

`summary`:改为 `Jira 拉取:新增 … · 更新 … · 完成 … · 重开 … · 忽略 …`。

`PullJiraResult`:加 `var reopened = 0`,`init(report:)` 里赋值。

- [ ] **Step 4: 跑测试,确认通过**

Run: `rtk test $TEST/JiraPullServiceTests` 与 `rtk test $TEST/MCPToolHandlersTests`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add WorkPanel/Sync/Jira/JiraPullService.swift WorkPanel/MCP/MCPToolHandlers.swift WorkPanel/Models/TodoTask.swift WorkPanelTests/JiraPullServiceTests.swift WorkPanelTests/MCPToolHandlersTests.swift
git commit -m "feat(jira): mirror Jira fields on every pull and sync completion both ways"
```

---

### Task 3: 归档映射 + 二段状态发现

**Files:**
- Modify: `WorkPanel/Sync/Jira/JiraPullService.swift`(`archiveMappingValue`、归档判定、`mappedColumnID`、`jiraDiscoveredStatuses` 写入处)
- Modify: `WorkPanel/UI/Settings/SettingsView.swift:533-538`
- Test: `WorkPanelTests/JiraPullServiceTests.swift`

**Interfaces:**
- Consumes: Task 2 的 `sync`
- Produces: `static let archiveMappingValue = "归档"`(在 `JiraPullService` 上,设置面板引用)

- [ ] **Step 1: 写失败的测试**

`JiraPullServiceTests` 加一节「归档映射」。每个用例开头照现有映射用例清 `jiraColumnMapping` 并 `defer` 再清。

```swift
@Test func statusMappedToArchiveInsertsAsCompleted() async throws {
    // 列:计划中、开发中;映射 ["AAA": ["已拒绝": JiraPullService.archiveMappingValue]]
    // issue(key: "AAA-1", statusName: "已拒绝"),statusCategory 非 done
    #expect(r == JiraPullReport(inserted: 1, insertedTitles: ["[AAA-1] 远端标题"]))
    #expect(t.isCompleted == true && t.columnID == nil)
}

@Test func removingArchiveMappingReopensTaskIntoMappedColumn() async throws {
    // 先按归档映射插入;把映射改成 "开发中";用同一 issue 再拉取(now: 2000)
    #expect(r == JiraPullReport(updated: 1, reopened: 1))
    #expect(t.isCompleted == false && t.columnID == cols[1].id)
}

@Test func archiveMappingValueBeatsColumnNamedArchive() async throws {
    // 列:计划中、归档;映射 ["AAA": ["已拒绝": 归档保留值]]
    #expect(t.isCompleted == true && t.columnID == nil)   // 走归档,不是名为「归档」的那一列
}

@Test func missingMappedColumnClearsColumnOnUpdate() async throws {
    // 列:计划中、开发中;映射 ["OC": ["正在进行": "开发中"]];插入后 BoardStore(context: ctx).delete(cols[1]) 并保存
    // 用同一 issue 再拉取
    #expect(r == JiraPullReport(updated: 1))
    #expect(try allTasks(ctx).first?.columnID == nil)
}

@Test func secondQueryStatusesJoinDiscoveredStatuses() async throws {
    // 同时清 jiraDiscoveredStatuses 并 defer 再清,清 jiraColumnMapping
    // 先插入 issue(key: "A-1");第二轮主查询空,二段返回 issue(key: "A-1", statusName: "已暂停")
    let discovered = Set(AppSettings.jiraDiscoveredStatuses.map { "\($0.project)|\($0.status)" })
    #expect(discovered == ["A|已暂停"])   // 整体替换为主查询 ∪ 二段查询
}
```

- [ ] **Step 2: 跑测试,确认失败**

Run: `rtk test $TEST/JiraPullServiceTests`
Expected: 构建失败,`JiraPullService` 没有 `archiveMappingValue`

- [ ] **Step 3: 实现**

- `JiraPullService` 加 `static let archiveMappingValue = "归档"`。
- `private static func isMappedToArchive(_ issue: JiraIssue) -> Bool`:`AppSettings.jiraColumnMapping[issue.projectKey]?[issue.statusName] == archiveMappingValue`。
- `mappedColumnID` 开头先判归档:命中返回 nil。
- `sync` 的完成判定改为 `issue.isDone || isMappedToArchive(issue)`。
- `jiraDiscoveredStatuses` 改为「主查询 ∪ 二段查询返回的 issue」整体替换。
- `SettingsView` 映射 Picker:列清单过滤掉 `name == JiraPullService.archiveMappingValue` 的实列;末尾加 `Text("归档").tag(JiraPullService.archiveMappingValue)`。

- [ ] **Step 4: 跑测试,确认通过**

Run: `rtk test $TEST/JiraPullServiceTests`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add WorkPanel/Sync/Jira/JiraPullService.swift WorkPanel/UI/Settings/SettingsView.swift WorkPanelTests/JiraPullServiceTests.swift
git commit -m "feat(jira): add archive target to status-column mapping"
```

---

### Task 4: 卡片人名行

**Files:**
- Modify: `WorkPanel/Models/TodoTask.swift`(计算属性)
- Modify: `WorkPanel/UI/Tasks/TaskCardView.swift:32-59`
- Test: `WorkPanelTests/TodoTaskTests.swift`

**Interfaces:**
- Consumes: Task 1 的 `jiraAssignee` / `jiraReporter`
- Produces: `TodoTask.jiraPeopleLine: String?`(Task 5 复用)

- [ ] **Step 1: 写失败的测试**

```swift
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
```

- [ ] **Step 2: 跑测试,确认失败**

Run: `rtk test $TEST/TodoTaskTests`
Expected: 构建失败,`TodoTask` 没有 `jiraPeopleLine`

- [ ] **Step 3: 实现**

- `TodoTask` 加计算属性 `var jiraPeopleLine: String?`:`jiraKey == nil` → nil;发起人与负责人都有且相同 → 单个名字;都有且不同 → `"\(发起人) → \(负责人)"`;只有发起人 → `"\(发起人) → 未分配"`;只有负责人 → 负责人名字;都无 → nil。
- `TaskCardView` 徽章 `HStack` 之后、同一 `VStack` 内加一行,仅当 `jiraPeopleLine` 非 nil:`HStack(spacing: 4)` 放人物图标与文案;10pt、次要文字色 `Theme.textSecondary`、`lineLimit(1)`,不用胶囊徽章。

- [ ] **Step 4: 跑测试,确认通过**

Run: `rtk test $TEST/TodoTaskTests`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add WorkPanel/Models/TodoTask.swift WorkPanel/UI/Tasks/TaskCardView.swift WorkPanelTests/TodoTaskTests.swift
git commit -m "feat(tasks): show Jira reporter and assignee on cards"
```

---

### Task 5: 详情 Jira 行 + 跳转按钮

**Files:**
- Modify: `WorkPanel/UI/Tasks/TaskEditorView.swift:216-243`(`controls`)
- Test: 无(界面改动,不跑 UI 测试;靠编译与用户目视验收)

**Interfaces:**
- Consumes: Task 4 的 `TodoTask.jiraPeopleLine`;现有 `AppSettings.jiraBrowseURL(forKey:)`

- [ ] **Step 1: 实现**

- 加计算属性 `private var editingTask: TodoTask?`:`mode` 为 `.edit(task)` 时返回该任务,新建为 nil。
- `controls` 里「标签」行之后加 `controlRow("Jira")`,仅当 `editingTask?.jiraKey` 非 nil 时出现:
  - `jiraPeopleLine` 非 nil 时显示文案(次要文字色、单行截断);为 nil 时不显示文字。
  - 按钮 `Label("在 Jira 中打开", systemImage: "arrow.up.right.square")`,`NoirPillButtonStyle()`;点击时 `AppSettings.jiraBrowseURL(forKey:)` 取到网址才 `NSWorkspace.shared.open`。`.help` 显示网址。

- [ ] **Step 2: 编译并跑全量单元包**

Run: `rtk test $TEST`
Expected: PASS(本任务只求编译通过且无回归)

- [ ] **Step 3: 提交**

```bash
git add WorkPanel/UI/Tasks/TaskEditorView.swift
git commit -m "feat(tasks): add Jira people row and open-in-browser button to the editor"
```

---

### Task 6: 收尾

**Files:**
- Modify: `docs/superpowers/specs/2026-11-10-jira-pull-sync-design.md`(顶部加一行取代说明)

- [ ] **Step 1: 旧 spec 顶部加一行指向新设计的取代说明,提交**

```bash
git add docs/superpowers/specs/2026-11-10-jira-pull-sync-design.md
git commit -m "docs(jira): point the original pull design at the faithful-mirror design"
```

- [ ] **Step 2: 全量单元包**

Run: `rtk test $TEST`
Expected: PASS

- [ ] **Step 3: 独立评审整批改动**

- [ ] **Step 4: `build.sh` 部署,提醒用户:部署后看板收起需重新呼出;设置里给「已拒绝」选归档**
