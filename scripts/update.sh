#!/bin/sh
# Open-Box 升级脚本(POSIX sh,兼容 OpenWrt ash 与 Debian dash)。OpenWrt 与 Debian / Ubuntu(systemd)都用它,
# 系统相关的分叉见 detect_platform。
#
# 用法:
#   sh update.sh                    # 全自动模式(优先 GitHub 直连,不通或过慢自动轮询内置镜像)
#   sh update.sh --direct           # 强制仅直连 GitHub,不回退镜像
#   sh update.sh --mirror           # 内置镜像优先,全部失败后回退直连
#   sh update.sh --mirror <前缀>     # 严格仅使用指定镜像前缀(不回退真实 GitHub 或内置镜像)
#   sh update.sh --detach           # 派生一个后台子进程去真正执行升级,自己立即返回;
#                                    # 后台日志在 systemd 的 /run/openbox-update 或 OpenWrt 的 /tmp 下。
#                                    # 供 LuCI 兜底页一键升级调用——rpcd 的 fs.exec 有超时,
#                                    # 而升级要下载约 106MB,同步调用必然中途超时;详见下方
#                                    # 自迁移小节的说明。可以和 --direct/--mirror 组合,
#                                    # 例如 sh update.sh --detach --mirror。
#   sh update.sh --cancel           # 请求取消一次正在运行的 --detach 升级。协作式:
#                                    # 不对升级进程发任何信号,只创建一个标志文件,由
#                                    # 正在跑的那个 update.sh 自己在下一个安全检查点
#                                    # 发现后自行清理、退出(见下方"进度/取消状态文件"
#                                    # 与 check_cancel_and_abort() 的说明)。一旦升级已
#                                    # 进入停服务/换文件阶段(committing)就不再生效。
#                                    # 固定往 stdout 打印一行——requested(已请求取消)/
#                                    # committing(已进入替换阶段,拒绝)/none(没有正在
#                                    # 运行的更新)——并永远以 exit 0 退出。供 LuCI
#                                    # 兜底页升级进度弹窗的"取消"按钮调用。
#   sh update.sh --probe direct     # 只读探测:测一下"某一个渠道"是否可用,不下载
#   sh update.sh --probe <前缀>      # 正文、不改动本地安装,也不需要 root/OpenWrt/
#                                    # 已有安装(见下方"--probe 分发"小节)。固定往
#                                    # stdout 打印一行结果——`ok <毫秒>` 或
#                                    # `fail <原因>`——并永远以 exit 0 退出,例如:
#                                    #   sh update.sh --probe direct
#                                    #   sh update.sh --probe https://ghfast.top
#                                    # 供 LuCI 兜底页"版本"卡片的渠道选择器调用
#                                    # (见 openwrt/luci/.../status.js):"一键检测"与
#                                    # 单渠道"检测此渠道"两个按钮共用同一条路径,由
#                                    # 页面侧对每个渠道各发起一次 fs.exec——rpcd 的
#                                    # fs.exec 有超时,一次 exec 里探测全部渠道有拖到
#                                    # 超时的风险,所以改成"一次 exec 只探测一个"。
#   sh update.sh --expected-sha256 <64 位小写十六进制> # 在官方验签之外，额外核对完整安装包指纹
#   sh update.sh --rollback --direct       # 从 GitHub 重新下载当前版本的上一个正式 Release 装回去
#   sh update.sh --rollback --mirror <前缀> # 同上,安装包经镜像下载(GitHub API 仍先直连)
#                                    # 本机不保留旧版备份,回退依赖能访问 GitHub;数据目录不动
#
# 不带 --direct/--mirror 时沿用安装时选择的下载通道(记录在 data/channel),这是
# 保持向后兼容的默认行为。下载与 SHA256 校验都在持久化分区的临时目录完成;只有
# 校验通过后,才把包解到 $INSTALL_ROOT 所在文件系统的暂存目录,再停服务、换文件。
# 任何一步失败都直接退出且不触碰现有安装。
# 保留 data/(用户保存的设置)与 etc/ 目录,替换 node/ panel/ bin/ 等程序文件。
# etc/config.json 是生成的运行配置,升级后会按 data/ 中的设置重新生成;对它和 init 脚本的手工编辑不是持久配置。
# 内核和 Geo 数据按发布清单校验，相同版本复用，不重复下载。
# 升级完成后重新生成配置并恢复原先运行的内核。

set -eu
# 调用方(rpcd 的 fs.exec、面板进程、curl | sh)的 umask 不一定是 022;解包和拷贝出来的文件要能被
# uhttpd / rpcd 读到,LuCI 的 status.js 曾因此变成 600 而 403(GitHub #103 #106 #110)
umask 022

REPO="liandu2024/Open-Box"
INSTALL_ROOT="/opt/open-box"
# 获取最新升级脚本早于主流程，也需要内置镜像列表，必须先初始化。
BUILTIN_MIRRORS="
https://ghfast.top
https://gh-proxy.com
https://gh.llkk.cc
"
OPENBOX_DL_CONNECT_SECS="${OPENBOX_DL_CONNECT_SECS:-15}"
OPENBOX_DL_LOW_SECS="${OPENBOX_DL_LOW_SECS:-20}"
OPENBOX_DL_MIN_SPEED="${OPENBOX_DL_MIN_SPEED:-30720}"
ADOPTED_SOURCE=""
# /tmp 是 tmpfs，升级包当前约 106MB；在内核和面板运行时把它下载到 /tmp
# 会额外消耗同等大小的运行内存，512MB 设备可能被 OOM killer 杀掉。默认改用
# /opt 所在持久化分区，仍可通过 OPENBOX_TMPDIR 指定外接存储等其它目录。
# TMP_PARENT 在下面用 openbox_pick_tmp_parent 现挑(见那一段的说明),这里先留空
TMP_PARENT=""
# 升级要在安装目录所在分区暂存一份新的(两阶段换文件,新旧并存才能原子切换),纯 Go 版内置 sing-box/mihomo 双核装好的一份
# 约 117MB，升级本身预留 180MB，数据库快照与回退临时文件另算。
MIN_FREE_KB=$((180 * 1024))
# 临时目录默认在持久化分区,这里只放下载下来的压缩包(内置双核完整包约 52MB,按需差异组件更小);
# 解包目标不在这里(见下方 Important 3),所以这个阈值不需要覆盖解包后的体积。
MIN_TMP_DOWNLOAD_KB=$((70 * 1024))

# ---------- 进度/取消状态文件 ----------
# 供 LuCI 兜底页轮询展示进度,以及 --cancel 判断当前处于哪个阶段。纯文本
# key=value 一行一个字段(不用 JSON——POSIX sh 里拼、转义 JSON 字符串是个坑),
# 每次整份重写、写到临时文件后 mv 原子替换到位,轮询方不会读到写到一半的文件。
# STATUS_PID 只在真正执行升级逻辑的那个进程里被赋值(见下方"预检"之前那一行);
# 参数解析阶段、--probe、--cancel 分支都不会走到那里,STATUS_PID 全程为空——
# write_status() 在这种情况下直接跳过,不产生任何文件 I/O。这保证了 --probe
# (渠道选择器"一键检测"一次要连发 4 次)与参数解析出错这类高频/无关调用,不会
# 覆盖掉真正一次升级正在写着的进度状态。
# systemd 面板有 PrivateTmp，SSH 和面板必须使用同一个独立于服务生命周期的目录。
# 升级旧单元时，原面板仍读 /tmp，保留旧路径并在启动新面板时同步进度。
UPDATE_STATE_DIR="${TMPDIR:-/tmp}"
UPDATE_RUNTIME_DIR=""
if [ ! -r /etc/openwrt_release ] && [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
  UPDATE_RUNTIME_DIR=/run/openbox-update
  if [ "${OPENBOX_PANEL_SANDBOXED:-}" = 1 ] || [ "${OPENBOX_UPDATE_RUNTIME_STATE:-}" = 1 ] ||
     grep -qx 'RuntimeDirectory=openbox-update' "${OPENBOX_INITD_DIR:-/etc/systemd/system}/openbox-panel.service" 2>/dev/null; then
    UPDATE_STATE_DIR="$UPDATE_RUNTIME_DIR"
  fi
fi
STATUS_PATH="$UPDATE_STATE_DIR/openbox-update.status"
CANCEL_FLAG="$UPDATE_STATE_DIR/openbox-update.cancel"
STATUS_PID=""
STATUS_SOURCE=""
STATUS_SOURCE_LABEL=""
STATUS_SPEED=""
STATUS_ITEM=""
STATUS_ATTEMPTS=""

info() { echo "[open-box] $*"; }
warn() { echo "[open-box] 警告:$*" >&2; }
# curl | sh 的时候,脚本本身是从 stdin 读进来的:我们一 exit,管道读端就关了,curl 还在写剩下的
# 内容就吃一个 EPIPE,于是用户在我们那句中文错误下面又看到一行莫名其妙的
# `curl: (23) Failure writing output to destination`(真机截图里就是这样,很容易被当成"下载失败")。
# 退出前把 stdin 剩下的内容读完,curl 就能正常写完、安静退出。只在 stdin 不是终端时做 ——
# 交互式跑 `sh install.sh` 时 stdin 是终端,cat 会一直等输入,那就真卡死了。
# ---- openbox-env-report:start ----
# 这一段在 install.sh / update.sh / uninstall.sh 三份里**一模一样**,由
# panel/server/system/script-parity.test.mjs 守着逐字相同。
#
# 装不上 / 升不上时把环境摊开来打一遍。起因是 GitHub #191:用户只看到一句「无法创建临时目录」,
# 我这边既不知道 /opt 为什么写不了,也没法让他一次就把该给的信息给全,来回问了好几轮还是靠猜。
# 这里的每一行都是排查时真会问的东西,而且全部容错——诊断信息自己出错绝不能把退出流程再搞砸。
openbox_env_report() {
  [ "${ENV_REPORT_ON:-0}" = "1" ] || return 0
  _er_root_parent=$(dirname -- "$INSTALL_ROOT")
  {
    echo ""
    echo "---- 环境信息(反馈问题时请连同上面的错误一起贴出来)----"
    echo "固件: $(sed -n 's/^DISTRIB_DESCRIPTION=//p' /etc/openwrt_release 2>/dev/null | tr -d "\"'" | head -n 1)"
    echo "系统: $(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d "\"'" | head -n 1)  服务管理: $([ -d /run/systemd/system ] && echo systemd || echo procd)"
    echo "内核: $(uname -r 2>/dev/null)  架构: $(uname -m 2>/dev/null)"
    echo "安装目录: $INSTALL_ROOT"
    echo "$_er_root_parent 所在文件系统: $(awk -v d="$_er_root_parent" '{ mp=$2; if (mp=="/" || index(d"/", mp"/")==1) { if (length(mp) > bl) { bl=length(mp); best=$1" 挂在 "mp" ("$3", "$4")" } } } END { print best }' /proc/mounts 2>/dev/null)"
    echo "$_er_root_parent 空间: $(df -Pk "$_er_root_parent" 2>/dev/null | awk 'END {printf "%s MB 可用 / 共 %s MB", int($4/1024), int($2/1024)}')"
    echo "$_er_root_parent 属性: $(ls -ld "$_er_root_parent" 2>&1 | head -n 1)"
    # 逐个试候选临时目录:这是 #191 那类故障最直接的证据
    for _er_c in ${OPENBOX_TMPDIR:+"$OPENBOX_TMPDIR"} "$_er_root_parent" /var/tmp /root /tmp; do
      [ -n "$_er_c" ] || continue
      _er_probe="$_er_c/.open-box-wtest.$$"
      rm -rf "$_er_probe" 2>/dev/null
      if _er_err=$( ( umask 077; mkdir -p "$_er_probe" ) 2>&1 ); then
        rmdir "$_er_probe" 2>/dev/null
        echo "可写检查 $_er_c: 可以建目录"
      else
        echo "可写检查 $_er_c: $_er_err"
      fi
    done
    echo "内存: $(awk '/^MemAvailable:/ {printf "%d MB 可用", $2/1024}' /proc/meminfo 2>/dev/null)"
    # 必需的只有 tar、gzip 和 curl / wget 其中一个;其余要么有退路(mktemp、ss / netstat),要么只在特定平台用(uci、nft)。
    # 以前一律写「缺少的命令」,好几个人把「ss」当成了安装失败的原因(GitHub #248 #250 #255)
    _er_need=""
    _er_opt=""
    for _er_t in tar gzip; do
      command -v "$_er_t" >/dev/null 2>&1 || _er_need="$_er_need $_er_t"
    done
    command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || _er_need="$_er_need curl/wget"
    for _er_t in mktemp ss netstat uci nft; do
      command -v "$_er_t" >/dev/null 2>&1 || _er_opt="$_er_opt $_er_t"
    done
    [ -n "$_er_need" ] && echo "缺少必需的命令:$_er_need"
    [ -n "$_er_opt" ] && echo "未安装的可选命令(不影响安装):$_er_opt"
    echo "----------------------------------------------------"
  } >&2
  return 0
}
# ---- openbox-env-report:end ----

# ---- openbox-glibc-node:start ----
# 这一段在 install.sh / update.sh 两份里**一模一样**,由 panel/server/system/script-parity.test.mjs 守着逐字相同。
#
# Debian / Ubuntu:发布包里的 Node 是 OpenWrt 用的 musl 版,glibc 系统上根本起不来(没有 musl 的加载器)。
# 按 meta.json 里的 nodeVersion 从 nodejs.org(不通就换 npmmirror)取同一版本的官方 glibc 二进制,对着
# SHASUMS256.txt 校验后只换 node/bin/node,再删掉 node/lib/(musl 版 libstdc++,glibc 的 Node 装上它会崩)。
# 换过的目录留一个 node/.flavor 标记(glibc <版本>):已经是这个版本的 glibc Node 就什么都不做——升级时
# 运行时组件没变,组件更新会把原来的 node/ 原样带过来。
openbox_glibc_node() {
  _gn_root="$1"
  _gn_ver=$(sed -n 's/.*"nodeVersion" *: *"\([^"]*\)".*/\1/p' "$_gn_root/meta.json" 2>/dev/null | head -n 1)
  _gn_arch=$(sed -n 's/.*"arch" *: *"\([^"]*\)".*/\1/p' "$_gn_root/meta.json" 2>/dev/null | head -n 1)
  [ -n "$_gn_ver" ] && [ -n "$_gn_arch" ] || { echo "meta.json 里没有 nodeVersion / arch"; return 1; }
  if [ -x "$_gn_root/node/bin/node" ] && [ "$(cat "$_gn_root/node/.flavor" 2>/dev/null)" = "glibc $_gn_ver" ]; then
    return 0
  fi
  # 升级时复用的运行时在暂存目录里是指向现有安装的链接:在这里替换就直接改到了还没提交的现有安装
  if [ -L "$_gn_root/node" ]; then echo "node 是指向现有安装的链接,不在这里替换"; return 1; fi
  _gn_name="node-v$_gn_ver-linux-$_gn_arch"
  _gn_tmp="$_gn_root/.node-glibc.$$"
  rm -rf "$_gn_tmp"
  mkdir -p "$_gn_tmp" || { echo "无法创建 $_gn_tmp"; return 1; }
  _gn_ok=""
  for _gn_base in "https://nodejs.org/dist/v$_gn_ver" "https://npmmirror.com/mirrors/node/v$_gn_ver"; do
    echo "  从 $_gn_base 下载 $_gn_name.tar.xz ..." >&2
    rm -f "$_gn_tmp/SHASUMS256.txt" "$_gn_tmp/$_gn_name.tar.xz"
    fetch_to_file "$_gn_base/SHASUMS256.txt" "$_gn_tmp/SHASUMS256.txt" 2>/dev/null || continue
    fetch_to_file "$_gn_base/$_gn_name.tar.xz" "$_gn_tmp/$_gn_name.tar.xz" 2>/dev/null || continue
    _gn_want=$(grep " $_gn_name\.tar\.xz\$" "$_gn_tmp/SHASUMS256.txt" 2>/dev/null | awk '{print $1}' | head -n 1)
    _gn_have=$(sha256sum "$_gn_tmp/$_gn_name.tar.xz" 2>/dev/null | awk '{print $1}')
    if [ -n "$_gn_want" ] && [ "$_gn_want" = "$_gn_have" ]; then _gn_ok=1; break; fi
    echo "  校验不符,换一个源" >&2
  done
  [ -n "$_gn_ok" ] || { rm -rf "$_gn_tmp"; echo "下载 glibc 版 Node $_gn_ver 失败(nodejs.org 与 npmmirror 都没拿到)"; return 1; }
  if ! tar -xJf "$_gn_tmp/$_gn_name.tar.xz" -C "$_gn_tmp" "$_gn_name/bin/node"; then
    rm -rf "$_gn_tmp"
    echo "解包 $_gn_name.tar.xz 失败(缺 xz?)"
    return 1
  fi
  mkdir -p "$_gn_root/node/bin"
  mv -f "$_gn_tmp/$_gn_name/bin/node" "$_gn_root/node/bin/node" || { rm -rf "$_gn_tmp"; echo "替换 node/bin/node 失败"; return 1; }
  chmod +x "$_gn_root/node/bin/node"
  rm -rf "$_gn_root/node/lib" "$_gn_tmp"
  printf 'glibc %s\n' "$_gn_ver" > "$_gn_root/node/.flavor"
  return 0
}
# ---- openbox-glibc-node:end ----

# ---- openbox-node-smoke:start ----
# 随包的 Node 真的能在这台机器上跑起来吗?(GitHub #145)
# `node -v` 不算数 —— 打版本号在解析参数阶段就返回了,V8 还没初始化;真正跑一句脚本才会暴露
# 「Check failed: 0 == ret.」这类启动即崩(页大小 / 地址空间 / 内存限制对不上)。不做这一步的话,
# Node 起不来的机器上安装脚本照样打印"安装完成",用户只看到面板打不开、status 还显示 running
# (procd 每 5 秒重拉一次),排查要绕一大圈。
#
# 内核缺 madvise 的设备(GitHub #290 #293:QWRT 等厂商固件编内核时关掉了 CONFIG_ADVISE_SYSCALLS):V8 一启动就
# 「Check failed: 0 == ret.」。随包带了一个只接管 madvise 的兼容库(openwrt/bin/compat/,源码 scripts/node-compat/):
# 直接跑不起来时带上它(LD_PRELOAD)再试一次,能跑就把库的路径记进 data/node-preload——面板服务、open-box 命令、
# 升级脚本启动 Node 时照着带上;直接就能跑的删掉这个文件(换了固件的机器不再带)。
#
# 升级时在换入之前先试暂存目录里的新 Node($1 = 那份的根目录,不给就是安装目录):起不来就在动现有安装之前中止,
# 不再等旧版本删掉之后才发现(审查第八项)。兼容库的路径按正式安装目录记,换入之后面板服务从那里加载。
openbox_node_try() {
  # $1:Node 所在的根目录;$2:要预加载的库,空 = 不带(显式清掉:面板发起的升级会从面板进程继承 LD_PRELOAD)
  # OPENSSL_CONF=/dev/null:不读系统的 OpenSSL 配置,有的固件那份写法随包 Node 解析不了(GitHub #265);面板服务也这样起
  LD_PRELOAD="$2" OPENSSL_CONF=/dev/null LD_LIBRARY_PATH="$1/node/lib" "$1/node/bin/node" -e 'process.stdout.write("ok")' 2>&1
}
openbox_node_smoke() {
  _ob_root="${1:-$INSTALL_ROOT}"
  _ob_preload_file="$INSTALL_ROOT/data/node-preload"
  [ -x "$_ob_root/node/bin/node" ] || { echo "缺少 $_ob_root/node/bin/node"; return 1; }
  _ob_out=$(openbox_node_try "$_ob_root" "") || true
  if [ "$_ob_out" = "ok" ]; then
    rm -f "$_ob_preload_file"
    return 0
  fi
  case "$(uname -m 2>/dev/null)" in
    aarch64|arm64) _ob_lib="libobmadvise-aarch64.so" ;;
    x86_64|amd64) _ob_lib="libobmadvise-x86_64.so" ;;
    *) _ob_lib="" ;;
  esac
  if [ -n "$_ob_lib" ] && [ -f "$_ob_root/openwrt/bin/compat/$_ob_lib" ] && [ "$(openbox_node_try "$_ob_root" "$_ob_root/openwrt/bin/compat/$_ob_lib")" = "ok" ]; then
    if mkdir -p "$INSTALL_ROOT/data" && printf '%s\n' "$INSTALL_ROOT/openwrt/bin/compat/$_ob_lib" > "$_ob_preload_file"; then
      echo "[open-box] 这台设备的内核没有 madvise 系统调用,随包 Node 改用兼容库运行($INSTALL_ROOT/openwrt/bin/compat/$_ob_lib)。" >&2
      return 0
    fi
    echo "无法写入 $_ob_preload_file"
  fi
  echo "$_ob_out" | head -n 5
  # 动态链接器报缺符号 = 固件的 musl C 库太老(OpenWrt 21.02 及更早是 1.1.x,没有 pthread_getname_np 等),
  # 随包 Node 要 musl 1.2.4 以上(见 openbox-musl-check 块);顺手把系统的版本号打出来,调用处据此提示升级固件
  case "$_ob_out" in
    *"symbol not found"*)
      for _ob_ld in /lib/ld-musl-*.so.1; do
        [ -x "$_ob_ld" ] && "$_ob_ld" 2>&1 | sed -n 's/^Version /系统的 musl C 库版本:/p'
        break
      done
      ;;
  esac
  return 1
}
# ---- openbox-node-smoke:end ----

# ---- openbox-panel-smoke:start ----
# 这一段在 install.sh / update.sh 两份里一模一样:
# 纯静态 Go 面板(bin/openbox-panel)直接执行 version 冒烟;兼容老版 Node 安装包(无 bin/openbox-panel 但有 node/bin/node)时走 Node 冒烟。
openbox_panel_smoke() {
  _ob_root="${1:-$INSTALL_ROOT}"
  if [ -x "$_ob_root/bin/openbox-panel" ]; then
    _ob_out=$("$_ob_root/bin/openbox-panel" version 2>&1) || {
      echo "$_ob_out" | head -n 5
      return 1
    }
    case "$_ob_out" in
      "openbox-panel "*) return 0 ;;
    esac
    echo "$_ob_out" | head -n 5
    return 1
  fi
  openbox_node_smoke "$_ob_root"
}
# ---- openbox-panel-smoke:end ----

# ---- openbox-tmp-parent:start ----
# 这一段在 install.sh / update.sh / uninstall.sh 三份里**一模一样**(三个脚本各自单独 curl 下来跑,
# 没法共用文件),由 panel/server/system/script-parity.test.mjs 守着逐字相同。
#
# 临时目录默认放在安装目录所在的持久化分区(/opt):下载包上百 MB,塞进 /tmp 的 tmpfs 会吃光内存。
# 但不是每台机器的 /opt 都能写 —— iStoreOS 25.12.5 上就建不了目录,老版本直接 die「无法创建临时
# 目录」,用户连装都装不上(GitHub #191)。所以按顺序试几个位置,挑第一个真能创建目录的;
# 一个都不行才报错,并且把最后一次的真实报错带出来,不再只甩一句"无法创建"。
openbox_tmp_probe_err=""
openbox_pick_tmp_parent() {
  _optp_install_parent=$(dirname -- "$INSTALL_ROOT")
  openbox_tmp_probe_err=""
  for _optp in ${OPENBOX_TMPDIR:+"$OPENBOX_TMPDIR"} "$_optp_install_parent" /var/tmp /root /tmp; do
    [ -n "$_optp" ] || continue
    mkdir -p "$_optp" 2>/dev/null || continue
    _optp_probe="$_optp/.open-box-wtest.$$"
    rm -rf "$_optp_probe" 2>/dev/null
    openbox_tmp_probe_err=$( ( umask 077; mkdir "$_optp_probe" ) 2>&1 ) || continue
    rmdir "$_optp_probe" 2>/dev/null
    printf '%s\n' "$_optp"
    return 0
  done
  return 1
}
# ---- openbox-tmp-parent:end ----

# ---- openbox-clear-wan-rules:start ----
# 这一段在 openwrt/initd/openbox、debian/bin/openbox-ctl、scripts/uninstall.sh、scripts/update.sh
# 四份里逐字一致，由 panel/server/system/script-parity.test.mjs 守着同步。
# 仅做无状态多 WAN 清理（按实际归属精准删除 Open-Box 受管策略路由：pref 801..863 且
# fwmark 0x02000081..0x020000bf/0x020000ff lookup 5101..5163，以及 pref 899 且
# fwmark 0x02000080/0x02000080 unreachable；不按优先级误删外部规则；清实际存在的
# table 5101..5163、删 table inet openbox_wan、还原 /var/run/openbox-wan-sysctl.state
# 中的 src_valid_mark 并删除状态文件）。
openbox_clear_wan_rules() {
  if command -v ip >/dev/null 2>&1; then
    for _ob_fam in -4 -6; do
      _ob_rules=$(ip "$_ob_fam" rule show 2>/dev/null || true)
      _ob_del_specs=$(printf '%s\n' "$_ob_rules" | awk '
        BEGIN { sc = 0; uc = 0 }
        {
          line = $0
          sub(/^[ \t]+/, "", line)
          colon = index(line, ":")
          if (colon <= 1) next
          pref_s = substr(line, 1, colon - 1)
          if (pref_s !~ /^[0-9]+$/) next
          pref = pref_s + 0
          if (!((pref >= 801 && pref <= 863) || pref == 899)) next
          body = substr(line, colon + 1)
          sub(/^[ \t]+/, "", body)
          sub(/[ \t]+$/, "", body)
          n = split(body, tok, /[ \t]+/)
          bad = 0; has_mark = 0; mark = -1; mask = -1; tbl = -1; act = ""
          i = 1
          while (i <= n) {
            t = tolower(tok[i])
            if (t == "from" || t == "to") {
              if (i + 1 > n || tolower(tok[i + 1]) != "all") { bad = 1; break }
              i += 2
            } else if (t == "fwmark") {
              if (has_mark || i + 1 > n) { bad = 1; break }
              fm = tok[i + 1]
              slash = index(fm, "/")
              if (slash <= 1) { bad = 1; break }
              for (p = 1; p <= 2; p++) {
                hs = tolower(p == 1 ? substr(fm, 1, slash - 1) : substr(fm, slash + 1))
                if (substr(hs, 1, 2) == "0x") hs = substr(hs, 3)
                if (hs == "" || hs ~ /[^0-9a-f]/) { bad = 1; break }
                hn = 0
                for (j = 1; j <= length(hs); j++) {
                  hn = hn * 16 + (index("0123456789abcdef", substr(hs, j, 1)) - 1)
                }
                if (p == 1) mark = hn
                else mask = hn
              }
              if (bad) break
              has_mark = 1
              i += 2
            } else if (t == "lookup" || t == "table") {
              if (tbl != -1 || i + 1 > n || tok[i + 1] !~ /^[0-9]+$/) { bad = 1; break }
              tbl = tok[i + 1] + 0
              if (act == "") act = "table"
              else if (act != "table") { bad = 1; break }
              i += 2
            } else if (t == "unreachable") {
              if (act != "") { bad = 1; break }
              act = "unreachable"
              i += 1
            } else {
              bad = 1; break
            }
          }
          if (bad || !has_mark) next
          if (pref >= 801 && pref <= 863 && act == "table" && mark >= 33554561 && mark <= 33554623 && mask == 33554687 && tbl >= 5101 && tbl <= 5163) {
            slot_out[++sc] = sprintf("%d 0x%08x/0x%08x lookup %d", pref, mark, mask, tbl)
          } else if (pref == 899 && act == "unreachable" && tbl == -1 && mark == 33554560 && mask == 33554560) {
            unreach_out[++uc] = sprintf("%d 0x%08x/0x%08x unreachable", pref, mark, mask)
          }
        }
        END {
          for (i = 1; i <= uc; i++) print unreach_out[i]
          for (i = sc; i >= 1; i--) print slot_out[i]
        }
      ' 2>/dev/null || true)
      if [ -n "$_ob_del_specs" ]; then
        printf '%s\n' "$_ob_del_specs" | while IFS=' ' read -r _ob_pref _ob_fwmark _ob_act _ob_tbl; do
          [ -n "$_ob_pref" ] && [ -n "$_ob_fwmark" ] && [ -n "$_ob_act" ] || continue
          if [ "$_ob_act" = "unreachable" ]; then
            ip "$_ob_fam" rule del pref "$_ob_pref" fwmark "$_ob_fwmark" unreachable >/dev/null 2>&1 || true
          elif [ "$_ob_act" = "lookup" ] && [ -n "$_ob_tbl" ]; then
            ip "$_ob_fam" rule del pref "$_ob_pref" fwmark "$_ob_fwmark" lookup "$_ob_tbl" >/dev/null 2>&1 || true
          fi
        done
      fi
      _ob_routes=$(ip "$_ob_fam" route show table all 2>/dev/null || true)
      _ob_tables=$(printf '%s\n%s\n' "$_ob_del_specs" "$_ob_routes" | awk '{
        for (i = 1; i < NF; i++) {
          if (($i == "table" || $i == "lookup") && $(i + 1) ~ /^[0-9]+$/) {
            t = $(i + 1) + 0
            if (t >= 5101 && t <= 5163 && !seen[t]++) print t
          }
        }
      }' 2>/dev/null || true)
      if [ -n "$_ob_tables" ]; then
        printf '%s\n' "$_ob_tables" | while IFS= read -r _ob_tbl; do
          [ -n "$_ob_tbl" ] || continue
          ip "$_ob_fam" route flush table "$_ob_tbl" >/dev/null 2>&1 || true
        done
      fi
    done
  fi
  if command -v nft >/dev/null 2>&1; then
    nft delete table inet openbox_wan >/dev/null 2>&1 || true
  fi
  _ob_sysctl_state="${OPENBOX_WAN_SYSCTL_STATE:-/var/run/openbox-wan-sysctl.state}"
  if [ -f "$_ob_sysctl_state" ] && [ ! -L "$_ob_sysctl_state" ]; then
    _ob_proc_root="${OPENBOX_PROC_SYS_NET_IPV4_CONF:-/proc/sys/net/ipv4/conf}"
    while IFS= read -r _ob_line || [ -n "$_ob_line" ]; do
      case "$_ob_line" in
        *=0|*=1) ;;
        *) continue ;;
      esac
      _ob_iface="${_ob_line%=*}"
      _ob_val="${_ob_line##*=}"
      case "$_ob_iface" in
        ''|.|..|*[!A-Za-z0-9_.@-]*) continue ;;
      esac
      [ "${#_ob_iface}" -le 15 ] || continue
      if [ -w "${_ob_proc_root}/${_ob_iface}/src_valid_mark" ]; then
        printf '%s\n' "$_ob_val" > "${_ob_proc_root}/${_ob_iface}/src_valid_mark" 2>/dev/null || true
      elif command -v sysctl >/dev/null 2>&1; then
        case "$_ob_iface" in
          *.*) sysctl -q -w "net/ipv4/conf/${_ob_iface}/src_valid_mark=${_ob_val}" >/dev/null 2>&1 || true ;;
          *) sysctl -q -w "net.ipv4.conf.${_ob_iface}.src_valid_mark=${_ob_val}" >/dev/null 2>&1 || true ;;
        esac
      fi
    done < "$_ob_sysctl_state"
  fi
  if [ -e "$_ob_sysctl_state" ] || [ -L "$_ob_sysctl_state" ]; then
    rm -f "$_ob_sysctl_state" 2>/dev/null || true
  fi
  return 0
}
# ---- openbox-clear-wan-rules:end ----

