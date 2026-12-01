#!/bin/bash
# Armbian 在 chroot 中调用: customize-image.sh $RELEASE $LINUXFAMILY $BOARD $BUILD_DESKTOP $ARCH
RELEASE=$1
LINUXFAMILY=$2
BOARD=$3
BUILD_DESKTOP=$4

set -e
echo ">>> HZ-RK3562 customize-image: RELEASE=${RELEASE} FAMILY=${LINUXFAMILY} BOARD=${BOARD}"

# fiq-debugger 串口登录
systemctl enable serial-getty@ttyFIQ0.service || true

# LT8912B MIPI->HDMI：开机用 I2C 写厂家 U-Boot 的 1080p 初始化序列
# Armbian 把 userpatches/overlay 挂载到 chroot 的 /tmp/overlay
if [ -f /tmp/overlay/hz-lt8912b/hz-lt8912b.sh ]; then
	apt-get update
	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends i2c-tools gpiod
	install -m 0755 /tmp/overlay/hz-lt8912b/hz-lt8912b.sh /usr/local/sbin/hz-lt8912b.sh
	install -m 0644 /tmp/overlay/hz-lt8912b/hz-lt8912b.service /etc/systemd/system/hz-lt8912b.service
	echo i2c-dev > /etc/modules-load.d/i2c-dev.conf
	systemctl enable hz-lt8912b.service
	echo ">>> hz-lt8912b.service installed"
else
	echo ">>> WARNING: /tmp/overlay/hz-lt8912b 不存在，跳过 HDMI 初始化服务"
fi

# ============================================================
# HDMI framebuffer console 中文显示支持（fbterm）
# 原因：Linux 内核自带的 fbcon 字体是内置 8x16 点阵，只认 ASCII，
#      无法渲染中文字形，所以直接在 HDMI 接的 getty 上看中文会变成菱形/方块。
#      fbterm 会读取 TrueType 字体在 framebuffer 上重新绘制字符，
#      替换掉默认的 agetty+fbcon 组合即可正常显示中文。
# 本版本保留账号密码登录：正常走 login 流程输入用户名密码，
# 登录成功后 shell 启动时自动进入 fbterm（而不是自动免密登录）。
# ============================================================
echo ">>> 安装 fbterm 及中文字体，启用 HDMI 中文控制台（保留密码登录）"
DEBIAN_FRONTEND=noninteractive apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
	fbterm fonts-wqy-zenhei

# 确保系统 locale 是 UTF-8（fbterm 依赖 UTF-8 才能正确解析中文）
if ! locale -a 2>/dev/null | grep -qi '^zh_CN.utf8$'; then
	DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends locales
	sed -i 's/^# *zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' /etc/locale.gen 2>/dev/null || \
		echo "zh_CN.UTF-8 UTF-8" >> /etc/locale.gen
	locale-gen zh_CN.UTF-8 || true
fi
echo 'LANG=zh_CN.UTF-8' > /etc/default/locale

# fbterm 需要 cap_sys_tty_config 这个 capability 才能接管 framebuffer 控制台，
# 普通用户登录时也能正常启动（root 不受影响）。
setcap cap_sys_tty_config+ep /usr/bin/fbterm 2>/dev/null || true

# 不修改 getty@tty1 的登录方式（继续走正常的用户名/密码 login），
# 只在 shell 的登录初始化脚本里加判断：
# 只有当前 tty 是 tty1（HDMI 对应的本地控制台）且还没进入 fbterm 时，
# 登录成功后自动执行 fbterm；SSH/串口登录的 tty 不受影响。
if ! grep -q 'fbterm' /root/.bash_profile 2>/dev/null; then
	cat >> /root/.bash_profile << 'EOF'

# 登录 HDMI(tty1) 本地控制台后自动进入 fbterm 以正常显示中文；
# 登录过程仍需正常输入用户名和密码，SSH/串口等其他 tty 不受影响。
if [ -z "$FBTERM" ] && [ "$(tty)" = "/dev/tty1" ]; then
	exec fbterm
fi
EOF
fi

# 同样加到 /etc/skel，确保后续创建的普通用户（armbian 安装器会强制建一个）
# 登录 tty1 时也能自动进入 fbterm。
mkdir -p /etc/skel
if ! grep -q 'fbterm' /etc/skel/.bash_profile 2>/dev/null; then
	cat >> /etc/skel/.bash_profile << 'EOF'

# 登录 HDMI(tty1) 本地控制台后自动进入 fbterm 以正常显示中文；
# 登录过程仍需正常输入用户名和密码，SSH/串口等其他 tty 不受影响。
if [ -z "$FBTERM" ] && [ "$(tty)" = "/dev/tty1" ]; then
	exec fbterm
fi
EOF
fi

echo ">>> fbterm 中文控制台配置完成（密码登录保留）"

# ============================================================
# 锁定内核相关包，防止 apt upgrade 用官方源的内核覆盖掉
# 板子专属的 hzhy_rk3562_mini.dtb（该 dtb 由本仓库 dts/ 目录在
# 构建时打补丁生成，只存在于这次编译出的内核包里，不在 Armbian
# 官方源中；apt upgrade 拉取官方内核包会导致这块板子专属的 dtb
# 丢失，进而无法启动）。
# ============================================================
echo ">>> 锁定内核/dtb 相关包版本，防止 apt upgrade 覆盖板级专属文件"
HOLD_PKGS=$(dpkg -l 2>/dev/null | awk '/linux-(image|dtb|headers)-.*-rk35xx/ {print $2}')
if [ -n "$HOLD_PKGS" ]; then
	# shellcheck disable=SC2086
	apt-mark hold $HOLD_PKGS || true
	echo ">>> 已锁定以下内核相关包："
	echo "$HOLD_PKGS" | sed 's/^/    /'
	echo ">>> 以后执行 apt upgrade 会跳过这些包；如需升级内核，请重新走一次"
	echo ">>> GitHub Actions 编译流程（带上 dts/ 板级补丁）后整体刷机，不要单独 apt upgrade 内核。"
else
	echo ">>> WARNING: 未找到 linux-image/dtb/headers-*-rk35xx 包，跳过锁定（请人工确认包名）"
fi

# 可选：国内镜像 / 时区 / 额外软件包
# sed -i 's#http://deb.debian.org#https://mirrors.tuna.tsinghua.edu.cn#g' /etc/apt/sources.list.d/*.sources /etc/apt/sources.list 2>/dev/null || true
# ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime && echo "Asia/Shanghai" > /etc/timezone
# apt-get update && apt-get install -y --no-install-recommends i2c-tools can-utils
