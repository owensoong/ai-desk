# 什么时候适合交接原页

如果重新打开网址只会得到一张空表，先确认工具能否接手包含草稿的那一页。再看它能否限制改写、让人随时接管，以及如何处理已保存的操作。下表按项目公开资料比较使用场景，没有做统一跑分。未列出的能力不代表项目缺少该功能。

| 工具 | 适合的工作 | 选择时要核对什么 |
| --- | --- | --- |
| **AI Desk 0.4.0** | 直接交接已登录的 Chrome 草稿，检查缺项、只补空项、逐批撤回 | 需要桌面助手和扩展。支持同源 iframe，未授权嵌入、验证码和真实系统输入需要人工介入 |
| [Playwright MCP](https://github.com/microsoft/playwright-mcp) | 多步浏览器自动化、测试与页面快照。[扩展](https://github.com/microsoft/playwright/blob/main/packages/extension/README.md)也能连接已有标签页 | 先确定要用独立环境还是已有登录。通用点击和填写任务需要明确覆盖与提交边界 |
| [Chrome DevTools MCP](https://github.com/ChromeDevTools/chrome-devtools-mcp) | 排查网络、控制台和性能问题，调试正在运行的 Chrome | 按连接模式配置调试访问。只需检查表单时，AI Desk 通过 Native Messaging 连接，无需调试端口 |
| [Browser MCP](https://github.com/BrowserMCP/mcp) | 通过扩展把本地浏览器和现有登录接入 MCP | 两者都可复用浏览器状态。对于多张同名草稿，重点比较目标选择、暂停方式和字段预览 |
| [mcp-chrome](https://github.com/hangwin/mcp-chrome) | 跨标签管理、内容分析、搜索与浏览器操作 | 检查桥接程序和工具权限。AI Desk 桌面包无需用户安装 Node.js，Chrome 接口限定为 12 个工具 |
| [Browser-Use](https://github.com/browser-use/browser-use) | 用 Python 编排浏览器代理任务，选择本地或托管浏览器 | 需要决定浏览器实例、模型和会话放在哪里。新实例可能没有原页未保存的内容 |
| [Cua](https://github.com/trycua/cua) | 跨应用 GUI 操作、隔离桌面和计算机使用评测 | 明确代理操作的是哪个桌面。AI Desk 的 Mac 全屏 Space 属于当前账户，不能提供虚拟机隔离 |
| [ChatGPT Atlas](https://openai.com/index/introducing-chatgpt-atlas/) | 在集成 ChatGPT 的浏览器内浏览并委托代理任务 | 适合在 Atlas 内开展的工作。若草稿已在 Chrome，先确认是否愿意迁移流程或重新登录 |

## 用同一张虚构表单试选型

1. 打开两张同名页面，在一张里手填一半并留下必填密码框。要求 AI 指出缺项，检查它是否暴露密码值或改动另一页。
2. 要求先预览再补空项，操作自定义下拉框后撤回。核对已填内容，并单独检查网站是否已自动保存。
3. 在另一窗口继续打字，再回原页接管。记录焦点、插入点和接管后的操作。站点脚本可能自行弹窗，单次成功不能外推到其他站点。

AI Desk 使用 [activeTab](https://developer.chrome.com/docs/extensions/develop/concepts/activeTab) 和 [Native Messaging](https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging)。跨子域接续需另行授权，具体见[权限与撤回](permissions.md)。