# 真要用临时目录时才挑一次(挑不到就带着真实原因退出)。挑好后各处复用同一个 TMP_PARENT。
ensure_tmp_parent() {
  [ -n "$TMP_PARENT" ] && return 0
  TMP_PARENT=$(openbox_pick_tmp_parent) || die "找不到可写的临时目录(依次试过 ${OPENBOX_TMPDIR:+${OPENBOX_TMPDIR}、}$(dirname -- "$INSTALL_ROOT")、/var/tmp、/root、/tmp)。最后一次的错误:${openbox_tmp_probe_err:-未知}。可用 OPENBOX_TMPDIR=<某个可写目录> 指定。"
  case "$TMP_PARENT" in
    /tmp|/tmp/*) warn "$(dirname -- "$INSTALL_ROOT") 写不了,改用 $TMP_PARENT(它通常是内存盘,上百 MB 的包可能放不下;不行就用 OPENBOX_TMPDIR 指到一块有空间的磁盘)。" ;;
  esac
  return 0
}

drain_stdin() {
  [ -t 0 ] && return 0
  # 必须有时间上限:stdin 是一个"开着但永远不来数据也不关"的管道时(从别的脚本里调、
  # 某些自动化环境),无限制的 cat 会把脚本挂死——本地实测就卡住过。curl | sh 的场景里
  # 剩下的脚本内容早就排在管道里了,几秒足够读完。
  if command -v timeout >/dev/null 2>&1; then
    timeout 3 cat >/dev/null 2>&1
    return 0
  fi
  # 没有 timeout 就退回 read -t(busybox ash 支持;dash 不支持会立刻失败,那就干脆不排空:
  # 顶多是 curl 再报一次 23,总比挂死强)
  while IFS= read -r -t 1 _ds_line 2>/dev/null; do :; done
  return 0
}

ACTIVE_COPY_TMP_DIR=""
cleanup_active_copy_tmp_dir() {
  if [ -n "${ACTIVE_COPY_TMP_DIR:-}" ]; then
    rm -f "$ACTIVE_COPY_TMP_DIR/file" 2>/dev/null || true
    rmdir "$ACTIVE_COPY_TMP_DIR" 2>/dev/null || true
    ACTIVE_COPY_TMP_DIR=""
  fi
}

die() {
  cleanup_active_copy_tmp_dir || true
  [ "${CORE_HELPERS_READY:-0}" != "1" ] || restore_core_if_suspended || true
  _die_msg="$*"
  if [ -n "${STATUS_ATTEMPTS:-}" ]; then
    case "$_die_msg" in
      *"$STATUS_ATTEMPTS"*) ;;
      *) _die_msg="${_die_msg} [尝试记录: ${STATUS_ATTEMPTS}]" ;;
    esac
  fi
  echo "[open-box] 错误:$_die_msg" >&2
  STATUS_SPEED=""
  write_status failed "" "" "$_die_msg"
  openbox_env_report
  drain_stdin
  exit 1
}

append_attempt() {
  _aa_entry=$(printf '%s(%s)' "$1" "$2" | tr '\r\n' '  ')
  if [ -n "${STATUS_ATTEMPTS:-}" ]; then
    STATUS_ATTEMPTS="${STATUS_ATTEMPTS} | ${_aa_entry}"
  else
    STATUS_ATTEMPTS="$_aa_entry"
  fi
}

# 供 write_status() 内部使用,写临时文件后原子 mv 到位;args: stage [bytes] [total]
# [message]。stage 取值:starting/probing/downloading/verifying/
# extracting/committing/restarting_core/done/failed/cancelled。
# 扩展键值:source / source_label / speed(纯整数 B/s,非下载置空) / item / attempts(全部单行清洗)
write_status() {
  [ -n "$STATUS_PID" ] || return 0
  _ws_stage=$(printf '%s' "$1" | tr '\r\n' '  ')
  _ws_bytes=$(printf '%s' "${2:-}" | tr '\r\n' '  ')
  _ws_total=$(printf '%s' "${3:-}" | tr '\r\n' '  ')
  _ws_message=$(printf '%s' "${4:-}" | tr '\r\n' '  ')
  _ws_source=$(printf '%s' "${STATUS_SOURCE:-}" | tr '\r\n' '  ')
  _ws_source_label=$(printf '%s' "${STATUS_SOURCE_LABEL:-}" | tr '\r\n' '  ')
  _ws_speed=""
  if [ "$_ws_stage" = "downloading" ]; then
    case "${STATUS_SPEED:-}" in
      ''|*[!0-9]*) _ws_speed="" ;;
      *) _ws_speed="$STATUS_SPEED" ;;
    esac
  fi
  _ws_item=$(printf '%s' "${STATUS_ITEM:-}" | tr '\r\n' '  ')
  _ws_attempts=$(printf '%s' "${STATUS_ATTEMPTS:-}" | tr '\r\n' '  ')
  _ws_tmp="$STATUS_PATH.$$.tmp"
  {
    echo "pid=$STATUS_PID"
    echo "stage=$_ws_stage"
    echo "bytes=$_ws_bytes"
    echo "total=$_ws_total"
    echo "message=$_ws_message"
    echo "source=$_ws_source"
    echo "source_label=$_ws_source_label"
    echo "speed=$_ws_speed"
    echo "item=$_ws_item"
    echo "attempts=$_ws_attempts"
  } > "$_ws_tmp" 2>/dev/null && mv -f "$_ws_tmp" "$STATUS_PATH" 2>/dev/null || return 0
  if [ -n "${UPDATE_RUNTIME_DIR:-}" ] && [ "$UPDATE_STATE_DIR" != "$UPDATE_RUNTIME_DIR" ]; then
    # 仅首次从无 PrivateTmp 的旧单元过渡。提交阶段已不可取消，锁始终在 /run。
    _ws_target="$UPDATE_RUNTIME_DIR/openbox-update.status"
    cp "$STATUS_PATH" "$_ws_target.$$.tmp" && mv -f "$_ws_target.$$.tmp" "$_ws_target" || true
    if [ "${OPENBOX_UPDATE_DISPATCHED:-0}" = 1 ] && [ -f "$UPDATE_LOG" ] && [ ! -L "$UPDATE_LOG" ]; then
      tail -n 100 "$UPDATE_LOG" > "$UPDATE_RUNTIME_DIR/openbox-update.log" 2>/dev/null || true
    fi
  fi
  # /tmp 被下载顶满时这里会失败:状态没更新是小事,set -e 把 worker 无声杀掉才是大事
  return 0
}

# 读状态文件里某一个字段的值(取第一处匹配),供 --cancel 判断当前阶段/PID 用。
status_field() {
  [ -r "$STATUS_PATH" ] || return 1
  sed -n "s/^$1=//p" "$STATUS_PATH" | head -n 1
}

cancel_requested() {
  [ -e "$CANCEL_FLAG" ]
}

# 可安全取消的阶段(starting/probing/downloading/verifying/extracting)里,每个
# 关键检查点都调这个函数:一旦发现取消标志,写 cancelled 状态并直接退出——退出
# 会触发下方注册的 cleanup() trap,自动清掉 TMP_DL/STAGE_DIR 与自迁移副本,这里
# 不用重复清理。一旦进入 committing(停服务、换文件)就不再调用这个函数,取消
# 标志从此被无视——"取消只能是协作式的、且止步于替换阶段之前"这条安全约束,
# 就落地在"这个函数在哪些地方被调用"上。
check_cancel_and_abort() {
  if cancel_requested; then
    info "收到取消请求,正在停止并清理…"
    write_status cancelled "" "" "已取消(用户请求)"
    exit 0
  fi
}

safe_rm_rf() {
  target="$1"
  if [ -z "$target" ] || [ "$target" = "/" ]; then
    die "内部错误:拒绝删除空路径或根目录"
  fi
  rm -rf -- "$target"
}

# 解包:装了 GNU tar 的固件(LibWrt 等)在 overlayfs 上解 pnpm 的目录结构会报
# "Directory renamed before its status could be extracted"(GitHub #140);busybox 自带的 tar 没这个毛病,
# 系统 tar 失败就换它重试一次(已经解出来的文件直接覆盖)。随包的 update-components.sh 也用它。
extract_tgz() {
  tar -xzf "$1" -C "$2" && return 0
  # 不先查 busybox --list:有的 busybox 编译时不带 --list,查不到也能用(GitHub #264);没有 tar 小程序时这一步只是再失败一次
  if command -v busybox >/dev/null 2>&1; then
    warn "系统 tar 解包失败,改用 busybox tar 重试..."
    busybox tar -xzf "$1" -C "$2" && return 0
  fi
  return 1
}

# 建临时目录:个别固件的 mktemp 不能执行(GitHub #165:sh: mktemp: Permission denied),退回 mkdir。
# 目录名带进程号和时间,mkdir 不带 -p:已存在就失败,不会踩到别人的目录。
make_tmp_dir() {
  _mt_dir=$(mktemp -d "$1.XXXXXX" 2>/dev/null) && [ -d "$_mt_dir" ] && { echo "$_mt_dir"; return 0; }
  _mt_dir="$1.$$.$(date +%s 2>/dev/null || echo 0)"
  ( umask 077; mkdir "$_mt_dir" ) 2>/dev/null || return 1
  echo "$_mt_dir"
}

# 供 --probe 计时用,毫秒。首选 /proc/uptime:第一列是开机以来的秒数、带两位小数
# (10ms 精度),任何 Linux 都有,busybox awk 就能算,不依赖 date 的实现。
# 以前只用 date +%s%N:OpenWrt 自带的 busybox date 不支持 %N,而且不是原样输出
# "%N"、是直接吞掉——得到的是纯数字的秒数,识别不出退化,再除以一百万就成了 1788,
# 前后两次相减永远是 0,LuCI 渠道检测于是每个渠道都显示「可用 0ms」(正式路由器
# 实测;开发路由器装的是 coreutils 的 date 所以看不出来)。date 只当没有 /proc 的
# 后备(开发机 macOS):%s%N 出来的要至少 16 位数字才当纳秒,否则按秒 ×1000。
now_ms() {
  if [ -r /proc/uptime ]; then
    t=$(awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime 2>/dev/null)
    case "$t" in
      ''|*[!0-9]*) ;;
      *) echo "$t"; return ;;
    esac
  fi
  t=$(date +%s%N 2>/dev/null || echo '')
  case "$t" in
    ''|*[!0-9]*) date +%s000 ;;
    ????????????????*) echo $((t / 1000000)) ;;
    *) echo "${t}000" ;;
  esac
}

# ---------- 下载相关辅助函数 ----------
# 挪到这里(自迁移判断与参数解析之前),是因为 --probe 复用 build_url()/
# probe_mirror_prefix() 的判定逻辑,而 --probe 的分发点(见下方)刻意排在自迁移与
# "预检"之前——探测不需要 root、不需要跑在 OpenWrt 上、也不需要已有安装,这样才能
# 在开发机 / CI 上直接跑通。POSIX sh 的函数必须先定义才能调用,所以这几个函数不能
# 留在原来"预检通过之后"的位置。
DOWNLOADER=""
OPENBOX_FETCH_PROXY=""
OPENBOX_FETCH_NO_PROXY=""
detect_downloader() {
  if command -v curl >/dev/null 2>&1; then
    DOWNLOADER="curl"
  elif command -v wget >/dev/null 2>&1; then
    DOWNLOADER="wget"
  else
    die "系统缺少 curl 与 wget,无法下载升级包。请先执行: opkg update && opkg install curl"
  fi
}

openbox_is_direct_url() {
  case "$1" in
    https://github.com/*|https://raw.githubusercontent.com/*|https://api.github.com/*|https://nodejs.org/*) return 0 ;;
    *) return 1 ;;
  esac
}

openbox_file_size() {
  [ -f "$1" ] || { echo 0; return 0; }
  _ofs_sz=$(ls -ln -- "$1" 2>/dev/null | awk 'NR==1{print $5}')
  case "$_ofs_sz" in
    ''|*[!0-9]*)
      _ofs_sz=$(wc -c < "$1" 2>/dev/null | awk '{print $1}')
      case "$_ofs_sz" in ''|*[!0-9]*) _ofs_sz=0 ;; esac
      ;;
  esac
  printf '%s\n' "$_ofs_sz"
}

openbox_kill_pid() {
  _kd_pid="$1"
  kill "$_kd_pid" 2>/dev/null || true
  _kd_w=0
  while kill -0 "$_kd_pid" 2>/dev/null && [ "$_kd_w" -lt 3 ]; do
    sleep 1
    _kd_w=$((_kd_w + 1))
  done
  kill -9 "$_kd_pid" 2>/dev/null || true
  wait "$_kd_pid" 2>/dev/null || true
}

openbox_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum -- "$1" 2>/dev/null | awk '{print $1}' | tr 'A-F' 'a-f'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 -- "$1" 2>/dev/null | awk '{print $1}' | tr 'A-F' 'a-f'
  else
    return 1
  fi
}

openbox_looks_like_html() {
  _lh_head=$(LC_ALL=C dd if="$1" bs=64 count=1 2>/dev/null | LC_ALL=C tr -d '\000\r\n\t ')
  case "$_lh_head" in
    '<'*) return 0 ;;
  esac
  return 1
}

DL_FAIL_REASON=""
openbox_verify_download() {
  _vd_file="$1"
  _vd_want=$(printf '%s' "${2:-}" | tr 'A-F' 'a-f')
  if [ ! -s "$_vd_file" ]; then
    DL_FAIL_REASON="空文件"
    return 1
  fi
  if openbox_looks_like_html "$_vd_file"; then
    DL_FAIL_REASON="返回 HTML 错误页"
    return 1
  fi
  if [ -n "$_vd_want" ]; then
    _vd_have=$(openbox_sha256 "$_vd_file") || { DL_FAIL_REASON="缺少 sha256sum/shasum"; return 1; }
    if [ "$_vd_have" != "$_vd_want" ]; then
      DL_FAIL_REASON="SHA256 不匹配"
      return 1
    fi
    return 0
  fi
  case "$_vd_file" in
    *.tar.gz|*.tgz)
      if command -v gzip >/dev/null 2>&1 && ! gzip -t "$_vd_file" >/dev/null 2>&1; then
        DL_FAIL_REASON="非有效 gzip 压缩包"
        return 1
      fi
      ;;
  esac
  return 0
}

_fetch_stdout_with_proxy() {
  _fsp_url="$1"
  _fsp_px="${2:-}"
  _fsp_np="${3:-}"
  case "$DOWNLOADER" in
    curl) env http_proxy="$_fsp_px" https_proxy="$_fsp_px" HTTP_PROXY="$_fsp_px" HTTPS_PROXY="$_fsp_px" all_proxy="" ALL_PROXY="" no_proxy="$_fsp_np" curl -fsSL --noproxy "$_fsp_np" --connect-timeout 5 --max-time 15 "$_fsp_url" ;;
    wget) env http_proxy="$_fsp_px" https_proxy="$_fsp_px" HTTP_PROXY="$_fsp_px" HTTPS_PROXY="$_fsp_px" all_proxy="" ALL_PROXY="" no_proxy="$_fsp_np" wget -q -T 15 -O - "$_fsp_url" ;;
  esac
}

fetch_to_stdout() {
  if openbox_is_direct_url "$1"; then
    if [ -n "${OPENBOX_FETCH_PROXY:-}" ]; then
      _ftso_rc=0
      _fetch_stdout_with_proxy "$1" "$OPENBOX_FETCH_PROXY" "${OPENBOX_FETCH_NO_PROXY:-localhost,127.0.0.1,::1}" || _ftso_rc=$?
      [ "$_ftso_rc" = "0" ] && return 0
      [ "$_ftso_rc" = "60" ] && return 60
      _ftso_rc=0
      _fetch_stdout_with_proxy "$1" "" "*" || _ftso_rc=$?
      return "$_ftso_rc"
    fi
    _ftso_rc=0
    _fetch_stdout_with_proxy "$1" "${http_proxy:-}" "${no_proxy:-}" || _ftso_rc=$?
    return "$_ftso_rc"
  fi
  _fetch_stdout_with_proxy "$1" "" "*"
}

_fetch_file_with_proxy() {
  _ffp_url="$1"
  _ffp_out="$2"
  _ffp_px="${3:-}"
  _ffp_np="${4:-}"
  case "$DOWNLOADER" in
    curl) env http_proxy="$_ffp_px" https_proxy="$_ffp_px" HTTP_PROXY="$_ffp_px" HTTPS_PROXY="$_ffp_px" all_proxy="" ALL_PROXY="" no_proxy="$_ffp_np" curl -fsSL --noproxy "$_ffp_np" --connect-timeout 10 --speed-limit 30720 --speed-time 20 -o "$_ffp_out" "$_ffp_url" ;;
    wget) env http_proxy="$_ffp_px" https_proxy="$_ffp_px" HTTP_PROXY="$_ffp_px" HTTPS_PROXY="$_ffp_px" all_proxy="" ALL_PROXY="" no_proxy="$_ffp_np" wget -q -T 20 -O "$_ffp_out" "$_ffp_url" ;;
  esac
}

fetch_to_file() {
  if openbox_is_direct_url "$1"; then
    if [ -n "${OPENBOX_FETCH_PROXY:-}" ]; then
      _ftf_rc=0
      _fetch_file_with_proxy "$1" "$2" "$OPENBOX_FETCH_PROXY" "${OPENBOX_FETCH_NO_PROXY:-localhost,127.0.0.1,::1}" || _ftf_rc=$?
      [ "$_ftf_rc" = "0" ] && return 0
      [ "$_ftf_rc" = "60" ] && return 60
      _ftf_rc=0
      _fetch_file_with_proxy "$1" "$2" "" "*" || _ftf_rc=$?
      return "$_ftf_rc"
    fi
    _ftf_rc=0
    _fetch_file_with_proxy "$1" "$2" "${http_proxy:-}" "${no_proxy:-}" || _ftf_rc=$?
    return "$_ftf_rc"
  fi
  _fetch_file_with_proxy "$1" "$2" "" "*"
}

build_url() {
  url="$1"
  if [ "$CHANNEL" = "mirror" ] && [ -n "$MIRROR_PREFIX" ]; then
    case "$MIRROR_PREFIX" in
      http://*|https://*) printf '%s/%s\n' "${MIRROR_PREFIX%/}" "$url" ;;
      *) printf 'https://%s/%s\n' "${MIRROR_PREFIX%/}" "$url" ;;
    esac
  else
    printf '%s\n' "$url"
  fi
}

# ---- openbox-download-sources:start ----
# 这一段在 install.sh / update.sh 里一模一样。
#   - CHANNEL=mirror 且 MIRROR_PREFIX 非空(--mirror <自定义前缀>):严格单源,绝不回退真实 GitHub 或内置镜像
#   - CHANNEL=direct(--direct):强制仅直连
#   - CHANNEL=mirror 且 MIRROR_PREFIX 为空(--mirror):内置镜像优先,失败再直连
#   - CHANNEL=auto(默认):GitHub 直连优先,失败/过慢自动轮询内置镜像
# 每行一个「来源 完整地址」,来源是 direct 或镜像前缀;BUILTIN_MIRRORS 在调用时已定义
openbox_download_sources() {
  _ds_ifs=$IFS
  IFS='
	 '
  _ds_list=""
  if [ "$CHANNEL" = "mirror" ] && [ -n "${MIRROR_PREFIX:-}" ]; then
    _ds_list="$MIRROR_PREFIX"
  elif [ "$CHANNEL" = "direct" ]; then
    _ds_list="direct"
  else
    if [ "$CHANNEL" = "mirror" ]; then
      _ds_base=""
      for _ds_m in $BUILTIN_MIRRORS; do
        [ -n "$_ds_m" ] && _ds_base="$_ds_base $_ds_m"
      done
      _ds_base="$_ds_base direct"
    else
      _ds_base="direct"
      for _ds_m in $BUILTIN_MIRRORS; do
        [ -n "$_ds_m" ] && _ds_base="$_ds_base $_ds_m"
      done
    fi
    if [ -n "${ADOPTED_SOURCE:-}" ]; then
      _ds_list="$ADOPTED_SOURCE"
      for _ds_m in $_ds_base; do
        [ "$_ds_m" = "$ADOPTED_SOURCE" ] || _ds_list="$_ds_list $_ds_m"
      done
    else
      _ds_list="$_ds_base"
    fi
  fi
  for _ds_src in $_ds_list; do
    [ -n "$_ds_src" ] || continue
    case "$_ds_src" in
      direct) printf 'direct %s\n' "$1" ;;
      http://*|https://*) printf '%s %s/%s\n' "$_ds_src" "${_ds_src%/}" "$1" ;;
      *) printf '%s https://%s/%s\n' "$_ds_src" "${_ds_src%/}" "$1" ;;
    esac
  done
  IFS=$_ds_ifs
}
# 拼好镜像前缀的地址还原成原始地址(升级时组件脚本传进来的就是拼好的)
openbox_unmirror_url() {
  _uu="$1"
  _uu_ifs=$IFS
  IFS='
	 '
  for _uu_cand in ${MIRROR_PREFIX:+"$MIRROR_PREFIX"} ${ADOPTED_SOURCE:+"$ADOPTED_SOURCE"} $BUILTIN_MIRRORS; do
    [ -n "$_uu_cand" ] || continue
    case "$_uu_cand" in
      http://*|https://*) _uu_p="${_uu_cand%/}/" ;;
      *) _uu_p="https://${_uu_cand%/}/" ;;
    esac
    case "$_uu" in
      "$_uu_p"*)
        _uu="${_uu#"$_uu_p"}"
        break
        ;;
    esac
  done
  IFS=$_uu_ifs
  printf '%s\n' "$_uu"
}
# 仅在全自动模式(CHANNEL=auto)下复用引导阶段命中的内置镜像,严格白名单校验防注入/劫持
openbox_init_adopted_source() {
  [ "$CHANNEL" = "auto" ] || return 0
  [ -z "${ADOPTED_SOURCE:-}" ] || return 0
  _ias_cand="${OPENBOX_ADOPTED_SOURCE:-}"
  [ -n "$_ias_cand" ] || return 0
  _ias_ifs=$IFS
  IFS='
	 '
  for _ias_m in $BUILTIN_MIRRORS; do
    [ -n "$_ias_m" ] || continue
    if [ "$_ias_cand" = "$_ias_m" ]; then
      ADOPTED_SOURCE="$_ias_m"
      break
    fi
  done
  IFS=$_ias_ifs
}
# 哪个来源下载成功就优先用它(仅 auto / 无前缀 --mirror 生效,不破坏 --direct 或 --mirror <自定义前缀>)
openbox_adopt_source() {
  if [ "$CHANNEL" = "mirror" ] && [ -n "${MIRROR_PREFIX:-}" ]; then
    return 0
  fi
  [ "$CHANNEL" = "direct" ] && return 0
  ADOPTED_SOURCE="$1"
}
openbox_source_label() {
  case "$1" in direct) echo "GitHub 直连" ;; *) echo "$1" ;; esac
}
openbox_short_source_label() {
  case "$1" in
    direct) echo "GitHub 直连" ;;
    *)
      _sl="${1#https://}"
      _sl="${_sl#http://}"
      printf '%s\n' "${_sl%/}"
      ;;
  esac
}
# ---- openbox-download-sources:end ----

# ---- openbox-release-signature:start ----
# 两份脚本独立运行，不从网络加载校验程序。用 sign-release-manifest.go --sync-public-key 同步。
RELEASE_VERIFY_PUBLIC_KEY_HEX='14f575352f2799413e1ae71aa4bc349cc97ec17292342a1b6c7c0eb96d63a751'
RELEASE_MANIFEST_NAME=open-box-release-manifest.json
RELEASE_VERIFIER=""
RELEASE_PANEL=""
RELEASE_TAG=""

# 首装没有可信的面板程序，只能使用宿主的 OpenSSL。升级只用已安装的面板。
openbox_select_verifier() {
  RELEASE_PANEL="${1:-}"
  RELEASE_VERIFIER=""
  if [ -z "$RELEASE_VERIFY_PUBLIC_KEY_HEX" ]; then
    warn "开发脚本尚未配置官方发布公钥，仅可使用兼容校验。正式发布必须先配置公钥。"
  elif [ -n "$RELEASE_PANEL" ] && [ -f "$INSTALL_ROOT/meta.json" ] &&
       grep -Eq '"releaseVerifier"[[:space:]]*:[[:space:]]*"ed25519-v1"' "$INSTALL_ROOT/meta.json"; then
    # 旧面板会把未知命令视为启动请求，不能用 --help 或试运行探测能力。
    [ -x "$RELEASE_PANEL" ] || die "已安装的验签面板不可用，不能继续升级。"
    RELEASE_VERIFIER=panel
  elif command -v openssl >/dev/null 2>&1 && openssl pkeyutl -help 2>&1 | grep -q '[-]rawin'; then
    RELEASE_VERIFIER=openssl
  else
    warn "本机没有支持 Ed25519 分离签名的面板或 OpenSSL 3，使用完整包兼容校验。"
  fi
}

# 输入是签名工具生成的原始 JSON 和 64 字节 Ed25519 签名。验签失败不得回退到无签名安装。
openbox_verify_manifest() {
  _ovm_file=$1
  _ovm_tag=$2
  _ovm_asset=${3:-}
  [ -s "$_ovm_file" ] && [ "$(openbox_file_size "$_ovm_file")" -le 1048576 ] || return 1
  [ "$(openbox_file_size "$_ovm_file.sig")" = 64 ] || return 1
  if [ "$RELEASE_VERIFIER" = panel ]; then
    "$RELEASE_PANEL" verify-manifest --pubkey "$RELEASE_VERIFY_PUBLIC_KEY_HEX" \
      --file "$_ovm_file" --sig "$_ovm_file.sig" --version "$_ovm_tag" --asset "$_ovm_asset"
    return $?
  fi
  [ "$RELEASE_VERIFIER" = openssl ] || return 1
  # Ed25519 SubjectPublicKeyInfo DER 前缀 + 原始公钥。BusyBox 不一定有 xxd。
  _ovm_oct=$(LC_ALL=C awk -v key="$RELEASE_VERIFY_PUBLIC_KEY_HEX" 'BEGIN {
    if (length(key)!=64 || key ~ /[^a-fA-F0-9]/) exit 1
    hex="0123456789abcdef"; key="302a300506032b6570032100" tolower(key)
    for (i=1;i<=length(key);i+=2)
      printf "\\0%03o", (index(hex,substr(key,i,1))-1)*16+index(hex,substr(key,i+1,1))-1
  }') || return 1
  printf '%b' "$_ovm_oct" > "$TMP_DL/release-public.der" || return 1
  openssl pkeyutl -verify -pubin -inkey "$TMP_DL/release-public.der" -keyform DER \
    -rawin -in "$_ovm_file" -sigfile "$_ovm_file.sig" >/dev/null 2>&1 || return 1
  # 只解析已验签的固定格式：一行头部，每个附件一行。拒绝缺失和重复名称。
  LC_ALL=C awk -F '"' -v tag="$_ovm_tag" -v name="$_ovm_asset" '
    NR==1 {
      if ($0 !~ /^\{"schema":1,"version":"v[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?","publishedAt":[1-9][0-9]*,"assets":\[$/ ||
          (tag!="" && tag!=$6)) exit 1
      version=$6; next
    }
    $0=="]}" { end=NR; next }
    {
      if ($0 !~ /^\{"name":"[A-Za-z0-9][A-Za-z0-9._+-]*","size":[1-9][0-9]*,"sha256":"[a-f0-9]+"\},?$/ ||
          length($10)!=64 || seen[$4]++) exit 1
      if (name==$4) record=$10 " " substr($7,2,length($7)-2)
    }
    END {
      if (end!=NR || NR<3 || version=="" || (name!="" && record=="")) exit 1
      print (name=="" ? version : record)
    }' "$_ovm_file"
}

openbox_load_release() {
  [ -n "$RELEASE_VERIFIER" ] || return 0
  RELEASE_MANIFEST="$TMP_DL/$RELEASE_MANIFEST_NAME"
  if [ -n "${3:-}" ]; then
    cp "$3/$RELEASE_MANIFEST_NAME" "$RELEASE_MANIFEST" &&
      cp "$3/$RELEASE_MANIFEST_NAME.sig" "$RELEASE_MANIFEST.sig" || return 1
    RELEASE_TAG=$(openbox_verify_manifest "$RELEASE_MANIFEST" "$2") || return 1
    return 0
  fi
  for _olr_url in $(openbox_download_sources "$1/$RELEASE_MANIFEST_NAME" | awk '{print $2}'); do
    rm -f "$RELEASE_MANIFEST" "$RELEASE_MANIFEST.sig"
    fetch_to_file_probe "$_olr_url" "$RELEASE_MANIFEST" || { [ "$?" != 60 ] || return 1; continue; }
    fetch_to_file_probe "$_olr_url.sig" "$RELEASE_MANIFEST.sig" || { [ "$?" != 60 ] || return 1; continue; }
    RELEASE_TAG=$(openbox_verify_manifest "$RELEASE_MANIFEST" "$2") && return 0
  done
  return 1
}

openbox_release_asset() {
  _ora_record=$(openbox_verify_manifest "$RELEASE_MANIFEST" "$RELEASE_TAG" "$1") || return 1
  [ "${_ora_record#* }" = "$(openbox_file_size "$2")" ] &&
    [ "${_ora_record%% *}" = "$(openbox_sha256 "$2")" ]
}

# 旧版和无验签工具的首装仅接受独立指纹、GitHub 直连或两个不同镜像的相同摘要。
openbox_confirm_digest() {
  if [ -n "${EXPECTED_SHA256:-}" ]; then
    [ "$2" = "$EXPECTED_SHA256" ]
    return $?
  fi
  [ -z "$RELEASE_VERIFIER" ] || return 0
  [ "$CHANNEL" = direct ] && return 0
  [ "${TRUSTED_FROM_DIRECT:-0}" = 1 ] && return 0
  [ "$CHANNEL" = auto ] && [ "$TRUSTED_DIRECT_BROKEN" = 0 ] && return 0
  _ocd_first=""
  for _ocd_url in $(openbox_download_sources "$1" | awk '{print $2}'); do
    [ "$_ocd_url" != "$1" ] || continue
    _ocd_host=${_ocd_url#*://}
    _ocd_host=${_ocd_host%%/*}
    [ "$_ocd_host" != "$_ocd_first" ] || continue
    fetch_to_file_probe "$_ocd_url" "$TMP_DL/.digest" || { [ "$?" != 60 ] || return 1; continue; }
    valid_sha_file "$TMP_DL/.digest" || continue
    [ "$(awk 'NR==1 { print tolower($1) }' "$TMP_DL/.digest")" = "$2" ] || return 1
    [ -z "$_ocd_first" ] || return 0
    _ocd_first="$_ocd_host"
  done
  return 1
}
# ---- openbox-release-signature:end ----

# 下载和校验沿用当前可用网络：FakeIP 应答和代理出网依赖正在运行的内核，
# 不能在获取脚本或升级包之前停掉它。只在全部校验通过、进入替换阶段时停服务。
# 旧升级入口可能已经停核再接力到本脚本，保留恢复逻辑以兼容这种入口。
OPENBOX_CORE_SUSPENDED=${OPENBOX_CORE_SUSPENDED:-0}
openbox_core_service() {
  if [ -x /etc/init.d/openbox ]; then
    printf '%s\n' /etc/init.d/openbox
  elif [ -x "$INSTALL_ROOT/debian/bin/openbox-ctl" ]; then
    printf '%s\n' "$INSTALL_ROOT/debian/bin/openbox-ctl"
  fi
}
flush_system_dns_cache() {
  # dnsmasq / resolved 可能缓存着关闭 FakeIP 之前的占位地址。停止内核后即使
  # 配置已恢复，仍要清掉这些旧应答；不修改用户的 FakeIP 或 DNS 配置。
  if [ -r /etc/openwrt_release ] && [ -x /etc/init.d/dnsmasq ] \
    && /etc/init.d/dnsmasq status >/dev/null 2>&1; then
    /etc/init.d/dnsmasq reload >/dev/null 2>&1 || die "刷新系统 DNS 缓存失败，未开始下载升级内容。"
  elif command -v resolvectl >/dev/null 2>&1 && resolvectl status >/dev/null 2>&1; then
    resolvectl flush-caches >/dev/null 2>&1 || die "刷新系统 DNS 缓存失败，未开始下载升级内容。"
  fi
  return 0
}
prepare_core_for_fetch() {
  _pc_restored=0
  [ "$OPENBOX_CORE_SUSPENDED" = "1" ] && _pc_restored=1
  restore_core_if_suspended || die "恢复升级入口暂停的内核失败，未开始下载升级内容。"
  _scs=$(openbox_core_service)
  [ -n "$_scs" ] || return 0
  # 旧升级入口(≤0.1.345)会先把内核停掉再接力,这里刚把它拉起来:procd 起实例
  # 要几秒,状态可能还是 starting。此时直接按“没在跑”处理会退回系统网络,而系统
  # 网络此刻仍在内核遗留的 FakeIP / dnsmasq 接管状态下,镜像探测全部超时失败
  # (0.1.345→346 实测)。刚由本函数拉起的,先等它真的 running 再决定下载网络。
  if [ "$_pc_restored" = "1" ]; then
    _pc_wait=0
    while ! "$_scs" status 2>/dev/null | grep -q running; do
      [ "$_pc_wait" -lt 30 ] || die "等待原内核恢复运行超时，未开始下载升级内容。请检查内核状态后重试。"
      sleep 1
      _pc_wait=$((_pc_wait + 1))
    done
  fi
  if "$_scs" status 2>/dev/null | grep -q running; then
    # running 早于 mixed 入站就绪；已有内核刚启动时也可能处于这个窗口。
    # 保留当前网络等待入口，超时明确失败，不改走系统网络或刷新 FakeIP 缓存。
    _pc_wait=0
    while ! openbox_fetch_proxy_ready; do
      [ "$_pc_wait" -lt 20 ] || die "等待内核下载入口 127.0.0.1:7891 就绪超时，未开始下载升级内容。内核未停止，请稍后重试。"
      sleep 1
      _pc_wait=$((_pc_wait + 1))
    done
    # 和面板测速共用的固定 mixed 入站。CONNECT 将域名交给内核，避免本机 / 上游
    # 缓存的 FakeIP 或入口旁路影响升级连接；仍按用户原有规则选择直连或代理。
    # 仅传给下载子进程，不把代理环境带进升级后启动的面板 / 内核服务。
    OPENBOX_FETCH_PROXY="http://127.0.0.1:7891"
    OPENBOX_FETCH_NO_PROXY="localhost,127.0.0.1,::1"
    return 0
  fi
  # 原本没开内核时仍走系统网络，只清掉可能遗留的 FakeIP 缓存，不启动内核。
  flush_system_dns_cache
}
openbox_fetch_proxy_ready() {
  # /proc 在 OpenWrt 和 Debian / Ubuntu 上都可读，不依赖可选的 netstat / ss。
  # 0100007F:1ED3 = 127.0.0.1:7891，0A = LISTEN。
  awk '$2 == "0100007F:1ED3" && $4 == "0A" { found = 1 } END { exit !found }' /proc/net/tcp 2>/dev/null
}
restore_core_if_suspended() {
  [ "$OPENBOX_CORE_SUSPENDED" = "1" ] || return 0
  [ "${POST_SWAP:-0}" = "1" ] && return 0
  _scs=$(openbox_core_service)
  [ -n "$_scs" ] || return 0
  info "把内核按原状拉起来..."
  if ! "$_scs" start >/dev/null 2>&1; then
    warn "恢复原先运行的内核失败，请在面板检查内核状态。"
    return 1
  fi
  OPENBOX_CORE_SUSPENDED=0
  export OPENBOX_CORE_SUSPENDED
}
stop_core_for_commit() {
  _scs=$(openbox_core_service)
  [ -n "$_scs" ] || return 0
  if "$_scs" status 2>/dev/null | grep -q running; then
    # 替换之前失败仍可恢复原内核；面板此时还在运行。
    OPENBOX_CORE_SUSPENDED=1
    OPENBOX_UPDATE_CORE_WAS_UP=1
    export OPENBOX_CORE_SUSPENDED OPENBOX_UPDATE_CORE_WAS_UP
    "$_scs" stop >/dev/null 2>&1 || die "停止内核失败，未替换安装文件。"
  fi
  _sc_wait=0
  while "$_scs" status 2>/dev/null | grep -q running || [ -e /sys/class/net/openbox-tun ]; do
    [ "$_sc_wait" -lt 25 ] || die "等待内核和 TUN 退出超时，未替换安装文件。"
    sleep 1
    _sc_wait=$((_sc_wait + 1))
  done
}
CORE_HELPERS_READY=1

# 探测专用的下载函数:比 fetch_to_file 多加连接/总时长上限,避免探测阶段卡在一个
# 已经死掉、只是不返回错误而是一直不响应的加速站上——真正下载 106MB 正文时仍用不
# 限时的 fetch_to_file,不希望网络慢的用户被这里的短超时误伤。
_fetch_probe_with_proxy() {
  _fp_url="$1"
  _fp_out="$2"
  _fp_px="${3:-}"
  _fp_np="${4:-}"
  case "$DOWNLOADER" in
    curl) env http_proxy="$_fp_px" https_proxy="$_fp_px" HTTP_PROXY="$_fp_px" HTTPS_PROXY="$_fp_px" all_proxy="" ALL_PROXY="" no_proxy="$_fp_np" curl -fsSL --noproxy "$_fp_np" --connect-timeout 5 --max-time 10 -o "$_fp_out" "$_fp_url" ;;
    wget) env http_proxy="$_fp_px" https_proxy="$_fp_px" HTTP_PROXY="$_fp_px" HTTPS_PROXY="$_fp_px" all_proxy="" ALL_PROXY="" no_proxy="$_fp_np" wget -q -T 10 -O "$_fp_out" "$_fp_url" ;;
  esac
}

fetch_to_file_probe() {
  if openbox_is_direct_url "$1"; then
    if [ -n "${OPENBOX_FETCH_PROXY:-}" ]; then
      _ffp_rc=0
      _fetch_probe_with_proxy "$1" "$2" "$OPENBOX_FETCH_PROXY" "${OPENBOX_FETCH_NO_PROXY:-localhost,127.0.0.1,::1}" || _ffp_rc=$?
      [ "$_ffp_rc" = "0" ] && return 0
      [ "$_ffp_rc" = "60" ] && return 60
      _ffp_rc=0
      _fetch_probe_with_proxy "$1" "$2" "" "*" || _ffp_rc=$?
      return "$_ffp_rc"
    fi
    _ffp_rc=0
    _fetch_probe_with_proxy "$1" "$2" "${http_proxy:-}" "${no_proxy:-}" || _ffp_rc=$?
    return "$_ffp_rc"
  fi
  _fetch_probe_with_proxy "$1" "$2" "" "*"
}

valid_sha_file() {
  awk '
    NR == 1 { ok = (NF >= 1 && length($1) == 64 && $1 !~ /[^0-9a-fA-F]/) }
    NR > 1 && NF { ok = 0 }
    END { exit !ok }' "$1" 2>/dev/null
}

valid_json_file() {
  [ -s "$1" ] || return 1
  openbox_looks_like_html "$1" && return 1
  awk '
    {
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (c != " " && c != "\t" && c != "\r" && c != "\n") {
          if (first == "") first = c
          last = c
        }
      }
    }
    END {
      if ((first == "{" && last == "}") || (first == "[" && last == "]")) exit 0
      exit 1
    }' "$1" 2>/dev/null
}

valid_trusted_file() {
  _vtf_file="$1"
  _vtf_kind="${2:-}"
  [ -s "$_vtf_file" ] || return 1
  case "$_vtf_kind" in
    sha) valid_sha_file "$_vtf_file" ;;
    json) valid_json_file "$_vtf_file" ;;
    *) ! openbox_looks_like_html "$_vtf_file" ;;
  esac
}

# 校验文件(.sha256 / components.json):auto 模式下优先直连取作信任锚,不通或返回 HTML 时置
# TRUSTED_DIRECT_BROKEN=1 后轮询内置镜像并严格校验格式;curl 60(缺 CA 证书)立即报错
TRUSTED_DIRECT_BROKEN=0
fetch_to_file_trusted() {
  TRUSTED_FROM_DIRECT=0
  _ftt_url="$1"
  _ftt_out="$2"
  _ftt_kind="${3:-}"
  if [ -z "$_ftt_kind" ]; then
    case "$_ftt_url" in
      *.sha256) _ftt_kind="sha" ;;
      *.json) _ftt_kind="json" ;;
    esac
  fi
  if [ "$CHANNEL" = "mirror" ] && [ -n "$MIRROR_PREFIX" ]; then
    rm -f "$_ftt_out"
    _ftt_rc=0
    fetch_to_file_probe "$(build_url "$_ftt_url")" "$_ftt_out" 2>/dev/null || _ftt_rc=$?
    [ "$_ftt_rc" = "60" ] && die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
    [ "$_ftt_rc" = "0" ] && valid_trusted_file "$_ftt_out" "$_ftt_kind" && return 0
    rm -f "$_ftt_out"
    return 1
  fi
  if [ "$CHANNEL" = "direct" ]; then
    rm -f "$_ftt_out"
    _ftt_rc=0
    fetch_to_file_probe "$_ftt_url" "$_ftt_out" 2>/dev/null || _ftt_rc=$?
    [ "$_ftt_rc" = "60" ] && die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
    [ "$_ftt_rc" = "0" ] && valid_trusted_file "$_ftt_out" "$_ftt_kind" && return 0
    rm -f "$_ftt_out"
    return 1
  fi
  if [ "$CHANNEL" = "auto" ] && [ "$TRUSTED_DIRECT_BROKEN" = "0" ]; then
    rm -f "$_ftt_out"
    _ftt_rc=0
    fetch_to_file_probe "$_ftt_url" "$_ftt_out" 2>/dev/null || _ftt_rc=$?
    if [ "$_ftt_rc" = "60" ]; then
      rm -f "$_ftt_out"
      die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
    fi
    if [ "$_ftt_rc" = "0" ] && valid_trusted_file "$_ftt_out" "$_ftt_kind"; then
      return 0
    fi
    TRUSTED_DIRECT_BROKEN=1
    rm -f "$_ftt_out"
  fi
  _ftt_ifs=$IFS
  IFS='
'
  for _ftt_line in $(openbox_download_sources "$_ftt_url"); do
    IFS=$_ftt_ifs
    _ftt_src=${_ftt_line%% *}
    _ftt_full=${_ftt_line#* }
    if [ "$_ftt_src" = "direct" ] && { [ "$CHANNEL" = "auto" ] || [ "$TRUSTED_DIRECT_BROKEN" = "1" ]; }; then
      IFS='
'
      continue
    fi
    rm -f "$_ftt_out"
    _ftt_rc=0
    fetch_to_file_probe "$_ftt_full" "$_ftt_out" 2>/dev/null || _ftt_rc=$?
    if [ "$_ftt_rc" = "60" ]; then
      rm -f "$_ftt_out"
      die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
    fi
    if [ "$_ftt_rc" = "0" ] && valid_trusted_file "$_ftt_out" "$_ftt_kind"; then
      [ "$_ftt_src" != direct ] || TRUSTED_FROM_DIRECT=1
      return 0
    fi
    [ "$_ftt_src" = "direct" ] && TRUSTED_DIRECT_BROKEN=1
    rm -f "$_ftt_out"
    IFS='
'
  done
  IFS=$_ftt_ifs
  return 1
}

_probe_content_length_with_proxy() {
  _pcl_url="$1"
  _pcl_px="${2:-}"
  _pcl_np="${3:-}"
  case "$DOWNLOADER" in
    curl)
      env http_proxy="$_pcl_px" https_proxy="$_pcl_px" HTTP_PROXY="$_pcl_px" HTTPS_PROXY="$_pcl_px" all_proxy="" ALL_PROXY="" no_proxy="$_pcl_np" curl -sIL --noproxy "$_pcl_np" --connect-timeout 5 --max-time 10 "$_pcl_url" 2>/dev/null \
        | tr -d '\r' | tr 'A-Z' 'a-z' \
        | awk '/^content-length:/{v=$2} END{if (v != "") print v}'
      ;;
    wget)
      ;;
  esac
}

probe_content_length() {
  if openbox_is_direct_url "$1"; then
    if [ -n "${OPENBOX_FETCH_PROXY:-}" ]; then
      _pcl_res=$(_probe_content_length_with_proxy "$1" "$OPENBOX_FETCH_PROXY" "${OPENBOX_FETCH_NO_PROXY:-localhost,127.0.0.1,::1}") || _pcl_res=""
      [ -n "$_pcl_res" ] && { printf '%s\n' "$_pcl_res"; return 0; }
      _pcl_rc=0
      _probe_content_length_with_proxy "$1" "" "*" || _pcl_rc=$?
      return "$_pcl_rc"
    fi
    _pcl_rc=0
    _probe_content_length_with_proxy "$1" "${http_proxy:-}" "${no_proxy:-}" || _pcl_rc=$?
    return "$_pcl_rc"
  fi
  _probe_content_length_with_proxy "$1" "" "*"
}

# 带进度上报、可取消、3秒滑窗看门狗与校验闭环的下载:
# 参数:$1 = URL,$2 = 目标文件路径,$3 = 总字节数(可为空),$4 = 期望 SHA256(可为空)。
download_with_progress() {
  _dwf_orig=$(openbox_unmirror_url "$1")
  _dwf_out="$2"
  _dwf_total="${3:-}"
  _dwf_sha="${4:-}"
  _dwf_prev=""
  STATUS_ATTEMPTS=""
  _dwf_ifs=$IFS
  IFS='
'
  for _dwf_line in $(openbox_download_sources "$_dwf_orig"); do
    IFS=$_dwf_ifs
    _dwf_src=${_dwf_line%% *}
    _dwf_full=${_dwf_line#* }
    if [ -n "$_dwf_prev" ]; then
      warn "从 ${_dwf_prev} 失败(${DL_FAIL_REASON:-网络错误}),换 $(openbox_source_label "$_dwf_src") 再试..."
    fi
    STATUS_SOURCE="$_dwf_src"
    STATUS_SOURCE_LABEL="$(openbox_short_source_label "$_dwf_src")"
    STATUS_SPEED=""
    _dwf_ok=0
    if [ "$_dwf_src" = "direct" ] && [ -n "${OPENBOX_FETCH_PROXY:-}" ]; then
      _dwf_rc=0
      download_with_progress_once "$_dwf_full" "$_dwf_out" "$_dwf_total" "$OPENBOX_FETCH_PROXY" "${OPENBOX_FETCH_NO_PROXY:-localhost,127.0.0.1,::1}" || _dwf_rc=$?
      [ "$_dwf_rc" = "60" ] && die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
      if [ "$_dwf_rc" = "0" ] && openbox_verify_download "$_dwf_out" "$_dwf_sha"; then
        _dwf_ok=1
      else
        [ "$_dwf_rc" = "0" ] || append_attempt "${STATUS_SOURCE_LABEL}(7891)" "${DL_FAIL_REASON:-下载失败(rc=${_dwf_rc})}"
        [ "$_dwf_rc" != "0" ] || append_attempt "${STATUS_SOURCE_LABEL}(7891)" "${DL_FAIL_REASON:-校验失败}"
        rm -f "$_dwf_out"
        _dwf_rc=0
        download_with_progress_once "$_dwf_full" "$_dwf_out" "$_dwf_total" "" "*" || _dwf_rc=$?
        [ "$_dwf_rc" = "60" ] && die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
        if [ "$_dwf_rc" = "0" ] && openbox_verify_download "$_dwf_out" "$_dwf_sha"; then
          _dwf_ok=1
        else
          append_attempt "${STATUS_SOURCE_LABEL}(裸连)" "${DL_FAIL_REASON:-下载失败(rc=${_dwf_rc})}"
        fi
      fi
    elif [ "$_dwf_src" = "direct" ]; then
      _dwf_rc=0
      download_with_progress_once "$_dwf_full" "$_dwf_out" "$_dwf_total" "${http_proxy:-}" "${no_proxy:-}" || _dwf_rc=$?
      [ "$_dwf_rc" = "60" ] && die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
      if [ "$_dwf_rc" = "0" ] && openbox_verify_download "$_dwf_out" "$_dwf_sha"; then
        _dwf_ok=1
      else
        append_attempt "$STATUS_SOURCE_LABEL" "${DL_FAIL_REASON:-下载失败(rc=${_dwf_rc})}"
      fi
    else
      _dwf_rc=0
      download_with_progress_once "$_dwf_full" "$_dwf_out" "$_dwf_total" "" "*" || _dwf_rc=$?
      [ "$_dwf_rc" = "60" ] && die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
      if [ "$_dwf_rc" = "0" ] && openbox_verify_download "$_dwf_out" "$_dwf_sha"; then
        _dwf_ok=1
      else
        append_attempt "$STATUS_SOURCE_LABEL" "${DL_FAIL_REASON:-下载失败(rc=${_dwf_rc})}"
      fi
    fi
    if [ "$_dwf_ok" = "1" ]; then
      STATUS_SPEED=""
      append_attempt "$STATUS_SOURCE_LABEL" "成功"
      openbox_adopt_source "$_dwf_src"
      return 0
    fi
    rm -f "$_dwf_out"
    _dwf_prev=$(openbox_source_label "$_dwf_src")
    IFS='
'
  done
  IFS=$_dwf_ifs
  STATUS_SPEED=""
  return 1
}

_DWP_ACTIVE_PID=""
download_with_progress_once() {
  _dwp_url="$1"
  _dwp_out="$2"
  _dwp_total="$3"
  if [ "$#" -ge 5 ]; then
    _dwp_px="$4"
    _dwp_np="$5"
  elif openbox_is_direct_url "$_dwp_url"; then
    _dwp_px="${OPENBOX_FETCH_PROXY:-${http_proxy:-}}"
    _dwp_np="${OPENBOX_FETCH_NO_PROXY:-${no_proxy:-}}"
  else
    _dwp_px=""
    _dwp_np="*"
  fi
  rm -f "$_dwp_out"
  case "$DOWNLOADER" in
    curl) env http_proxy="$_dwp_px" https_proxy="$_dwp_px" HTTP_PROXY="$_dwp_px" HTTPS_PROXY="$_dwp_px" all_proxy="" ALL_PROXY="" no_proxy="$_dwp_np" curl -fsSL --noproxy "$_dwp_np" --connect-timeout 10 --speed-limit 30720 --speed-time 20 -o "$_dwp_out" "$_dwp_url" & ;;
    wget) env http_proxy="$_dwp_px" https_proxy="$_dwp_px" HTTP_PROXY="$_dwp_px" HTTPS_PROXY="$_dwp_px" all_proxy="" ALL_PROXY="" no_proxy="$_dwp_np" wget -q -T 20 -O "$_dwp_out" "$_dwp_url" & ;;
  esac
  _dwp_pid=$!
  _DWP_ACTIVE_PID="$_dwp_pid"
  _dwp_elapsed=0
  _dwp_low=0
  _dwp_b1=0
  _dwp_b2=0
  _dwp_b3=0
  STATUS_SPEED=""
  DL_FAIL_REASON=""
  write_status downloading 0 "$_dwp_total" ""
  while kill -0 "$_dwp_pid" 2>/dev/null; do
    if cancel_requested; then
      openbox_kill_pid "$_dwp_pid"
      _DWP_ACTIVE_PID=""
      rm -f "$_dwp_out"
      info "收到取消请求,已终止下载并清理。"
      STATUS_SPEED=""
      write_status cancelled "" "" "已取消(用户请求)"
      exit 0
    fi
    sleep 1
    kill -0 "$_dwp_pid" 2>/dev/null || break
    _dwp_elapsed=$((_dwp_elapsed + 1))
    _dwp_bytes=$(openbox_file_size "$_dwp_out")
    if [ "$_dwp_elapsed" -ge 3 ]; then
      _dwp_delta=$((_dwp_bytes - _dwp_b3))
      [ "$_dwp_delta" -lt 0 ] && _dwp_delta=0
      _dwp_speed=$((_dwp_delta / 3))
    else
      _dwp_speed=$((_dwp_bytes / _dwp_elapsed))
    fi
    _dwp_b3=$_dwp_b2
    _dwp_b2=$_dwp_b1
    _dwp_b1=$_dwp_bytes
    STATUS_SPEED="$_dwp_speed"
    write_status downloading "$_dwp_bytes" "$_dwp_total" ""
    if [ "$_dwp_bytes" -eq 0 ] && [ "$_dwp_elapsed" -ge "$OPENBOX_DL_CONNECT_SECS" ]; then
      DL_FAIL_REASON="首字节停滞超过${OPENBOX_DL_CONNECT_SECS}s"
      warn "下载停滞(${DL_FAIL_REASON}),终止当前连接..."
      openbox_kill_pid "$_dwp_pid"
      _DWP_ACTIVE_PID=""
      rm -f "$_dwp_out"
      STATUS_SPEED=""
      return 1
    fi
    if [ "$_dwp_elapsed" -ge 5 ]; then
      if [ "$_dwp_speed" -lt "$OPENBOX_DL_MIN_SPEED" ]; then
        _dwp_low=$((_dwp_low + 1))
      else
        _dwp_low=0
      fi
      if [ "$_dwp_low" -ge "$OPENBOX_DL_LOW_SECS" ]; then
        DL_FAIL_REASON="持续低速(<$((OPENBOX_DL_MIN_SPEED / 1024))KB/s达${OPENBOX_DL_LOW_SECS}s)"
        warn "下载过慢(${DL_FAIL_REASON}),终止当前连接..."
        openbox_kill_pid "$_dwp_pid"
        _DWP_ACTIVE_PID=""
        rm -f "$_dwp_out"
        STATUS_SPEED=""
        return 1
      fi
    fi
  done
  _dwp_rc=0
  wait "$_dwp_pid" || _dwp_rc=$?
  _DWP_ACTIVE_PID=""
  STATUS_SPEED=""
  if [ "$_dwp_rc" -ne 0 ]; then
    rm -f "$_dwp_out"
    DL_FAIL_REASON="下载失败(rc=${_dwp_rc})"
    return "$_dwp_rc"
  fi
  if cancel_requested; then
    rm -f "$_dwp_out"
    info "收到取消请求,已终止下载并清理。"
    write_status cancelled "" "" "已取消(用户请求)"
    exit 0
  fi
  _dwp_final=$(openbox_file_size "$_dwp_out")
  write_status downloading "$_dwp_final" "$_dwp_total" ""
  return 0
}

# ---- openbox-router-release:start ----
# GitHub Latest 可能是仅发布客户端的版本。只接受带独立升级脚本校验文件的
# 路由器正式版；Latest 不符合时，从公开 Release feed 中按版本倒序查找。
# auto 模式下优先直连 GitHub，不通或超时自动轮询内置镜像；--mirror <前缀> 仅查该前缀。
_rr_is_direct() {
  case "$1" in
    https://github.com/*|https://raw.githubusercontent.com/*|https://api.github.com/*) return 0 ;;
    *) return 1 ;;
  esac
}
_rr_ver_lt() {
  awk -v a="${1#v}" -v b="${2#v}" '
    BEGIN {
      na = split(a, aa, "."); nb = split(b, bb, ".");
      for (i = 1; i <= 3; i++) {
        av = (i <= na ? aa[i] + 0 : 0); bv = (i <= nb ? bb[i] + 0 : 0);
        if (av < bv) exit 0;
        if (av > bv) exit 1;
      }
      exit 1;
    }'
}
_rr_head_tag() {
  _rht_url="$1"
  _rht_px="${2:-}"
  _rht_np="${3:-}"
  case "$DOWNLOADER" in
    curl) env http_proxy="$_rht_px" https_proxy="$_rht_px" HTTP_PROXY="$_rht_px" HTTPS_PROXY="$_rht_px" all_proxy="" ALL_PROXY="" no_proxy="$_rht_np" curl -sI --noproxy "$_rht_np" --connect-timeout 5 --max-time 10 "$_rht_url" 2>/dev/null ;;
    wget) env http_proxy="$_rht_px" https_proxy="$_rht_px" HTTP_PROXY="$_rht_px" HTTPS_PROXY="$_rht_px" all_proxy="" ALL_PROXY="" no_proxy="$_rht_np" wget -q -O - -T 10 "$_rht_url" 2>/dev/null | sed -n 's|.*/releases/tag/\(v[0-9][0-9A-Za-z._-]*\).*|\1|p' | head -n 1 ;;
  esac | sed -n 's/^[Ll]ocation: .*\/releases\/tag\/\(v[0-9][0-9A-Za-z._-]*\).*/\1/p; /^v[0-9][0-9A-Za-z._-]*$/p' | head -n 1
}
resolve_latest_tag_from() {
  if _rr_is_direct "$1"; then
    if [ -n "${OPENBOX_FETCH_PROXY:-}" ]; then
      _rlt_tag=$(_rr_head_tag "$1" "$OPENBOX_FETCH_PROXY" "${OPENBOX_FETCH_NO_PROXY:-localhost,127.0.0.1,::1}") || _rlt_tag=""
      [ -n "$_rlt_tag" ] && { printf '%s\n' "$_rlt_tag"; return 0; }
      _rlt_rc=0
      _rr_head_tag "$1" "" "*" || _rlt_rc=$?
      return "$_rlt_rc"
    fi
    _rlt_rc=0
    _rr_head_tag "$1" "${http_proxy:-}" "${no_proxy:-}" || _rlt_rc=$?
    return "$_rlt_rc"
  fi
  _rr_head_tag "$1" "" "*"
}
_rr_get_text() {
  _rgt_url="$1"
  _rgt_to="${2:-10}"
  _rgt_px="${3:-}"
  _rgt_np="${4:-}"
  case "$DOWNLOADER" in
    curl) env http_proxy="$_rgt_px" https_proxy="$_rgt_px" HTTP_PROXY="$_rgt_px" HTTPS_PROXY="$_rgt_px" all_proxy="" ALL_PROXY="" no_proxy="$_rgt_np" curl -fsSL --noproxy "$_rgt_np" --connect-timeout 5 --max-time "$_rgt_to" "$_rgt_url" ;;
    wget) env http_proxy="$_rgt_px" https_proxy="$_rgt_px" HTTP_PROXY="$_rgt_px" HTTPS_PROXY="$_rgt_px" all_proxy="" ALL_PROXY="" no_proxy="$_rgt_np" wget -q -O - -T "$_rgt_to" "$_rgt_url" ;;
  esac
}
ROUTER_RELEASE_LAST_RC=0
router_release_text() {
  _rrt_to="${2:-10}"
  ROUTER_RELEASE_LAST_RC=0
  if _rr_is_direct "$1"; then
    if [ -n "${OPENBOX_FETCH_PROXY:-}" ]; then
      if _rr_out=$(_rr_get_text "$1" "$_rrt_to" "$OPENBOX_FETCH_PROXY" "${OPENBOX_FETCH_NO_PROXY:-localhost,127.0.0.1,::1}" 2>/dev/null); then
        printf '%s\n' "$_rr_out"
        return 0
      else
        ROUTER_RELEASE_LAST_RC=$?
      fi
      [ "$ROUTER_RELEASE_LAST_RC" = "60" ] && return 60
      if _rr_out=$(_rr_get_text "$1" "$_rrt_to" "" "*" 2>/dev/null); then
        printf '%s\n' "$_rr_out"
        return 0
      else
        ROUTER_RELEASE_LAST_RC=$?
      fi
      return "$ROUTER_RELEASE_LAST_RC"
    fi
    if _rr_out=$(_rr_get_text "$1" "$_rrt_to" "${http_proxy:-}" "${no_proxy:-}" 2>/dev/null); then
      printf '%s\n' "$_rr_out"
      return 0
    else
      ROUTER_RELEASE_LAST_RC=$?
    fi
    return "$ROUTER_RELEASE_LAST_RC"
  fi
  if _rr_out=$(_rr_get_text "$1" "$_rrt_to" "" "*" 2>/dev/null); then
    printf '%s\n' "$_rr_out"
    return 0
  else
    ROUTER_RELEASE_LAST_RC=$?
  fi
  return "$ROUTER_RELEASE_LAST_RC"
}
router_release_available() {
  printf '%s\n' "$2" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$' || return 1
  _rr_sha=$(router_release_text "$1/releases/download/$2/update.sh.sha256" 10 2>/dev/null) || return 1
  printf '%s\n' "$_rr_sha" | awk '
    NR == 1 { name = $2; sub(/^\*/, "", name); ok = NF == 2 && length($1) == 64 && $1 !~ /[^0-9a-fA-F]/ && name == "update.sh" }
    NR > 1 && NF { ok = 0 }
    END { exit !ok }'
}
_rr_resolve_single() {
  _rr_base=${1%/releases/latest}
  _rr_latest=$(resolve_latest_tag_from "$1") || _rr_latest=""
  _rr_cand=""
  if [ -n "$_rr_latest" ]; then
    if router_release_available "$_rr_base" "$_rr_latest"; then
      _rr_cand="$_rr_latest"
    else
      [ "${ROUTER_RELEASE_LAST_RC:-0}" = "60" ] && return 60
    fi
  fi
  _rr_need_atom=0
  if [ -z "$_rr_cand" ]; then
    _rr_need_atom=1
  elif [ -n "${ROUTER_MIN_VERSION:-}" ] && ! _rr_ver_lt "$ROUTER_MIN_VERSION" "$_rr_cand"; then
    _rr_need_atom=1
  fi
  if [ "$_rr_need_atom" = "1" ]; then
    if _rr_feed=$(router_release_text "$_rr_base/releases.atom" 12 2>/dev/null); then
      :
    else
      _rr_rc=$?
      [ "$_rr_rc" = "60" ] && return 60
      [ -n "$_rr_cand" ] && { printf '%s\n' "$_rr_cand"; return 0; }
      return 1
    fi
    _rr_tags=$(printf '%s\n' "$_rr_feed" | tr '"' '\n' \
      | sed -n 's|.*/releases/tag/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p' \
      | awk '!seen[$0]++' \
      | awk -F. '{ printf "%010d.%010d.%010d %s\n", substr($1, 2), $2, $3, $0 }' \
      | sort -r | awk '{ print $2 }')
    for _rr_tag in $_rr_tags; do
      [ "$_rr_tag" != "$_rr_latest" ] || continue
      if [ -n "$_rr_cand" ] && ! _rr_ver_lt "$_rr_cand" "$_rr_tag"; then
        break
      fi
      if router_release_available "$_rr_base" "$_rr_tag"; then
        _rr_cand="$_rr_tag"
        break
      fi
      [ "${ROUTER_RELEASE_LAST_RC:-0}" = "60" ] && return 60
    done
  fi
  [ -n "$_rr_cand" ] || return 1
  printf '%s\n' "$_rr_cand"
}
ROUTER_RELEASE_SOURCE=""
resolve_router_release_tag() {
  ROUTER_RELEASE_SOURCE=""
  if ! _rr_is_direct "$1"; then
    _rr_rc=0
    _rr_resolve_single "$1" || _rr_rc=$?
    return "$_rr_rc"
  fi
  if [ "$CHANNEL" = "mirror" ] && [ -n "${MIRROR_PREFIX:-}" ]; then
    _rr_rc=0
    _rr_resolve_single "$(build_url "$1")" || _rr_rc=$?
    return "$_rr_rc"
  fi
  if [ "$CHANNEL" = "direct" ]; then
    _rr_rc=0
    _rr_res=$(_rr_resolve_single "$1") || _rr_rc=$?
    [ "$_rr_rc" = "0" ] && ROUTER_RELEASE_SOURCE="direct"
    [ -n "$_rr_res" ] && printf '%s\n' "$_rr_res"
    return "$_rr_rc"
  fi
  _rr_stale=""
  _rr_ifs=$IFS
  IFS='
'
  for _rr_line in $(openbox_download_sources "$1"); do
    IFS=$_rr_ifs
    _rr_src=${_rr_line%% *}
    _rr_u=${_rr_line#* }
    _rr_rc=0
    _rr_res=$(_rr_resolve_single "$_rr_u") || _rr_rc=$?
    if [ "$_rr_rc" = "60" ]; then
      return 60
    fi
    if [ -z "$_rr_res" ]; then
      [ "$_rr_src" = "direct" ] && TRUSTED_DIRECT_BROKEN=1
      IFS='
'
      continue
    fi
    if [ -n "${ROUTER_MIN_VERSION:-}" ] && ! _rr_ver_lt "$ROUTER_MIN_VERSION" "$_rr_res"; then
      if [ -z "$_rr_stale" ] || _rr_ver_lt "$_rr_stale" "$_rr_res"; then
        _rr_stale="$_rr_res"
      fi
      IFS='
'
      continue
    fi
    ROUTER_RELEASE_SOURCE="$_rr_src"
    printf '%s\n' "$_rr_res"
    return 0
  done
  IFS=$_rr_ifs
  if [ -n "$_rr_stale" ]; then
    printf '%s\n' "$_rr_stale"
    return 0
  fi
  return 1
}
# ---- openbox-router-release:end ----

# 探测单个"渠道"是否真的可用(--probe 保留向后兼容):direct 测直连,其它当镜像前缀。
probe_mirror_prefix() {
  candidate="$1"
  probe_file="$TMP_DL/.mirror-probe"
  rm -f "$probe_file"
  _pm_old_ch="$CHANNEL"
  _pm_old_mp="$MIRROR_PREFIX"
  if [ "$candidate" = "direct" ]; then
    CHANNEL="direct"
    MIRROR_PREFIX=""
  else
    CHANNEL="mirror"
    MIRROR_PREFIX="$candidate"
  fi
  _pm_sha_url="$SHA_URL"
  case "$_pm_sha_url" in
    */releases/latest/download/*)
      _pm_tag=$(resolve_router_release_tag "$(build_url "https://github.com/$REPO/releases/latest")") || {
        CHANNEL="$_pm_old_ch"; MIRROR_PREFIX="$_pm_old_mp"; return 1;
      }
      _pm_sha_url="https://github.com/$REPO/releases/download/$_pm_tag/$ASSET.sha256"
      ;;
  esac
  probe_url=$(build_url "$_pm_sha_url")
  if ! fetch_to_file_probe "$probe_url" "$probe_file" 2>/dev/null; then
    rm -f "$probe_file"
    CHANNEL="$_pm_old_ch"; MIRROR_PREFIX="$_pm_old_mp"
    return 1
  fi
  hash=$(awk 'NR==1{print $1}' "$probe_file" 2>/dev/null)
  name=$(awk 'NR==1{print $2}' "$probe_file" 2>/dev/null)
  rm -f "$probe_file"
  CHANNEL="$_pm_old_ch"; MIRROR_PREFIX="$_pm_old_mp"
  name=${name#\*}
  if [ "$name" != "$ASSET" ] || [ "${#hash}" != 64 ]; then
    return 1
  fi
  case "$hash" in
    *[!0-9a-fA-F]*) return 1 ;;
  esac
  return 0
}

# 本脚本随发布包铺到 /opt/open-box/update.sh(供 LuCI 兜底页一键升级调用)。升级
# 要把 node/ panel/ bin/ openwrt/ 整棵目录树连同 meta.json 一起换掉,而本脚本自己
# 现在也活在这棵目录树里——busybox ash 是边读边执行脚本文件的,自己在跑的时候被
# 自己即将执行的替换逻辑动到,属于自找麻烦(与 uninstall.sh 同一个坑,解法照抄:
# 发现自己在安装目录里,先复制到安装目录所在持久化分区的临时目录再重新执行;原地那份和目录一起被替换
# 掉即可)。
#
# 这里比 uninstall.sh 多一层:--detach 会再 fork 一次真正干活的子进程(见下方),
# 所以"跑完删除临时副本"这件事不能在这里的 case 分支里一次性做完——挪到下面与
# STAGE_DIR/TMP_DL 共用的 cleanup() trap 里,只在真正执行升级逻辑的那个进程(前台
# 同步调用,或者 --detach 派生出的后台子进程)退出时才删除,派发进程本身提前退出、
# 不动这个文件,避免删掉后台子进程还在读的脚本。
#
# --probe 与 --cancel 都是"只读/一次性副作用"的快速分支(--probe 不改动任何文件;
# --cancel 至多创建一个标志文件),不会替换脚本自身或安装目录下的任何文件,不需要
# 走这套自迁移逻辑——走了反而会留下一份从不清理的脚本拷贝:自迁移拷贝的
# 清理挂在"真正执行升级逻辑"的 cleanup() trap 里,这两个分支用的都是自己更早的
# exit 路径,够不到那个 trap。这里先对 "$@" 做一次极简预扫描(不消费参数,不影响
# 下面正式的参数解析),扫到 --probe 或 --cancel 就跳过自迁移。
# 这个预扫描结果下面还会被复用一次(见参数初始化处 CHANNEL_OVERRIDE/
# CLI_MIRROR_PREFIX 从环境变量读回的那段):--probe/--cancel 是完全独立于
# --detach 派生子进程这条路径的一次性调用,决不能被"父进程传给 --detach 子进程"
# 用的环境变量意外影响到——哪怕那两个环境变量出于任何原因残留在调用者的环境里,
# --probe/--cancel 也必须表现得像它们完全不存在一样。
_probe_or_cancel_scan=0
_channel_cli_scan=0
for _a in "$@"; do
  case "$_a" in
    --probe|--cancel) _probe_or_cancel_scan=1 ;;
    --direct|--mirror) _channel_cli_scan=1 ;;
  esac
done

if [ "$_probe_or_cancel_scan" != "1" ] && [ "${OPENBOX_UPDATE_RELOCATED:-0}" != "1" ]; then
  case "$0" in
    "$INSTALL_ROOT"/*)
      ensure_tmp_parent
      _self_copy="$TMP_PARENT/.openbox-update.$$.sh"
      cp -f -- "$0" "$_self_copy" || die "无法把升级脚本复制到临时目录:$TMP_PARENT,请改用:wget -O- <脚本地址> | sh"
      chmod +x "$_self_copy" 2>/dev/null || true
      OPENBOX_UPDATE_RELOCATED=1
      export OPENBOX_UPDATE_RELOCATED
      exec sh "$_self_copy" "$@"
      ;;
  esac
fi

# ---------- 参数解析:--detach、至多一个 --direct/--mirror [前缀],或者 --probe <渠道>,
#            或者 --cancel ----------
# CHANNEL_OVERRIDE 为空表示未显式指定路线,沿用 read_channel() 读到的安装时记录
# (向后兼容:今天不传参数的调用方行为不变)。--direct、--mirror、--probe、--cancel
# 两两互斥;--detach 与 --probe/--cancel 也互斥(探测、取消都是同步的一次性调用,
# 不存在"派生到后台"的意义)。
DETACH=0
ROLLBACK_MODE=0
# 期望装到的版本(tag)。面板发起升级时会把它探到的最新 tag 传进来(--expect),
# 派生到后台的子进程通过环境变量接力。有它就下载带版本号的资产
# (releases/download/<tag>/open-box-<tag>-linux-<arch>.tar.gz):每个版本 URL 唯一,
# 加速镜像缓存了上一版同名的稳定资产也串不过来——2026-09-03 真机上就是这么栽的:
# 面板说最新 v0.1.56,镜像给的却是缓存的 v0.1.55 包,校验文件也是同一份缓存,校验照过。
# 没传的话自己直连 GitHub 探一次 tag,探不到再退回稳定资产名。
EXPECT_VERSION="${OPENBOX_UPDATE_EXPECT:-}"
EXPECTED_SHA256=""
set_expected_sha256() {
  [ -z "$EXPECTED_SHA256" ] || die "--expected-sha256 只能指定一次。"
  [ "${#1}" = 64 ] || die "--expected-sha256 需要 64 位小写十六进制摘要。"
  case "$1" in *[!0123456789abcdef]*) die "--expected-sha256 需要 64 位小写十六进制摘要。" ;; esac
  EXPECTED_SHA256=$1
}
if [ "$_probe_or_cancel_scan" != 1 ] && [ "${OPENBOX_UPDATE_DISPATCHED:-0}" = 1 ] &&
   [ -n "${OPENBOX_UPDATE_EXPECTED_SHA256:-}" ]; then
  set_expected_sha256 "$OPENBOX_UPDATE_EXPECTED_SHA256"
fi
# CHANNEL_OVERRIDE/CLI_MIRROR_PREFIX 的初始值优先从环境变量读回——这是 --detach
# 派生后台子进程时,父进程把自己已经解析好的路线选择传给子进程的方式(实际赋值
# 见下方 --detach 小节真正派生子进程的那一行)。子进程重新执行的是同一份脚本、
# 同一套参数解析逻辑,但命令行参数是空的,不会再重新拼一份 argv 转发下去——
# POSIX sh 没有数组,--mirror <前缀> 的前缀本身是一个 URL(可能带 : / . 等字符),
# 把它安全地拼回一份能被重新正确解析的参数字符串没有必要冒这个转义的险,环境变量
# 传值不涉及任何拼接/转义,天然规避这类坑。
# 下面这两行只是"起点"值:--direct/--mirror/--probe/--cancel 的解析分支完全不变,
# 命令行参数依旧优先(手动在命令行跑 `sh update.sh --direct` 之类不受影响、行为
# 不变)。顺手轻量校验一下环境变量的取值,格式不对就当作没设置、静默忽略而不是
# die()——这条代码路径也会被"直接手动执行一次 update.sh"这种最普通的调用方式
# 执行到,不应该被一个偶然带着同名环境变量、原本与本次调用无关的外部环境弄挂,
# 也不会因为父进程只用临时赋值(`VAR=x cmd`,不是 export)把值传给子进程,而让
# 这两个环境变量泄漏进 --probe、--cancel 或任何后续调用。
#
# 更进一步:--probe/--cancel 这两条路径直接跳过读取,而不是"读回来再靠合法性
# 校验兜底"——复用上面自迁移小节已经算好的 _probe_or_cancel_scan(同一个判定:
# "$@" 里有没有 --probe 或 --cancel)。原因是校验兜底堵不住一种真实的误伤:如果
# 调用者的环境里恰好带着这两个变量且取值合法(例如上一次 --detach 子进程的环境
# 由于某种异常被后续调用继承,或者用户自己手动 export 了同名变量再跑 --probe/
# --cancel),下面 --probe/--cancel 分支里"不能与 --direct/--mirror 同时使用"的
# 互斥检查会把 CHANNEL_OVERRIDE 非空误判成命令行传了 --direct/--mirror,平白 die()
# 掉一次跟路线选择毫无关系的探测/取消调用。--probe/--cancel 是一次性只读调用,
# 犯不着担这个风险,直接不读环境变量最干脆。
# 获取最新脚本时，旧 worker 会同时留下渠道环境变量和显式参数。显式参数优先，
# 只有不带渠道参数的 --detach 子进程才从环境读回；互斥检查仍针对命令行里的重复选择。
if [ "$_probe_or_cancel_scan" != "1" ] && [ "$_channel_cli_scan" != "1" ]; then
  CHANNEL_OVERRIDE="${OPENBOX_UPDATE_CHANNEL_OVERRIDE:-}"
  case "$CHANNEL_OVERRIDE" in
    ''|direct|mirror) ;;
    *) CHANNEL_OVERRIDE="" ;;
  esac
  CLI_MIRROR_PREFIX="${OPENBOX_UPDATE_MIRROR_PREFIX:-}"
  case "$CLI_MIRROR_PREFIX" in
    ''|*[!A-Za-z0-9._:/-]*) CLI_MIRROR_PREFIX="" ;;
  esac
else
  CHANNEL_OVERRIDE=""
  CLI_MIRROR_PREFIX=""
fi
PROBE_CHANNEL=""
CANCEL_MODE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --detach)
      [ "$ROLLBACK_MODE" = "0" ] || die "--rollback 不能与 --detach 同时使用。"
      [ -z "$PROBE_CHANNEL" ] || die "--detach 不能与 --probe 同时使用。"
      [ "$CANCEL_MODE" = "0" ] || die "--detach 不能与 --cancel 同时使用。"
      DETACH=1
      shift
      ;;
    --rollback)
      [ "$DETACH" = "0" ] || die "--rollback 不能与 --detach 同时使用。"
      [ "$CANCEL_MODE" = "0" ] || die "--rollback 不能与 --cancel 同时使用。"
      [ -z "$PROBE_CHANNEL" ] || die "--rollback 不能与 --probe 同时使用。"
      [ "$ROLLBACK_MODE" = "0" ] || die "--rollback 只能指定一次。"
      ROLLBACK_MODE=1
      shift
      ;;
    --cancel)
      [ "$ROLLBACK_MODE" = "0" ] || die "--rollback 不能与 --cancel 同时使用。"
      [ "$DETACH" = "0" ] || die "--cancel 不能与 --detach 同时使用。"
      [ -z "$CHANNEL_OVERRIDE" ] || die "--cancel 不能与 --direct/--mirror 同时使用。"
      [ -z "$PROBE_CHANNEL" ] || die "--cancel 不能与 --probe 同时使用。"
      CANCEL_MODE=1
      shift
      ;;
    --direct)
      [ -z "$CHANNEL_OVERRIDE" ] || die "--direct 不能与 --mirror 同时使用。"
      [ -z "$PROBE_CHANNEL" ] || die "--direct 不能与 --probe 同时使用。"
      [ "$CANCEL_MODE" = "0" ] || die "--direct 不能与 --cancel 同时使用。"
      CHANNEL_OVERRIDE="direct"
      shift
      ;;
    --mirror)
      [ -z "$CHANNEL_OVERRIDE" ] || die "--mirror 不能与 --direct 同时使用。"
      [ -z "$PROBE_CHANNEL" ] || die "--mirror 不能与 --probe 同时使用。"
      [ "$CANCEL_MODE" = "0" ] || die "--mirror 不能与 --cancel 同时使用。"
      CHANNEL_OVERRIDE="mirror"
      shift
      # 值可选:紧跟的下一个参数若不是以 -- 开头,当作镜像前缀消费掉;否则
      # (包括没有下一个参数,或下一个参数是另一个 -- 开头的选项)保持为空,
      # 交给下方内置镜像列表自动探测选用。
      if [ $# -ge 1 ]; then
        case "$1" in
          --*) ;;
          *)
            CLI_MIRROR_PREFIX="$1"
            case "$CLI_MIRROR_PREFIX" in
              '') die "--mirror 的值不能为空(留空表示使用内置镜像列表,应省略这个参数)" ;;
              *[!A-Za-z0-9._:/-]*) die "--mirror 的值包含非法字符(只允许字母、数字、. _ : / -):$CLI_MIRROR_PREFIX" ;;
            esac
            shift
            ;;
        esac
      fi
      ;;
    --expected-sha256|--expected-sha256=*)
      [ "$_probe_or_cancel_scan" != 1 ] || die "--expected-sha256 不能与 --probe 或 --cancel 同时使用。"
      case "$1" in
        --expected-sha256)
          [ $# -ge 2 ] || die "--expected-sha256 需要 64 位小写十六进制摘要。"
          shift
          set_expected_sha256 "$1" ;;
        *) set_expected_sha256 "${1#*=}" ;;
      esac
      shift
      ;;
    --expect)
      shift
      [ $# -ge 1 ] || die "--expect 需要一个参数:期望升级到的版本 tag(例如 --expect v0.1.56)。"
      EXPECT_VERSION="$1"
      case "$EXPECT_VERSION" in
        --*) die "--expect 后需要版本 tag，不能是另一个选项。" ;;
        '') die "--expect 的值不能为空。" ;;
        *[!A-Za-z0-9._-]*) die "--expect 的值包含非法字符(只允许字母、数字、. _ -):$EXPECT_VERSION" ;;
      esac
      shift
      ;;
    --probe)
      [ "$ROLLBACK_MODE" = "0" ] || die "--rollback 不能与 --probe 同时使用。"
      [ "$DETACH" = "0" ] || die "--probe 不能与 --detach 同时使用。"
      [ -z "$CHANNEL_OVERRIDE" ] || die "--probe 不能与 --direct/--mirror 同时使用。"
      [ "$CANCEL_MODE" = "0" ] || die "--probe 不能与 --cancel 同时使用。"
      shift
      [ $# -ge 1 ] || die "--probe 需要一个参数:direct 或镜像前缀(例如:--probe direct、--probe https://ghfast.top)。"
      PROBE_CHANNEL="$1"
      case "$PROBE_CHANNEL" in
        --*) die "--probe 后需要渠道，不能是另一个选项。" ;;
        '') die "--probe 的值不能为空。" ;;
        direct) ;;
        *[!A-Za-z0-9._:/-]*) die "--probe 的值包含非法字符(只允许字母、数字、. _ : / -):$PROBE_CHANNEL" ;;
      esac
      shift
      ;;
    *)
      die "未知参数:$1(可用参数:--detach、--rollback、--expect <版本>、--expected-sha256 <完整包摘要>、--direct、--mirror [前缀]、--probe <渠道>、--cancel)"
      ;;
  esac
done

# --detach 转发子进程要用的路线选择(CHANNEL_OVERRIDE/CLI_MIRROR_PREFIX)通过
# 环境变量传递,不再靠重建一份 argv(见上方参数初始化处的说明,以及下方 --detach
# 小节真正派生子进程的那一行)。

# ---------- --probe:只读探测单个渠道,不下载正文、不改动本地安装 ----------
# 供 LuCI 兜底页"版本"卡片的渠道选择器调用(见 status.js 顶部注释):"一键检测"与
# 单渠道"检测此渠道"两个按钮共用这一条路径——页面侧对 4 个渠道各发起一次 fs.exec,
# 这里每次只探测调用方指定的那一个;原因是 rpcd 的 fs.exec 有超时,一次 exec 里
# 探测全部 4 个渠道有拖到超时的风险,拆成"一次一个"之后,一键检测按钮和单渠道按钮
# 天然共用同一条代码路径。
#
# 复用上面 probe_mirror_prefix() 抓 .sha256 并校验内容格式(64 位十六进制哈希 +
# 匹配的资产名)的判定逻辑,而不是只看 HTTP 状态码——这是唯一能把"200 但是个
# HTML 错误页"的假死镜像识别出来的办法,见该函数定义处的注释。
#
# 特意不做 check_root/detect_platform/check_installed:探测是纯只读操作,不修改任何
# 系统状态,也不要求已有安装存在——这样才能在非 OpenWrt 的开发机 / CI 上直接跑通
# (构建验证阶段要用到);生产环境下这条路径仍然只会被 LuCI 通过 fs.exec 在真正
# 装好的 OpenWrt 上调用,ACL 已经把 exec 权限限制在 /opt/open-box/update.sh 这一份
# 装好的文件上。
#
# 无论探测成功还是失败,固定往 stdout 打印一行后以 exit 0 结束:
#   ok <毫秒>     —— 该渠道可用,附带耗时
#   fail <原因>   —— 该渠道不可用,或本机连探测前提都不满足(CPU 架构未知、缺
#                    curl 与 wget、建不了临时目录等)
# 不用退出码区分成功/失败:调用方(status.js)只需要读 stdout 的第一个词,不必再
# 分支处理"exec 本身报错"与"渠道探测失败"两种情况。
if [ -n "$PROBE_CHANNEL" ]; then
  PROBE_RAW_ARCH=$(uname -m 2>/dev/null || true)
  case "$PROBE_RAW_ARCH" in
    x86_64) ARCH="x64" ;;
    # Linux/OpenWrt 的 uname -m 对 arm64 CPU 报的是 "aarch64";这里额外接受
    # Darwin(macOS)用的字面量 "arm64",只是为了让 --probe 能在开发机/CI 上直接
    # 跑通验证(见本次改动的验收要求)——真实 OpenWrt 设备的 uname -m 从不会
    # 报 "arm64"。不影响 map_arch()(下方主流程仍然只认 aarch64)。
    aarch64|arm64) ARCH="arm64" ;;
    *)
      echo "fail 不支持的 CPU 架构:${PROBE_RAW_ARCH:-未知}"
      exit 0
      ;;
  esac

  if command -v curl >/dev/null 2>&1; then
    DOWNLOADER="curl"
  elif command -v wget >/dev/null 2>&1; then
    DOWNLOADER="wget"
  else
    echo "fail 系统缺少 curl 与 wget"
    exit 0
  fi

  ASSET="open-box-linux-${ARCH}.tar.gz"
  ASSET_URL="https://github.com/$REPO/releases/latest/download/$ASSET"
  SHA_URL="$ASSET_URL.sha256"

  TMP_DL=$(make_tmp_dir "${TMPDIR:-/tmp}/open-box-probe") || {
    echo "fail 无法创建临时目录"
    exit 0
  }
  trap 'safe_rm_rf "$TMP_DL"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  PROBE_START_MS=$(now_ms)
  # 探测沿用已运行内核的下载入口；只读 status / socket，不启动服务或刷新 DNS。
  _probe_svc=$(openbox_core_service)
  if [ -n "$_probe_svc" ] && "$_probe_svc" status 2>/dev/null | grep -q running; then
    if ! openbox_fetch_proxy_ready; then
      echo "fail 内核下载入口尚未就绪，请稍后重试"
      exit 0
    fi
    OPENBOX_FETCH_PROXY="http://127.0.0.1:7891"
    OPENBOX_FETCH_NO_PROXY="localhost,127.0.0.1,::1"
  fi
  if probe_mirror_prefix "$PROBE_CHANNEL"; then
    echo "ok $(($(now_ms) - PROBE_START_MS))"
  else
    echo "fail 探测失败(连接失败、超时,或返回内容不是预期的校验文件)"
  fi
  exit 0
fi

# ---------- --cancel:请求取消一次正在运行的更新(协作式,不发任何信号) ----------
# 这个分支本身不 kill 任何进程,只读状态文件判断该说哪句话、要不要创建取消标志:
# 真正杀掉下载子进程、清理临时/暂存目录的动作,全部由正在运行的那个 update.sh
# worker 自己在下一次检查点发现标志后完成(见 check_cancel_and_abort() 与
# download_with_progress() 的说明)。
#
# 固定往 stdout 打印这三个词之一并以 exit 0 结束(与 --probe 的 ok/fail 一样不用
# 退出码区分,只看 stdout 第一个词):
#   requested  —— 当前处于可安全取消的阶段(starting/probing/downloading/
#                 verifying/extracting),已写入取消标志
#   committing —— 已进入停服务/换文件阶段,取消标志不再被检查,原样拒绝
#   none       —— 没有检测到正在运行的更新:状态文件缺失、记录的 PID 已不在,
#                 或者上一次更新已经跑完/失败/被取消过(阶段是 done/failed/
#                 cancelled/无法识别)
#
# 同样不需要 root/OpenWrt/已有安装,不走自迁移逻辑(见文件头自迁移小节的预扫描)。
if [ "$CANCEL_MODE" = "1" ]; then
  if [ ! -r "$STATUS_PATH" ]; then
    echo "none"
    exit 0
  fi
  _c_stage=$(status_field stage) || _c_stage=""
  case "$_c_stage" in
    committing)
      echo "committing"
      exit 0
      ;;
    starting|probing|downloading|verifying|extracting)
      _c_pid=$(status_field pid) || _c_pid=""
      # 状态文件里记录了 PID 却已经不在了:说明那次更新是崩溃退出的(断电、
      # OOM-kill),不是真的还在跑,不应该假装"已请求取消"糊弄用户——如实报告
      # 没有更新在运行。PID 字段本身为空(--detach 派发进程同步预写、子进程还
      # 没来得及补上完整状态)时无法判断存活与否,按"可能还在跑"处理,不误报。
      if [ -n "$_c_pid" ] && ! kill -0 "$_c_pid" 2>/dev/null; then
        echo "none"
        exit 0
      fi
      : > "$CANCEL_FLAG" 2>/dev/null || die "无法写入取消标记:$CANCEL_FLAG"
      echo "requested"
      exit 0
      ;;
    *)
      echo "none"
      exit 0
      ;;
  esac
fi

# 先写私有文件，再用一个硬链接原子发布 PID。空目录（旧脚本中断）
# 没有持锁人。竞争者无权写状态，也不能递归删除别人刚取得的锁。
UPDATE_LOCK="${UPDATE_RUNTIME_DIR:-$UPDATE_STATE_DIR}/openbox-update.status.lock"
release_update_lock() {
  if [ "$(cat "$UPDATE_LOCK/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$UPDATE_LOCK/pid" 2>/dev/null || true
  fi
  rm -f "$UPDATE_LOCK/.pid.$$" 2>/dev/null || true
  rmdir "$UPDATE_LOCK" 2>/dev/null || true
  # 通过 exec 从尚未迁移到 /run 的旧脚本接力，旧锁也属于当前 PID。
  if [ -n "${UPDATE_RUNTIME_DIR:-}" ] && [ "$UPDATE_STATE_DIR" != "$UPDATE_RUNTIME_DIR" ] &&
     [ "$(cat "$STATUS_PATH.lock/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$STATUS_PATH.lock/pid" 2>/dev/null || true
    rmdir "$STATUS_PATH.lock" 2>/dev/null || true
  fi
  STATUS_PID=""
}
claim_update_lock() {
  if [ -n "${UPDATE_RUNTIME_DIR:-}" ]; then
    (umask 077; mkdir -p "$UPDATE_RUNTIME_DIR") || die "无法创建 systemd 更新状态目录。"
    if [ "$UPDATE_STATE_DIR" != "$UPDATE_RUNTIME_DIR" ]; then
      _legacy_pid=$(cat "$STATUS_PATH.lock/pid" 2>/dev/null || true)
      case "$_legacy_pid" in
        ""|*[!0-9]*|0|"$$"|"${OPENBOX_DISPATCH_OWNER:-}") ;;
        *) if kill -0 "$_legacy_pid" 2>/dev/null; then die "已有旧版更新在进行中(pid $_legacy_pid)。"; fi ;;
      esac
    fi
  fi
  _candidate="$UPDATE_LOCK/.pid.$$"
  if [ "${OPENBOX_UPDATE_SYSTEMD_HANDOFF:-0}" = 1 ]; then
    unset OPENBOX_UPDATE_SYSTEMD_HANDOFF
    # systemd 的子服务与派发进程同时存活。只接手本次派发的锁，
    # 以原子替换避免两次更新在释放/重取锁之间相互覆盖。
    [ -n "${OPENBOX_DISPATCH_OWNER:-}" ] &&
      [ "$(cat "$UPDATE_LOCK/pid" 2>/dev/null || true)" = "$OPENBOX_DISPATCH_OWNER" ] &&
      printf '%s\n' "$$" > "$_candidate" && mv -f "$_candidate" "$UPDATE_LOCK/pid" ||
      die "无法接手本次更新锁。"
    return 0
  fi
  for _try in 1 2 3; do
    mkdir -p "$UPDATE_LOCK" 2>/dev/null || break
    printf '%s\n' "$$" > "$_candidate" 2>/dev/null || continue
    if ln "$_candidate" "$UPDATE_LOCK/pid" 2>/dev/null; then
      rm -f "$_candidate"
      return 0
    fi
    _owner=$(cat "$UPDATE_LOCK/pid" 2>/dev/null) || continue
    case "$_owner" in
      "$$") rm -f "$_candidate"; return 0 ;; # exec 接力，进程不变
      ""|*[!0-9]*|0) _owner= ;;
      *)
        if kill -0 "$_owner" 2>/dev/null; then
          if [ "$_owner" = "${OPENBOX_DISPATCH_OWNER:-}" ]; then sleep 1; continue; fi
          die "已有一次更新在进行中(pid $_owner),请等它结束或先取消。"
        fi ;;
    esac
    # 同一个过期 PID 只允许一个竞争者处理，取得清理权后再核对一次。
    _reap="$UPDATE_LOCK/reap.${_owner:-empty}"
    if ln "$_candidate" "$_reap" 2>/dev/null; then
      if _current=$(cat "$UPDATE_LOCK/pid" 2>/dev/null); then
        case "$_current" in ""|*[!0-9]*|0) _current= ;; esac
        if [ "$_current" = "$_owner" ]; then rm -f "$UPDATE_LOCK/pid"; fi
      fi
      rm -f "$_reap"
    else
      _reaper=$(cat "$_reap" 2>/dev/null || true)
      if [ -n "$_reaper" ] && ! kill -0 "$_reaper" 2>/dev/null; then rm -f "$_reap"; fi
    fi
  done
  die "无法取得更新锁 ${UPDATE_LOCK}。"
}

# PID 1 在自己的挂载命名空间中启动服务。调用者可能在私有 /tmp 中，
# 路径也可能是相对路径，先把正在执行的脚本复制到双方可见的运行目录。
dispatch_systemd_update() {
  _sd_worker=$(mktemp "$UPDATE_RUNTIME_DIR/worker.XXXXXXXX") || return 1
  cat "$0" > "$_sd_worker" || { rm -f "$_sd_worker"; return 1; }
  _sd_refreshed=1
  if [ "${OPENBOX_UPDATE_RELOCATED:-0}" = 1 ]; then _sd_refreshed="${OPENBOX_UPDATE_REFRESHED:-0}"; fi
  set -- --collect --quiet --property=Type=exec --property=WorkingDirectory=/ --description="Open-Box update" \
    "--setenv=PATH=$PATH" "--setenv=OPENBOX_DISPATCH_OWNER=$$" \
    "--setenv=OPENBOX_UPDATE_CHANNEL_OVERRIDE=$CHANNEL_OVERRIDE" "--setenv=OPENBOX_UPDATE_MIRROR_PREFIX=$CLI_MIRROR_PREFIX" \
    "--setenv=OPENBOX_UPDATE_EXPECT=$EXPECT_VERSION" "--setenv=OPENBOX_UPDATE_EXPECTED_SHA256=$EXPECTED_SHA256" \
    --setenv=OPENBOX_UPDATE_DISPATCHED=1 --setenv=OPENBOX_UPDATE_SYSTEMD_HANDOFF=1 \
    --setenv=OPENBOX_UPDATE_RELOCATED=1 "--setenv=OPENBOX_UPDATE_REFRESHED=$_sd_refreshed" \
    "--setenv=OPENBOX_DL_CONNECT_SECS=${OPENBOX_DL_CONNECT_SECS:-15}" "--setenv=OPENBOX_DL_LOW_SECS=${OPENBOX_DL_LOW_SECS:-20}" \
    "--setenv=OPENBOX_DL_MIN_SPEED=${OPENBOX_DL_MIN_SPEED:-30720}" "--setenv=OPENBOX_UPDATE_HEALTH_WAIT=${OPENBOX_UPDATE_HEALTH_WAIT:-90}"
  if [ "$UPDATE_STATE_DIR" = "$UPDATE_RUNTIME_DIR" ]; then
    set -- "$@" --setenv=OPENBOX_UPDATE_RUNTIME_STATE=1
  else
    # 旧单元还在宿主 /tmp 轮询。私有 TMPDIR 和面板沙箱标记不能带给服务。
    set -- "$@" "--setenv=TMPDIR=$UPDATE_STATE_DIR"
  fi
  case "${OPENBOX_TMPDIR:-}" in
    /tmp|/tmp/*|/var/tmp|/var/tmp/*) ;;
    /*) set -- "$@" "--setenv=OPENBOX_TMPDIR=$OPENBOX_TMPDIR" ;;
  esac
  # 不用 --wait。systemd-run 只等启动，worker 会在进入预检时接管锁。
  if systemd-run "$@" /bin/sh -c 'exec /bin/sh "$1" >"$2" 2>&1 </dev/null' sh "$_sd_worker" "$UPDATE_LOG"; then
    _sd_wait=0
    while [ "$(cat "$UPDATE_LOCK/pid" 2>/dev/null || true)" = "$$" ] && [ "$_sd_wait" -lt 50 ]; do
      sleep 0.1
      _sd_wait=$((_sd_wait + 1))
    done
  fi
  # 快速完成的 worker 可能已经写完终态并释放锁，不得再覆盖其日志或状态。
  [ "$(cat "$UPDATE_LOCK/pid" 2>/dev/null || true)" = "$$" ] || return 0
  rm -f "$_sd_worker"
  return 1
}

# ---------- --detach:派生后台子进程,自己立即返回 ----------
# LuCI 一键升级通过 rpcd 的 fs.exec 调用本脚本;fs.exec 是同步等待且有超时的,
# 升级却要下载约 106MB,同步跑必然中途被杀。所以 --detach 分支只做一件事:再拉起
# 一份自己(不带 --detach,避免无限递归),输出重定向到日志文件,然后立刻退出——
# fs.exec 几乎瞬间就能返回,真正的下载/替换在后台独立进程里进行,LuCI 页面转而
# 轮询 meta.json 的版本号与这份日志。原有的 --direct/--mirror 选择通过环境变量
# (OPENBOX_UPDATE_CHANNEL_OVERRIDE/OPENBOX_UPDATE_MIRROR_PREFIX,见下方真正派生
# 子进程的那一行)带给子进程,不再通过命令行参数——子进程重新解析参数时会先从
# 环境变量把它们读回来(见上方参数初始化处的说明)。
#
# 优先用 setsid 让后台进程彻底脱离当前会话/控制终端。部分 OpenWrt 固件没有
# 单独的 setsid 链接,但 BusyBox 仍然编译了 setsid applet,所以两种入口都要探测。
# 极简固件连 applet 也没有时,退回双重后台派发:忽略 HUP/INT/TERM,关闭标准输入输出,
# 并让第二层子进程在派发脚本退出后继续运行;有 nohup 再套一层,连 nohup 都没有的固件
# (#406)直接起。这样不会因为 rpcd 的 fs.exec 请求结束而在下载中途直接失败;状态文件
# 仍由真正的 worker 写入,页面继续按原逻辑轮询。
UPDATE_LOG="$UPDATE_STATE_DIR/openbox-update.log"
if [ "$DETACH" = "1" ]; then
  trap release_update_lock EXIT
  claim_update_lock
  export OPENBOX_DISPATCH_OWNER=$$
  # 先在派发进程里同步截断日志,而不是指望子进程的重定向去截断:fs.exec 一返回,
  # LuCI 就可能立刻开始轮询日志,子进程真正被调度、打开重定向目标之间存在极小的
  # 时间窗口,截断动作若晚了,轮询有概率读到上一次运行残留的旧日志内容
  # (可能误命中"错误:"或"无需升级"的匹配)。状态文件同理:同步预写一行
  # "stage=starting"(还没有 pid,子进程调度起来后会自己补上完整记录),避免
  # LuCI 轮询到的是上一次更新遗留的 done/failed/cancelled 状态;顺带清掉可能
  # 残留的取消标志,防止新这次更新一启动就被上一次的取消请求误伤。
  # 已有一个活着的 worker 在跑就不再派第二个:两个 worker 会互删暂存目录、互写状态文件
  _live_pid=$(sed -n 's/^pid=\([0-9][0-9]*\)$/\1/p' "$STATUS_PATH" 2>/dev/null | head -n 1)
  _live_stage=$(sed -n 's/^stage=//p' "$STATUS_PATH" 2>/dev/null | head -n 1)
  if [ -n "$_live_pid" ] && kill -0 "$_live_pid" 2>/dev/null; then
    case "$_live_stage" in
      done|failed|cancelled|"") ;;
      *) die "已有一次更新在进行中(pid $_live_pid,阶段 $_live_stage),请等它结束或先取消。" ;;
    esac
  fi
  : > "$UPDATE_LOG" 2>/dev/null || true
  { echo "stage=starting"; } > "$STATUS_PATH" 2>/dev/null || true
  rm -f "$CANCEL_FLAG" 2>/dev/null || true
  # OpenWrt 同理(#375):procd 把每个服务实例放进自己的 cgroup(/sys/fs/cgroup/services/<服务>/<实例>),从面板
  # 发起时派发进程和 worker 都在面板那一组里。2026-09 下旬起的 procd(OpenWrt SNAPSHOT;instance_free →
  # instance_remove_cgroup)停服务时先把组里剩下的进程全杀掉再删目录,下面「停止服务」停面板时 worker、正在跑的
  # 「停内核」和它触发的 dnsmasq 重启一起没了:停在 committing、面板停着、内核还在跑。派生 worker 之前先把派发
  # 进程挪进根 cgroup(cgroup v2 的根不受「内部进程」限制),worker 跟着就不在面板那一组了。挪不动就照旧派发
  # (老 procd 停服务只删空目录、不杀组里的进程,照样能升)
  if [ -r /etc/openwrt_release ] && grep -q '^0::/services/' /proc/self/cgroup 2>/dev/null \
    && [ -w /sys/fs/cgroup/cgroup.procs ]; then
    echo $$ > /sys/fs/cgroup/cgroup.procs 2>/dev/null \
      || warn "没能把升级进程挪出 $(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null),较新的 procd 停面板时可能把它一起结束;遇到请 SSH 登录后运行 open-box update"
  fi
  if [ -n "$UPDATE_RUNTIME_DIR" ] && command -v systemd-run >/dev/null 2>&1; then
    _sd_failed=0
    dispatch_systemd_update || _sd_failed=1
    # 只删除本次 exec 自迁移产生的临时副本，原始安装脚本始终保留。
    case "$0" in */.openbox-update."$$".sh) rm -f -- "$0" ;; esac
    if [ "$_sd_failed" = 1 ]; then
      STATUS_PID=$$
      die "无法在独立 systemd 服务中启动升级，请 SSH 登录后运行 open-box update。"
    fi
  elif [ "${OPENBOX_PANEL_SANDBOXED:-}" = 1 ] ||
       { [ ! -r /etc/openwrt_release ] && grep -q 'openbox-panel\.service' /proc/self/cgroup 2>/dev/null; }; then
    STATUS_PID=$$
    die "独立 systemd 服务不可用，在面板里升级会在停面板时被一起结束。请 SSH 登录后运行 open-box update。"
  elif command -v setsid >/dev/null 2>&1; then
    # 套一层子壳 ( … & ):worker 直接挂在派发进程底下时,rpcd 的 fs.exec 一直不回话,LuCI 那条请求只能等到超时
    # (GitHub #469 查清的,open-box 命令行 cmd_start_detach 有说明);套上以后派发完立刻返回
    ( OPENBOX_UPDATE_CHANNEL_OVERRIDE="$CHANNEL_OVERRIDE" OPENBOX_UPDATE_MIRROR_PREFIX="$CLI_MIRROR_PREFIX" OPENBOX_UPDATE_EXPECT="$EXPECT_VERSION" OPENBOX_UPDATE_EXPECTED_SHA256="$EXPECTED_SHA256" OPENBOX_UPDATE_DISPATCHED=1 \
      setsid sh "$0" >"$UPDATE_LOG" 2>&1 </dev/null & )
  elif command -v busybox >/dev/null 2>&1 && busybox setsid true >/dev/null 2>&1; then
    # BusyBox 常见的编译方式是保留 applet、但不创建 /usr/bin/setsid 链接。
    ( OPENBOX_UPDATE_CHANNEL_OVERRIDE="$CHANNEL_OVERRIDE" OPENBOX_UPDATE_MIRROR_PREFIX="$CLI_MIRROR_PREFIX" OPENBOX_UPDATE_EXPECT="$EXPECT_VERSION" OPENBOX_UPDATE_EXPECTED_SHA256="$EXPECTED_SHA256" OPENBOX_UPDATE_DISPATCHED=1 \
      busybox setsid sh "$0" >"$UPDATE_LOG" 2>&1 </dev/null & )
  else
    # 没有 setsid 的极简固件:双重 fork,避免把 worker 留在 fs.exec 的前台会话里。两层 subshell 都忽略
    # HUP/INT/TERM(忽略状态一直继承到 worker)、关闭输出后立即返回。有 nohup 就再套一层;连 nohup 都没有的
    # 固件(#406:面板里升级报「nohup: not found」,worker 根本没派发出去)直接起 sh,上面的忽略已经够用
    _ob_nohup=""
    if command -v nohup >/dev/null 2>&1; then _ob_nohup="nohup"; fi
    info "本机未提供 setsid,改用双重后台派发升级任务。"
    (
      trap '' HUP INT TERM
      (
        trap '' HUP INT TERM
        # shellcheck disable=SC2086
        OPENBOX_UPDATE_CHANNEL_OVERRIDE="$CHANNEL_OVERRIDE" OPENBOX_UPDATE_MIRROR_PREFIX="$CLI_MIRROR_PREFIX" OPENBOX_UPDATE_EXPECT="$EXPECT_VERSION" OPENBOX_UPDATE_EXPECTED_SHA256="$EXPECTED_SHA256" OPENBOX_UPDATE_DISPATCHED=1 \
          $_ob_nohup sh "$0" >"$UPDATE_LOG" 2>&1 </dev/null &
      ) >/dev/null 2>&1 &
    ) >/dev/null 2>&1 &
  fi
  info "升级已在后台启动,日志:$UPDATE_LOG"
  exit 0
fi

# ---------- 预检 ----------
check_root() {
  [ "$(id -u)" = "0" ] || die "请以 root 身份运行本脚本。"
}

# 跑在哪种系统上。OpenWrt(procd / uci / LuCI)是原生形态;Debian / Ubuntu(systemd)2026-09 起也能装:
# 服务由 systemd 管(debian/systemd/*.service),面板用 debian/bin/ 下的 systemctl 包装脚本代替 /etc/init.d,
# 没有 LuCI、没有 dnsmasq 分流、防火墙自理(README 有说明)。两种都不是就拒绝。
PLATFORM=""
detect_platform() {
  if [ -r /etc/openwrt_release ]; then
    PLATFORM="openwrt"
    CORE_SVC=/etc/init.d/openbox
    PANEL_SVC=/etc/init.d/openbox-panel
    CLI_LINK=/usr/bin/open-box
    INITD_DIR="${OPENBOX_INITD_DIR:-/etc/init.d}"
    INITD_SUFFIX=""
  elif [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    PLATFORM="systemd"
    CORE_SVC="$INSTALL_ROOT/debian/bin/openbox-ctl"
    PANEL_SVC="$INSTALL_ROOT/debian/bin/openbox-panel-ctl"
    CLI_LINK=/usr/local/bin/open-box
    INITD_DIR="${OPENBOX_INITD_DIR:-/etc/systemd/system}"
    INITD_SUFFIX=".service"
  else
    die "未检测到 OpenWrt(缺少 /etc/openwrt_release),也不是 systemd 系统。Open-Box 支持 OpenWrt 路由器和 Debian / Ubuntu(systemd)。"
  fi
}

# 持久化升级事务恢复（防止换组件途中强杀/断电后重试误删唯一 .old 或命中同版本分支提前退出）
UPGRADE_TX="$INSTALL_ROOT/.update-tx"
UPGRADE_DB_FILES="openbox.sqlite openbox.sqlite-wal openbox.sqlite-shm openbox.sqlite-journal"
# 备份与恢复都先写同目录临时文件。短写不能损坏已有的可用副本。
copy_upgrade_file() {
  _cu_dir=$(make_tmp_dir "$2.tmp") || return 1
  ACTIVE_COPY_TMP_DIR="$_cu_dir"
  _cu_ok=1
  if cp -p "$1" "$_cu_dir/file" && mv -f "$_cu_dir/file" "$2"; then
    _cu_ok=0
  else
    rm -f "$_cu_dir/file" 2>/dev/null || true
  fi
  rmdir "$_cu_dir" 2>/dev/null || true
  ACTIVE_COPY_TMP_DIR=""
  return "$_cu_ok"
}
# 旧面板已停止。只备份 SQLite 的固定文件集，记录原本不存在的边车文件，
# 避免回退时用新版留下的 WAL 重放到旧数据库。其他用户数据始终留在原位。
snapshot_upgrade_database() {
  _db_backup="$UPGRADE_TX/data-backup"
  (umask 077; mkdir "$_db_backup") || return 1
  for _db_name in $UPGRADE_DB_FILES; do
    _db_src="$INSTALL_ROOT/data/$_db_name"
    [ ! -L "$_db_src" ] || return 1
    _db_hash=absent
    if [ -e "$_db_src" ]; then
      [ -f "$_db_src" ] || return 1
      copy_upgrade_file "$_db_src" "$_db_backup/$_db_name" || return 1
      chmod 600 "$_db_backup/$_db_name" || return 1
      _db_hash=$(openbox_sha256 "$_db_backup/$_db_name") || return 1
      [ "${#_db_hash}" = 64 ] && [ "$_db_hash" = "$(openbox_sha256 "$_db_src")" ] || return 1
    fi
    printf '%s %s\n' "$_db_name" "$_db_hash" >> "$UPGRADE_TX/sqlite-snapshot" || return 1
  done
}

restore_upgrade_database() {
  _db_backup="$UPGRADE_TX/data-backup"
  # 先验证整份快照，再替换任何文件。恢复过程中断时保留快照，下一次可重新执行。
  for _db_name in $UPGRADE_DB_FILES; do
    _db_dst="$INSTALL_ROOT/data/$_db_name"
    [ ! -L "$_db_dst" ] && { [ ! -e "$_db_dst" ] || [ -f "$_db_dst" ]; } || return 1
    _db_hash=$(awk -v name="$_db_name" '$1 == name { print $2 }' "$UPGRADE_TX/sqlite-snapshot") || return 1
    _db_src="$_db_backup/$_db_name"
    [ ! -L "$_db_src" ] || return 1
    if [ "$_db_hash" = absent ]; then
      [ ! -e "$_db_src" ] || return 1
    else
      [ "${#_db_hash}" = 64 ] && [ -f "$_db_src" ] && [ "$(openbox_sha256 "$_db_src")" = "$_db_hash" ] || return 1
    fi
  done
  (umask 077; mkdir -p "$INSTALL_ROOT/data") || return 1
  for _db_name in $UPGRADE_DB_FILES; do
    _db_dst="$INSTALL_ROOT/data/$_db_name"
    if [ -f "$_db_backup/$_db_name" ]; then
      # 组件交换失败时原数据库通常未变，省掉再次占用一整份数据库空间。
      cmp -s "$_db_backup/$_db_name" "$_db_dst" 2>/dev/null || copy_upgrade_file "$_db_backup/$_db_name" "$_db_dst" || return 1
      _db_hash=$(awk -v name="$_db_name" '$1 == name { print $2 }' "$UPGRADE_TX/sqlite-snapshot") || return 1
      [ "$(openbox_sha256 "$_db_dst")" = "$_db_hash" ] || return 1
    else
      rm -f "$_db_dst" || return 1
      [ ! -e "$_db_dst" ] || return 1
    fi
  done
}

write_upgrade_tx_state() {
  mkdir -p "$UPGRADE_TX" || return 1
  printf '%s\n' "$1" > "$UPGRADE_TX/state.tmp" && mv "$UPGRADE_TX/state.tmp" "$UPGRADE_TX/state"
}
recover_interrupted_upgrade() {
  # 快照与待重启标记分开存放。服务可能已接受新写入后才报告启动失败，
  # 下一次只能补启动服务，不能再用旧快照覆盖用户数据。
  _rec_restart="$INSTALL_ROOT/.update-restart-panel"
  start_recovered_panel() {
    [ -f "$_rec_restart" ] || return 0
    if [ "${PLATFORM:-}" = systemd ]; then
      systemctl is-active --quiet openbox-panel >/dev/null 2>&1 ||
        systemctl start openbox-panel >/dev/null 2>&1 || die "已恢复旧文件，但原面板启动失败，请检查服务后重试。"
    else
      [ -x "${PANEL_SVC:-}" ] || die "已恢复旧文件，但原面板启动脚本不存在。"
      "$PANEL_SVC" status 2>/dev/null | grep -qx running ||
        "$PANEL_SVC" start >/dev/null 2>&1 || die "已恢复旧文件，但原面板启动失败，请检查服务后重试。"
    fi
    rm -f "$_rec_restart" || die "无法清除恢复后的面板启动标记。"
  }
  _tx_comps="${UPDATE_COMPONENTS:-node panel bin openwrt debian}"
  _need_recover=0
  if [ -f "$UPGRADE_TX/state" ]; then
    _need_recover=1
    if [ -r "$UPGRADE_TX/components" ]; then
      _saved_comps=$(cat "$UPGRADE_TX/components" 2>/dev/null || true)
      [ -n "$_saved_comps" ] && _tx_comps="$_saved_comps"
    fi
  else
    _is_go_install=0
    [ -x "$INSTALL_ROOT/bin/openbox-panel" ] && [ -s "$INSTALL_ROOT/meta.json" ] && _is_go_install=1
    for _rc in $_tx_comps; do
      # Node -> 纯 Go 升级已提交(.update-tx 已删)后、清理 node.old 前断电:
      # 纯 Go 安装不再有 node/ 目录，不能将已退役的 node.old 误判为孤儿回滚，否则会把新版本误回退到旧 Node。
      if [ "$_rc" = "node" ] && [ "$_is_go_install" = "1" ]; then
        continue
      fi
      if [ -e "$INSTALL_ROOT/$_rc.old" ] && [ ! -e "$INSTALL_ROOT/$_rc" ]; then
        _need_recover=1
        break
      fi
    done
    if [ "$_need_recover" = "0" ] && [ "$_is_go_install" = "1" ] && [ -e "$INSTALL_ROOT/node.old" ] && [ ! -e "$INSTALL_ROOT/node" ]; then
      safe_rm_rf "$INSTALL_ROOT/node.old" || true
    fi
  fi
  if [ "$_need_recover" != "1" ]; then
    # 备份尚未发布 state 或提交后清理被打断，不能留存已不再需要的密码与会话快照。
    if [ -d "$UPGRADE_TX/data-backup" ] || [ -f "$UPGRADE_TX/sqlite-snapshot" ] ||
       { [ -f "$_rec_restart" ] && [ -d "$UPGRADE_TX" ]; }; then
      safe_rm_rf "$UPGRADE_TX" || die "无法清理未使用的升级快照。"
    fi
    start_recovered_panel
    return 0
  fi

  _tx_state=$(cat "$UPGRADE_TX/state" 2>/dev/null || echo "orphan-old")
  warn "检测到上次升级在阶段 ${_tx_state} 意外中断，先恢复旧版本组件再继续..."

  # 恢复组件前先停掉可能仍在运行的面板进程(如 verifying 阶段新面板已启动但未通过健康检查就被强杀)，
  # 避免替换正在运行的二进制或端口冲突；恢复完成后若原本在跑再拉起。
  _rec_panel_was_up=0
  # 恢复本身也可能中断（包括启动旧面板失败），保留原来需要拉起面板的记录。
  [ ! -f "$UPGRADE_TX/restart-panel" ] && [ ! -f "$_rec_restart" ] || _rec_panel_was_up=1
  if [ "${PLATFORM:-}" = "systemd" ]; then
    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet openbox-panel 2>/dev/null; then
      _rec_panel_was_up=1
      [ ! -f "$UPGRADE_TX/state" ] || printf '1\n' > "$UPGRADE_TX/restart-panel" || die "无法记录恢复后的面板启动状态，未替换文件。"
      systemctl stop openbox-panel >/dev/null 2>&1 || die "恢复中断升级时面板停止失败，已保留现场与 .old 备份。"
      _rec_w=0
      while systemctl is-active --quiet openbox-panel 2>/dev/null; do
        [ "$_rec_w" -lt 10 ] || die "恢复中断升级时面板未停止，已保留现场与 .old 备份。"
        sleep 1
        _rec_w=$((_rec_w + 1))
      done
    fi
  elif [ -n "${PANEL_SVC:-}" ] && [ -x "${PANEL_SVC:-}" ]; then
    if "$PANEL_SVC" status 2>/dev/null | grep -qx running; then
      _rec_panel_was_up=1
      [ ! -f "$UPGRADE_TX/state" ] || printf '1\n' > "$UPGRADE_TX/restart-panel" || die "无法记录恢复后的面板启动状态，未替换文件。"
      "$PANEL_SVC" stop >/dev/null 2>&1 || die "恢复中断升级时面板停止失败，已保留现场与 .old 备份。"
      _rec_w=0
      while "$PANEL_SVC" status 2>/dev/null | grep -qx running; do
        [ "$_rec_w" -lt 10 ] || die "恢复中断升级时面板未停止，已保留现场与 .old 备份。"
        sleep 1
        _rec_w=$((_rec_w + 1))
      done
    fi
  fi

  _rec_failed=""
  _tx_new_only=""
  [ -r "$UPGRADE_TX/new_only" ] && _tx_new_only=$(tr '\n' ' ' < "$UPGRADE_TX/new_only" 2>/dev/null || true)

  for _rc in $_tx_comps; do
    if [ -e "$INSTALL_ROOT/$_rc.old" ]; then
      if [ -e "$INSTALL_ROOT/$_rc" ]; then
        safe_rm_rf "$INSTALL_ROOT/$_rc" || { _rec_failed="$_rec_failed $_rc"; continue; }
      fi
      mv "$INSTALL_ROOT/$_rc.old" "$INSTALL_ROOT/$_rc" || _rec_failed="$_rec_failed $_rc"
    elif [ -f "$UPGRADE_TX/state" ]; then
      # 仅清理升级前原本不存在的纯新增组件(new_only)，绝不删除原本有 .old 备份且可能刚恢复完成的旧组件
      case " $_tx_new_only " in
        *" $_rc "*)
          [ -e "$INSTALL_ROOT/$_rc" ] && { safe_rm_rf "$INSTALL_ROOT/$_rc" || _rec_failed="$_rec_failed $_rc"; }
          ;;
      esac
    fi
  done

  if [ -f "$UPGRADE_TX/state" ] && [ -d "$UPGRADE_TX/initd-backup" ]; then
    for _rb in openbox openbox-panel; do
      if [ -e "$UPGRADE_TX/initd-backup/$_rb" ]; then
        copy_upgrade_file "$UPGRADE_TX/initd-backup/$_rb" "$INITD_DIR/$_rb$INITD_SUFFIX" || _rec_failed="$_rec_failed initd:$_rb"
      fi
    done
    if [ -n "$INITD_SUFFIX" ]; then
      systemctl daemon-reload >/dev/null 2>&1 || _rec_failed="$_rec_failed systemd"
    fi
    if [ -e "$UPGRADE_TX/initd-backup/meta.json" ]; then
      copy_upgrade_file "$UPGRADE_TX/initd-backup/meta.json" "$INSTALL_ROOT/meta.json" || _rec_failed="$_rec_failed meta.json"
    fi
    for _rb in update.sh uninstall.sh; do
      if [ -e "$UPGRADE_TX/initd-backup/$_rb" ]; then
        copy_upgrade_file "$UPGRADE_TX/initd-backup/$_rb" "$INSTALL_ROOT/$_rb" || _rec_failed="$_rec_failed $_rb"
      fi
    done
  fi

  if [ -f "$UPGRADE_TX/state" ] && { [ -d "$UPGRADE_TX/data-backup" ] || [ -f "$UPGRADE_TX/sqlite-snapshot" ]; }; then
    restore_upgrade_database || _rec_failed="$_rec_failed SQLite"
  fi
  if [ -n "$_rec_failed" ]; then
    die "恢复上次中断的升级失败(未恢复:$_rec_failed)，已保留现场与 .old 备份，未继续替换。请手工检查 $INSTALL_ROOT 后重试。"
  fi
  if [ "$_rec_panel_was_up" = "1" ]; then
    touch "$_rec_restart" || die "无法记录待启动的旧面板，已保留恢复事务。"
  fi
  rm -f "$UPGRADE_TX/state" || die "无法结束已恢复的升级事务。"
  if [ -d "$UPGRADE_TX" ]; then
    safe_rm_rf "$UPGRADE_TX" || die "无法清理已恢复的升级快照，尚未启动面板。"
  fi
  start_recovered_panel
  info "已将上次中断的升级完整恢复到升级前状态，继续检查升级..."
}

check_installed() {
  if [ ! -d "$INSTALL_ROOT" ] || [ ! -f "$INSTALL_ROOT/meta.json" ]; then
    # 同上:给能直接照抄的命令,别只说"请使用 install.sh"
    die "未检测到现有 Open-Box 安装($INSTALL_ROOT)。首次安装请复制下面这条命令运行:
  curl -fsSL https://raw.githubusercontent.com/liandu2024/Open-Box/main/scripts/install.sh | sh
无法直连时，请从可信设备取得并核实 install.sh，复制到当前目录后运行:
  sh install.sh --mirror
"
  fi
}

map_arch() {
  RAW_ARCH=$(uname -m 2>/dev/null || true)
  case "$RAW_ARCH" in
    x86_64) ARCH="x64" ;;
    aarch64) ARCH="arm64" ;;
    *) die "不支持的 CPU 架构:${RAW_ARCH:-未知}。" ;;
  esac
}

