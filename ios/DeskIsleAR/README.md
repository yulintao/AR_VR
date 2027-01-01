# Desk Isle AR · 摄像头 + ARKit + LiDAR 空间叠加模块

把原创 3D 桌面角色「小月」以**真实米制尺寸**叠加到现实桌面，并让真实物体（水杯、键盘、同事）正确遮挡她。

- 相机：`ARView` + `ARWorldTrackingConfiguration`
- 空间：平面检测 + `ARWorldMap` 可持久化锚点
- LiDAR：`sceneReconstruction = .meshWithClassification`，网格转 `OcclusionMaterial` 遮挡体
- 无 LiDAR：`smoothedSceneDepth` 深度帧 + `personSegmentationWithDepth` 人物遮挡降级

## 目录

```
DeskIsleAR/
├── project.yml                     # XcodeGen 工程描述（可选）
├── DeskIsleAR/
│   ├── App/DeskIsleARApp.swift
│   ├── AR/ARStageConfiguration.swift
│   ├── AR/ARStageController.swift
│   ├── AR/ARStageView.swift
│   ├── AR/MeshOcclusionManager.swift
│   ├── AR/PlacementController.swift
│   ├── AR/CharacterController.swift
│   ├── AR/CharacterAnimator.swift
│   ├── AR/PlaceholderFigure.swift
│   ├── Content/YinYueProfile.swift
│   └── UI/StageHUD.swift
└── Resources/Info.plist            # 只列了需要新增的键
```

## 跑起来

1. 安装 XcodeGen（`brew install xcodegen`），在 `ios/DeskIsleAR` 下执行 `xcodegen generate`，打开生成的 `.xcodeproj`；或手工新建 iOS App（SwiftUI + RealityKit）把 `DeskIsleAR/` 目录拖进工程，Bundle ID 任填，部署目标 **iOS 17.0**。
2. 把 `Resources/Info.plist` 里新增的权限键合并进工程 Info（文案已按实际网络行为写清；ATS 仅放开局域网明文，其余强制 HTTPS）。
3. 真机运行（**模拟器没有 AR 能力**）。推荐 iPhone 12 Pro 及以上（有 LiDAR）。
4. 首次进入对准桌面，等引导浮层消失后点桌面任意处放置角色；长按地面可重新放置，双击角色触发台词。

## 资产接入

没有美术资产时，代码会**自动用灰模人形占位**（`PlaceholderFigure`），可以先把链路跑通。接入正式模型：

1. 把 `yinyue.usdz` 放进 Bundle，保持文件名一致（`YinYueProfile.modelName`）。
2. 模型朝向：USDZ 默认朝 +Z；若朝向相反，改 `YinYueProfile.modelFacingOffset`（默认 `.pi`）。
3. 缩放不用手调：`CharacterController` 会读包围盒，把角色高度缩放到 `YinYueProfile.realWorldHeight`（默认 0.25 m，桌面微缩比例）。要真人等高就改成 1.6。
4. 动画按名字匹配：`idle` / `wave` / `speak`，没有动画也能正常显示静态模型。

## 动态（角色不是一张立着的图）

`CharacterAnimator` 是独立的动态层，按 30 fps 驱动，分两条路：

| 情况 | 谁在动 | 效果 |
|---|---|---|
| USDZ 带骨骼剪辑 | RealityKit 播 `idle` / `wave` / `speak` | 骨骼级动作，程序化层只做位移 |
| 没有剪辑（灰模、静态模型） | 程序化驱动部件 | 呼吸起伏、发梢摆、广袖飘、说话点头、每 5–9 秒随机扫视、绕桌踱步 |

部件按名字模糊匹配：`head` / `hair` / `sleeveL` / `sleeveR` / `skirt` / `torso`。
USDZ 里只要 bone 名带这些关键字就能被驱动，不用额外改模型。

## 伸手直接触摸（默认开启）

角色放置后，不用进 2D 菜单、也不用先开「手势放置」模式：把手伸进镜头就能直接和她互动。

