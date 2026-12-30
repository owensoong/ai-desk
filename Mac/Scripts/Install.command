#!/bin/bash
set -euo pipefail
cd -P "$(dirname "$0")"
echo "安装到 ~/Applications，保留旧应用备份。请先从菜单栏退出旧版 AI Desk。"
Scripts/install.sh "$PWD/AI Desk.app"
echo "应用已安装。正在为当前用户注册 Chrome 本机助手。"
helper="$HOME/Applications/AI Desk.app/Contents/MacOS/ai-desk-chrome"
if "$helper" install >/dev/null; then
    echo "本机助手已就绪。请在 AI Desk 中选择「连接 Chrome」，按指南加载一次扩展。"
else
    echo "应用已更新，Chrome 助手尚未就绪。请在「连接 Chrome」中检查安装路径。" >&2
    exit 1
fi
open "$HOME/Applications/AI Desk.app"