# 崩溃中断的升级(断电、OOM-kill——512MB 机器上是真实场景)会跳过下方的 EXIT/INT/
# TERM trap,留下 "$INSTALL_ROOT/.update-stage.$$" 这个约 200MB 的暂存目录。目录名
# 以点开头,uninstall.sh 保留 data 时用的 "$INSTALL_ROOT"/* 通配符不会匹配到它
# (POSIX 通配符默认不匹配点开头的文件名),下一次 update.sh 又会用一个新的 $$,
# 于是永远没人清理,直到存储预检开始莫名其妙地失败。本脚本同一时刻只应有一个实例
# 在跑(单实例假设已在别处成立),所以把所有匹配到的暂存目录都清掉是安全的——
# 放在存储预检之前,这样回收出来的空间会计入这次的可用空间判断。
cleanup_stale_stage_dirs() {
  for d in "$INSTALL_ROOT"/.update-stage.*; do
    [ -e "$d" ] || continue
    safe_rm_rf "$d"
  done
  # 下载目录 .open-box-update.XXXXXX(约 100MB)和自迁移的脚本副本 .openbox-update.<pid>.sh 现在也在
  # 持久化分区里(TMP_PARENT 默认 /opt),断电 / OOM 之后同样没人收——这里一并清掉。
  # 正在跑的这一份脚本副本($0)和它所在目录不能动:sh 是边读边执行的。
  _self=$(cd -- "$(dirname -- "$0")" 2>/dev/null && pwd -P)/$(basename -- "$0")
  [ -n "$TMP_PARENT" ] || return 0
  for d in "$TMP_PARENT"/.open-box-update.* "$TMP_PARENT"/.openbox-update.*.sh; do
    [ -e "$d" ] || continue
    # 两边都按物理路径比(TMP_PARENT 可能是符号链接,比如 /tmp -> /private/tmp)
    _dp=$(cd -- "$(dirname -- "$d")" 2>/dev/null && pwd -P)/$(basename -- "$d")
    case "$_self" in
      "$d"|"$d"/*|"$_dp"|"$_dp"/*) continue ;;
    esac
    safe_rm_rf "$d"
  done
}

# 找到给定路径所在(或将会所在)的文件系统,供 df 检测可用空间——沿路径向上找到
# 第一个已存在的祖先目录(很多路径在检测时可能还不存在,比如 /tmp 下的子目录)。
free_space_kb_for() {
  dir="$1"
  while [ ! -d "$dir" ] && [ "$dir" != "/" ]; do
    dir=$(dirname -- "$dir")
  done
  [ -d "$dir" ] || dir="/"
  df -Pk "$dir" 2>/dev/null | awk 'END { print $4 }'
}

check_storage() {
  kb=$(free_space_kb_for "$INSTALL_ROOT")
  case "$kb" in
    ''|*[!0-9]*) die "无法检测可用存储空间(df 命令输出异常)。" ;;
  esac
  # 提前检查快照与回退时最大单文件的临时空间，避免换完程序才发现数据库无法还原。
  _db_kb=0
  _largest_kb=0
  for _db_name in $UPGRADE_DB_FILES; do
    _db_size=$(openbox_file_size "$INSTALL_ROOT/data/$_db_name")
    _file_kb=$(( (_db_size + 1023) / 1024 ))
    _db_kb=$((_db_kb + _file_kb))
    [ "$_file_kb" -le "$_largest_kb" ] || _largest_kb=$_file_kb
  done
  _needed_kb=$((MIN_FREE_KB + _db_kb + _largest_kb))
  if [ "$kb" -lt "$_needed_kb" ]; then
    die "可用存储不足:检测到约 $((kb / 1024))MB,升级和数据库回退至少需要 $(((_needed_kb + 1023) / 1024))MB 可用空间。"
  fi
}

# 临时目录默认在持久化分区,不在这里解包(见 Important 3);仍然值得单独测一下,
# 避免连下载都放不下就走到后面才失败。检测失败时不阻断
# (df 在个别精简系统上可能对某些挂载点报错),只是提前警示,交给后面真正的下载步骤
# 决定成败。
check_tmp_space() {
  # 先把临时目录挑出来:以前这里在 ensure_tmp_parent 之前跑,TMP_PARENT 还是空串,
  # free_space_kb_for "" 量的是当前目录(多半是板载 overlay),/opt 挂着大盘的路由器也被
  # 误报「可用空间不足(约 73MB)」(GitHub #228)。ensure_tmp_parent 幂等,重复调无害
  ensure_tmp_parent
  tmp_base="$TMP_PARENT"
  kb=$(free_space_kb_for "$tmp_base")
  case "$kb" in
    ''|*[!0-9]*)
      warn "无法检测 $tmp_base 可用空间,跳过预检,直接尝试下载。"
      return 0
      ;;
  esac
  if [ "$kb" -lt "$MIN_TMP_DOWNLOAD_KB" ]; then
    die "$tmp_base 可用空间不足(约 $((kb / 1024))MB),下载和暂存升级包可能会失败。请清理 $tmp_base,或设置 OPENBOX_TMPDIR 指向空间更充足的目录后重试。"
  fi
}

# 决定这次升级实际使用的通道:默认全自动模式(auto:直连优先,失败自动轮询内置镜像),
# 不再读取或依赖 data/channel 锁死来源;保留 --direct / --mirror [前缀] 覆盖。
resolve_channel() {
  case "$CHANNEL_OVERRIDE" in
    direct)
      CHANNEL="direct"
      MIRROR_PREFIX=""
      ;;
    mirror)
      CHANNEL="mirror"
      MIRROR_PREFIX="$CLI_MIRROR_PREFIX"
      ;;
    *)
      CHANNEL="auto"
      MIRROR_PREFIX=""
      openbox_init_adopted_source
      ;;
  esac
}

# 自刷新比升级主流程更早，必须先用本机面板校验脚本，不能执行尚未验签的下载内容。
openbox_verify_update_script() (
  [ "$RELEASE_VERIFIER" = panel ] || return 1
  _ovu_current=$(sed -n 's/.*"version" *: *"\([^"]*\)".*/\1/p' "$INSTALL_ROOT/meta.json" 2>/dev/null | head -n 1)
  [ -n "$_ovu_current" ] && _rr_ver_lt "$_ovu_current" "$2" || return 1
  TMP_DL=$(make_tmp_dir "$TMP_PARENT/.open-box-script") || return 1
  trap 'safe_rm_rf "$TMP_DL"' EXIT
  RELEASE_MANIFEST="$TMP_DL/$RELEASE_MANIFEST_NAME"
  RELEASE_TAG="$2"
  fetch_to_file_probe "$1/$RELEASE_MANIFEST_NAME" "$RELEASE_MANIFEST" &&
    fetch_to_file_probe "$1/$RELEASE_MANIFEST_NAME.sig" "$RELEASE_MANIFEST.sig" &&
    openbox_release_asset update.sh "$3"
)

