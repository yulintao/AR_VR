# Desk Isle AR · 摄像头 + ARKit + LiDAR 空间叠加模块

把 3D 角色（本期为「银月」风格的银发仙侠少女）以**真实米制尺寸**叠加到现实桌面，并让真实物体（水杯、键盘、同事）正确遮挡她。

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
2. 把 `Resources/Info.plist` 里的 `NSCameraUsageDescription` 合并进工程 Info（文案已写好：不上传画面）。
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

## 版权提醒

银月是《凡人修仙传》的角色，本模块只做**风格参考**：银白长发、清冷气质、月白长裙。商用需自行取得授权，不要直接使用官方立绘、动画或游戏模型资源。灰模与生成的概念图仅作开发占位。

**当前 `Content/yinyue_animated.usdz`（89.9 MB）是 miHoYo 素材派生物**：源模型为「安娜丝塔夏」，模型提供 miHoYo、改造 观海，原 readme 明确「请勿二次配布、请勿用于商业用途」。因此它**只能用于本地真机调试与内部演示，禁止随 App 上架、分发或公开分发 IPA**。要发布必须先替换该资产（可用 CC0 的 MakeHuman 底座自制，或换商用授权的角色），替换时同步改 `YinYueProfile.riggedModelName` 与 `.github/workflows/ios-build.yml` 里的资产断言。

全部素材的逐条出处与授权结论见 `docs/素材授权清单.md`。
## 角色呈现模式

`CharacterController.renderMode` 默认 `.billboard`：用 `Content/yinyue_billboard.png` 做始终面向相机的立牌，观感接近参考动画；改成 `.mesh` 则加载 `Content/yinyue.usdz` 体块模型，有真实体积但只是代理资产。

立牌是平面，走到正侧方会看出是卡片；体块模型能配合 LiDAR 遮挡体现厚度。按场景取舍，代码里切换一行即可。
