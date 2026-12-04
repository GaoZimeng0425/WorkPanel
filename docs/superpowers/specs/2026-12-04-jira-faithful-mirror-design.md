# Jira 卡忠实镜像 + 发起人/负责人 + 归档映射设计

日期:2026-12-04(修订 Jira 拉取同步)

## 意图与动机

用户提出四点(对话已拍板):

1. Jira 任务要显示发起人(reporter)和负责人(assignee):卡片上加,点开的详情里也加。
2. 详情里加「跳转到 Jira 网页」的按钮。
3. 「本地优先」是错的,Jira 卡应当忠实反映真实的 Jira 状态。
4. 状态 → 列映射的下拉要有所有列,**包括归档**。

动机(2026-12-04 实测):

- 现行「本地优先」判定过宽:`BoardStore.move` 会把目标列整列的 `boardOrder` 重排,随后的 `saveTracking()` 把这些任务的 `modifiedAt` 一律抬到当前时刻。用户在「计划中」列拖动过一次排序,整列 Jira 卡就都被判成「拉取后被本地改过」,从此每次拉取都跳过远端更新。74 张未完成 Jira 卡中 32 张被这样冻结,全停在「计划中」;对照 Jira,其中 AAA-11679 早已是「已解决」,却没有挪到「测试中」。
- 人名字段从未拉取:请求字段、`JiraIssue`、`TodoTask` 里都没有。

**本文取代** [2026-11-10-jira-pull-sync-design.md](2026-11-10-jira-pull-sync-design.md) 的「合并规则(核心)」一节,以及其反目标中的「本地已完成的任务被远程复活」;取代 [2026-11-10-jira-status-column-mapping-design.md](2026-11-10-jira-status-column-mapping-design.md) 中「应用时机:本地改过则不动」。原设计的其余部分(鉴权、分页上限、denylist、二段查询、字段映射表)继续有效。

## 目标 / 非目标 / 反目标

**目标**

- Jira 提供的字段,每次拉取都以 Jira 为准,不论本地是否改过
- 完成状态 = Jira 的事实:远端 Done,或状态映射到「归档」
- 发起人/负责人在卡片与详情可见;详情可一键打开 Jira 页面
- 映射下拉可选「归档」

**非目标**

- 不回写 Jira(仍是单向拉取)
- 不把 Jira 卡在编辑器里做成只读,也不加「本地修改会被还原」的提示
- MCP 的 `TaskDTO` 不加人名字段(AI 需要时走 Atlassian MCP)
- 不做按人筛选/分组
- 不存 Jira 状态名到任务,详情不显示 Jira 状态
- 不显示头像,只显示名字
- 看板「归档」列的卡片不加人名(它是独立的一行式渲染,只有标题)

**反目标**

- 本地删除的 Jira 卡被重新插入(denylist 保留)
- 无变化的拉取抬高任务的 `modifiedAt`(会破坏导入/导出的 newest-wins 合并)
- WorkPanel 自己的字段被拉取改写:开始时间、重复、稍后提醒、紧急覆盖、列内序号、当日规划

## 约束

- 沿用既有:REST v3 `search/jql`、5 页 × 50 条上限、`JiraIssue` 规范化视图、`jiraKey` 关联、`SyncTaskDTO` 全量编解码
- `TodoTask` 新增属性必须是带默认值的可选属性(轻量迁移;项目无 VersionedSchema)
- 只跑单元包 `WorkPanelTests`,不跑 UI 测试
- 默认 JQL 为 `assignee = currentUser() AND statusCategory != Done`:主查询只含「分配给当前用户且未 Done」的 issue
- 现有数据 262 张 Jira 卡(未完成 74 / 已完成 188)。规则切换后的首轮拉取:32 张冻结卡解冻(31 张位置不变,AAA-11679 挪到「测试中」);AAA-12108(本地完成、Jira 里是「已拒绝」)恢复未完成——用户配好「已拒绝 → 归档」后下一轮重新归档;未完成的卡全部补上人名

## 方案(已选定,次级取舍见各节)

**合并规则**

- **A. 完全镜像,完成双向(选定)**:Jira 字段无条件跟远端;完成与否由 Jira 决定,可进可退。
- B. 保留本地优先,只收窄触发条件(列内排序不算改过):否决。用户明确「本地优先是错的」;且只要改过一次标题,这张卡就永久不再跟随 Jira。
- C. 完全镜像但完成单向:否决(用户选 A)。本地勾的完成会与 Jira 长期不一致,且把映射改成归档后卡片无法再回来。

**归档在映射表里的取值**

- **A. 保留串「归档」(选定)**:与现有「列名字符串」共用同一存储结构,零迁移,手写 defaults 也直观。代价:若真建一列叫「归档」,它不能作为映射目标——看板本身已有虚拟归档列,再建同名实列没有意义。
- B. 映射值改用列 ID 加前缀标记:要迁移现有列名数据、改设置面板的绑定。否决。

**人名在卡片上的位置**