# 装好的旧脚本只负责派发:先取最新 Release 的升级脚本,再由它执行这次升级。放在后台派发之后、
# 真正的 worker 持锁取脚本，exec 后沿用同一 PID。
# --probe / --cancel 已在上面返回;手动下载到安装目录外的脚本也直接执行(发布验收用)。
refresh_update_script() {
  detect_downloader
  ensure_tmp_parent
  resolve_channel
  _fresh="$TMP_PARENT/.openbox-update-fresh.$$.sh"
  trap 'restore_core_if_suspended || true; if [ -n "${UPDATE_LOCK:-}" ]; then release_update_lock; fi; rm -f -- "$_fresh"; if [ "${OPENBOX_UPDATE_RELOCATED:-0}" = "1" ]; then rm -f -- "$0"; fi' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  STATUS_ITEM="script"
  STATUS_ATTEMPTS=""
  write_status starting "" "" "正在获取最新升级脚本"
  _latest_url="https://github.com/$REPO/releases/latest"
  _ready=0
  # 保持现有内核及 DNS 接管；旧入口若已暂停内核，先恢复再获取脚本。
  prepare_core_for_fetch
  _rus_ifs=$IFS
  IFS='
'
  for _rus_line in $(openbox_download_sources "$_latest_url"); do
    IFS=$_rus_ifs
    _source=${_rus_line%% *}
    _latest_src_url=${_rus_line#* }
    rm -f -- "$_fresh"
    STATUS_SOURCE="$_source"
    STATUS_SOURCE_LABEL="$(openbox_short_source_label "$_source")"
    write_status starting "" "" "正在获取最新升级脚本(${STATUS_SOURCE_LABEL})"
    _refresh_tag="$EXPECT_VERSION"
    if [ -z "$_refresh_tag" ] || [ "$ROLLBACK_MODE" = "1" ]; then
      _rus_tag_rc=0
      _refresh_tag=$(_rr_resolve_single "$_latest_src_url") || _rus_tag_rc=$?
      if [ "$_rus_tag_rc" = "60" ]; then
        append_attempt "$STATUS_SOURCE_LABEL" "证书校验失败(60)"
        break
      fi
      if [ -z "$_refresh_tag" ]; then
        append_attempt "$STATUS_SOURCE_LABEL" "获取版本失败"
        IFS='
'
        continue
      fi
    fi
    _url="${_latest_src_url%/releases/latest}/releases/download/$_refresh_tag/update.sh"
    _rus_dl_rc=0
    fetch_to_file_probe "$_url" "$_fresh" 2>/dev/null || _rus_dl_rc=$?
    if [ "$_rus_dl_rc" = "60" ]; then
      append_attempt "$STATUS_SOURCE_LABEL" "证书校验失败(60)"
      break
    fi
    if [ "$_rus_dl_rc" = "0" ] \
      && [ "$(head -n 1 "$_fresh" 2>/dev/null)" = '#!/bin/sh' ] \
      && grep -q '^# Open-Box 升级脚本' "$_fresh" 2>/dev/null \
      && openbox_verify_update_script "${_url%/*}" "$_refresh_tag" "$_fresh" \
      && sh -n "$_fresh" 2>/dev/null; then
      _ready=1
      [ -n "$EXPECT_VERSION" ] || [ "$ROLLBACK_MODE" = "1" ] || EXPECT_VERSION="$_refresh_tag"
      append_attempt "$STATUS_SOURCE_LABEL" "成功"
      break
    fi
    append_attempt "$STATUS_SOURCE_LABEL" "脚本获取或校验失败"
    IFS='
'
  done
  IFS=$_rus_ifs
  if [ "$_ready" != "1" ]; then
    # 取不到最新脚本不能把整次升级卡死:正在跑的这一份就是发布包里校验过的 update.sh
    # 继续用它升级,现有安装到校验通过前仍然不动。
    STATUS_SOURCE=""
    STATUS_SOURCE_LABEL=""
    write_status starting "" "" "下载不到最新升级脚本,改用随包升级脚本继续"
    info "下载不到最新升级脚本,改用随包升级脚本继续"
    STATUS_ATTEMPTS=""
    rm -f -- "$_fresh"
    return 0
  fi
  if cancel_requested; then
    write_status cancelled "" "" "已取消(用户请求)"
    restore_core_if_suspended || true
    rm -f "$CANCEL_FLAG" 2>/dev/null || true
    exit 0
  fi
  set --
  [ "$ROLLBACK_MODE" = "0" ] || set -- "$@" --rollback
  case "$CHANNEL_OVERRIDE" in
    direct) set -- "$@" --direct ;;
    mirror)
      set -- "$@" --mirror
      [ -z "$CLI_MIRROR_PREFIX" ] || set -- "$@" "$CLI_MIRROR_PREFIX"
      ;;
  esac
  [ -z "$EXPECT_VERSION" ] || set -- "$@" --expect "$EXPECT_VERSION"
  [ -z "${EXPECTED_SHA256:-}" ] || set -- "$@" --expected-sha256 "$EXPECTED_SHA256"
  rm -f -- "$0"
  # 旧版脚本不会识别同 PID 的接力，交给它自行取锁。
  if [ -n "${UPDATE_LOCK:-}" ] && ! grep -q '^claim_update_lock() {' "$_fresh"; then release_update_lock; fi
  # argv 已完整接力，清掉旧 worker 环境记录；镜像暂存着旧脚本时也不会重复解析渠道。
  OPENBOX_UPDATE_CHANNEL_OVERRIDE= OPENBOX_UPDATE_MIRROR_PREFIX= OPENBOX_UPDATE_EXPECT= OPENBOX_UPDATE_EXPECTED_SHA256= \
    OPENBOX_UPDATE_REFRESHED=1 OPENBOX_UPDATE_RELOCATED=1 OPENBOX_UPDATE_DISPATCHED=1 \
    OPENBOX_UPDATE_CORE_WAS_UP="${OPENBOX_UPDATE_CORE_WAS_UP:-0}" \
    OPENBOX_CORE_SUSPENDED="${OPENBOX_CORE_SUSPENDED:-0}" \
    exec sh "$_fresh" "$@"
}

