import XCTest

/// GitHub Actions 截图测试：在 iOS Simulator 里用 nonAR 预览模式加载真实 USDZ，
/// 用 0/90/180/270 四个绝对角度拍转盘图，证明角色是真 3D 网格而不是贴图；
/// 另外验证单指手势、平移入口和跳舞期间的旋转。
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
        // 顶部提示文字已按要求从主画面移除，改用截图测试专属按钮判断预览入口生效。
        let ready = app.buttons["test.yaw0"]
        XCTAssertTrue(ready.waitForExistence(timeout: 45), "预览模式没有进入 placed 状态")

        // 等 94 MB 的 USDZ 加载完成，否则第一张会拍到空场景。
        Thread.sleep(forTimeInterval: 1.8)
        let window = app.windows.firstMatch

        // 四个绝对角度构成转盘：如果模型是贴纸，四张图会完全一样。
        setYaw(0, id: "test.yaw0")
        capture("00-front-yaw0", window)
        setYaw(90, id: "test.yaw90")
        capture("01-side-yaw90", window)
        setYaw(180, id: "test.yaw180")
        capture("02-back-yaw180", window)
        setYaw(270, id: "test.yaw270")
        capture("03-side-yaw270", window)

        // 主画面已按要求去掉天气卡片与所有顶部说明文字，只保留角色与场景。
        XCTAssertFalse(app.buttons["weather.card"].exists, "天气卡片应已从主画面移除")
        XCTAssertFalse(app.buttons["weather.button"].exists, "天气按钮应已从主页面移除")

        // 3D 天气场景：入口在菜单「场景」分组，验证大海/沙滩/棕榈树微缩场景渲染。
        menuAction("menu.weather")
        Thread.sleep(forTimeInterval: 0.8)
        capture("11-weather-3d-scene", window)

        // 沙滩椅躺下：从固定椅子（角色右前方约 0.55 m）自主走过去后播躺平帧段，
        // 诊断字段应出现 lie=lie 与 chairΔ=0.00 / walkΔ=0.00；再点一次起身恢复。
        menuAction("menu.beach")
        Thread.sleep(forTimeInterval: 9.5)
        let lieDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(lieDebug.contains("lie=lie"), "走上沙滩后没有进入躺平状态：\(lieDebug)")
        XCTAssertTrue(lieDebug.contains("walkDist=0.55") && lieDebug.contains("walkΔ=0.00"),
                      "角色未自主走到固定沙滩椅：\(lieDebug)")
        capture("11a-beach-lie-down", window)
        menuAction("menu.beach")
        Thread.sleep(forTimeInterval: 0.6)
        let standDebug = app.staticTexts["test.debug"].label
        XCTAssertFalse(standDebug.contains("lie=lie"), "再点一次应起身离开沙滩：\(standDebug)")

        // 回归：先放海滩再放人物，沙面必须自动对齐脚下，不能从腰腿处截断人物。
        app.buttons["test.beachAlign"].tap()
        Thread.sleep(forTimeInterval: 3.0)
        let alignDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(alignDebug.contains("beachΔy=0.0000"),
                      "先放海滩再放人物后沙面高度未对齐：\(alignDebug)")
        XCTAssertTrue(alignDebug.contains("beachΔxz=0.0000"),
                      "先放海滩再放人物后沙滩中心未对齐站位：\(alignDebug)")
        capture("11b-beach-align-after-character", window)

        // 回归：先滩后人 + 角色与海滩朝向不一致时，沙滩椅仍是固定地标，
        // 角色必须真实走过去（中途可见走路中，椅子坐标前后不变，不能瞬移拽上椅子）。
        app.buttons["test.beachChairWalk"].tap()
        Thread.sleep(forTimeInterval: 5.5)
        let walkingDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(walkingDebug.contains("走向椅子 walkDist=0.5"),
                      "角色未开始自主走向沙滩椅：\(walkingDebug)")
        capture("11c0-beach-chair-walking", window)
        Thread.sleep(forTimeInterval: 8.5)
        let chairDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(chairDebug.contains("lie=lie"),
                      "先滩后人后无法走上沙滩椅躺下：\(chairDebug)")
        XCTAssertTrue(chairDebug.contains("chairΔ=0.00") && chairDebug.contains("walkΔ=0.00"),
                      "人物未准确走到沙滩椅站位：\(chairDebug)")
        XCTAssertTrue(chairDebug.contains("nudge=0.0"),
                      "躺下后发生了大瞬移校正，说明没有靠走路到达：\(chairDebug)")
        capture("11c-beach-chair-walk", window)

        // 收起海景，避免留在后续截图里。
        menuAction("menu.weather")

        // MediaPipe Hand Landmarker / Vision 并存开关：默认 Vision，切换后状态可见；
        // 模拟器若模型未就绪会自动回退 Vision，因此切回时按当前文本判断。
        app.buttons["test.handBackend"].tap()
        Thread.sleep(forTimeInterval: 1.2)
        let backendDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(backendDebug.contains("hand=MediaPipe") || backendDebug.contains("ready=false"),
                      "手势引擎未触发 MediaPipe 切换：\(backendDebug)")
        if app.staticTexts["test.debug"].label.contains("hand=MediaPipe") {
            app.buttons["test.handBackend"].tap()
            Thread.sleep(forTimeInterval: 0.4)
        }

        // 截图聊天：AR 截图 → 多模态分析/本地场景理解 → Vidu S3 或本地播报。
        app.buttons["test.screenshotChat"].tap()
        Thread.sleep(forTimeInterval: 1.2)
        let chatDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(chatDebug.contains("chat="),
                      "截图聊天未产出结果：\(chatDebug)")
        capture("11d-screenshot-chat", window)

        // 扫描放置：验证进入扫描模式后显示已识别平面网格与提示。
        let planeScan = app.buttons["test.planescan"]
        if planeScan.exists {
            planeScan.tap()
            Thread.sleep(forTimeInterval: 0.6)
            capture("12-plane-scan-place", window)
            // 扫到平面后立刻退出扫描模式，否则青色网格和扫描提示会一直留在
            // 后面的路线/舞蹈截图里，干扰对角色位置和动画的判断。
            menuAction("scan.place")
        }

        // 选点定位：圆盘确认面板 + 两个用途按钮。
        let targetPick = app.buttons["test.targetpick"]
        if targetPick.exists {
            targetPick.tap()
            // SwiftUI 收到 @Published 后要重建视图树，用 waitForExistence 而不是即时 exists。
            let place = app.buttons["target.place"]
            let route = app.buttons["target.route"]
            XCTAssertTrue(place.waitForExistence(timeout: 8), "缺少「放人物到这里」按钮")
            XCTAssertTrue(route.waitForExistence(timeout: 8), "缺少「加入路线」按钮")
            capture("13-target-picking", window)
            route.tap()
            Thread.sleep(forTimeInterval: 0.3)
            // 加入路线后圆盘已收起，退出选点模式避免面板挡住后续截图。
            let exit = app.buttons["退出"]
            if exit.exists { exit.tap() }
            Thread.sleep(forTimeInterval: 0.2)
        }

        // 手势放置：AR 场景内 3D 悬浮菜单，指尖悬停高亮 + 捏合选择，无需进菜单。
        // 大平面圆盘已隐藏，只保留指尖小圆盘。
        let status = app.staticTexts["gesture.status"]
        let debug = app.staticTexts["test.debug"]
        let quickToggle = app.buttons["gesture.quickToggle"]

        // 常驻小按钮一键开手势，状态提示随即出现。
        XCTAssertTrue(quickToggle.exists, "缺少 AR 常驻手势开关按钮")
        quickToggle.tap()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertTrue(status.waitForExistence(timeout: 8), "点手势开关后没有出现手势状态")
        // 在 3D 菜单「取消」上捏合，直接退出手势模式。
        app.buttons["test.gestureMenuCancel"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertFalse(status.exists, "捏合 3D 菜单「取消」后应退出手势模式")

        app.buttons["test.gestureRight"].tap()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertTrue(status.waitForExistence(timeout: 8), "手势状态没有显示")
        XCTAssertTrue(status.label.contains("右手指尖对准桌面"), "右手指尖状态不对：\(status.label)")
        XCTAssertTrue(debug.label.contains("平面圆盘隐藏"), "手势模式仍显示旧的大平面圆盘：\(debug.label)")
        capture("14-gesture-right", window)

        // 3D 菜单默认隐藏：捏一下唤出，再捏一下收起。
        app.buttons["test.gestureMenuToggle"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("已唤出 3D 菜单"), "捏合没有唤出菜单：\(status.label)")
        capture("14-gesture-menu-summoned", window)

        // 真实 ARView 投影路径：故意偏离按钮中心几像素，仍应命中同一个按钮。
        app.buttons["test.gestureMenuHit"].tap()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(debug.label.contains("菜单命中测试通过"),
                      "3D 菜单按钮命中偏移：\(debug.label)")
        capture("14-gesture-menu-hit", window)

        app.buttons["test.gestureMenuToggle"].tap()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(status.label.contains("收起 3D 菜单"), "捏合没有收起菜单：\(status.label)")

        // 悬停 3D 菜单「确认放置」→ 状态提示高亮，圆盘保持定格。
        app.buttons["test.gestureHoverPlace"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("悬停「确认放置」"), "悬停 3D 菜单高亮失败：\(status.label)")
        capture("14a-gesture-menu-hover", window)

        app.buttons["test.gestureNoHand"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("圆盘定格"), "手离开时圆盘应定格：\(status.label)")
        capture("14b-gesture-no-hand", window)

        app.buttons["test.gestureLeft"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("左手指尖对准桌面"), "左手指尖状态不对：\(status.label)")
        capture("14c-gesture-left", window)

        // 在 3D 菜单「加入路线」上捏合，验证手势选路点。
        app.buttons["test.gestureMenuRoute"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("已加入路线"), "3D 菜单加入路线失败：\(status.label)")

        // 再模拟左手指向并在 3D 菜单「确认放置」上捏合放人物。
        app.buttons["test.gestureLeft"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        app.buttons["test.gestureMenuPlace"].tap()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertFalse(status.exists, "捏合 3D 菜单「确认放置」后手势模式应自动收起")
        XCTAssertTrue(debug.label.contains("左手确认放置 · 已放到指尖位置"),
                      "左手 3D 菜单确认放置状态不对：\(debug.label)")

        app.buttons["test.gestureRight"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        app.buttons["test.gestureMenuPlace"].tap()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertTrue(debug.label.contains("右手确认放置 · 已放到指尖位置"),
                      "右手 3D 菜单确认放置状态不对：\(debug.label)")
        capture("15-gesture-right-placed", window)

        // 手势核心算法自检：掌宽归一化 / 平滑 / 防连发 / 手跟随 / 坐标映射 / 指尖外推。
        app.buttons["test.gestureCheck"].tap()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertTrue(debug.label.contains("手势自检通过"),
                      "手势核心算法自检未通过：\(debug.label)")
        XCTAssertTrue(debug.label.contains("菜单命中") && debug.label.contains("双手切换")
                        && debug.label.contains("捏合锁光标") && debug.label.contains("停留确认")
                        && debug.label.contains("置信度加权") && debug.label.contains("圆盘自适应")
                        && debug.label.contains("自适应降频") && debug.label.contains("遮挡掌宽兜底")
                        && debug.label.contains("单帧误触抑制") && debug.label.contains("越界保护")
                        && debug.label.contains("短锁跟手"),
                      "手势自检项未覆盖完整：\(debug.label)")

        // 指令覆盖自检：22+ 条语音/AI 指令全部有关键词与角色回应，3D 菜单含互动动作。
        app.buttons["test.commandCoverage"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("指令覆盖自检通过"),
                      "指令覆盖自检未通过：\(debug.label)")
        // 商业互动自检：看向我 / 变大变小 / 转一圈 / 打招呼真实驱动角色。
        app.buttons["test.interactions"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("互动自检通过") && debug.label.contains("打招呼挥手+气泡"),
                      "商业互动自检未通过：\(debug.label)")

        // 手势与人物交互：触碰人物 → 3D 动作菜单 → 捏合跳舞 / 走动 / 指尖旋转 / 指尖移动。
        // 上一步「确认放置」会自动收起手势，这里先重新打开再模拟触碰人物。
        app.buttons["test.gestureRight"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.waitForExistence(timeout: 8), "重新开启手势后状态没有显示")
        app.buttons["test.gestureTouch"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("触碰人物"), "指尖触碰人物未弹出动作菜单：\(status.label)")
        capture("16-gesture-character-menu", window)

        app.buttons["test.gestureMenuDance"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("触碰跳舞"), "触碰人物捏合跳舞失败：\(debug.label)")

        app.buttons["test.gestureMenuWalk"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("触碰走动"), "触碰人物捏合走动失败：\(debug.label)")
        // 关掉走动，避免后续截图角色一直在走。
        app.buttons["test.gestureMenuWalk"].tap()
        Thread.sleep(forTimeInterval: 0.2)

        app.buttons["test.gestureRotateChar"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("已完成旋转人物"), "手势旋转人物失败：\(status.label)")
        capture("17-gesture-character-rotated", window)

        app.buttons["test.gestureMoveChar"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("已完成移动人物"), "手势移动人物失败：\(status.label)")
        capture("18-gesture-character-moved", window)

        // 手势拿起 → 指尖搬运 → 再捏合放下：捏合人物直接进入搬运，再捏合落到新位置。
        app.buttons["test.gestureCarry"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(status.label.contains("搬运人物中"), "捏合拿起人物后未进入搬运状态：\(status.label)")
        XCTAssertTrue(debug.label.contains("搬运人物"), "捏合拿起人物调试文本不对：\(debug.label)")
        capture("18a-gesture-carry", window)

        app.buttons["test.gestureDrop"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("放下人物"), "再捏合未放下人物：\(debug.label)")
        XCTAssertTrue(status.label.contains("已放下人物"), "放下人物后状态不对：\(status.label)")
        capture("18b-gesture-drop", window)

        // AI / Siri 指令链路：中文关键词本地解析 → 指令总线 → 角色跳舞。
        app.buttons["test.aiCommand"].tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(debug.label.contains("跳舞"), "AI 口令解析后没有驱动角色：\(debug.label)")
        capture("19-ai-voice-command", window)

        // Siri 对话：听写原句 → 角色回应 → AR 场景里角色嘴边 3D 气泡。
        app.buttons["test.siriDialogue"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(debug.label.contains("Siri对话"), "Siri 对话没有生成回应：\(debug.label)")
        XCTAssertTrue(debug.label.contains("看仔细了"), "Siri 对话回应不对：\(debug.label)")
        capture("23-siri-dialogue-bubble", window)

        app.buttons["test.siriWeather"].tap()
        Thread.sleep(forTimeInterval: 0.4)
        XCTAssertTrue(debug.label.contains("天色如何"), "Siri 闲聊回应不对：\(debug.label)")
        capture("24-siri-dialogue-chat", window)

        // 语音操控 iPhone AI：识别出的话 → 端侧 AI 解析 → 角色动作 + 嘴边气泡。
        app.buttons["test.voiceAI"].tap()
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(debug.label.contains("语音·"), "语音 AI 没有走端侧链路：\(debug.label)")
        XCTAssertTrue(debug.label.contains("转过来看看"), "语音识别文本没有显示：\(debug.label)")
        XCTAssertTrue(debug.label.contains("指令「右转」"), "语音口令没有驱动角色：\(debug.label)")
        capture("25-voice-ai-command", window)

        // 省电模式切换：两次点击应来回切换（UserDefaults 会持久化，不假设初始态）。
        app.buttons["test.lowPower"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        let firstPower = debug.label
        XCTAssertTrue(firstPower.contains("lowPower=on") || firstPower.contains("lowPower=off"),
                      "省电模式状态标记缺失：\(firstPower)")
        app.buttons["test.lowPower"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        let secondPower = debug.label
        let firstOn = firstPower.contains("lowPower=on")
        let secondOn = secondPower.contains("lowPower=on")
        XCTAssertTrue(firstOn != secondOn, "省电模式第二次点击没有来回切换：\(firstPower) -> \(secondPower)")

        // 全手势操作：从任意情境进「更多」→ 翻页 → 执行场景/路线动作，全程不进 2D 菜单。
        app.buttons["test.gestureMore"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("捏合 更多"), "3D 菜单更多入口失败：\(debug.label)")
        capture("20-gesture-browser-page1", window)

        app.buttons["test.gestureNext"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("捏合 下一页"), "3D 菜单翻页失败：\(debug.label)")
        capture("21-gesture-browser-page2", window)

        app.buttons["test.gesturePlanes"].tap()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(debug.label.contains("捏合 显示平面"), "平面开关手势失败：\(debug.label)")
        app.buttons["test.gesturePlanes"].tap() // 恢复，避免影响后续截图
        Thread.sleep(forTimeInterval: 0.2)

        app.buttons["test.gestureClearRoute"].tap()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(debug.label.contains("捏合 清路线"), "清路线手势失败：\(debug.label)")

        app.buttons["test.gestureBack"].tap()
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertTrue(debug.label.contains("捏合 上一页"), "3D 菜单回退失败：\(debug.label)")
        capture("22-gesture-browser-back", window)

        // 交互测试结束，收起手势模式避免影响后续旋转/走路截图。
        app.buttons["test.gestureMenuCancel"].tap()
        Thread.sleep(forTimeInterval: 0.2)

        // 回正后走一次真正的 UIPanGestureRecognizer，验证单指横滑绑定生效。
        setYaw(0, id: "test.yaw0")
        let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.48))
        let end = window.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.48))
        start.press(forDuration: 0.1, thenDragTo: end)
        Thread.sleep(forTimeInterval: 0.5)
        capture("04-one-finger-drag", window)

        // XCUITest 不提供稳定的多指手势，用测试入口直接验证平移结果。
        setYaw(0, id: "test.yaw0")
        app.buttons["test.move"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        capture("05-moved", window)

        // 走动：角色绕小圈步行，相机/场景不动；多等一会儿便于看出位移。
        let walkItem = app.buttons["menu.walk"]
        if walkItem.waitForExistence(timeout: 5) {
            menuAction("menu.walk")
            Thread.sleep(forTimeInterval: 1.2)
            capture("07-walking", window)
            menuAction("menu.walk")
            Thread.sleep(forTimeInterval: 0.3)
            capture("08-walk-stopped", window)
        }

        // 屏幕画路线 → 沿路线行走：测试入口直接给一条折线路线，
        // 验证锚点沿路点移动、朝向跟着切线转，而不是整屏移动。
        if walkItem.exists {
            // 故意再开一次绕圈：验证"已经走动时切换到指定路线"也能生效，
            // 这正是之前 isPatrolling didSet 不触发导致路线不走的场景。
            menuAction("menu.walk")
        }
        // 3D 路线跟随自检：固定输入验证不同高度路点会真的爬升/下降，不依赖真实帧间隔。
        let routeCheck = app.buttons["test.routeselfcheck"]
        if routeCheck.exists {
            routeCheck.tap()
            Thread.sleep(forTimeInterval: 0.3)
            let checkDebug = app.staticTexts["test.debug"].label
            XCTAssertTrue(checkDebug.contains("3D路线自检通过"),
                          "3D 路线跟随自检未通过：\(checkDebug)")
        }

        let routeWalk = app.buttons["test.routewalk"]
        if routeWalk.exists {
            routeWalk.tap()
            Thread.sleep(forTimeInterval: 0.8)
            capture("09-route-walking", window)
            let firstDebug = app.staticTexts["test.debug"].label
            let firstPos = position(in: firstDebug)
            Thread.sleep(forTimeInterval: 0.9)
            let midDebug = app.staticTexts["test.debug"].label
            let midPos = position(in: midDebug)
            Thread.sleep(forTimeInterval: 0.9)
            capture("10-route-walking-later", window)
            let secondDebug = app.staticTexts["test.debug"].label
            let secondPos = position(in: secondDebug)
            // 路线是往返闭环，两个采样点可能刚好落在闭环上相距很近的位置，
            // 所以不能只判直线位移。路点索引推进 / 朝向变化同样证明在走。
            let advanced = routeIndex(in: firstDebug) != routeIndex(in: secondDebug)
            var moved = false
            var heightChanged = false
            let samples = [firstPos, midPos, secondPos].compactMap { $0 }
            if samples.count >= 2 {
                for i in 0..<(samples.count - 1) {
                    let a = samples[i], b = samples[i + 1]
                    if hypot(b.0 - a.0, b.1 - a.1) > 0.01 { moved = true }
                }
                let ys = samples.map { $0.1 }
                if let minY = ys.min(), let maxY = ys.max(), maxY - minY > 0.005 {
                    heightChanged = true
                }
            }
            XCTAssertTrue(advanced || moved,
                          "路线行走期间角色没有推进：\(firstDebug) -> \(secondDebug)")
            // 预览路线带 3 cm 高度变化：角色必须真的沿 3D 折线爬升，而不是只走 XZ 投影。
            XCTAssertTrue(heightChanged,
                          "角色没有沿路线高度变化（只走了水平投影）：\(firstDebug) / \(midDebug) / \(secondDebug)")
        }

        // 舞蹈期间再转，确认骨骼动画不会覆盖锚点上的偏航。
        if app.buttons["menu.dance"].exists { menuAction("menu.dance") }
        Thread.sleep(forTimeInterval: 0.8)
        setYaw(90, id: "test.yaw90")
        Thread.sleep(forTimeInterval: 0.4)
        capture("06-dancing-yaw90", window)

        // 跳完舞保持站立：段尾判定 + 收尾回到站立姿势，不再无限循环。
        app.buttons["test.danceStand"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("舞蹈收尾站立自检通过"),
                      "跳完舞未保持站立：\(debug.label)")
        capture("06a-dance-finished-standing", window)

        // 打招呼：挥手动画（USDZ 574–618 帧）+ 嘴边 3D 气泡。
        // 正对镜头挥手，截图能看到举手与气泡。
        setYaw(0, id: "test.yaw0")
        app.buttons["test.greet"].tap()
        Thread.sleep(forTimeInterval: 0.55)
        XCTAssertTrue(debug.label.contains("打招呼自检通过"),
                      "打招呼未驱动挥手+气泡：\(debug.label)")
        capture("06b-greeting-wave", window)

        // 指令动作全链路自检：22 条指令逐条真跑，核对可见动作/气泡，防止空壳分支。
        app.buttons["test.commandActions"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertTrue(debug.label.contains("指令动作自检通过"),
                      "指令动作全链路自检未通过：\(debug.label)")

        // 国际化自检：简/英/日/韩四套 .strings 键对齐、无空值，多语言口令可解析。
        app.buttons["test.localization"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertTrue(debug.label.contains("国际化自检通过"),
                      "国际化自检未通过：\(debug.label)")

        // 以下两项会改变角色/沙滩高度或虚拟机位，放在最后，避免干扰前面的截图回归。
        // 沙滩贴地：真实地面比桌面低 0.25 m 时，沙滩与角色同步下贴地面，不再悬空。
        app.buttons["test.groundBeach"].tap()
        Thread.sleep(forTimeInterval: 0.5)
        let groundDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(groundDebug.contains("groundΔ=0.250") && groundDebug.contains("charΔ=0.250"),
                      "沙滩未贴合真实地面或角色未同步落地：\(groundDebug)")
        capture("11e-grounded-beach", window)

        // 运镜：展开海滩并启动镜头序列，核对虚拟相机确实在推拉移动。
        app.buttons["test.cinematic"].tap()
        Thread.sleep(forTimeInterval: 0.8)
        let cinemaDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(cinemaDebug.contains("运镜") && cinemaDebug.contains("cam("),
                      "运镜未驱动虚拟相机：\(cinemaDebug)")
        capture("11f-cinematic-beach", window)
        app.buttons["test.cinematicToggle"].tap()
        Thread.sleep(forTimeInterval: 0.3)

        // Apple Health 融合自检：注入活力/疲惫两份模拟快照，核对角色巡逻节奏与一次性事件映射。
        app.buttons["test.health"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        let healthDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(healthDebug.contains("健康自检通过"),
                      "健康指标融合自检未通过：\(healthDebug)")

        // 直接触摸自检：伸手摸头/轻戳/挥手/牵手、视线跟随与 3D 接触光点全链路。
        app.buttons["test.directTouch"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        let touchDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(touchDebug.contains("直接触摸自检通过"),
                      "直接触摸互动自检未通过：\(touchDebug)")
        XCTAssertTrue(app.staticTexts["directTouch.status"].exists,
                      "默认应开启直接触摸并展示状态提示")
        capture("11g-direct-touch", window)

        // 行走地图：定位路线 + 步数 → 角色在地图上的行走路线。
        app.buttons["test.walkingRoute"].tap()
        Thread.sleep(forTimeInterval: 0.3)
        let walkRouteDebug = app.staticTexts["test.debug"].label
        XCTAssertTrue(walkRouteDebug.contains("行走路线自检通过"),
                      "行走路线自检未通过：\(walkRouteDebug)")

        app.buttons["test.walkingMap"].tap()
        let walkSteps = app.staticTexts["walkmap.steps"]
        XCTAssertTrue(walkSteps.waitForExistence(timeout: 12), "行走地图未打开")
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(walkSteps.label, "1200", "演示步数应驱动角色按 1200 步前进")
        let walkMapDebug = app.staticTexts["walkmap.debug"].label
        XCTAssertTrue(walkMapDebug.contains("steps=1200") && walkMapDebug.contains("lap=0")
                      && walkMapDebug.contains("markers=1"),
                      "行走路线未按定位路线与步数计算：\(walkMapDebug)")
        XCTAssertTrue(app.staticTexts["walkmap.progress"].label.hasSuffix("%"),
                      "缺少路线进度")
        XCTAssertTrue(app.staticTexts["walkmap.status"].exists, "缺少行走状态说明")
        XCTAssertTrue(app.buttons["walkmap.recenter"].exists, "缺少回到路线按钮")
        capture("11h-walking-map", window)
        app.buttons["walkmap.done"].tap()
        Thread.sleep(forTimeInterval: 0.5)

        // 关闭地图页后路线与记录状态应保留（路线记录器由舞台持有，不随页面销毁）。
        app.buttons["test.walkingMap"].tap()
        let reopenedSteps = app.staticTexts["walkmap.steps"]
        XCTAssertTrue(reopenedSteps.waitForExistence(timeout: 12), "行走地图重新打开失败")
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertEqual(reopenedSteps.label, "1200", "重新打开地图后步数应保持")
        let reopenedDebug = app.staticTexts["walkmap.debug"].label
        XCTAssertTrue(reopenedDebug.contains("steps=1200") && reopenedDebug.contains("markers=1")
                      && !reopenedDebug.contains("plan=none"),
                      "重新打开地图后路线应保留：\(reopenedDebug)")
        XCTAssertFalse(app.staticTexts["walkmap.empty"].exists, "重新打开地图不应丢失定位路线")
        app.buttons["walkmap.done"].tap()
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// 所有操作都收进主页面唯一的菜单里：先展开菜单，点条目，再确认菜单已收起。
    private func menuAction(_ id: String) {
        let menu = app.buttons["menu.main"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "缺少主菜单按钮")
        if !app.buttons[id].exists { menu.tap() }
        let item = app.buttons[id]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "菜单中缺少条目 \(id)")
        item.tap()
        Thread.sleep(forTimeInterval: 0.4)
    }

    private func setYaw(_ degrees: Int, id: String) {
        let button = app.buttons[id]
        XCTAssertTrue(button.exists, "缺少测试按钮 \(id)")
        button.tap()
        Thread.sleep(forTimeInterval: 0.35)
    }

    /// 从诊断文字里读出当前路点索引 `route n/…`。
    private func routeIndex(in text: String) -> Int? {
        guard let range = text.range(of: "route ") else { return nil }
        let tail = text[range.upperBound...]
        guard let token = tail.split(separator: " ", maxSplits: 1).first else { return nil }
        return Int(token.split(separator: "/").first ?? "")
    }

    /// 从诊断文字里读出 `pos x,y`（第二个分量是高度 Y），用来断言角色真的沿 3D 路线移动了。
    private func position(in text: String) -> (Double, Double)? {
        guard let range = text.range(of: "pos ") else { return nil }
        let tail = text[range.upperBound...]
        guard let token = tail.split(separator: " ", maxSplits: 1).first else { return nil }
        let nums = token.split(separator: ",")
        guard nums.count == 2,
              let x = Double(nums[0]), let z = Double(nums[1]) else { return nil }
        return (x, z)
    }

    private func capture(_ name: String, _ element: XCUIElement) {
        // 模拟器在 ARView 持续渲染时偶发 element.screenshot() 请求超时（30s），
        // 直接抓主屏幕并先等一小段渲染稳定时间，避免整条 UI 测试被一次截图抖动打断。
        _ = element
        Thread.sleep(forTimeInterval: 0.25)
        let png = XCUIScreen.main.screenshot().pngRepresentation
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
