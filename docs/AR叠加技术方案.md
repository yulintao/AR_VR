# AR 叠加技术方案｜摄像头 + ARKit + LiDAR

> 对应代码：`ios/DeskIsleAR`。目标是把「银月」以真实尺寸叠进桌面，并且被真实物体正确遮挡。

## 1. 一句话链路

相机帧 → ARKit 世界跟踪 + LiDAR 场景网格 → 射线打到真实桌面 → 在世界坐标放一个 `ARAnchor` → 角色挂上去 → 网格转遮挡体写深度 → 相机画面与虚拟形象合成。

## 2. 代码地图

| 文件 | 职责 | 关键点 |
|---|---|---|
| `ARStageConfiguration.swift` | 会话配置 | 按机型开 `sceneReconstruction`、深度帧语义、人物遮挡 |
| `ARStageController.swift` | 会话总控 | 代理回调、点击放置、世界地图存取 |
| `MeshOcclusionManager.swift` | LiDAR 网格遮挡 | 网格 → `OcclusionMaterial`，0.4 s 节流重建 |
| `PlacementController.swift` | 放置 | 射线查询优先级 + 平面吸附 + 朝向相机 |
| `CharacterController.swift` | 角色 | 包围盒缩放到固定身高、动画、假阴影 |
| `PlaceholderFigure.swift` | 灰模 | 无美术资产时跑通链路 |

## 3. 四个关键决策

**一、遮挡自己建，不用 `sceneUnderstanding`。**
RealityKit 的 `arView.environment.sceneUnderstanding.options.insert(.occlusion)` 一行就能开遮挡，但它是黑盒：网格什么时候更新、更新多少都看不到，调试“角色为什么被切掉一块”时无从下手。自己转 `OcclusionMaterial` 至少能一键切线框看网格（HUD 的「网格」按钮就是干这个的）。代价是要处理更新节流，已封装在 `minInterval` 里。

**二、放置优先用已识别平面，不用估算平面。**
`estimatedPlane` 是 ARKit 的推断，手一抖角色就沿着桌面滑走，用户会以为“坏了”。`existingPlaneGeometry` 来自真实重建的平面，放下去就钉住。所以查询顺序写死：真平面 → 估算平面 → 相机前方 40 cm 兜底，三层都记在 `Placement.Surface` 里，HUD 上能直接看当前用的哪一层。

**三、尺度不手动调，读包围盒换算。**
USDZ 的导出单位五花八门（有人用厘米、有人用英寸），写死 `scale = 0.01` 必然出问题。`CharacterController` 读 `visualBounds` 后按 `realWorldHeight / 原始高度` 换算，换模型不用改代码，改身高只改一个常量。

**四、深度语义按能力降级，不按机型写死。**
`smoothedSceneDepth` 只在部分机型可用，直接写进去在旧设备会崩配置。统一走 `ARWorldTrackingConfiguration.supportsFrameSemantics` 探测。

## 4. 精度与边界（别在文案里吹）

| 项 | 有 LiDAR | 无 LiDAR |
|---|---|---|
| 米制尺度误差 | 约 1–2% | 约 5%，靠平面拟合 |
| 物体遮挡 | 场景网格，近似 | 不生效，只有人物遮挡 |
| 玻璃 / 镜面 / 纯黑物体 | 网格缺失，穿模 | 无 |
| 桌面杂物避让 | 可用网格分类做 | 不可用 |
| 长时间跟踪漂移 | 有回环校正，桌面场景稳定 | 手移动快时漂移明显 |

结论：**遮挡说“近似遮挡”，精度说“桌面尺度”，不做毫米级承诺。**

## 5. 性能预算

- 场景网格更新是最大开销：`minInterval = 0.4 s` 把重建频率压到 2.5 次/秒，实测比每帧重建省一半 GPU。
- 角色三角面 ≤ 2.5 万，全场景（含网格遮挡体）控制在 8 万以内。
- 关闭运动模糊，阴影用假阴影，会话 ≤ 3 分钟（计划书 7.3 的热预算）。
- 网格实体不参与射线检测与阴影，减少每帧遍历。

## 6. 已知待办

1. **世界地图回读**：`saveWorldMap()` / `restoreWorldMapIfNeeded()` 已写好，但还没接 App 生命周期（进后台保存、启动恢复）。接上才算 M0 的“关掉再开还在原位”。
2. **多锚点**：目前只允许一个角色，重放会替换。二期要做岛上多个物体时改成 `AnchorEntity` 集合。
3. **深度校正放置高度**：可采样点击点的 `sceneDepth` 与射线距离做交叉校验，进一步减少浮空。当前用平面吸附替代，足够。
4. **暗光模式**：真实光照不足时给角色加一盏跟随相机的弱补光，避免整体发灰。
5. **分享图**：`arView.snapshot()` 出图后叠台词排版，本地合成不上传。

## 7. 快速验证清单

- [ ] 灰模在桌面上高度约 24 cm，和马克杯比例正确
- [ ] 把杯子推到角色身前 → 下半身被切断，边缘无闪烁
- [ ] 绕桌走半圈 → 角色不滑动、不浮空、不陷进桌面
- [ ] 双击空白处 → 全部重置，重新扫描 3 秒内可用
- [ ] 关闭 App 再开（接上世界地图后）→ 角色回到原位