# 接力脚本可能继承“内核已暂停”。在预检及临时目录创建之前就接管恢复责任，
# 避免 set -e / 信号退出时留下已暂停的内核。--probe / --cancel / --detach 派发已返回。
trap 'cleanup_active_copy_tmp_dir || true; restore_core_if_suspended || true; release_update_lock; if [ "${OPENBOX_UPDATE_RELOCATED:-0}" = "1" ]; then rm -f -- "$0"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

claim_update_lock
STATUS_PID=$$
# 中断时 bin/ 可能缺失，或与 meta.json 不属于同一版本。先恢复已安装的可信版本，
# 不执行半升级状态下的验签程序，也不在恢复前刷新脚本。
_defer_verifier=0
if [ -f "$INSTALL_ROOT/.update-tx/state" ] || { [ -d "$INSTALL_ROOT/bin.old" ] && [ ! -d "$INSTALL_ROOT/bin" ]; }; then
  _defer_verifier=1
else
  openbox_select_verifier "$INSTALL_ROOT/bin/openbox-panel"
fi
if [ "$_defer_verifier" = 0 ] && [ "$RELEASE_VERIFIER" = panel ] && [ "${OPENBOX_UPDATE_RELOCATED:-0}" = "1" ] && [ "${OPENBOX_UPDATE_REFRESHED:-0}" != "1" ]; then
  refresh_update_script
