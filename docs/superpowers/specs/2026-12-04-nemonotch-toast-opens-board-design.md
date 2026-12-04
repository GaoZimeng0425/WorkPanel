# NemoNotch 提醒卡点击打开看板设计

日期:2026-12-04

## 意图与动机

Jira 新增任务的 NemoNotch 提醒卡,点击后没有可见反应。用户希望:提醒卡保持一张汇总卡不变,点击后打开 WorkPanel 的看板。

## 现状(已核实)

- 提醒卡载荷只带 `jumpBundleId`([NemoNotchToast.swift](../../WorkPanel/Notifications/NemoNotchToast.swift))。
- NemoNotch 点击外部卡时,经 Launch Services 打开目标 app(`AppActivator.openApp` → `NSWorkspace.openApplication`)。它的注释写明:这等同点 Dock 图标,会向已运行的实例投递 reopen 事件。
- WorkPanel 的 `AppDelegate` 没有实现 `applicationShouldHandleReopen(_:hasVisibleWindows:)`,事件被丢弃。WorkPanel 是菜单栏应用,没有常规窗口,所以看起来毫无反应。

## 方案(已选定 A)

- **A. 接上 reopen 事件,打开看板(选定)**:只在 WorkPanel 加一个 delegate 方法;NemoNotch 与提醒载荷都不动。
- B. 提醒卡带 `jumpURL` + WorkPanel 注册网址 scheme:能带参数(将来可直达某个任务),但本项目用自动生成的 Info.plist,注册 scheme 需要新增 Info.plist 文件并改工程文件;汇总卡用不到参数。否决。
- C. 一卡一任务 + 网址直达详情:用户否决,要保持一张汇总卡。

## 行为

- 收到 reopen 事件且看板不可见 → 打开看板,与看板快捷键走同一条路径。
- 看板已可见 → 不收起。
- 不以 `hasVisibleWindows` 作判据:WorkPanel 的面板不是常规窗口,该值不可靠;以看板自身是否可见为准。
- 其他场合触发的 reopen(Finder、Spotlight、启动台里再次「打开」WorkPanel)行为相同:弹出看板。
- 冷启动(应用未运行时被打开)只触发 `applicationDidFinishLaunching`,不触发 reopen,不自动开看板。

## 非目标

- 不改提醒卡的标题、正文、数量
- 不做网址 scheme,不直达单个任务详情
- 任务提醒通知(ReminderScheduler)的点击行为不变

## 代码位置

- `WorkPanel/WorkPanelApp.swift`:`AppDelegate` 加 `applicationShouldHandleReopen(_:hasVisibleWindows:)`;把 `toggleBoard()` 里「显示看板」的部分抽成 `showBoard()` 供两处共用。
- 决策抽成可测的静态纯函数,新增测试文件 `WorkPanelTests/AppDelegateTests.swift`:看板不可见 → 打开;看板可见 → 不动。

## 已知限制(接受)

- reopen 事件分不清来源,任何「重新打开」都会弹看板。
- 「点卡 → 看板出现」依赖系统投递 reopen 事件,单测覆盖不到,靠真机验收。

## 验收

- 单元测试:决策函数两个分支红 → 绿;全量单元包通过。
- 真机(用户目视):点提醒卡后看板出现;看板已开时再点不收起;在 Finder 里再次打开 WorkPanel 会弹出看板。