| 动作 | 触发 | 角色反馈 |
|---|---|---|
| 视线跟随 | 指尖靠近角色 | 头/身体轻微转向指尖（±24°），手离开自动回正 |
| 摸头 | 指尖停在头顶 60ms | 低头点头 + 粉色 3D 接触光点与涟漪 + 轻触觉 + 嘴边气泡 |
| 轻戳 | 指尖较快划过脸/身体 | 后仰回弹 + 青色涟漪 + 中等触觉 + 气泡 |
| 挥手 | 手掌左右摆动 | 播挥手帧段回应 + 气泡 |
| 牵手 | 指尖停在身侧手部区并捏合/停留 | 金色持续光点 + 轻微侧倾与视线跟随 |

实现分布在 `AR/DirectTouchInteraction.swift`（分区判定、3D 接触光点、状态机）、
`CharacterController` 的 `setTouchGaze` / `playHeadPat` / `playPoke`、
`ARStageController` 的 `handleDirectTouch`。光点放在角色前方、贴合指尖屏幕位置，
形成「真实手指 → 接触光点 → 虚拟角色」的层次；材质关闭深度写入，避免被角色网格盖住。

与原有「手势放置」模式可同时开启：捏合仍然走 3D 菜单与取放/搬运链路，互不抢占。
角色未放置或用户关闭「伸手直接触摸」时，完全不跑 Vision 检测；长时间无手自动降到 8fps 省电。
手部关键点与触摸事件只在本机处理，不上传、不存储（见 `docs/隐私政策.md`）。

底部「走动」按钮控制巡逻：半径 7.5 cm、18 秒一圈，朝向切线方向，看起来像在桌上踱步而不是滑动。走太远会掉下桌子，所以半径是收着的。

## 关键参数一览

| 参数 | 位置 | 默认 | 说明 |
|---|---|---|---|
| 角色真实高度 | `YinYueProfile.realWorldHeight` | 0.25 m | 桌面微缩；LiDAR 保证米制准确，非 Pro 机型误差约 ±5% |
| 网格更新节流 | `MeshOcclusionManager.minInterval` | 0.4 s | 降低重建网格重算频率，省电、稳定帧率 |
| 遮挡体是否显示线框 | HUD「网格」按钮 | 关 | 调试用，正式包关闭 |
| 动画帧率 | `CharacterAnimator.frameRate` | 30 fps | 程序化动画不需要 60，省电且更稳 |
| 巡逻半径 / 周期 | `CharacterAnimator.patrolRadius` / `patrolPeriod` | 7.5 cm / 18 s | 半径别超过桌面半径，否则会走到桌沿外 |
| 放置偏好 | `PlacementController` | 先 `existingPlaneGeometry` 再 `estimatedPlane` | 有 LiDAR 时优先已建好的面，避免角色浮空 |

## 机型分层（和计划书 7.2 一致）

| 能力 | LiDAR（12 Pro+） | 无 LiDAR（A12+） |
|---|---|---|
| 平面放置 | `existingPlaneGeometry`，稳定不漂 | `estimatedPlane`，轻微漂移 |
| 遮挡 | 场景网格遮挡，水杯/键盘真实挡住角色 | 仅人物遮挡 + 单目深度，物体遮挡不承诺 |
| 尺度 | 米制可信，可直接做「25 cm 高」 | 误差 ±5%，建议首次放置后用视觉锚点校正 |

## 验收（M0）

- 关闭 App 再打开，同一张桌子角色回到原位（需接 `ARWorldMap` 存档，本期留了 `ARStageController.saveWorldMap()` 钩子）。
- 把水杯移到角色前面，角色下半身被正确切断，没有「漂浮贴纸」感。
- 连续放置 5 次，成功率 ≥ 80%；单次会话 ≤ 3 分钟无降频。

## 版权与默认角色资产

默认 3D 角色是 `Content/yinyue_animated.usdz`（约 92.7 MB，15 个条目：`anastasia.usdc` + 13 张贴图）：带 UsdSkel 骨架与 676 帧动画，1–83 帧走路、84–573 帧舞蹈、574–618 帧挥手、619–676 帧躺平，帧段与 `CharacterController` 对齐。替换资产时同步改 `YinYueProfile.riggedModelName` 与 `.github/workflows/ios-build.yml` 的资产断言。

> 授权提醒：该角色由 miHoYo 派生模型改造，原条款为「请勿二次配布、请勿商用」，仅适合自用与内部演示；对外分发或上架前需取得授权，或改回程序化占位资产（`tools/gen_compliant_character_usdz.py` 可重新生成）。逐条出处见 `docs/素材授权清单.md`。