fi

# refresh_update_script 会替换退出钩子，走随包脚本时重新接管。
trap 'cleanup_active_copy_tmp_dir || true; restore_core_if_suspended || true; release_update_lock; if [ "${OPENBOX_UPDATE_RELOCATED:-0}" = "1" ]; then rm -f -- "$0"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 派发进程在 fork 之前已经清过一次取消标志;这里再清会把"派发到 worker 启动之间"到达的
# 取消请求抹掉。只有前台直接执行(没有派发进程)才需要在这里清残留。
[ "${OPENBOX_UPDATE_DISPATCHED:-0}" = "1" ] || rm -f "$CANCEL_FLAG" 2>/dev/null || true
write_status starting "" "" ""

# ---- openbox-musl-check:start ----
# 随包 Node 的运行库(libgcc_s / libstdc++,取自 Alpine)用了 DT_RELR 重定位,musl 1.2.4 起才支持:更老的 musl 加载时
# 不做这类重定位,随包 Node 一跑就段错误(#429 #341:iStoreOS 22.03 / OpenWrt 22.03 是 musl 1.2.3);1.1.x(OpenWrt 21.02
# 及更早)更是缺符号。用户定:这类固件不迁就,提示升级到 iStoreOS 24 / OpenWrt 24 以上,在下载之前就拦下。
# 系统 musl 的版本号由动态链接器自己报(直接执行它会打 "Version 1.2.3");读不到 / 认不出就不拦,交给后面的 Node 冒烟测试
openbox_musl_version() {
  for _ob_ld in ${OPENBOX_MUSL_LOADERS:-/lib/ld-musl-*.so.1}; do
    [ -x "$_ob_ld" ] || continue
    "$_ob_ld" 2>&1 | sed -n 's/^Version \([0-9][0-9.]*\).*/\1/p' | head -n 1
    return 0
  done
}
openbox_musl_too_old() {
  _ob_mv=$(openbox_musl_version)
  case "$_ob_mv" in [0-9]*.[0-9]*) ;; *) return 1 ;; esac
  _ob_m1=$(echo "$_ob_mv" | cut -d. -f1)
  _ob_m2=$(echo "$_ob_mv" | cut -d. -f2)
  _ob_m3=$(echo "$_ob_mv" | cut -d. -f3)
  _ob_m3=${_ob_m3:-0}
  case "$_ob_m1$_ob_m2$_ob_m3" in *[!0-9]*) return 1 ;; esac
  if [ "$_ob_m1" -ne 1 ]; then [ "$_ob_m1" -lt 1 ]; return; fi
  if [ "$_ob_m2" -ne 2 ]; then [ "$_ob_m2" -lt 2 ]; return; fi
  [ "$_ob_m3" -lt 4 ]
}
openbox_old_firmware_message() {
  echo "固件太老:系统的 musl C 库是 $(openbox_musl_version),Open-Box 要 1.2.4 以上(iStoreOS 22.03、OpenWrt 22.03 及更早的固件都不行)。请升级到 iStoreOS 24 / OpenWrt 24 以上。"
}
# ---- openbox-musl-check:end ----

# 从这里起的失败都算"升的过程中出的事",带上环境信息;上面的参数错误 / --probe 不用
ENV_REPORT_ON=1
info "预检..."
check_root
detect_platform
recover_interrupted_upgrade
if [ "$_defer_verifier" = 1 ]; then
  openbox_select_verifier "$INSTALL_ROOT/bin/openbox-panel"
fi
check_installed
map_arch
cleanup_stale_stage_dirs
check_storage
check_tmp_space
resolve_channel
info "预检通过(架构 $ARCH,通道 $CHANNEL)。"

# 所有升级入口在联网前恢复旧入口可能暂停的内核；正在运行的内核保持运行，
# FakeIP、直连不进内核及用户的 DNS / 分流设置均保持不变。
prepare_core_for_fetch

# ---------- 系统依赖:内核模块与命令 ----------
# 路由器固件的默认镜像常缺其中一两样(#44 缺 kmod-nft-queue;有用户缺 kmod-veth 导致规则页不能模拟 LAN
# 终端)。这里按"功能是否可用"检查(模块可能直接编进内核,不看包名),缺的就地用 opkg / apk 装;装不上
# 只警告不中断——面板和内核在缺项下各有明确提示,不该因为软件源不通就装不了 Open-Box。
#   kmod-tun           tun 设备,内核起不来的硬要求
#   kmod-nft-queue     首包预判的 queue 表达式,缺了只关闭预判,仍保留 auto_redirect
#   kmod-nft-nat       auto_redirect 的 redirect 表达式(fw4 默认自带,顺手核对)
#   kmod-veth ip-full  规则页「真实路由 · 模拟 LAN 终端」要建网络命名空间和 veth
#   ca-bundle          HTTPS 证书(订阅、更新下载)
# OPENBOX_SKIP_DEPS=1 跳过这一步(自己管软件包的人用)。三个路径变量只为测试时能指到假目录。
DEP_TUN_DEV="${DEP_TUN_DEV:-/dev/net/tun}"
DEP_SYS_MODULE="${DEP_SYS_MODULE:-/sys/module}"
DEP_CA_BUNDLE="${DEP_CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}"
dep_ok() {
  case "$1" in
    kmod-tun) [ -e "$DEP_TUN_DEV" ] || { modprobe tun >/dev/null 2>&1; [ -e "$DEP_TUN_DEV" ]; } ;;
    kmod-nft-queue) [ -d "$DEP_SYS_MODULE/nft_queue" ] || modprobe nft_queue >/dev/null 2>&1 ;;
    kmod-nft-nat) [ -d "$DEP_SYS_MODULE/nft_redir" ] || modprobe nft_redir >/dev/null 2>&1 ;;
    kmod-veth) [ -d "$DEP_SYS_MODULE/veth" ] || modprobe veth >/dev/null 2>&1 ;;
    ip-full) ip netns list >/dev/null 2>&1 ;;
    ca-bundle) [ -s "$DEP_CA_BUNDLE" ] ;;
    # 下面这项只在 Debian / Ubuntu 上检查:nft 命令装 Open-Box 自己的表
    nftables) command -v nft >/dev/null 2>&1 ;;
    *) return 0 ;;
  esac
}
# 依赖名按 OpenWrt 的包名写;Debian / Ubuntu 换成 apt 的包名,内核模块随发行版内核自带(没有单独的包,装不上只能提示)
dep_pkg() {
  [ "${_dep_pm:-}" = "apt-get" ] || { echo "$1"; return 0; }
  case "$1" in
    kmod-*) echo "" ;;
    ip-full) echo "iproute2" ;;
    ca-bundle) echo "ca-certificates" ;;
    *) echo "$1" ;;
  esac
}
dep_effect() {
  case "$1" in
    kmod-tun) echo "内核起不来(没有 tun 设备)" ;;
    # queue 是首包预判的可选能力;tcp31 已单独探测表达式,不可用时仍保留 auto_redirect。
    # 核心自用的上游 DNS 由 entry-bypass 的 output 防循环规则保护,与预判无关。
    kmod-nft-queue)
      echo "只影响入口的「首包预判放行」,仍保留 nftables 转发;内核自用 DNS 由防循环规则保护"
      ;;
    kmod-nft-nat) echo "auto_redirect 转发规则加不上,退到兼容模式" ;;
    kmod-veth|ip-full) echo "规则页不能模拟 LAN 终端(可改用内核诊断)" ;;
    ca-bundle) echo "HTTPS 订阅和更新下载会因证书校验失败" ;;
    nftables) echo "起内核前装不上 Open-Box 自己的 nft 表(进内核前放行 / 直连应答放行不生效)" ;;
  esac
}
# 各包管理器的软件源配置在哪(提示用)
dep_feeds() {
  case "${_dep_pm:-}" in
    opkg) echo "/etc/opkg/distfeeds.conf" ;;
    apk) echo "/etc/apk/repositories.d/distfeeds.list" ;;
    apt-get) echo "/etc/apt/sources.list(.d)" ;;
    *) echo "软件源配置" ;;
  esac
}
# 面板的后台升级进程继承 ProtectSystem=full。仅把补齐依赖的 apt 操作交给
# 系统管理器，保持原有超时和同步等待，失败后仍走下方的逐项诊断。
dep_run_manager() {
  if [ "${PLATFORM:-}" = systemd ] && [ "${OPENBOX_PANEL_SANDBOXED:-}" = 1 ]; then
    [ "$1" = apt-get ] || return 1
    shift
    systemd-run --quiet --wait --pipe --collect --property=RuntimeMaxSec=180s \
      --setenv=DEBIAN_FRONTEND=noninteractive /usr/bin/apt-get "$@"
  else
    $_dep_to "$@"
  fi
}
ensure_dependencies() {
  if [ "${OPENBOX_SKIP_DEPS:-}" = "1" ]; then
    info "按 OPENBOX_SKIP_DEPS=1 跳过系统依赖检查。"
    return 0
  fi
  _dep_all="kmod-tun kmod-nft-queue kmod-nft-nat kmod-veth ip-full ca-bundle"
  [ "${PLATFORM:-openwrt}" = "systemd" ] && _dep_all="$_dep_all nftables"
  _dep_missing=""
  for _d in $_dep_all; do dep_ok "$_d" || _dep_missing="$_dep_missing $_d"; done
  if [ -z "$_dep_missing" ]; then
    info "系统依赖齐全(tun / nftables queue+nat / veth / ip netns / 证书)。"
    return 0
  fi
  _dep_pm=""
  _dep_verb=""
  _dep_updated=1
  _dep_unknown=""
  _dep_kernel=""
  if command -v opkg >/dev/null 2>&1; then _dep_pm=opkg; _dep_verb="opkg install"
  elif command -v apk >/dev/null 2>&1; then _dep_pm=apk; _dep_verb="apk add"
  elif command -v apt-get >/dev/null 2>&1; then _dep_pm=apt-get; _dep_verb="apt-get install -y --no-install-recommends"; export DEBIAN_FRONTEND=noninteractive
  fi
  if [ "${OPENBOX_OFFLINE_DEPS:-0}" = "1" ]; then
    warn "离线安装模式跳过在线补齐依赖，当前缺少系统依赖:${_dep_missing# }。"
    for _d in $_dep_missing; do
      _dep_pkg=$(dep_pkg "$_d")
      if [ -z "$_dep_pkg" ]; then
        warn "仍缺 ${_d}:$(dep_effect "$_d")。这个内核模块应随系统内核自带，请检查内核配置(modprobe ${_d#kmod-} 的报错)。"
      else
        warn "仍缺 ${_d}:$(dep_effect "$_d")。联网后可按需执行:${_dep_pm:-opkg} update && ${_dep_verb:-opkg install} ${_dep_pkg}"
      fi
    done
    return 0
  fi
  if [ -z "$_dep_pm" ]; then
    warn "缺少系统依赖:${_dep_missing# };没找到 opkg / apk / apt-get,请自行安装。"
  else
    info "缺少系统依赖:${_dep_missing# },尝试用 $_dep_pm 安装(软件源不通时只提示,不中断)..."
    _dep_to=""
    command -v timeout >/dev/null 2>&1 && _dep_to="timeout 180"
    _dep_updated=1
    dep_run_manager "$_dep_pm" update >/dev/null 2>&1 || { _dep_updated=0; warn "$_dep_pm update 失败(软件源不通?),仍尝试安装。"; }
    # 逐个装:一个装不上不连累其它(内核模块包要和当前内核版本一致,厂商固件常对不上)。记下装不上的原因,
    # 最后按原因提示——以前一律提示「opkg install 包名」,软件源不通 / 源里没有这个包时照着敲也只会得到 Unknown package
    for _d in $_dep_missing; do
      _dep_pkg=$(dep_pkg "$_d")
      [ -n "$_dep_pkg" ] || continue
      _dep_out=$(dep_run_manager $_dep_verb "$_dep_pkg" 2>&1) || true
      # 内核对不上时 opkg 也先打一行 Unknown package(真机输出),所以先认内核
      case "$_dep_out" in
        *"kernel (="*|*"kernel="*) _dep_kernel="$_dep_kernel $_d" ;;
        *"Unknown package"*|*"no such package"*) _dep_unknown="$_dep_unknown $_d" ;;
      esac
    done
  fi
  _dep_still=""
  for _d in $_dep_missing; do dep_ok "$_d" || _dep_still="$_dep_still $_d"; done
  if [ -z "$_dep_still" ]; then
    info "系统依赖已补齐:${_dep_missing# }"
    return 0
  fi
  for _d in $_dep_still; do
    _dep_pkg=$(dep_pkg "$_d")
    if [ -z "$_dep_pkg" ]; then
      warn "仍缺 $_d:$(dep_effect "$_d")。这个内核模块应随系统内核自带,请检查内核配置(modprobe ${_d#kmod-} 的报错)。"
    elif [ "$_d" = "kmod-nft-queue" ]; then
      # 用户 2026-10-01:装不上就不管了——提示不装也能用,给出手动安装命令,用户自己装。v0.1.267~272 会按内核版本
      # 去别的源自动找,而且找不到时把整个安装 / 升级带退出了(set -e,GitHub #354 #358),这段已经拿掉
      _dep_why=""
      case " $_dep_unknown " in *" $_d "*) _dep_why="固件的软件源里没有这个包,要从固件作者的软件源装" ;; esac
      case " $_dep_kernel " in *" $_d "*) _dep_why="软件源里的包和本机内核版本对不上,要从固件作者的软件源装" ;; esac
      [ "$_dep_updated" = "0" ] && _dep_why="${_dep_pm:-opkg} update 没成功,先检查 $(dep_feeds) 里的软件源地址"
      warn "仍缺 $_d:$(dep_effect "$_d")。不装也能用;要装请自行执行:${_dep_pm:-opkg} update && ${_dep_verb:-opkg install} $_dep_pkg${_dep_why:+($_dep_why)}"
    elif [ "$_dep_updated" = "0" ]; then
      warn "仍缺 $_d:$(dep_effect "$_d")。$_dep_pm update 没成功,软件源连不上时什么包都装不了:先检查 $(dep_feeds) 里的软件源地址(国内连不上官方源可换镜像),等 $_dep_pm update 能成功后再执行:$_dep_pm update && $_dep_verb $_dep_pkg"
    else
      case " $_dep_unknown " in
        *" $_d "*) warn "仍缺 $_d:$(dep_effect "$_d")。软件源里没有这个包(第三方固件的软件源里常没有官方内核模块):换一个自带 $_dep_pkg 的固件,或者从固件作者的软件源安装。" ;;
        *)
          case " $_dep_kernel " in
            *" $_d "*) warn "仍缺 $_d:$(dep_effect "$_d")。软件源里的 $_dep_pkg 和本机内核版本对不上(第三方 / 厂商固件常见):从固件作者的软件源安装,或者换一个自带它的固件。" ;;
            *) warn "仍缺 $_d:$(dep_effect "$_d")。可稍后手动执行:$_dep_pm update && ${_dep_verb:-opkg install} $_dep_pkg" ;;
          esac
          ;;
      esac
    fi
  done
  return 0
}
ensure_dependencies

detect_downloader

# ---------- 资产地址 ----------
# 从 Latest / Release feed 确认包含升级脚本的路由器版本，再使用带版本号的地址。
# auto 模式下直连优先，不通或超时自动轮询内置镜像；无客户端 Release 的隐式降级或跨平台升级。
LATEST_URL="https://github.com/$REPO/releases/latest"
# Compare plain numeric semver tags without depending on sort -V (not available in
# every BusyBox build). Returns success when $1 is older than $2.
version_less_than() {
  awk -v a="${1#v}" -v b="${2#v}" '
    BEGIN {
      na = split(a, aa, "."); nb = split(b, bb, ".");
      for (i = 1; i <= 3; i++) {
        av = (i <= na ? aa[i] + 0 : 0); bv = (i <= nb ? bb[i] + 0 : 0);
        if (av < bv) exit 0;
        if (av > bv) exit 1;
      }
      exit 1;
    }'
}

# curl -f 的 22 和 wget 的下载失败无法区分 404、限流和服务器错误。
# 只在这类失败时复核最终 HTTP 状态，只有明确的 404/410 才允许跳过版本。
rollback_asset_missing() {
  case "$DOWNLOADER:$2" in
    curl:22)
      _ram_status=$(curl -sSL -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "$1" 2>/dev/null) || return 1 ;;
    wget:1|wget:8)
      _ram_status=$(wget -S -O /dev/null -T 10 "$1" 2>&1 | awk '$1 ~ /^HTTP\// { status = $2 } END { print status }') ;;
    *) return 1 ;;
  esac
  [ "$_ram_status" = 404 ] || [ "$_ram_status" = 410 ]
}

