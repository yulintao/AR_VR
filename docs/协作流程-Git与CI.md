# 协作流程：一切走 Git 与 GitHub Actions

> 生效日期：2026-12-05　适用仓库：`yulintao/AR_VR`（私有，默认分支 `main`）

## 1. 约定

- 代码、文档、CI 配置全部通过 Git 推送，不再依赖浏览器网页端提交。
- `main` 为唯一常驻分支；小改动直接提交 `main`，大改动开分支后 PR。
- 提交信息用中文，前缀取 `feat:` / `fix:` / `ci:` / `docs:` / `chore:`。
- 编译只发生在 GitHub Actions（本机是 Windows，无 Xcode 工具链）。

## 2. 推送通道

远端已从 HTTPS 切换为 SSH：

```
origin  git@github.com:yulintao/AR_VR.git
```

`~/.ssh/config` 中的 `Host github.com` 负责把连接改道到 `ssh.github.com:443`（穿透 443 端口），并指定密钥：

```
Host github.com
    HostName ssh.github.com
    Port 443
    User git
    IdentityFile C:/Users/yulintao/.ssh/id_ed25519_gh_agent
    IdentitiesOnly yes
    ProxyCommand "C:/Program Files/Git/mingw64/bin/connect.exe" -S 127.0.0.1:10808 %h %p
```

- 密钥：`C:\Users\yulintao\.ssh\id_ed25519_gh_agent`（ed25519，**无口令**，已作为 Authentication Key 登记在 GitHub 账号上，标题 `doubao-agent-windows`）。
- 之所以换 SSH：HTTPS 用的是 classic PAT，只带 `repo` scope，改 `.github/workflows/*` 会被拒（`refusing to allow an OAuth App ... without workflow scope`）。SSH 推送不受该限制。
- 旧的 `id_ed25519_github` 带口令，无法在非交互脚本里使用，保留但不作为默认。

自检命令：

```
ssh -T -p 443 git@ssh.github.com     # 期望 Hi yulintao!
git ls-remote origin refs/heads/main
```

## 3. 日常操作

```
cd E:\code\AR_VR
git add -A
git commit -m "feat: ..."
git push origin main
```

推送后 Actions 自动触发（`ios/**` 或 workflow 文件变更时）。看结果：

```
gh run list          # 若装了 gh
```

未装 `gh` 时走 API（token 从凭据管理器取，不落盘）：

```
$cred = ("protocol=https`nhost=github.com`n`n" | git credential fill)
$tok  = (($cred -split "`n") | ? { $_ -like 'password=*' }) -replace '^password=',''
$h    = @{ Authorization = "token $tok"; 'User-Agent' = 'doubao' }
Invoke-RestMethod -Headers $h "https://api.github.com/repos/yulintao/AR_VR/actions/runs?per_page=3"
```

## 4. CI 产出

`.github/workflows/ios-build.yml` 在 `macos-15` 上：XcodeGen 生成工程 → 模拟器 Debug 构建 → 真机 Release 无签名构建 → 打包上传。

| 产物 | 用途 |
| --- | --- |
| `DeskIsleAR-apps / DeskIsleAR-simulator.app.zip` | 模拟器可跑（解压后拖进 Simulator） |
| `DeskIsleAR-apps / DeskIsleAR-device-unsigned.app.zip` | 真机 `.app`，供自签工具注入后安装 |
| `DeskIsleAR-apps / DeskIsleAR-device-unsigned.ipa` | `Payload/` 结构的未签名 ipa |
| `build-logs` | 两个 `xcodebuild` 完整日志 |

未签名 `.ipa` 需要自己用开发者证书重签（Xcode / Sideloadly / `codesign`）才能装到 iPhone；LiDAR 遮挡、人体遮挡这类能力只有真机能验证。

## 5. 踩过的坑

- `ssh-keygen -N '""'` 在 PowerShell 里会把口令设成两个引号字符，密钥看似"无口令"实则加密，握手阶段 `Server accepts key` 之后直接 `Permission denied`。清口令：`ssh-keygen -p -P '""' -N '' -f <key>`。
- SSH 走 Clash fake-ip（解析到 `198.18.x.x`）时偶发 `Connection closed` / 握手超时，重试即可；主机密钥指纹与 GitHub 官方一致，不是中间人。
- git HTTPS 偶发 `TLS connect error: error:0A000126`，用 HTTP/1.1 + 增大 postBuffer 重试可过。