## 角色呈现模式

`CharacterController` 默认加载 `YinYueProfile.riggedModelName` 指向的 `yinyue_animated.usdz`（带 UsdSkel 骨骼与 676 帧动画的实体模型）；无骨骼资产时退回 `PlaceholderFigure` 程序化占位。

## Apple Health 融合（只读、本机）

主菜单「健康同步」由用户主动开启，才请求 HealthKit 最小读取权限（步数、活动能量、睡眠、站立小时、心率）；扩展类型（距离、爬楼、静息心率、HRV、正念、体能训练）默认不申请，未授权时按空数据静默降级。

- `Services/HealthKitService.swift`：单例 `HKHealthStore` + 异步查询描述符，产出 `HealthSnapshot`。
- `Services/HealthStateResolver.swift`：把快照换算成主观状态（精神/活力/平稳/疲惫/需要休息）与巡逻节奏、呼吸周期、灯光暖度，并做当日去重的一次性事件（久坐起身、运动庆祝、步数里程碑、放松陪伴、夜间休息）。
- 三条融合路径均复用现有能力：状态驱动 `CharacterController.applyHealthState` / `CharacterAnimator` / 主光色温；事件驱动 `ARCommandBus` 新增「健康状态 / 起身提醒 / 运动庆祝 / 静一静」四条指令；对话驱动 `ARConversationService` 的健康问答。
- `AR/HealthAuraEffect.swift` 提供 3D 地面光环：正念/夜间休息按呼吸周期伸缩、运动完成暖色扩散、步数里程碑一次性脉冲；久坐提醒会先转向用户再挥手。
- 合规边界：仅用于本机陪伴与习惯提醒，不做诊断或异常告警；不写回 HealthKit、不进 iCloud、不参与截图聊天 / 照片生成 / 天气服务或诊断日志；权限文案见 `NSHealthShareUsageDescription`，隐私清单见 `PrivacyInfo.xcprivacy`，隐私政策见 `docs/隐私政策.md`（上架前需将其发布为公开 HTTPS 链接并填入 App Store Connect）。

## 行走地图（定位路线 + 步数驱动）

主菜单「行走地图」：用真实定位路线与当日步数决定角色在地图上的行走路线。

- `Services/WalkingRoutePlanner.swift`：纯逻辑。定位点清洗（3 m 漂移过滤）+ Douglas–Peucker 抽稀；角色前进距离 = 步数 × 步幅（步幅优先由健康数据的「距离 / 步数」推算，否则用 0.72 m 均值）；步数超过路线长度后按环形继续绕圈，并记录圈数与剩余步数；每 1000 步生成一个里程碑落点；`walkedPath` / `remainingPath` 分别供地图高亮已走与未走路段。
- `Services/WalkingRouteTracker.swift`：`CLLocationManager` 只在前台、用户主动点「开始记录」时更新（`distanceFilter = 4 m`，过滤精度差于 35 m 的漂移点）；默认降低定位精度时用 `WalkingRoute` 用途键请求一次临时精确位置；路线只留在本机内存，不写磁盘、不上传。记录器由 `ARStageController` 持有，关闭地图页后继续记录、重新打开仍保留同一条路线，只有点「清除」或退出 App 才释放。
- `UI/WalkingMapView.swift`：MapKit 地图展示定位路线（白）、角色已走路线（银）、步数里程碑、起终点与角色位置/朝向；底部面板展示今日步数、角色已走距离、路线全长、当前圈进度与状态，并可开始 / 停止记录、清除路线、刷新步数；右上角「回到路线」重新框选整条路线。地图页停留期间每 20 秒自动刷新一次健康步数，角色随步数增加沿定位路线前进。
- 截图测试模式使用内置演示路线（约 987 m）与 1200 步演示步数，不触发定位授权；`previewWalkingRouteSelfCheck()` 验证 0 步 / 1200 步 / 5000 步（绕圈）与整圈边界、取点钳制、抽稀、步幅推算。
- 隐私：定位路线仅在本机内存使用；步数沿用 HealthKit 只读快照，不写回、不上传。权限文案见 `NSLocationWhenInUseUsageDescription`、`NSLocationTemporaryUsageDescriptionDictionary` 与 `NSHealthShareUsageDescription`。