- **A. 标题下独立一行(选定)**。
- B. 挤进现有徽章行:否决。列宽保底 260,该行已有 KEY 徽章 + 优先级 + 截止 + 2 个标签。
- C. 只放悬浮提示:否决。要逐张悬停才看得到。

## 合并规则(核心)

主循环,对主 JQL 返回的每个 issue:

1. 本地已有同 `jiraKey` 的任务(同 key 多条取 `createdAt` 最早)→ `sync(issue → 该任务)`。
2. 本地没有 → 命中 denylist 则跳过并计 `skipped`;否则新建任务、`sync`、插入并计 `inserted`。

`sync(issue → task, now)` 对既有任务与新任务一视同仁:

**a. 字段应用**。逐个比较后赋值:`title`、`notes`、`deadline`、`priorityRaw`、`tags`、`columnID`、`jiraAssignee`、`jiraReporter`。只在该字段与目标值不同时才赋值(SwiftData 对相同值赋值也会标记对象已变更)。有任一赋值则计 `updated`;全部相同则不赋值。

**b. 完成同步**。`shouldBeCompleted = issue.isDone || 该 issue 的状态映射到「归档」`。

| 本地 | Jira | 动作 | 计数 |
|---|---|---|---|
| 未完成 | 应完成 | `isCompleted = true`、`completedAt = now` | `completed` |
| 已完成 | 不应完成 | `isCompleted = false`、`completedAt = nil` | `reopened` |
| 一致 | — | 不动 | — |

完成与恢复都不动 `snoozedUntil` 与 `recurrence`(与现有 `markCompleted` 对称);恢复因此不能复用 `TodoStore.reopen`(它会清掉 `snoozedUntil`)。

**时间戳**。一次 `sync` 只要有改动(任一字段赋值,或完成状态翻转),就写 `modifiedAt = now` 与 `jiraSyncedAt = now`;什么都没改则不碰任务对象。

**二段查询**。滑出主 JQL、未完成、已关联的 key(每轮 ≤ 50 个)用 `issuekey IN (...)` 补查。现状只取 `isDone`;改为:返回的 issue 对仍然存活的本地任务走同一个 `sync`。这样被取消分配的票也会更新人名(显示「未分配」)与标题。`await` 之后重新 fetch(现有的并发删除防护不变)。

**状态发现**。`jiraDiscoveredStatuses` 改为「主查询 ∪ 二段查询」见过的 `(项目, 状态)`,每次拉取整体替换。否则只在二段查询里出现的状态在设置面板里没有映射行,用户无法为它选列或归档。

**不动的字段**:`startDate`、`recurrenceRaw`、`snoozedUntil`、`urgencyOverride`、`planOrder`、`boardOrder`、`DayPlan` 归属。

**denylist** 不变:只在插入时生效,更新、完成同步照常。

**报告**(`JiraPullReport`):

- `skipped` 保留字段名,语义改为「命中忽略清单而未插入」
- 新增 `reopened`:本次由完成恢复为未完成的张数
- `updated` 只计字段确有变化的既有任务;完成状态的变化单独计入 `completed` / `reopened`
- 摘要文案改为「Jira 拉取:新增 N · 更新 N · 完成 N · 重开 N · 忽略 N」
- MCP 的 `PullJiraResult` 增 `reopened`;`skipped` 字段名不变(对外契约)

`jiraSyncedAt` 的含义改为「上次拉取实际改动这张卡的时刻」,不再是本地修改的判定基准。字段保留(导出与 MCP 仍在用)。

## 数据链路:发起人 / 负责人

- `JiraClient.fields` 增 `"assignee"`、`"reporter"`
- 解析:`UserDTO { displayName: String? }`;`displayName` 缺失或为空串 → nil
- `JiraIssue` 末尾增 `assigneeName: String?`、`reporterName: String?`(可选属性,现有构造调用不必改)
- `TodoTask` 增 `jiraAssignee: String?`、`jiraReporter: String?`,默认 nil
- `SyncTaskDTO` 增同名两个可选字段(旧文档缺键解码为 nil)
- 远端 `assignee` 为 null → 本地 nil

## 显示

**人名行文案**(卡片与详情共用):`TodoTask.jiraPeopleLine: String?`

| 发起人 | 负责人 | 文案 |
|---|---|---|
| 有 | 相同 | 单个名字 |
| 有 | 不同 | 「发起人 → 负责人」 |
| 有 | 无 | 「发起人 → 未分配」 |
| 无 | 有 | 负责人名字 |
| 无 | 无 | nil(不显示文字);非 Jira 卡也是 nil |

**卡片**(`TaskCardView`,看板各透镜与菜单栏列表共用):徽章行下方新增一行,仅当 `jiraPeopleLine` 非 nil。图标 + 文案,单行截断,次要文字色,不用胶囊徽章。

```
○ ●  AAA-11679 标题……
      ↗AAA-11679 ⧉  [中]  [#v1.5 · TUI 开发]
      ⦿ 马金龙 → 赵振华
```

**详情**(`TaskEditorView`):`controls` 里「标签」行之后新增一行,仅编辑带 `jiraKey` 的任务时出现(新建不出现):

