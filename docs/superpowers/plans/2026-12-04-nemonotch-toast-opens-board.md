# NemoNotch 提醒卡点击打开看板 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 系统发来「重新打开」事件时(NemoNotch 提醒卡被点击),打开 WorkPanel 看板;看板已可见则不收起。

**Architecture:** `AppDelegate` 实现 `applicationShouldHandleReopen(_:hasVisibleWindows:)`,用从看板快捷键路径里抽出的 `showBoard()` 打开看板;开不开由静态纯函数 `reopenAction(boardVisible:)` 决定,便于单测。提醒载荷与 NemoNotch 都不改。

**Tech Stack:** Swift 6、SwiftUI、AppKit delegate、Swift Testing。

**Spec:** docs/superpowers/specs/2026-12-04-nemonotch-toast-opens-board-design.md

## Global Constraints

- 测试只跑单元包,不跑、不新增任何 UI 测试。全量命令:`xcodebuild test -project WorkPanel.xcodeproj -scheme WorkPanel -destination 'platform=macOS' -only-testing:WorkPanelTests CODE_SIGNING_ALLOWED=NO`;只跑单个套件时在 `WorkPanelTests` 后接 `/<Suite>`。下文 `$TEST` 指全量命令,`$TEST/<Suite>` 指接了套件名的形式。
- 提交用 Conventional Commits 带 scope;`git add` 只加明确路径,不带 `.zcode/`、`skills-lock.json`
- 不改 `NemoNotchToast`、不改提醒载荷、不注册网址 scheme
- 不以 `hasVisibleWindows` 作判据,以看板自身是否可见为准
- 代码注释用简体中文,密度与风格匹配周边

## Review Focus

1. 看板已可见时又点了提醒卡 → 不收起、不重建内容。Task 1 `reopenLeavesVisibleBoardAlone`
2. 应用在运行但面板都关着 → 点卡必须弹出看板。Task 1 `reopenShowsBoardWhenBoardIsHidden`
3. 判断不依赖系统给的 `hasVisibleWindows`(面板不是常规窗口,该值不可靠)→ 决策函数的入参只有 `boardVisible`。Task 1:由签名钉住
4. 应用未运行时点卡(冷启动)→ 不自动弹看板。只在 `applicationDidFinishLaunching` 的界面测试分支里开看板,本计划不改它;真机验收
5. delegate 的返回值 → 返回 `false`,不让 AppKit 再去重开常规窗口。无可见差异;真机验收

---

### Task 1: 接上 reopen 事件

**Files:**
- Modify: `WorkPanel/WorkPanelApp.swift:61-121`(`AppDelegate`)
- Test: `WorkPanelTests/AppDelegateTests.swift`(Create)

**Interfaces:**
- Produces: `AppDelegate.ReopenAction`(嵌套枚举,`.showBoard` / `.none`);`static func reopenAction(boardVisible: Bool) -> ReopenAction`;`private func showBoard()`

- [ ] **Step 1: 写失败的测试**

新建 `WorkPanelTests/AppDelegateTests.swift`:

```swift
import Testing
@testable import WorkPanel

@MainActor
struct AppDelegateTests {
    @Test func reopenShowsBoardWhenBoardIsHidden() {
        #expect(AppDelegate.reopenAction(boardVisible: false) == .showBoard)
    }

    @Test func reopenLeavesVisibleBoardAlone() {
        #expect(AppDelegate.reopenAction(boardVisible: true) == .none)
    }
}
```

- [ ] **Step 2: 跑测试,确认失败**

Run: `rtk test $TEST/AppDelegateTests`
Expected: 构建失败,`AppDelegate` 没有 `reopenAction`

- [ ] **Step 3: 实现**

- `AppDelegate` 内加嵌套枚举 `enum ReopenAction { case showBoard, none }` 与 `static func reopenAction(boardVisible: Bool) -> ReopenAction`:可见 → `.none`,不可见 → `.showBoard`。
- 把 `toggleBoard()` 里的显示分支抽成 `private func showBoard()`,内容与现状一致;`toggleBoard()` 改为「可见则收起,否则调 `showBoard()`」。
- 加 `func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool`:决策为 `.showBoard` 时调 `showBoard()`;始终返回 `false`。

- [ ] **Step 4: 跑测试,确认通过**

Run: `rtk test $TEST/AppDelegateTests`
Expected: PASS

- [ ] **Step 5: 提交**

```bash
git add WorkPanel/WorkPanelApp.swift WorkPanelTests/AppDelegateTests.swift
git commit -m "feat(app): open the board when the app is reopened"
```

---

### Task 2: 收尾

- [ ] **Step 1: 全量单元包**

Run: `rtk test $TEST`
Expected: PASS

- [ ] **Step 2: 独立评审整批改动**

- [ ] **Step 3: `build.sh` 部署**(应用会退出并重启几秒,看板收起需重新呼出)

- [ ] **Step 4: 真机验收:代发一张测试卡,请用户点击**

向本机 NemoNotch 发一张带 `jumpBundleId` 的卡(端口与令牌现读 `~/.NemoNotch/hook-port`、`hook-token`):

```bash
curl -s -X POST "http://127.0.0.1:$(cat ~/.NemoNotch/hook-port)/v1/toast" \
  -H "X-NemoNotch-Token: $(cat ~/.NemoNotch/hook-token)" -H "Content-Type: application/json" \
  -d '{"schema":1,"app":"WorkPanel","title":"WorkPanel 验收:点这张卡应打开看板","icon":"sf:bolt.fill","jumpBundleId":"com.nemo.BrightnessApp.WorkPanel"}'
```

Expected: HTTP 200;用户点击后看板出现;看板已开时再点不收起。
