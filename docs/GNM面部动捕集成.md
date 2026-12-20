# GNM 面部动捕集成

把 Google 的 **GNM Prediction**（2026-12-17 开源）接到本项目，实现"录一段正脸视频 → 角色做出你的头部姿态和表情"。

## 能力边界（先说清楚）

GNM Prediction 是**头部/面部**模型，不是全身动捕：

- 输出：头部+眼球+下颌关节旋转 `(F,4,3)` 轴角、383 维 PCA 表情、68 个 OpenXR 混合形状（blendshape）。
- 不做：全身骨骼、手部、身体重定向。

所以本集成的做法是：**用 GNM 驱动头部姿态和表情，身体继续跳 IRIS OUT**。两者在 Blender 里烘焙进同一个 USDZ 的同一条骨骼剪辑，iOS 直接播放。

## 数据流

```
手机录视频
  -> server/gnm_mocap_server.py        POST /mocap  轮询 /mocap/jobs/{id}
     -> tools/gnm_predict.py           GNM 拟合：视频 -> mocap.json
     -> tools/mocap_retarget.py        OpenXR 68 混合形状 -> MMD 62 表情，头部轴角 -> 頭骨欧拉角
     -> tools/blender_bake_mocap_usdz.py  在 IRIS OUT 舞步上叠加头部姿态+表情 -> mocap USDZ
  -> 手机下载 USDZ，CharacterController.playMocapClip() 播放 mocap 剪辑
```

## 服务端部署

GNM 需要 Python 3.12+ 和约 2 GB 首次下载的 checkpoint，建议放在有 GPU/大内存的机器上，不要塞进 iOS App。

```bash
# 1. GNM 环境（独立 conda）
conda create -n gnm python=3.12 && conda activate gnm
git clone https://github.com/google/GNM.git && cd GNM
pip install -e ".[predict]"          # 不含 Mitsuba 渲染，省掉 LLVM 依赖

# 2. API 服务环境（当前 python 即可）
pip install fastapi uvicorn python-multipart

# 3. 启动（Windows 路径用引号）
python server/gnm_mocap_server.py \
  --gnm-python /path/to/gnm/env/python \
  --blender "C:/Program Files/Blender Foundation/Blender 5.3/blender.exe" \
  --port 8001
```

第一次真实动捕会自动下载 GLR/GMR/GNM Head 模型到 `~/.cache/gnm/prediction/`。

## 客户端使用

1. 打开 App，等角色放置好。
2. 点底部「面部动捕」。
3. 填服务地址（默认 `http://192.168.1.10:8001`），选一段 5–10 秒正脸视频。
4. 想先跑通链路不下载 GNM 模型：打开「演示模式」，服务端用合成头部运动。
5. 点「开始动捕」，完成后角色原地换成动捕版本并自动播放。单指拖动仍可 360° 查看。

## 已验证

用演示数据跑通了全链路：

- `gnm_predict.py --demo` 生成 90 帧头部姿态+68 混合形状；
- `mocap_retarget.py` 映射出 13 个 MMD 表情（眨眼、笑、张嘴、扬眉等），头部角度在自然范围；
- `blender_bake_mocap_usdz.py` 产出 70 MB USDZ：Y-up、`mocap_MOCAP_face` 剪辑 90 帧旋转 + 90 帧 61 个 blendshape 权重（峰值 1.0）、ZIP_STORED。
- `gnm_mocap_server.py` 本地 HTTP 烟雾测试通过：`POST /mocap?demo=1` → `GET /mocap/jobs/{id}` 返回 `done` → `GET /mocap/models/{id}.usdz` 下载到 71 MB USDZ，重新打开确认 828 joints、90 帧骨骼旋转、90 帧 blendShapeWeights。
- GitHub Actions `iOS Build` run `50577025692` 成功：模拟器与设备构建、bundle 校验、IPA 打包全部通过；IPA 内确认包含 `yinyue_animated.usdz` 与 `FaceMocapService`/`FaceMocapSheet` 符号。

## 映射表

`tools/mocap_retarget.py` 里的 `OPENXR_TO_MMD` 是 68 通道到 62 个日文 MMD 表情的语义映射，可按观感调整增益：

- 眨眼：`eyeBlink_L/R` → `まばたき` + 左右 `ウィンク`
- 笑：`mouthSmile_L/R` → `にこり`/`にこり左/右` + `笑い`
- 张嘴：`jawOpen` → `あ`/`あ２`/`下顎調整`
- 吐舌：`tongueOut` → `ぺろっ`/`てへぺろ`/`舌広げ`
- 眉毛：`browDown/InnerUp/OuterUp` → `怒り`/`困る`/`びっくり`

## 后续可做

- 真机录视频走一遍真实 GNM（需下载模型），按观感微调 `mocap_retarget.py` 增益与头部角度缩放 `--ease`。
- 想要实时动捕：GNM 的 `edge_xxs` 关卡关键点模型只有 33 MB，可考虑转 CoreML 在端侧跑关键点，表情回归仍留服务端。
- 想把面部动捕叠加到任意身体动作而非固定 IRIS OUT：在 bake 脚本里把头部关键帧叠加到对应身体动作的 action 上即可。
