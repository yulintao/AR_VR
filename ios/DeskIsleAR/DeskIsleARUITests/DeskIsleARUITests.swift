import XCTest

/// GitHub Actions 截图测试：在 iOS Simulator 里用 nonAR 预览模式加载真实 USDZ，
/// 验证角色不是贴图、单指能转、双指/测试按钮能平移，并把每一帧截图存成 artifact。
final class DeskIsleARUITests: XCTestCase {

    private var app: XCUIApplication!

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["--screenshot-test"]
        app.launch()
    }

    func testPreviewRotationAndMovement() throws {
        // 用 HUD 上唯一的「截图测试」标签判断预览入口已生效；角色 ready 后
        // hint 会被正常流程改写成「点她说话 · 单指转 · 双指移 · 跳舞按钮」。
        let ready = app.staticTexts["截图测试"]
        XCTAssertTrue(ready.waitForExistence(timeout: 45), "预览模式没有进入 placed 状态")

        // 等 USDZ 的 Entity.load 完成，否则第一张会拍到空场景。
        Thread.sleep(forTimeInterval: 1.2)
        let window = app.windows.firstMatch
        capture("01-front", window)

        // 真正走一次 UIPanGestureRecognizer：单指横滑应该改变 yaw。
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.48))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.48))
        start.press(forDuration: 0.1, thenDragTo: end)
        Thread.sleep(forTimeInterval: 0.5)
        capture("02-after-one-finger-drag", window)

        // XCUITest 不提供稳定的多指手势，用测试入口直接验证旋转/平移结果。
        app.buttons["test.rotate"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("03-rotated-90", window)

        app.buttons["test.move"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("04-moved", window)

        app.buttons["test.rotate180"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("05-back-side", window)

        // 直接把 yaw 设为绝对 180°，验证 pivot 四元数是否真的驱动渲染。
        app.buttons["test.yaw180"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("07-absolute-180", window)

        // 舞蹈期间再转一次，确认 pivot 不会被骨骼动画覆盖。
        let dance = app.buttons["跳舞"]
        if dance.exists { dance.tap() }
        Thread.sleep(forTimeInterval: 0.8)
        app.buttons["test.rotate"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("06-dancing-rotated", window)
    }

    private func capture(_ name: String, _ element: XCUIElement) {
        let png = element.screenshot().pngRepresentation
        let dir = ProcessInfo.processInfo.environment["SCREENSHOT_DIR"]
            ?? NSHomeDirectory() + "/Desktop/DeskIsleAR-screenshots"
        let url = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let file = url.appendingPathComponent("\(name).png")
        try? png.write(to: file)
        let debug = app.staticTexts["test.debug"]
        print("[screenshot] \(file.path)")
        print("[debug] \(name): \(debug.exists ? debug.label : "(no debug label)")")
    }
}