```
Jira    马金龙 → 赵振华   [↗ 在 Jira 中打开]
```

- 按钮打开 `AppSettings.jiraBrowseURL(forKey:)`,与卡片的打开按钮同一行为:点击时取不到网址就不动作,不做禁用态。
- 人名文案为 nil 时这一行只有按钮。升级后、首次拉取前,所有 Jira 卡都是这个样子。
- 整行只读。

## 映射:归档选项

- 常量 `JiraPullService.archiveMappingValue = "归档"`,设置面板引用它
- 下拉顺序:「不映射」| 各看板列 | 「归档」
- 下拉里过滤掉名为「归档」的实列:它的名字被保留字占用,本来就无法作为映射目标;不过滤会出现两个同 tag 的选项
- 判定:`AppSettings.jiraColumnMapping[project]?[status] == archiveMappingValue`
- 归档判定先于列名查找:映射到「归档」的 issue `columnID = nil`
- 映射仍是每机配置,不预置任何默认值;用户自己在下拉里选

## 本地对 Jira 卡的修改

编辑器、MCP 的 `update_task` / `move_task`、看板拖拽都仍可改 Jira 卡的任何字段,行为不变。其中属于 Jira 的字段与完成状态会在下次拉取时还原。

## 代码位置

- `WorkPanel/Sync/Jira/JiraClient.swift`——请求字段、DTO、`JiraIssue` 新属性
- `WorkPanel/Sync/Jira/JiraPullService.swift`——`JiraPullReport`、`sync`、归档判定、状态发现、摘要文案、`archiveMappingValue`
- `WorkPanel/Models/TodoTask.swift`——两个属性、`jiraPeopleLine`
- `WorkPanel/Sync/SyncDocument.swift`——`SyncTaskDTO` 两个属性
- `WorkPanel/MCP/MCPToolHandlers.swift`——`PullJiraResult.reopened`
- `WorkPanel/UI/Tasks/TaskCardView.swift`——人名行
- `WorkPanel/UI/Tasks/TaskEditorView.swift`——Jira 行 + 跳转按钮
- `WorkPanel/UI/Settings/SettingsView.swift`——下拉加「归档」并过滤同名实列
- `docs/superpowers/specs/2026-11-10-jira-pull-sync-design.md`——顶部加一行指向本文的取代说明

## 测试(WorkPanelTests)

`JiraClientTests`:解析 `assignee` / `reporter` 的 `displayName`;`assignee` 为 null → nil;`displayName` 空串 → nil;字段缺失 → nil。

`JiraPullServiceTests`:

- 改写现有「本地优先」用例:本地改过的任务被远端覆盖;本地拖走的卡被搬回映射列;本地勾的完成在 Jira 仍开放时恢复;远端 Done 且本地改过时既完成也还原字段
- `remoteDoneCompletesLocalTask`:`jiraSyncedAt` 断言改为随同步更新
- 新增:同一 issue 重复拉取 → `updated == 0`、`modifiedAt` 与 `jiraSyncedAt` 都不变
- 新增:只有完成状态翻转(字段全同)→ 计 `completed` 或 `reopened`,两个时间戳都更新,`snoozedUntil` 不变
- 新增:人名写入任务;远端撤销负责人 → 本地 nil
- 新增:状态映射到归档 → 插入即完成;把映射改回某列 → 恢复未完成并进该列
- 新增:真有列叫「归档」时,映射值「归档」仍走归档
- 新增:二段查询返回未 Done 的 issue → 字段与人名更新
- 新增:二段查询见过的状态也进入 `jiraDiscoveredStatuses`
- 新增:`skipped` 计 denylist 命中数;摘要含「重开」「忽略」

`TodoTaskTests`:`jiraPeopleLine` 的五个分支。

`SyncDocumentTests`:人名往返;缺键的旧文档解码为 nil。

`MCPToolHandlersTests`:现有 `pull_jira` 用例解码 `PullJiraResult`,自动覆盖新增的 `reopened` 键;`JiraIssue` 夹具无需改动(新属性是末尾可选属性)。

## 已知限制(接受)

- 在编辑器里改 Jira 卡的标题、备注、优先级、截止、标签、所在列,下次拉取被还原,没有任何提示
- 本地勾的完成同理:Jira 没流转就恢复为未完成
- 状态未映射(或映射到已删除的列)的 Jira 卡回到第一列;手动拖到别的列,下次拉取后仍回第一列。目前 AAA「已拒绝」与 OC「待办」未映射,可在下拉里选列或归档
- 已完成的 Jira 卡不主动对账。Jira 里重开的票会重新匹配主 JQL,由主循环恢复;若重开后不再匹配 JQL(如换了负责人),本地保持完成
- Jira 里被删除或移出可见范围的票,本地卡片保持最后一次同步的样子
- 二段查询每轮 ≤ 50 个 key,超出留待下轮

## 留给实现者

- 人名行的图标与字号(与现有 10pt 徽章协调)
- `sync` 内部如何拆分
- 测试与夹具的命名