# 从 GitHub 已发布的 Release 中找出当前版本的直接上一个版本。只接受
# vMAJOR.MINOR.PATCH 形式的正式版本，自动跳过非版本标签。
resolve_previous_tag() {
  _rpt_current="$1"
  _rpt_api="https://api.github.com/repos/$REPO/releases?per_page=100"
  _rpt_atom="https://github.com/$REPO/releases.atom"
  _rpt_tags=""
  if [ "$CHANNEL" = "mirror" ] && [ -n "$MIRROR_PREFIX" ]; then
    _rpt_json=$(fetch_to_stdout "$(build_url "$_rpt_api")" 2>/dev/null) || _rpt_json=""
    if [ -n "$_rpt_json" ]; then
      _rpt_tags=$(printf '%s' "$_rpt_json" | tr ',' '\n' | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p')
    fi
    if [ -z "$_rpt_tags" ]; then
      _rpt_feed=$(fetch_to_stdout "$(build_url "$_rpt_atom")" 2>/dev/null) || return 1
      _rpt_tags=$(printf '%s\n' "$_rpt_feed" | tr '"' '\n' | sed -n 's|.*/releases/tag/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p')
    fi
  elif [ "$CHANNEL" = "direct" ]; then
    _rpt_json=$(fetch_to_stdout "$_rpt_api" 2>/dev/null) || _rpt_json=""
    if [ -n "$_rpt_json" ]; then
      _rpt_tags=$(printf '%s' "$_rpt_json" | tr ',' '\n' | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p')
    fi
    if [ -z "$_rpt_tags" ]; then
      _rpt_feed=$(fetch_to_stdout "$_rpt_atom" 2>/dev/null) || return 1
      _rpt_tags=$(printf '%s\n' "$_rpt_feed" | tr '"' '\n' | sed -n 's|.*/releases/tag/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p')
    fi
  else
    _rpt_ifs=$IFS
    IFS='
'
    for _rpt_line in $(openbox_download_sources "$_rpt_atom"); do
      IFS=$_rpt_ifs
      _rpt_src=${_rpt_line%% *}
      _rpt_u=${_rpt_line#* }
      if [ "$_rpt_src" = "direct" ]; then
        _rpt_json=$(fetch_to_stdout "$_rpt_api" 2>/dev/null) || _rpt_json=""
        if [ -n "$_rpt_json" ]; then
          _rpt_tags=$(printf '%s' "$_rpt_json" | tr ',' '\n' | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p')
          [ -n "$_rpt_tags" ] && break
        fi
      fi
      _rpt_feed=$(fetch_to_stdout "$_rpt_u" 2>/dev/null) || _rpt_feed=""
      if [ -n "$_rpt_feed" ]; then
        _rpt_tags=$(printf '%s\n' "$_rpt_feed" | tr '"' '\n' | sed -n 's|.*/releases/tag/\(v[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$|\1|p')
        [ -n "$_rpt_tags" ] && break
      fi
      IFS='
'
    done
    IFS=$_rpt_ifs
  fi
  # 客户端也会用三段版本号。与升级探测一致，按版本倒序确认路由器资产，
  # 同一候选先试完用户允许的来源，再考虑更早版本。
  _rpt_ordered=$(printf '%s\n' "$_rpt_tags" | awk -F. 'NF == 3 && !seen[$0]++ {
    printf "%010d.%010d.%010d %s\n", substr($1, 2), $2, $3, $0
  }' | sort -r | awk '{ print $2 }')
  _rpt_bases=$(openbox_download_sources "https://github.com/$REPO" | awk '{ print $2 }')
  for _rpt_tag in $_rpt_ordered; do
    version_less_than "$_rpt_tag" "$_rpt_current" || continue
    _rpt_uncertain=0
    for _rpt_base in $_rpt_bases; do
      _rpt_url="$_rpt_base/releases/download/$_rpt_tag/update.sh.sha256"
      # 命令替换在子 shell 里执行，必须在这里读退出码。
      _rpt_rc=0
      _rpt_sha=$(router_release_text "$_rpt_url" 10) || _rpt_rc=$?
      if [ "$_rpt_rc" = 0 ] && printf '%s\n' "$_rpt_sha" | awk '
        NR == 1 { name = $2; sub(/^\*/, "", name); ok = NF == 2 && length($1) == 64 && $1 !~ /[^0-9a-fA-F]/ && name == "update.sh" }
        NR > 1 && NF { ok = 0 }
        END { exit !ok }'; then
        printf '%s\n' "$_rpt_tag"
        return 0
      fi
      rollback_asset_missing "$_rpt_url" "$_rpt_rc" || _rpt_uncertain=1
    done
    [ "$_rpt_uncertain" = 0 ] || return 2
  done
  return 1
}

# 资产地址:有版本号就用带版本号的资产名。
set_asset_urls() {
  if [ -n "$EXPECT_VERSION" ]; then
    ASSET="open-box-${EXPECT_VERSION}-linux-${ARCH}.tar.gz"
    ASSET_URL="https://github.com/$REPO/releases/download/${EXPECT_VERSION}/$ASSET"
  else
    ASSET="open-box-linux-${ARCH}.tar.gz"
    ASSET_URL="https://github.com/$REPO/releases/latest/download/$ASSET"
  fi
  SHA_URL="$ASSET_URL.sha256"
}
set_asset_urls

OLD_VERSION=$(sed -n 's/.*"version" *: *"\([^"]*\)".*/\1/p' "$INSTALL_ROOT/meta.json" 2>/dev/null | head -n 1)

# ---------- 下载到临时目录(此时仍未触碰现有安装) ----------
# STAGE_DIR 在校验通过后才会被赋非空值并创建(见下方);清理函数统一处理两者,
# 无论脚本在哪一步退出都不留半成品。
STAGE_DIR=""
cleanup() {
  trap '' INT TERM
  if [ -n "${_DWP_ACTIVE_PID:-}" ]; then
    openbox_kill_pid "$_DWP_ACTIVE_PID" 2>/dev/null || true
    _DWP_ACTIVE_PID=""
  fi
  cleanup_active_copy_tmp_dir || true
  [ "${CORE_HELPERS_READY:-0}" != "1" ] || restore_core_if_suspended || true
  safe_rm_rf "$TMP_DL"
  [ -n "$STAGE_DIR" ] && safe_rm_rf "$STAGE_DIR"
  # 只有真正执行升级逻辑的这个进程(前台同步调用,或者 --detach 派生出的后台子
  # 进程)才清理 /tmp 里的自身副本——见文件头自迁移小节的说明,派发进程本身不
  # 设这个 trap,不会跟这里冲突。
  if [ "${OPENBOX_UPDATE_RELOCATED:-0}" = "1" ]; then
    rm -f -- "$0"
  fi
  # 事务未完成时，旧组件和数据库可能尚未配套恢复，不能擅自拉起面板。
  if [ "${POST_SWAP:-0}" = "1" ] && [ "${PANEL_STARTED:-0}" != "1" ] && [ ! -f "$UPGRADE_TX/state" ] && [ -x "${PANEL_SVC:-/etc/init.d/openbox-panel}" ]; then
    "${PANEL_SVC:-/etc/init.d/openbox-panel}" start >/dev/null 2>&1 || true
  fi
  release_update_lock
  return 0
}
ensure_tmp_parent
TMP_DL=$(make_tmp_dir "$TMP_PARENT/.open-box-update") || die "无法在 $TMP_PARENT 下创建临时目录。"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# 从这里开始,cleanup() trap 已经注册好(TMP_DL 已创建)——检查点可以放心
# exit 0,不用担心留下未追踪的临时目录。
check_cancel_and_abort

# 没给 --expect 就在这里探最新版本号:auto 模式下直连优先,不通/超时自动轮询内置镜像。
if [ -z "$EXPECT_VERSION" ] && [ "$ROLLBACK_MODE" = "0" ]; then
  STATUS_ITEM="manifest"
  write_status probing "" "" "正在检查最新版本"
  ROUTER_MIN_VERSION="$OLD_VERSION"
  _rlt_rc=0
  EXPECT_VERSION=$(resolve_router_release_tag "$LATEST_URL") || _rlt_rc=$?
  if [ "$_rlt_rc" = "60" ]; then
    die "HTTPS 证书校验失败(curl 退出码 60，缺少 CA 证书或系统时间异常)。请先安装 ca-bundle / ca-certificates 或校准系统时间后重试。"
  fi
  if [ "$_rlt_rc" != "0" ] || [ -z "$EXPECT_VERSION" ]; then
    EXPECT_VERSION=""
  elif [ -n "$ROUTER_RELEASE_SOURCE" ]; then
    openbox_adopt_source "$ROUTER_RELEASE_SOURCE"
  fi
  case "$EXPECT_VERSION" in
    *[!A-Za-z0-9._-]*) EXPECT_VERSION="" ;;
  esac
  set_asset_urls
fi

if [ "$ROLLBACK_MODE" = "1" ]; then
  [ -n "$OLD_VERSION" ] || die "无法读取当前安装版本,不能自动寻找上一个 Release。"
  info "正在查找 $OLD_VERSION 的上一个 GitHub Release..."
  _rpt_result=0
  EXPECT_VERSION=$(resolve_previous_tag "$OLD_VERSION") || _rpt_result=$?
  [ "$_rpt_result" != 2 ] || die "无法核实上一个版本的路由器资产，已停止回退。请检查网络或下载源后重试。"
  [ "$_rpt_result" = 0 ] || die "无法找到 $OLD_VERSION 的上一个正式 Release。"
  ASSET="open-box-${EXPECT_VERSION}-linux-${ARCH}.tar.gz"
  ASSET_URL="https://github.com/$REPO/releases/download/${EXPECT_VERSION}/$ASSET"
  SHA_URL="$ASSET_URL.sha256"
  info "将从 $OLD_VERSION 回退到 ${EXPECT_VERSION}。"
fi

# releases/latest/download/<资产> 是个**会动的指针**:106MB 正文要下几分钟,几十字节的
# .sha256 是另一次请求。两次请求之间只要发布了新版本,拿到的就是"旧正文 + 新校验和",
# 校验必然失败。真机 192.168.3.35 上就这么失败过一次:v0.1.49 的包配上 v0.1.50 的
# 校验和,报"SHA256 不匹配",而两个文件各自都是完好的。
#
# 办法:正文前后各取一次校验和,两次不一致就说明中途发新版了,丢掉重下(最多三轮)。
# 这样仍然是"每次都升到最新版、隔多少个版本都能直接升",只是不再把跨越发布边界的
# 那一次误判成文件损坏。
# 新版本按组件校验并按需下载；旧版本没有组件清单时沿用完整包路径。
_COMPONENT_PREPARED=0

# LuCI 会把刚刚探到的最新版通过 --expect 传进来。若本地 meta.json 已经是这个
# 版本,直接结束本次请求,不要为了重新铺同一份 app/LuCI 文件而再次下载和替换。
# 这一步放在临时目录和 cleanup trap 建好之后,确保提前退出仍会释放更新锁。
if [ -n "$EXPECT_VERSION" ] && [ -n "$OLD_VERSION" ] && [ "$OLD_VERSION" = "$EXPECT_VERSION" ]; then
  info "当前已是最新版本($OLD_VERSION),无需升级。"
  write_status done "" "" "已是最新版本,无需升级"
  exit 0
fi
# 探到的「最新版本」比装着的还旧:镜像缓存了旧的 releases/latest 跳转,或者面板探版本号时拿到的是旧的。
# 这不是升级,也不该悄悄降级(要回旧版本用 --rollback)
if [ "$ROLLBACK_MODE" = "0" ] && [ -n "$EXPECT_VERSION" ] && [ -n "$OLD_VERSION" ] && version_less_than "$EXPECT_VERSION" "$OLD_VERSION"; then
  info "探到的最新版本 $EXPECT_VERSION 比当前的 $OLD_VERSION 还旧(镜像缓存了旧的版本信息?),不降级。"
  write_status done "" "" "当前版本比探到的最新版本还新,无需升级"
  exit 0
fi

# 已启用验签的安装或在线回退绝不降级；无 OpenSSL 3 的旧版（未声明 ed25519-v1）
# 允许按完整包兼容校验（GitHub 直连 / 双独立镜像 / --expected-sha256）完成一次性跨代升级。
if [ -z "$RELEASE_VERIFIER" ] &&
   { [ "$ROLLBACK_MODE" = 1 ] ||
     { [ -f "$INSTALL_ROOT/meta.json" ] &&
       grep -Eq '"releaseVerifier"[[:space:]]*:[[:space:]]*"ed25519-v1"' "$INSTALL_ROOT/meta.json"; }; }; then
  die "缺少官方 Ed25519 验签公钥或工具，不能继续升级或回退。"
fi
if ! openbox_load_release "${ASSET_URL%/*}" "$EXPECT_VERSION"; then
  if [ "$ROLLBACK_MODE" = 1 ]; then
    die "无法验证目标版本的官方 Ed25519 签名清单，未签名的历史版本不支持在线回退。"
  fi
  die "官方 Ed25519 发布清单缺失、签名无效或版本不匹配，已放弃升级。"
fi
if [ -n "$RELEASE_VERIFIER" ] && [ -z "$EXPECT_VERSION" ]; then
  if [ -n "$OLD_VERSION" ] && ! version_less_than "$OLD_VERSION" "$RELEASE_TAG"; then
    info "签名清单版本 $RELEASE_TAG 不高于已安装版本 ${OLD_VERSION}，无需升级。"
    write_status done "" "" "无需升级"
    exit 0
  fi
  EXPECT_VERSION=$RELEASE_TAG
  set_asset_urls
fi

# 使用本机 Go 面板内置的 component-update 执行 schema:2 按需组件升级。
# 绝不 source 老版 Node 的 panel/server/system/update-components.sh(老版脚本会强制要求
# runtime/node 与 schema:1,导致从 Node 旧版跨代升级到纯 Go 新版直接报错)。
prepare_go_component_update() {
  # 组件拼装无法证明完整归档的指纹。用户显式指定时必须下载、验证原包。
  [ -z "$EXPECTED_SHA256" ] || return 1
  [ -n "$RELEASE_VERIFIER" ] || return 1
  _go_panel="$INSTALL_ROOT/bin/openbox-panel"
  [ -x "$_go_panel" ] || return 1
  if [ -n "$EXPECT_VERSION" ]; then
    _manifest_name="open-box-${EXPECT_VERSION}-linux-${ARCH}-components.json"
    _manifest_base="https://github.com/$REPO/releases/download/$EXPECT_VERSION"
  else
    _manifest_name="open-box-linux-${ARCH}-components.json"
    _manifest_base="https://github.com/$REPO/releases/latest/download"
  fi
  info "读取 Open-Box 组件版本清单..."
  STATUS_ITEM="manifest"
  write_status probing "" "" "正在读取组件版本清单"
  if ! fetch_to_file_trusted "$_manifest_base/$_manifest_name" "$TMP_DL/components.json" json; then
    warn "未取到组件清单,改用完整安装包升级。"
    return 1
  fi
  openbox_release_asset "$_manifest_name" "$TMP_DL/components.json" || die "组件清单与官方签名不符，已放弃升级。"
  if fetch_to_file_trusted "$_manifest_base/$_manifest_name.sha256" "$TMP_DL/components.json.sha256" sha; then
    _cm_want=$(awk 'NR==1{print $1}' "$TMP_DL/components.json.sha256" 2>/dev/null || true)
    if command -v sha256sum >/dev/null 2>&1; then
      _cm_have=$(sha256sum "$TMP_DL/components.json" | awk '{print $1}')
    else
      _cm_have=$(shasum -a 256 "$TMP_DL/components.json" | awk '{print $1}')
    fi
    [ -n "$_cm_want" ] && [ "$_cm_want" = "$_cm_have" ] || die "组件清单校验失败(SHA256 不匹配),现有安装未改动。"
  else
    warn "未取到组件清单的校验文件,只按清单内容校验。"
  fi
  check_cancel_and_abort
  # 老版 schema:1 清单(仅在 --rollback 到旧版 Node Release 时出现)退回完整安装包流程
  if grep -q '"schema"[[:space:]]*:[[:space:]]*1\b' "$TMP_DL/components.json" 2>/dev/null; then
    info "目标版本为旧版组件结构,改用完整安装包处理。"
    return 1
  fi
  "$_go_panel" component-update plan "$TMP_DL/components.json" "$INSTALL_ROOT" "$ARCH" "$EXPECT_VERSION" \
    > "$TMP_DL/components.plan" || return 1
  _cm_ver=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$TMP_DL/components.json" | head -n 1)
  [ -n "$_cm_ver" ] || return 1
  _cm_base="https://github.com/$REPO/releases/download/$_cm_ver"
  STAGE_DIR="$INSTALL_ROOT/.update-stage.$$"
  safe_rm_rf "$STAGE_DIR"
  mkdir -p "$STAGE_DIR/bin" || die "无法创建升级暂存目录。"
  while read -r _kind _action _name _hash _size; do
    [ -n "$_kind" ] || continue
    check_cancel_and_abort
    case "$_kind" in
      app|kernel|kernel-mihomo|geo) ;;
      *) die "未知更新组件:${_kind}" ;;
    esac
    if [ "$_action" = "reuse" ]; then
      info "${_kind} 版本及文件校验一致,复用本地文件,不下载。"
      case "$_kind" in
        kernel)
          for _kf in sing-box sing-box.LICENSE sing-box.BUILD-INFO.json; do
            if [ -f "$INSTALL_ROOT/bin/$_kf" ]; then
              ln "$INSTALL_ROOT/bin/$_kf" "$STAGE_DIR/bin/$_kf" 2>/dev/null || cp -p "$INSTALL_ROOT/bin/$_kf" "$STAGE_DIR/bin/$_kf" || die "无法复用 sing-box。"
            fi
          done
          ;;
        kernel-mihomo)
          for _kf in mihomo mihomo.LICENSE mihomo.SOURCE.txt; do
            if [ -f "$INSTALL_ROOT/bin/$_kf" ]; then
              ln "$INSTALL_ROOT/bin/$_kf" "$STAGE_DIR/bin/$_kf" 2>/dev/null || cp -p "$INSTALL_ROOT/bin/$_kf" "$STAGE_DIR/bin/$_kf" || die "无法复用 mihomo。"
            fi
          done
          ;;
        geo)
          mkdir -p "$STAGE_DIR/panel/server/resources"
          cp -pR "$INSTALL_ROOT/panel/server/resources/geodata" "$STAGE_DIR/panel/server/resources/geodata" \
            || die "无法复用 Geo 数据。"
          ;;
        *) die "无法复用程序组件:${_kind}" ;;
      esac
      continue
    fi
    info "下载 ${_kind} 更新:${_name}"
    STATUS_ITEM="$_kind"
    download_with_progress "$_cm_base/$_name" "$TMP_DL/$_name" "$_size" "$_hash" \
      || die "下载组件 ${_kind} 失败。现有安装未改动。"
    check_cancel_and_abort
    printf '%s  %s\n' "$_hash" "$_name" > "$TMP_DL/$_name.sha256"
    if command -v sha256sum >/dev/null 2>&1; then
      (cd "$TMP_DL" && sha256sum -c "$_name.sha256" >/dev/null) || die "${_kind} SHA256 校验失败。"
    else
      (cd "$TMP_DL" && shasum -a 256 -c "$_name.sha256" >/dev/null) || die "${_kind} SHA256 校验失败。"
    fi
    write_status extracting "" "" "正在解包 ${_kind}"
    extract_tgz "$TMP_DL/$_name" "$STAGE_DIR" || die "组件 ${_kind} 解包失败。"
    rm -f "$TMP_DL/$_name" "$TMP_DL/$_name.sha256"
  done < "$TMP_DL/components.plan"
  "$_go_panel" component-update verify "$TMP_DL/components.json" "$STAGE_DIR" "$ARCH" \
    || die "组合后的安装包校验失败,现有安装未改动。"
  UPDATE_COMPONENTS="node panel bin openwrt debian"
  return 0
}

# 从带 mihomo 的旧版跨代升级到纯 Go 轻量包时:如果本机已安装或正在使用 mihomo,自动按新版本清单复用或升级 mihomo 组件。
preserve_optional_mihomo_in_stage() {
  [ -x "$STAGE_DIR/bin/openbox-panel" ] || return 0
  [ ! -x "$STAGE_DIR/bin/mihomo" ] || return 0
  _need_mihomo=0
  [ -x "$INSTALL_ROOT/bin/mihomo" ] && _need_mihomo=1
  if [ -f "$INSTALL_ROOT/etc/router-kernel" ] && [ "$(tr -d ' \r\n' < "$INSTALL_ROOT/etc/router-kernel" 2>/dev/null || true)" = "mihomo" ]; then
    _need_mihomo=1
  fi
  [ "$_need_mihomo" = "1" ] || return 0

  _pm_ver=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STAGE_DIR/meta.json" 2>/dev/null | head -n 1)
  _pm_mf="open-box-${_pm_ver}-linux-${ARCH}-components.json"
  _pm_base="https://github.com/$REPO/releases/download/$_pm_ver"
  if [ -n "$RELEASE_VERIFIER" ] && [ -n "$_pm_ver" ] && \
     fetch_to_file_trusted "$_pm_base/$_pm_mf" "$TMP_DL/mihomo-components.json" json; then
    openbox_release_asset "$_pm_mf" "$TMP_DL/mihomo-components.json" || die "Mihomo 组件清单与官方签名不符，已放弃升级。"
    _pm_line=$("$STAGE_DIR/bin/openbox-panel" component-update plan "$TMP_DL/mihomo-components.json" "$INSTALL_ROOT" "$ARCH" "$_pm_ver" 2>/dev/null | awk '$1 == "kernel-mihomo" { print; exit }' || true)
    if [ -n "$_pm_line" ]; then
      set -- $_pm_line
      _pm_act="${2:-}"
      _pm_asset="${3:-}"
      _pm_sha="${4:-}"
      _pm_size="${5:-}"
      if [ "$_pm_act" = "reuse" ] && [ -x "$INSTALL_ROOT/bin/mihomo" ]; then
        info "已检测到本机 Mihomo 与新版本一致,自动保留本地 Mihomo。"
        for _kf in mihomo mihomo.LICENSE mihomo.SOURCE.txt; do
          [ -f "$INSTALL_ROOT/bin/$_kf" ] && cp -p "$INSTALL_ROOT/bin/$_kf" "$STAGE_DIR/bin/$_kf" 2>/dev/null || true
        done
        return 0
      elif [ "$_pm_act" = "download" ] && [ -n "$_pm_asset" ] && [ -n "$_pm_sha" ]; then
        info "检测到本机正在使用 Mihomo,同步下载新版本 Mihomo 组件:${_pm_asset}"
        STATUS_ITEM="kernel-mihomo"
        if download_with_progress "$_pm_base/$_pm_asset" "$TMP_DL/$_pm_asset" "$_pm_size" "$_pm_sha"; then
          printf '%s  %s\n' "$_pm_sha" "$_pm_asset" > "$TMP_DL/$_pm_asset.sha256"
          _sha_ok=0
          if command -v sha256sum >/dev/null 2>&1; then
            (cd "$TMP_DL" && sha256sum -c "$_pm_asset.sha256" >/dev/null) && _sha_ok=1
          else
            (cd "$TMP_DL" && shasum -a 256 -c "$_pm_asset.sha256" >/dev/null) && _sha_ok=1
          fi
          if [ "$_sha_ok" = "1" ] && extract_tgz "$TMP_DL/$_pm_asset" "$STAGE_DIR"; then
            rm -f "$TMP_DL/$_pm_asset" "$TMP_DL/$_pm_asset.sha256"
            return 0
          fi
          rm -f "$TMP_DL/$_pm_asset" "$TMP_DL/$_pm_asset.sha256"
        fi
        warn "按需下载新版 Mihomo 组件失败,回退保留本机现有 Mihomo。"
      fi
    fi
  fi
  if [ -x "$INSTALL_ROOT/bin/mihomo" ]; then
    for _kf in mihomo mihomo.LICENSE mihomo.SOURCE.txt; do
      [ -f "$INSTALL_ROOT/bin/$_kf" ] && cp -p "$INSTALL_ROOT/bin/$_kf" "$STAGE_DIR/bin/$_kf" 2>/dev/null || true
    done
  fi
}

if [ -x "$INSTALL_ROOT/bin/openbox-panel" ]; then
  if prepare_go_component_update; then _COMPONENT_PREPARED=1; fi
fi
if [ "$_COMPONENT_PREPARED" = "0" ]; then
_dl_round=0
while :; do
  _dl_round=$((_dl_round + 1))

  STATUS_ITEM="package"
  fetch_to_file_trusted "$SHA_URL" "$TMP_DL/$ASSET.sha256.pre" sha || die "下载校验文件失败:${SHA_URL}。现有安装未改动。"
  _pre_sha=$(awk 'NR==1{print $1}' "$TMP_DL/$ASSET.sha256.pre" 2>/dev/null | tr 'A-F' 'a-f')
  [ -z "$EXPECTED_SHA256" ] || [ "$_pre_sha" = "$EXPECTED_SHA256" ] || die "发布包摘要与 --expected-sha256 不一致，已放弃升级。"
  openbox_confirm_digest "$SHA_URL" "$_pre_sha" || die "无法从两个独立镜像确认完整包摘要，请改用 --direct、--expected-sha256 或安装 OpenSSL 3（openssl-util）。"
  check_cancel_and_abort

  info "下载发布包:$ASSET"
  _probe_first_line=$(openbox_download_sources "$ASSET_URL" | head -n 1)
  ASSET_DL_URL=${_probe_first_line#* }
  [ -n "$ASSET_DL_URL" ] || ASSET_DL_URL=$(build_url "$ASSET_URL")
  ASSET_TOTAL=$(probe_content_length "$ASSET_DL_URL") || ASSET_TOTAL=""
  case "$ASSET_TOTAL" in ''|*[!0-9]*) ASSET_TOTAL='' ;; esac
  download_with_progress "$ASSET_URL" "$TMP_DL/$ASSET" "$ASSET_TOTAL" "$_pre_sha" || die "下载升级包失败(已尝试所有可用来源):${ASSET_URL}。现有安装未改动。"

  check_cancel_and_abort

  fetch_to_file_trusted "$SHA_URL" "$TMP_DL/$ASSET.sha256" sha || die "下载校验文件失败:${SHA_URL}。现有安装未改动。"

  check_cancel_and_abort

  # 两次校验和一致 = 这一轮没跨过发布边界,拿到的是同一个版本的正文与校验和
  if cmp -s "$TMP_DL/$ASSET.sha256.pre" "$TMP_DL/$ASSET.sha256"; then
    break
  fi
  if [ "$_dl_round" -ge 3 ]; then
    die "连续三次在下载过程中赶上新版本发布,已放弃升级,现有安装未做任何改动。稍后重试即可。"
  fi
  info "下载期间发布了更新的版本,重新下载最新的升级包..."
done

write_status verifying "" "" ""

if command -v sha256sum >/dev/null 2>&1; then
  SHA_TOOL="sha256sum"
  SHA_ARGS="-c"
elif command -v shasum >/dev/null 2>&1; then
  SHA_TOOL="shasum"
  SHA_ARGS="-a 256 -c"
else
  die "系统缺少 sha256sum/shasum,无法校验升级包完整性。现有安装未改动。"
fi

if [ -n "$RELEASE_VERIFIER" ]; then
  openbox_release_asset "$ASSET" "$TMP_DL/$ASSET" || die "升级包名称、大小或摘要与官方签名清单不符。"
fi
if [ -n "$EXPECTED_SHA256" ] && [ "$(openbox_sha256 "$TMP_DL/$ASSET")" != "$EXPECTED_SHA256" ]; then
  die "实际升级包与 --expected-sha256 不一致，已放弃升级。"
fi
info "校验 SHA256..."
if ! ( cd "$TMP_DL" && $SHA_TOOL $SHA_ARGS "$ASSET.sha256" >/dev/null ); then
  die "升级包校验失败(SHA256 不匹配),已放弃升级,现有安装未做任何改动。"
fi
info "校验通过。"

# ---------- 解包(校验通过之后才做,且解到 /opt 所在文件系统)----------
# 实测:发布包约 106MB,解开后约 204MB;解包不使用 /tmp,避免 tmpfs 上限不足导致
# ENOSPC——虽然会安全失败(校验已经通过,不会碰现有
# 安装),但这一档机器永远升不了级。改到 $INSTALL_ROOT 所在文件系统的暂存目录,
# 复用的是 flash/eMMC 而不是内存,且与"校验通过前不碰安装目录"的不变式并不冲突:
# 暂存目录与正式安装目录是分开的路径,真正替换现有安装是最后一步(P6 终审
# Important 3)。
check_cancel_and_abort
write_status extracting "" "" ""

info "解包..."
STAGE_DIR="$INSTALL_ROOT/.update-stage.$$"
safe_rm_rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR" || die "无法在 $INSTALL_ROOT 下创建暂存目录(权限或空间不足?)。现有安装未改动。"
extract_tgz "$TMP_DL/$ASSET" "$STAGE_DIR" || die "解包失败。现有安装未改动。"
preserve_optional_mihomo_in_stage
fi # 完整包 / 按需组件均已在 STAGE_DIR 准备好
for must in panel bin openwrt meta.json; do
  [ -e "$STAGE_DIR/$must" ] || die "升级包内容不完整,缺少 ${must}。现有安装未改动。"
done
[ -x "$STAGE_DIR/bin/openbox-panel" ] || [ -e "$STAGE_DIR/node" ] || die "升级包内容不完整,缺少面板运行程序。现有安装未改动。"

# 这是最后一个可以安全取消的检查点:再往下就要读版本号、决定是否进入停服务/
# 换文件的 committing 阶段——一旦过了这里,取消标志不再被检查(见下方 committing
# 小节开头的说明)。
check_cancel_and_abort

NEW_VERSION=$(sed -n 's/.*"version" *: *"\([^"]*\)".*/\1/p' "$STAGE_DIR/meta.json" 2>/dev/null | head -n 1)
[ -n "$NEW_VERSION" ] || die "升级包的 meta.json 无法解析版本号。现有安装未改动。"
if [ -n "$EXPECT_VERSION" ] && [ "$NEW_VERSION" != "$EXPECT_VERSION" ]; then
  die "下载到的包是 $NEW_VERSION,不是期望的 $EXPECT_VERSION(镜像缓存了旧包?请稍后重试或用 --direct 直连 GitHub 再试)。现有安装未改动。"
fi
# 没探到版本号时用的是会动的 releases/latest/download:镜像缓存的旧包连同它的校验和一起对得上,不拦就会悄悄降级
if [ "$ROLLBACK_MODE" = "0" ] && [ -n "$OLD_VERSION" ] && version_less_than "$NEW_VERSION" "$OLD_VERSION"; then
  die "下载到的包是 $NEW_VERSION,比当前的 $OLD_VERSION 还旧(镜像缓存了旧包?),不降级;要回到旧版本请用 --rollback。现有安装未改动。"
fi
if [ "$_COMPONENT_PREPARED" = "0" ] && [ -n "$OLD_VERSION" ] && [ "$OLD_VERSION" = "$NEW_VERSION" ]; then
  info "当前已是最新版本($OLD_VERSION),无需升级。"
  write_status done "" "" "已是最新版本,无需升级"
  exit 0
fi
if [ -n "$OLD_VERSION" ]; then
  info "$OLD_VERSION → $NEW_VERSION"
else
  info "升级到 $NEW_VERSION"
fi

# ---------- 新版本的面板先在暂存目录里试(现有安装和服务都还没动)----------
# 纯静态 Go 面板无需 glibc Node 或 madvise 兼容库;仅在回退到老版 Node 安装包时保留 glibc Node 替换与 musl 诊断。
if [ ! -x "$STAGE_DIR/bin/openbox-panel" ] && [ -d "$STAGE_DIR/node" ] && [ "$PLATFORM" = "systemd" ]; then
  info "Debian / Ubuntu:检查 glibc 版 Node 运行时(旧版发布包)..."
  if ! _gn_err=$(openbox_glibc_node "$STAGE_DIR"); then
    [ -n "$_gn_err" ] && printf '%s\n' "$_gn_err" >&2
    die "glibc 版 Node 没装上(请检查能否访问 nodejs.org 或 npmmirror.com)。现有安装未改动。"
  fi
