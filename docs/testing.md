# AI Desk 0.4.0 · 构建与验收

生产运行不需要 Node.js。开发使用 Go 1.24 或更新版、Node 22 或更新版、npm 和桌面版 Chrome。Swift 应用需要 macOS 14 以上与 Apple 命令行开发工具。Python 3.9 以上用于测试和打包。

## 快速验证

```sh
go mod verify
go vet ./...
go test -race ./...
npm ci --ignore-scripts
node node_modules/playwright-core/cli.js install chromium --no-shell
python3 -B -m unittest discover -s tests -p 'test_pack.py'
npm run check
npm test
```

npm test 会在临时用户目录中部署程序，核实主机注册、扩展内容和移除流程。测试仅连接自己的本机样例站。浏览器测试通过 Chrome for Testing 的测试接口触发真实工具栏操作。使用独立浏览器配置，不需要给日常 Chrome 开启远程调试。Windows 端到端测试只允许在一次性环境执行。

## 0.4.0 回归清单

用本机虚构表单逐项记录实际结果，区分自动化覆盖、人工观察与跳过项。不要把这里的验收目标当作通过记录。

| 场景 | 预期结果 |
| --- | --- |
| 工具发现 | 助手列出 12 个 Chrome 工具。Mac 应用另有 6 个工作区工具。核对 MCP schema 与扩展实际参数 |
| 只读检查 | 必填敏感项计入 `manualRequired`，即使请求 `values: true` 也不返回敏感值。拒绝写入 |
| 智能填表 | 同源 iframe 与 `contenteditable` 可读写，未授权框架保持隔离，另测已授权子域框架的可见范围。核对 `preview` 的 `planned` 与实际变化 |
| 控件与撤回 | 测试 Tea、Ant Design、Element Plus 和 ARIA 下拉、复选、单选、开关、选项卡。下拉点击保留历史，连续六批只撤回最近五批。拒绝覆盖、提交、付款和删除 |
| 全权托管 | 检查 `replace`、按键、等待超时、同站导航、后台新页及同站 `_blank`。确认另一窗口的插入点、焦点、活动标签与输入内容 |
| 可选站点授权 | 分别测试仅 `activeTab`、拒绝授权、接受 `optional_host_permissions` 和移除权限后的子域切换 |
| 虚拟指针 | 蓝色工作、琥珀色暂停，悬浮条可恢复。滚轮不暂停，真实点击和打字暂停。检查指针层不遮挡页面、不主动获取焦点 |

## macOS 单架构与通用包

在项目根目录运行与 CI 相同的单架构检查。每次使用新的构建目录。

```sh
Mac/Scripts/build.sh "$PWD/build/native"
python3 -B Mac/Tests/test_mac.py "$PWD/build/native/AI Desk.app/Contents/MacOS/AIDesk" --rounds 1
```

GitHub [已停用托管 macos-14](https://github.com/actions/runner-images/issues/13518)，日常 CI 使用 macos-15。只有配置了隔离的 `self-hosted`、`macos-14` 双标签机器后，才在可信分支手动触发 CI 并勾选 `sonoma`。部署目标仍为 macOS 14。通用包复测如下。

```sh
Mac/Scripts/universal.sh "$PWD/build"
app="$PWD/build/AI Desk.app"
python3 -B Mac/Tests/test_mac.py "$app/Contents/MacOS/AIDesk" --rounds 3
AI_DESK_MAC_APP="$app/Contents/MacOS/AIDesk" AI_DESK_TEST_BIN="$app/Contents/MacOS/ai-desk-chrome" node tests/chrome.mjs
```

只构建当前架构时可以运行 Mac/Scripts/build.sh，指定空输出目录。原生测试用临时目录与测试页面。Mac 前台采样只覆盖受测进程在采样时刻的状态。Intel 兼容性还需用 Intel 真机复核。

## Windows

在 Mac 上运行 `scripts/windows-build.sh "$PWD/build"` 可交叉构建 Windows x64 与 ARM64 版本。Windows 使用纯 Go 单文件，包含扩展和离线向导。资源文件由固定版本的 go-winres 生成。交叉编译成功不代表已通过 Windows 应用验收。

在全新的 Windows 测试虚拟机中，使用 PowerShell 运行下方命令。脚本需要 Go、Node 与 npm，并会下载对应版本的 Chrome for Testing。若本机已存在 AI Desk 的注册项，测试会拒绝覆盖。

```powershell
./scripts/windows.ps1 -DisposableVM
```

还要在普通 Windows 用户下双击程序，确认显示状态与安装按钮，验证带空格和中文的路径、同一用户的命名管道、首次注册与卸载。分别检查 x64 和 ARM64。若要对外发布，请在对应平台实测后更新测试记录。

## 连接排查

应用里的「查看状态」可区分文件就绪、历史连接和正在分享的页面。命令行运行助手的 `doctor` 检查文件和注册，`status` 查看交接计数。没有可用页面时，`chrome_tabs` 会给出以下状态之一。提示不会附带本机路径或上次连接时间。

| setup | 建议操作 |
| --- | --- |
| helper_missing | 从应用打开连接设置，安装本机助手 |
| update_required | 使用同一版本的应用和扩展，在 Chrome 中重新加载 |
| extension_pending | 本版本还没有握手记录。加载扩展后从标签页管理检查连接 |
| ready_to_share | 之前连通过。确认扩展已启用，在目标页点图标 |
| no_available_tab | 有在线连接。请在扩展管理面板核对交接状态和短编号 |
| paused | 全局暂停。等待用户从 Mac 端恢复。已有连接时也可能直接返回暂停提示 |

## 归档

使用干净的 Git 工作树。在同一空的 build 目录中完成两端构建并测试后，执行以下命令。目标版本目录须不存在。

```sh
python3 scripts/pack.py build dist/0.4.0
(cd dist/0.4.0 && shasum -a 256 -c SHA256SUMS.txt)
```

脚本检查 Windows PE 架构、GUI 标记和资源，检查 Mac 两个二进制的架构和包签名，按白名单生成程序包。源码仅包含 Git 跟踪的文件。压缩文件不包含工作树状态、个人客户端配置、安装后生成的向导、测试配置和认证信息。不要将用户安装目录当作分发目录。

归档会逐一比较 Windows 和 Mac 每个架构内嵌的扩展与安装指南。独立扩展压缩包只包含清单和运行必需的资源，不能替代桌面端。
