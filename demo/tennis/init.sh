#!/bin/sh
# tennis demo 启动脚本 —— 运行仓库A（robot-controller）的自动捡球程序
#
# 仓库A 部署在 /home/whh/work/robot-controller，运行命令 python3 -m src.main。
# 若存在 venv（如板端 /home/cat/venv_rk3576，rknn 运行时）则优先激活，
# 开发机上没有 venv 时直接用系统 python3。
#
# 通过环境变量注入配置：
#   AKA00_ARM_ANGLES -> 仓库B根目录的 arm_angles.json（Web 界面在线调好的那份），
#                       仓库A启动时据此生成动作序列
#   AKA00_MODEL      -> 仓库A自带的网球检测 rknn 模型

ROBOT_CONTROLLER="/home/whh/work/robot-controller"
VENV_ACTIVATE="/home/cat/venv_rk3576/bin/activate"

# 路径无关：从 init.sh 自身位置反推仓库B根目录（demo/tennis/init.sh -> ../../），
# 与部署目录名无关（AKA_HOME 默认 /home/cat/AKA-00）。
INIT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
AKA_HOME="$(cd "$INIT_DIR/../.." && pwd)"

if [ ! -d "$ROBOT_CONTROLLER/src" ]; then
    echo "tennis demo: 仓库A不存在: $ROBOT_CONTROLLER" >&2
    exit 1
fi

# venv 存在则激活（板端 rknn 环境），不存在则用系统 python3（开发机）
if [ -f "$VENV_ACTIVATE" ]; then
    . "$VENV_ACTIVATE"
fi

export AKA00_ARM_ANGLES="$AKA_HOME/arm_angles.json"
export AKA00_MODEL="$ROBOT_CONTROLLER/models/yolov8n-int8-tennis.rknn"

# main.py 读 config/ 等相对路径，必须在仓库A根目录下运行
cd "$ROBOT_CONTROLLER" || exit 1

# exec 让 python3 直接替换 shell 进程，后端 SIGTERM 能直达 src.main
exec python3 -m src.main