fi
info "检查新版本的面板能否运行..."
if ! _ob_panel_err=$(openbox_panel_smoke "$STAGE_DIR"); then
  warn "新版本随包的面板在这台设备上起不来:"
  [ -n "$_ob_panel_err" ] && printf '%s\n' "$_ob_panel_err" >&2
  if [ ! -x "$STAGE_DIR/bin/openbox-panel" ]; then
    case "$_ob_panel_err" in *"symbol not found"*) die "$(openbox_old_firmware_message)现有安装未改动。" ;; esac
    openbox_musl_too_old && die "$(openbox_old_firmware_message)现有安装未改动。"
  fi
  die "新版本的面板在这台设备上跑不起来,升级中止,现有安装未改动。请把上面几行连同 uname -a、cat /etc/openwrt_release、head -3 /proc/meminfo 的输出发到 GitHub issue。"
fi

# ---------- 校验并解包成功之后,才允许停服务、动现有安装 ----------
# 从这里开始进入"替换阶段"(committing):不再调用 check_cancel_and_abort(),
# 收到的 --cancel 一律回复"已进入替换阶段,无法取消"(见 --cancel 分支里对
# stage=committing 的处理)。这是"取消只能是协作式的"这条安全约束的边界——外部
# kill 若砸在 node/panel/bin/openwrt 的 mv 替换过程中,装置会被拆成半旧半新;
# 而只要 update.sh 自己不再检查取消标志、一路跑到底,这里的每一步失败都仍然是
# "自己发现问题后 die() 退出",不是"被外力打断",能保持 die() 里描述的那些
# "现有安装应仍完整"之类的保证。顺手清掉可能残留的取消标志(理论上不会有,防御
# 一下不留尾巴)。
write_status committing "" "" ""
rm -f "$CANCEL_FLAG" 2>/dev/null || true

# 记住内核此刻是否在跑:升级完把它按新版本重新生成配置再拉起来,不用用户再进面板点启动
CORE_WAS_RUNNING=0
if [ "${OPENBOX_UPDATE_CORE_WAS_UP:-0}" = "1" ] || { [ -x "$CORE_SVC" ] && "$CORE_SVC" status 2>/dev/null | grep -q running; }; then
  CORE_WAS_RUNNING=1
fi

stop_update_panel() {
  [ -x "$PANEL_SVC" ] && "$PANEL_SVC" stop >/dev/null 2>&1 || return 1
  _panel_wait=0
  while "$PANEL_SVC" status 2>/dev/null | grep -qx running; do
    [ "$_panel_wait" -lt 25 ] || return 1
    sleep 1
    _panel_wait=$((_panel_wait + 1))
  done
}
_panel_was_up=0
"$PANEL_SVC" status 2>/dev/null | grep -qx running && _panel_was_up=1
info "停止服务..."
stop_core_for_commit
if ! stop_update_panel; then
  # stop 可能已经生效但返回失败，尽量恢复旧服务。退出钩子负责恢复旧内核。
  "$PANEL_SVC" status 2>/dev/null | grep -qx running || "$PANEL_SVC" start >/dev/null 2>&1 || true
  die "旧面板停止失败，未替换安装文件。"
fi
if [ "$ROLLBACK_MODE" = "1" ]; then
  openbox_clear_wan_rules
fi

info "替换 node/ panel/ bin/ openwrt/(保留 data/ 与 etc/)..."
# 换文件期间不响应 Ctrl-C / 关机的 TERM:这时 cleanup 一跑会把还没搬过去的组件连同暂存
# 目录一起删掉,安装就成了半新半旧
trap '' INT TERM
POST_SWAP=1
# ---- swap:begin ----
# 两阶段替换 + 整体回退:
#   1) 先把四个旧组件各自挪到 .old(全部挪完之前一个都不删);
#   2) 再把四个新组件从暂存目录挪进来;
#   3) init 脚本也铺完、新版本的面板起来并应答 /api/health 之后,才统一删 .old(见下方「面板起来了才删旧版本」);
#      面板起不来就整体回退到旧版本(审查第八项)。
# 中途任何一步失败都整体回退:新的删掉、.old 挪回原位,现有安装回到升级前的样子。
# 以前是换一个删一个 .old,第三个失败时前两个的旧版本已经没了,装置卡成半新半旧,
# 只能手工修或重装。
COMPONENTS="${UPDATE_COMPONENTS:-node panel bin openwrt debian}"
# init 脚本(OpenWrt)/ systemd 单元(Debian)铺到哪、叫什么:回退和铺装两处都按这两个变量走
if [ "$PLATFORM" = "systemd" ]; then
  INITD_DIR="${OPENBOX_INITD_DIR:-/etc/systemd/system}"
  INITD_SUFFIX=".service"
else
  INITD_DIR="${OPENBOX_INITD_DIR:-/etc/init.d}"
  INITD_SUFFIX=""
fi
SWAPPED_NEW=""
rollback_components() {
  _rb_failed=""
  # state 发布前未替换任何组件。此时备份可能尚未完成，禁止覆盖原件。
  if [ ! -f "$UPGRADE_TX/state" ]; then
    [ ! -d "$UPGRADE_TX" ] || safe_rm_rf "$UPGRADE_TX"
    return $?
  fi
  _rb_backup_dir="$UPGRADE_TX/initd-backup"
  for _rb in $COMPONENTS; do
    # 新的可能已经挪进来、也可能挪到一半:只要它是这次挪进来的,先清掉
    case " $SWAPPED_NEW " in
      *" $_rb "*) [ -e "$INSTALL_ROOT/$_rb" ] && safe_rm_rf "$INSTALL_ROOT/$_rb" ;;
    esac
    if [ -e "$INSTALL_ROOT/$_rb.old" ]; then
      if [ -e "$INSTALL_ROOT/$_rb" ]; then
        safe_rm_rf "$INSTALL_ROOT/$_rb" || { _rb_failed="$_rb_failed $_rb"; continue; }
      fi
      mv "$INSTALL_ROOT/$_rb.old" "$INSTALL_ROOT/$_rb" || _rb_failed="$_rb_failed $_rb"
    fi
  done
  # init 脚本铺到一半失败的话,已经铺进去的也要换回旧的;meta.json 同理
  for _rb in openbox openbox-panel; do
    if [ -e "$_rb_backup_dir/$_rb" ]; then
      copy_upgrade_file "$_rb_backup_dir/$_rb" "$INITD_DIR/$_rb$INITD_SUFFIX" || _rb_failed="$_rb_failed initd:$_rb"
    fi
  done
  if [ -n "$INITD_SUFFIX" ]; then
    systemctl daemon-reload >/dev/null 2>&1 || _rb_failed="$_rb_failed systemd"
  fi
  if [ -e "$_rb_backup_dir/meta.json" ]; then
    copy_upgrade_file "$_rb_backup_dir/meta.json" "$INSTALL_ROOT/meta.json" || _rb_failed="$_rb_failed meta.json"
  fi
  for _rb in update.sh uninstall.sh; do
    if [ -e "$_rb_backup_dir/$_rb" ]; then
      copy_upgrade_file "$_rb_backup_dir/$_rb" "$INSTALL_ROOT/$_rb" || _rb_failed="$_rb_failed $_rb"
    fi
  done
  if [ -d "$UPGRADE_TX/data-backup" ] || [ -f "$UPGRADE_TX/sqlite-snapshot" ]; then
    if restore_upgrade_database; then
      info "rollback-check database-restored ${OLD_VERSION:-unknown}"
    else
      _rb_failed="$_rb_failed SQLite"
    fi
  fi
  if [ -z "$_rb_failed" ]; then
    rm -f "$UPGRADE_TX/state" || return 1
    [ -d "$UPGRADE_TX" ] && safe_rm_rf "$UPGRADE_TX"
    return 0
  fi
  return 1
}

# 升级前内核在跑 → 按(当时装着的)版本重新生成配置并启动,走面板同款流水线(panel/server/cli/
# deploy.mjs:冲突检测 → 规则集 → 校验 → 落盘 → DNS 接管 → 防火墙 → 启动 → 验证)。
# 绝不能退回 init 脚本直接起旧配置:停内核时 DNS 接管已被还原,不经流水线重新接管就把内核
# 拉起来,dnsmasq 模式下路由器自己的 DNS 会在 dnsmasq 和内核之间打环、什么都解析不了
# (开发路由器实测)。那个版本没有这个脚本(只会是降级到老版本)就保持停止,提示去面板点启动。
# 新版本面板起不来、或者换文件途中失败,整体回退之后也走这里,把旧版本的内核拉起来。结果写进 CORE_MSG
# (定义放在换文件之前:swap_failed 在换文件途中就会调它)
# 放在换文件之前:失败回退时也需要等旧面板完成启动 / 数据库迁移。
panel_healthy() {
  _ph_port=$(cat "$INSTALL_ROOT/data/panel-port" 2>/dev/null | tr -dc '0-9' || true)
  [ -n "$_ph_port" ] || _ph_port=2026
  _ph_deadline=$(( $(date +%s) + $1 ))
  while :; do
    case "$DOWNLOADER" in
      curl) _ph_body=$(curl -fsS --max-time 3 "http://127.0.0.1:$_ph_port/api/health" 2>/dev/null || true) ;;
      *) _ph_body=$(wget -q -T 3 -O - "http://127.0.0.1:$_ph_port/api/health" 2>/dev/null || true) ;;
    esac
    case "$_ph_body" in
      *'"ok":true'*)
        # 启动时的版本快照与正在应答的二进制必须同时匹配，磁盘上的 meta.json
        # 已被替换，不能单凭它或旧进程的 200 应答提交事务。
        [ -n "${2:-}" ] || return 0
        _ph_version=$(printf '%s' "$_ph_body" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
        _ph_pid=$(printf '%s' "$_ph_body" | sed -n 's/.*"pid":\([0-9][0-9]*\)[,}].*/\1/p')
        if [ "$_ph_version" = "$2" ] && [ -n "$_ph_pid" ] && [ "${3:-/proc}/$_ph_pid/exe" -ef "$INSTALL_ROOT/bin/openbox-panel" ]; then
          return 0
        fi
        # 显式降级到仅有 ok 的旧版协议时，要求面板服务确实完成停、启。
        if [ "${ROLLBACK_MODE:-0}" = 1 ] && [ -z "$_ph_version$_ph_pid" ] && "$PANEL_SVC" status 2>/dev/null | grep -qx running; then
          return 0
        fi ;;
    esac
    [ "$(date +%s)" -lt "$_ph_deadline" ] || return 1
    sleep 2
  done
}

restart_core() {
  CORE_MSG="升级前内核未运行，保持停止。"
  [ "$CORE_WAS_RUNNING" = "1" ] || return 0
  if ! panel_healthy "${OPENBOX_UPDATE_HEALTH_WAIT:-90}"; then
    warn "面板尚未应答,没有自动部署内核,请在面板恢复后手动启动。"
    CORE_MSG="面板尚未应答,内核未自动重启;请在面板恢复后手动启动。"
    return 1
  fi
  PANEL_GO_BIN="$INSTALL_ROOT/bin/openbox-panel"
  DEPLOY_CLI="$INSTALL_ROOT/panel/server/cli/deploy.mjs"
  _deploy_mode=""
  if [ -x "$PANEL_GO_BIN" ]; then
    _deploy_mode="go"
  elif [ -x "$INSTALL_ROOT/node/bin/node" ] && [ -f "$DEPLOY_CLI" ]; then
    _deploy_mode="node"
  fi
  if [ -n "$_deploy_mode" ]; then
    write_status restarting_core "" "" "面板已重启,正在重新生成配置并启动内核"
    info "升级前内核在运行,重新生成配置并启动内核..."
    _deploy_out="$UPDATE_STATE_DIR/deploy.log"
    _deploy_try=1
    while :; do
      if [ "$_deploy_mode" = "go" ]; then
        if (cd / && OPENBOX_ROOT="$INSTALL_ROOT" ZASHBOARD_DB_PATH="$INSTALL_ROOT/data/openbox.sqlite" \
           "$PANEL_GO_BIN" deploy) >"$_deploy_out" 2>&1; then
          break
        else
          _deploy_rc=$?
        fi
      else
        if (cd / && OPENBOX_ROOT="$INSTALL_ROOT" ZASHBOARD_DB_PATH="$INSTALL_ROOT/data/openbox.sqlite" \
           LD_PRELOAD="$(cat "$INSTALL_ROOT/data/node-preload" 2>/dev/null)" \
           OPENSSL_CONF=/dev/null LD_LIBRARY_PATH="$INSTALL_ROOT/node/lib" "$INSTALL_ROOT/node/bin/node" "$DEPLOY_CLI") >"$_deploy_out" 2>&1; then
          break
        else
          _deploy_rc=$?
        fi
      fi
      if [ "$_deploy_try" -lt 3 ] && grep -q "database is locked" "$_deploy_out" 2>/dev/null; then
        warn "起内核时数据库正被面板占用,5 秒后重试(第 $_deploy_try 次失败)..."
        _deploy_try=$((_deploy_try + 1))
        sleep 5
        continue
      fi
      warn "内核启动失败(部署退出码 $_deploy_rc),部署输出的最后几行(全文在 $_deploy_out):"
      tail -n 15 "$_deploy_out" 2>/dev/null | sed 's/^/    /' >&2
      CORE_MSG="内核启动失败,请到面板查看原因后重新启动。"
      return 1
    done
  else
    warn "这个版本没有自动启动内核的脚本,请到面板重新启动内核。"
    CORE_MSG="这个版本没有自动启动内核的脚本,请到面板重新启动内核。"
    return 1
  fi
  _core_wait=0
  while ! "$CORE_SVC" status 2>/dev/null | grep -qx running; do
    if [ "$_core_wait" -ge 25 ]; then
      CORE_MSG="部署返回成功，但内核未进入运行状态。"
      return 1
    fi
    sleep 1
    _core_wait=$((_core_wait + 1))
  done
  CORE_MSG="内核已重新生成配置并启动。"
}

swap_failed() {
  if rollback_components; then
    # 旧版本的面板和内核拉回来:面板以前靠退出时的 cleanup 拉,内核没人管,升级前在跑的就一直停着
    "$PANEL_SVC" start >/dev/null 2>&1 || die "$1 旧文件已还原，但原面板启动失败。"
    PANEL_STARTED=1
    restart_core || die "$1 旧文件已还原，但原服务未恢复。$CORE_MSG"
    die "$1 已把 node/ panel/ bin/ openwrt/ 与 init 脚本整体回退到升级前的版本,现有安装应仍完整($INSTALL_ROOT);${CORE_MSG}请检查磁盘空间与权限后重试。"
  fi
  die "$1 回退时也失败了(没能挪回:$_rb_failed),安装现处于不一致状态:请检查 $INSTALL_ROOT 下各组件与对应的 .old 目录,必要时手工把 .old 挪回原名,或重新运行 update.sh。"
}
# 先清理上次提交后遗留的旧 .old 目录，再创建本次升级事务目录，避免在 backing_up 前断电被误恢复成更早版本
for comp in $COMPONENTS; do
  if [ -e "$INSTALL_ROOT/$comp.old" ]; then
    if [ "$comp" = "node" ] && [ -x "$INSTALL_ROOT/bin/openbox-panel" ] && [ -s "$INSTALL_ROOT/meta.json" ] && [ ! -e "$INSTALL_ROOT/node" ]; then
      safe_rm_rf "$INSTALL_ROOT/$comp.old" || die "清理遗留的 ${comp}.old 失败。"
    elif [ ! -e "$INSTALL_ROOT/$comp" ]; then
      mv "$INSTALL_ROOT/$comp.old" "$INSTALL_ROOT/$comp" || die "恢复遗留的 ${comp}.old 失败。"
    else
      safe_rm_rf "$INSTALL_ROOT/$comp.old" || die "清理遗留的 ${comp}.old 失败。"
    fi
  fi
done
# 持久化升级事务目录（位于 $INSTALL_ROOT/.update-tx，断电/SIGKILL 后重启由 recover_interrupted_upgrade 读回）
safe_rm_rf "$UPGRADE_TX"
(umask 077; mkdir -p "$UPGRADE_TX/initd-backup") || swap_failed "无法创建升级事务目录。"
printf '%s\n' "$COMPONENTS" > "$UPGRADE_TX/components" || swap_failed "无法记录升级组件清单。"
printf '%s\n' "${OLD_VERSION:-}" > "$UPGRADE_TX/old_version" || swap_failed "无法记录旧版本号。"
: > "$UPGRADE_TX/swapped" || swap_failed "无法初始化升级组件日志。"
: > "$UPGRADE_TX/new_only" || swap_failed "无法初始化新增组件日志。"
[ -e "$INSTALL_ROOT/meta.json" ] && { copy_upgrade_file "$INSTALL_ROOT/meta.json" "$UPGRADE_TX/initd-backup/meta.json" || swap_failed "无法持久化备份 meta.json。"; }
for _script in update.sh uninstall.sh; do
  [ -e "$INSTALL_ROOT/$_script" ] && { copy_upgrade_file "$INSTALL_ROOT/$_script" "$UPGRADE_TX/initd-backup/$_script" || swap_failed "无法持久化备份 ${_script}。"; }
done
for _initd in openbox openbox-panel; do
  if [ -e "$INITD_DIR/$_initd$INITD_SUFFIX" ]; then
    copy_upgrade_file "$INITD_DIR/$_initd$INITD_SUFFIX" "$UPGRADE_TX/initd-backup/$_initd" || swap_failed "无法持久化备份 $INITD_DIR/$_initd${INITD_SUFFIX}。"
  fi
done
if [ "$_panel_was_up" = 1 ]; then
  printf '1\n' > "$UPGRADE_TX/restart-panel" || swap_failed "无法记录升级前的面板状态。"
fi
snapshot_upgrade_database || swap_failed "无法备份 SQLite 数据库，未替换任何组件。"
write_upgrade_tx_state "backing_up" || swap_failed "无法写入升级事务阶段。"

for comp in $COMPONENTS; do
  if [ -e "$INSTALL_ROOT/$comp" ]; then
    mv "$INSTALL_ROOT/$comp" "$INSTALL_ROOT/$comp.old" || swap_failed "无法备份旧的 ${comp}。"
  fi
done
write_upgrade_tx_state "swapping" || swap_failed "无法更新升级事务阶段。"
for comp in $COMPONENTS; do
  if [ -e "$STAGE_DIR/$comp" ]; then
    SWAPPED_NEW="$SWAPPED_NEW $comp"
    printf '%s\n' "$comp" >> "$UPGRADE_TX/swapped" || swap_failed "无法记录已替换组件 ${comp}。"
    if [ ! -e "$INSTALL_ROOT/$comp.old" ]; then
      printf '%s\n' "$comp" >> "$UPGRADE_TX/new_only" || swap_failed "无法记录新增组件 ${comp}。"
    fi
    mv "$STAGE_DIR/$comp" "$INSTALL_ROOT/$comp" || swap_failed "替换 $comp 失败(可能是磁盘空间不足)。"
  fi
done
# 换不上就整体回退:组件已经是新的,meta 还是旧的的话版本号、组件核对(下次升级按它算复用)都会错(GPT 复核第四项)
mv "$STAGE_DIR/meta.json" "$INSTALL_ROOT/meta.json" || swap_failed "替换 meta.json 失败。"
# uninstall.sh 随产物分发(LuCI 兜底页要调它),升级时一并刷新,免得留着旧版本的
# 卸载逻辑去清理新版本铺下的东西。
if [ -e "$STAGE_DIR/uninstall.sh" ]; then
  mv "$STAGE_DIR/uninstall.sh" "$INSTALL_ROOT/uninstall.sh" && chmod +x "$INSTALL_ROOT/uninstall.sh" || \
    warn "uninstall.sh 替换失败,可继续使用旧版卸载脚本。"
fi
# update.sh 同理:自己也随产物分发,升级时一并刷新,免得下次升级还在跑旧逻辑。
# 此刻实际在跑的是 /tmp 里的迁移副本(见文件头自迁移小节),这里动的是
# $INSTALL_ROOT/update.sh——不是当前进程正在读的那个文件,替换安全。
if [ -e "$STAGE_DIR/update.sh" ]; then
  mv "$STAGE_DIR/update.sh" "$INSTALL_ROOT/update.sh" && chmod +x "$INSTALL_ROOT/update.sh" || \
    warn "update.sh 替换失败,可继续使用旧版升级脚本。"
fi

# 发布产物在 CI runner 上打包,tar 里的属主 uid/gid 是 runner 的,不是这台路由器的
# root(0);统一改回 0:0,避免残留一个陌生 uid(P6 终审 Minor)。
chown -R 0:0 "$INSTALL_ROOT" || warn "重置 $INSTALL_ROOT 属主为 root 失败,可能不影响使用。"


info "重新铺装 init 脚本与 LuCI 文件..."
if [ "$PLATFORM" = "systemd" ]; then
  chmod +x "$INSTALL_ROOT/debian/bin/"* "$INSTALL_ROOT/debian/shim/"* 2>/dev/null || true
  cp "$INSTALL_ROOT/debian/systemd/openbox.service" "$INITD_DIR/openbox.service" || swap_failed "无法安装 $INITD_DIR/openbox.service。"
  cp "$INSTALL_ROOT/debian/systemd/openbox-panel.service" "$INITD_DIR/openbox-panel.service" || swap_failed "无法安装 $INITD_DIR/openbox-panel.service。"
  chmod 644 "$INITD_DIR/openbox.service" "$INITD_DIR/openbox-panel.service" 2>/dev/null || true
  systemctl daemon-reload >/dev/null 2>&1 || swap_failed "systemd 无法加载新单元，不能确认面板与升级脚本使用同一状态目录。"
else
  cp "$INSTALL_ROOT/openwrt/initd/openbox" "$INITD_DIR/openbox" || swap_failed "无法安装 $INITD_DIR/openbox。"
  cp "$INSTALL_ROOT/openwrt/initd/openbox-panel" "$INITD_DIR/openbox-panel" || swap_failed "无法安装 $INITD_DIR/openbox-panel。"
  chmod +x "$INITD_DIR/openbox" "$INITD_DIR/openbox-panel"
fi
# 旧版本(.old)先留着:新版本的面板真的起来了才删(见下方),起不来还能整体回退
write_upgrade_tx_state "verifying" || swap_failed "无法记录升级健康检查阶段。"
info "rollback-check installed $NEW_VERSION"
# ---- swap:end ----

if [ "$PLATFORM" = "openwrt" ]; then
mkdir -p /www/luci-static/resources/view/openbox || warn "无法创建 LuCI 视图目录(不影响面板本身,LuCI 页面可能是旧的)。"
# 按目录拷,不写死文件名(理由同 install.sh:视图文件会改名来绕开浏览器缓存)
cp "$INSTALL_ROOT/openwrt/luci/htdocs/luci-static/resources/view/openbox/"*.js \
  /www/luci-static/resources/view/openbox/ || warn "无法安装 LuCI 视图文件(不影响面板本身,LuCI 页面可能是旧的)。"
chmod 644 /www/luci-static/resources/view/openbox/*.js 2>/dev/null || true
# 改名前的老视图文件(v0.1.215 及更早叫 status.js):菜单已经不指它了,留着只会让人
# 以为还有一个旧页面。面板 init 脚本里也兜了一次,这里顺手清掉。
rm -f /www/luci-static/resources/view/openbox/status.js 2>/dev/null || true

mkdir -p /usr/share/luci/menu.d || warn "无法创建 LuCI 菜单目录(不影响面板本身,LuCI 页面可能是旧的)。"
cp "$INSTALL_ROOT/openwrt/luci/root/usr/share/luci/menu.d/luci-app-openbox.json" \
  /usr/share/luci/menu.d/luci-app-openbox.json || warn "无法安装 LuCI 菜单文件(不影响面板本身,LuCI 页面可能是旧的)。"
chmod 644 /usr/share/luci/menu.d/luci-app-openbox.json 2>/dev/null || true
if [ -f "$INSTALL_ROOT/openwrt/bin/luci-compat.sh" ]; then
  . "$INSTALL_ROOT/openwrt/bin/luci-compat.sh"
  openbox_install_luci_compat "$INSTALL_ROOT" || warn "无法安装 Lua LuCI 兼容入口,请直接访问 Open-Box 面板。"
fi

mkdir -p /usr/share/rpcd/acl.d || warn "无法创建 rpcd ACL 目录(不影响面板本身,LuCI 页面可能是旧的)。"
# 先比对再覆盖:rpcd 只有在 ACL 真的变了时才需要重启,而重启 rpcd 会清空它内存里的
# 全部 LuCI 会话——用户每升一次级就被踢回登录页(实测反馈:「更新之后,一定要重新
# 登录?」)。ACL 文件多数升级里根本没动,那种情况不该付出重新登录的代价。
_ACL_SRC="$INSTALL_ROOT/openwrt/luci/root/usr/share/rpcd/acl.d/luci-app-openbox.json"
_ACL_DST=/usr/share/rpcd/acl.d/luci-app-openbox.json
_acl_changed=0
if [ ! -f "$_ACL_DST" ] || ! cmp -s "$_ACL_SRC" "$_ACL_DST"; then
  _acl_changed=1
fi
cp "$_ACL_SRC" "$_ACL_DST" || warn "无法安装 rpcd ACL 文件(不影响面板本身,LuCI 页面可能是旧的)。"
chmod 644 "$_ACL_DST" 2>/dev/null || true

fi

# 命令行 open-box(SSH 下看面板密码 / 检查升级)。OpenWrt 放 /usr/bin,Debian 放 /usr/local/bin(CLI_LINK)。
# 不覆盖别人放在那里的真文件;建不了只警告。面板的 init 脚本每次启动也会补一次(从不认识这个文件的老版本升上来时靠它)
if [ -f "$INSTALL_ROOT/openwrt/bin/open-box" ] && { [ ! -e "$CLI_LINK" ] || [ -L "$CLI_LINK" ]; }; then
  chmod +x "$INSTALL_ROOT/openwrt/bin/open-box" 2>/dev/null || true
  ln -sf "$INSTALL_ROOT/openwrt/bin/open-box" "$CLI_LINK" 2>/dev/null || warn "无法创建 $CLI_LINK(不影响面板)。"
fi

# 用 -rf 而不是 -f:OpenWrt <=22.03 的 Lua 版 LuCI 里 /tmp/luci-modulecache 是
# 目录,rm -f 对目录返回非零,在 set -eu 下会直接中止脚本(P6 终审 Important 4)。
# 菜单/视图文件的变化靠清缓存即可生效,不需要动 rpcd。
if [ "$PLATFORM" = "openwrt" ]; then
rm -rf /tmp/luci-*cache* 2>/dev/null || true
if [ "$_acl_changed" = "1" ] && [ -x /etc/init.d/rpcd ]; then
  info "rpcd 权限文件有变化,重启 rpcd(LuCI 需要重新登录一次)..."
  /etc/init.d/rpcd restart >/dev/null 2>&1 || warn "重启 rpcd 失败,LuCI 页面权限可能要等下次重启路由器后才生效。"
fi
fi


info "启动面板..."
if [ "$PLATFORM" = "openwrt" ]; then
  RETRY_HINT="可稍后在 LuCI → 服务 → Open-Box 中重试"
  PANEL_LOG_HINT="logread | grep openbox-panel"
else
  RETRY_HINT="可稍后用 systemctl status openbox-panel 查看原因"
  PANEL_LOG_HINT="journalctl -u openbox-panel -n 50"
fi
"$PANEL_SVC" enable || warn "设置面板开机自启失败,${RETRY_HINT}。"
_upgrade_failure=""
if ! "$PANEL_SVC" start; then
  info "rollback-check startup-failed $NEW_VERSION"
  _upgrade_failure="新面板启动命令失败"
else
  PANEL_STARTED=1
  info "等待新版本的面板应答..."
  if ! panel_healthy "${OPENBOX_UPDATE_HEALTH_WAIT:-90}" "$NEW_VERSION"; then
    info "rollback-check startup-failed $NEW_VERSION"
    _upgrade_failure="新面板进程或版本校验失败"
  elif [ ! -s "$INSTALL_ROOT/meta.json" ] || ! grep -q '"version"' "$INSTALL_ROOT/meta.json" 2>/dev/null || { [ -e "$INSTALL_ROOT/data/openbox.sqlite" ] && [ ! -s "$INSTALL_ROOT/data/openbox.sqlite" ]; }; then
    _upgrade_failure="新面板配置不可读"
  elif ! restart_core; then
    _upgrade_failure="$CORE_MSG"
  fi
fi
if [ -n "$_upgrade_failure" ]; then
  warn "${_upgrade_failure}，整体回退到 ${OLD_VERSION:-升级前的版本}..."
  write_status committing "" "" "${_upgrade_failure}，正在回退到 ${OLD_VERSION:-升级前的版本}"
  # 部署可能启动了一半，不能在新服务仍运行时换回旧文件。
  stop_core_for_commit
  stop_update_panel || die "${_upgrade_failure}，无法停止新面板，已保留 .old 和升级事务。"
  PANEL_STARTED=0
  openbox_clear_wan_rules
  if rollback_components; then
    "$PANEL_SVC" start >/dev/null 2>&1 || die "${_upgrade_failure}，旧文件已还原，但原面板启动失败。"
    PANEL_STARTED=1
    restart_core || die "${_upgrade_failure}，旧文件已还原，但原服务未恢复。$CORE_MSG"
    info "rollback-check restored ${OLD_VERSION:-unknown}"
    die "${_upgrade_failure}，已整体回退到 ${OLD_VERSION:-升级前的版本}。$CORE_MSG 请检查 ${PANEL_LOG_HINT}。"
  fi
  die "${_upgrade_failure}，回退也失败了(没能挪回:$_rb_failed)，请检查 $INSTALL_ROOT 下对应的 .old 目录。"
fi
# 先原子删除事务标记，再清理快照和 .old。清理中断也不会用残缺快照回退新版本。
rm -f "$UPGRADE_TX/state" || die "无法提交升级事务，请检查安装目录权限。"
[ -d "$UPGRADE_TX" ] && safe_rm_rf "$UPGRADE_TX"
for comp in $COMPONENTS; do
  [ -e "$INSTALL_ROOT/$comp.old" ] && safe_rm_rf "$INSTALL_ROOT/$comp.old"
done
[ -x "$INSTALL_ROOT/bin/openbox-panel" ] && rm -f "$INSTALL_ROOT/data/node-preload" 2>/dev/null || true

write_status done "" "" "升级完成:$NEW_VERSION;$CORE_MSG"

echo ""
echo "Open-Box 已升级到 ${NEW_VERSION}。"
echo "面板已重新启动;$CORE_MSG"
echo ""
