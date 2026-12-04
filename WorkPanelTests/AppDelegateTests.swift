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
