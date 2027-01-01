#!/bin/bash
# ================================================================
# diy-part1.sh —— 源码准备阶段：打补丁 + 注入外部包
#
# 运行时机：feeds install 之后、defconfig 之前；工作目录 = 源码根目录。
# 由 workflow 的 plugins 输入注入 DIY_PLUGINS，共四种取值：
#   none（默认）   ttyd 补丁 + xxstyle 主题 + IPTV 依赖 + ZMesh 套件
#   common        above + KMS(vlmcsd) + lumen + lucky（前端 + 后端）
#   all           above + ddns-go + PLUGINS 表全部插件及其后端依赖
#   <包名列表>     始终层 + 显式指定的插件（空格分隔，如 "luci-app-tailscale"）
#
# 【关键约定】外部包要真正装进固件必须同时满足：
#   1) 拷进已注册 feed 并建 package/feeds/<feed>/<pkg> 符号链接，
#      否则 apk 索引（PACKAGE_SUBDIRS）扫不到 —— package/custom 不在扫描列表；
#   2) configs/*.config 中存在对应的 CONFIG_PACKAGE_<包名>=y。
#   另注：./scripts/feeds install 读的是 feeds update 阶段的旧索引，动态拷入的
#   新包不在其中，会静默跳过、不建符号链接，因此本脚本一律手动 ln。
#
# 脚本分四部分：通用函数 → 始终层 → 模式分流 → common / all 层。
# ================================================================

set -u

# ---------- 全局配置 ----------
MODE="${DIY_PLUGINS:-none}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=========================================="
echo "拉取可选插件 (diy-part1.sh): ${MODE}"
echo "=========================================="

# ================================================================
# 第一部分：通用函数
# ================================================================

# 浅克隆仓库；$1=url $2=目标目录 $3=分支（可空则用默认分支）
clone() {
  local url="$1" dir="$2" br="$3"
  if [ -n "$br" ]; then
    git clone --depth 1 -b "$br" "$url" "$dir" >/dev/null 2>&1
  else
    git clone --depth 1 "$url" "$dir" >/dev/null 2>&1
  fi
}

# 源码树中是否已存在同名包；同时识别实体目录与 feeds install 建的符号链接
pkg_present() { find package -maxdepth 6 \( -type d -o -type l \) -name "$1" 2>/dev/null | grep -q .; }

# 【luci feed 模式】拷包进 luci feed 并建符号链接，使其进入 apk 索引
# $1=含 Makefile 的源目录  $2=包名  $3=feed 内目录（默认 feeds/luci/extra）
inject_luci_pkg() {
  local src="$1" name="$2" feed_dir="${3:-feeds/luci/extra}"
  if [ -f "package/feeds/luci/$name/Makefile" ]; then
    echo "跳过 $name：luci feed 符号链接已就绪"
    return 0
  fi
  [ -f "$src/Makefile" ] || { echo "::warning::$name 无 Makefile，跳过"; return 0; }
  mkdir -p "$feed_dir" package/feeds/luci
  rm -rf "package/custom/$name"   # 清理旧缓存里错误注入的副本，避免同名包重复
  [ -d "$feed_dir/$name" ] || cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/luci/$name"
  echo "✅ $name -> $feed_dir/$name (+ luci feed 符号链接)"
}

# 【packages feed 模式】拷包进 packages feed 并建符号链接
# $1=含 Makefile 的源目录  $2=包名  $3=feed 内子目录（如 net）
inject_packages_pkg() {
  local src="$1" name="$2" feed_dir="feeds/packages/$3"
  if [ -d "$feed_dir/$name" ] && [ -e "package/feeds/packages/$name" ]; then
    echo "跳过 $name：packages feed 目录与符号链接均已就绪"
    return 0
  fi
  [ -f "$src/Makefile" ] || {
    echo "::warning::$name 源文件缺失，跳过（apk install 可能报 no such package）"
    return 0
  }
  mkdir -p "$feed_dir" package/feeds/packages
  rm -rf "package/custom/$name"   # 清理旧缓存里错误注入的副本，避免同名包重复
  [ -d "$feed_dir/$name" ] || cp -r "$src" "$feed_dir/$name"
  ln -sfn "../../../$feed_dir/$name" "package/feeds/packages/$name"
  if [ -f "package/feeds/packages/$name/Makefile" ]; then
    echo "✅ $name: $feed_dir + package 符号链接就绪"
  else
    echo "::error::$name 符号链接无效，依赖将缺失"
  fi
}

# ================================================================
# 第二部分：始终层（与 MODE 无关，三档都执行）
# ================================================================

# ---- 2.1 ttyd 修复：libwebsockets 5.1.0 下启动后立即退出 ----
# 两套源码 feed 锁定的 packages 提交里 ttyd 仍是 1.7.7-r1，搭配 libwebsockets
# 5.1.0 时会打印 "Listening on port: 7681" 后立即退出（openwrt/packages#31418），
# LuCI 终端因此提示连接被拒绝。这里按上游修复补丁并提升 PKG_RELEASE；
# 若后续 feed 已自带修复则跳过。
TTYD_FIX_PATCH="$SCRIPT_DIR/scripts/ttyd/110-run-libuv-loop-directly.patch"
if [ -f "$TTYD_FIX_PATCH" ]; then
  for ttyd_dir in $(find feeds -maxdepth 4 -type d -name ttyd 2>/dev/null); do
    [ -f "$ttyd_dir/Makefile" ] || continue
    grep -q '^PKG_NAME:=ttyd$' "$ttyd_dir/Makefile" || continue
    if [ -f "$ttyd_dir/patches/110-run-libuv-loop-directly.patch" ]; then
      echo "跳过 ttyd 修复：feed 已自带补丁 ($ttyd_dir)"
      continue
    fi
    grep -q '^PKG_VERSION:=1\.7\.7$' "$ttyd_dir/Makefile" || continue
    grep -q '^PKG_RELEASE:=1$' "$ttyd_dir/Makefile" || continue
    mkdir -p "$ttyd_dir/patches"
    cp "$TTYD_FIX_PATCH" "$ttyd_dir/patches/110-run-libuv-loop-directly.patch"
    sed -i 's/^PKG_RELEASE:=1$/PKG_RELEASE:=2/' "$ttyd_dir/Makefile"
    echo "✅ ttyd 已打 libwebsockets 5.1 修复补丁 -> $ttyd_dir"
  done
fi

# ---- 2.2 XxStyle 主题 4 件套（luci feed）----
# xxosdev/luci-theme-xxstyle v1.3.1，别人 PT1570 固件同款；默认主题切换由
# diy-part2.sh 的 97-luci-theme-default 负责。
XXSTYLE_PKGS="luci-theme-xxstyle luci-app-xxstyle xxstyle-data xxstyle-stun"
XX_FEED_DIR="feeds/luci/xxstyle-suite"
need_xxstyle=0
for p in $XXSTYLE_PKGS; do [ -f "package/feeds/luci/$p/Makefile" ] || need_xxstyle=1; done
if [ "$need_xxstyle" -eq 1 ]; then
  xxtmp="$(mktemp -d)/xxstyle"
  if clone "https://github.com/xxosdev/luci-theme-xxstyle" "$xxtmp" "main" && [ -d "$xxtmp/packages" ]; then
    for p in $XXSTYLE_PKGS; do
      inject_luci_pkg "$xxtmp/packages/$p" "$p" "$XX_FEED_DIR"
    done
  else
    echo "::warning::XxStyle 套件拉取失败，固件将不含 xxstyle 主题"
  fi
else
  echo "XxStyle 4 件套 luci feed 符号链接已齐全，跳过拉取"
fi

# ---- 2.3 IPTV v2 依赖（packages feed）----
# luci-app-rtl9617c-iptv-v2 在 common.config 始终层勾选，其依赖 msd_lite /
# rtp2httpd 只存在于 ImmortalWrt 的 packages feed；lyq1996 源锁定的是 OpenWrt
# 官方 packages（不含这两个包），defconfig 会静默丢弃缺失依赖，直到 apk install
# 才报 "no such package" 使编译失败。ImmortalWrt 源自带，靠 pkg_present 跳过。
IPTV_SRC=""
for p in msd_lite rtp2httpd; do
  if [ -d "feeds/packages/net/$p" ] && [ -e "package/feeds/packages/$p" ]; then
    echo "跳过 $p：packages feed 目录与符号链接均已就绪"
    continue
  fi
  # 两个包都在同一上游仓库，只需 clone 一次
  if [ -z "$IPTV_SRC" ]; then
    IPTV_SRC="$(mktemp -d)/packages"
    clone "https://github.com/immortalwrt/packages" "$IPTV_SRC" "master" \
      || echo "::warning::IPTV 依赖源拉取失败，固件将缺 msd_lite/rtp2httpd"
  fi
  src=""
  for cand in "$IPTV_SRC/net/$p" "$IPTV_SRC/packages/net/$p"; do
    [ -f "$cand/Makefile" ] && { src="$cand"; break; }
  done
  inject_packages_pkg "$src" "$p" "net"
done

# ---- 2.4 ZMesh 跨厂商 Mesh 套件（luci + packages feed，始终层）----
# xxosdev/zmesh：luci-app-zmesh 前端（luci feed）+ zmesh/ 目录下的单 Makefile
#   定义 zmeshd-ir / zmeshd / zmesh-ctl / zmesh-mod-* 共 10 个包（packages feed）；
#   luci-app-zmesh 的 LUCI_DEPENDS:=+luci-base +rpcd-mod-ucode +zmeshd +zmesh-ctl，
#   zmeshd 又 DEPENDS:=+ip-bridge +zmeshd-ir，依赖链上游自带，只需注入这三个目录。
# xxosdev/zmesh-agent：zmesh-agent 受控端微代理（packages feed），纯 C11 零外部库依赖；
#   与本机 zmeshd 运行时自动互斥（controller 角色下 agent 退让），可同时编译进固件。
ZM_LUCI_OK=0
ZM_PKG_OK=0
ZM_AGENT_OK=0
[ -f "package/feeds/luci/luci-app-zmesh/Makefile" ] && ZM_LUCI_OK=1
[ -f "package/feeds/packages/zmesh/Makefile" ] && ZM_PKG_OK=1
[ -f "package/feeds/packages/zmesh-agent/Makefile" ] && ZM_AGENT_OK=1
if [ "$ZM_LUCI_OK" -eq 0 ] || [ "$ZM_PKG_OK" -eq 0 ]; then
  zmtmp="$(mktemp -d)/zmesh"
  if clone "https://github.com/xxosdev/zmesh" "$zmtmp" "main"; then
    inject_luci_pkg "$zmtmp/luci-app-zmesh" "luci-app-zmesh" "feeds/luci/zmesh-suite"
    inject_packages_pkg "$zmtmp/zmesh" "zmesh" "net"
  else
    echo "::warning::zmesh 拉取失败，固件将不含 zmeshd/luci-app-zmesh"
  fi
else
  echo "跳过 zmesh：luci-app-zmesh + zmesh 符号链接已就绪"
fi
if [ "$ZM_AGENT_OK" -eq 0 ]; then
  zamt="$(mktemp -d)/zmesh-agent"
  if clone "https://github.com/xxosdev/zmesh-agent" "$zamt" "main"; then
    inject_packages_pkg "$zamt/zmesh-agent" "zmesh-agent" "net"
  else
    echo "::warning::zmesh-agent 拉取失败，固件将不含 zmesh-agent"
  fi
else
  echo "跳过 zmesh-agent：zmesh-agent 符号链接已就绪"
fi

# ================================================================

# >>> ponwrt-builder: extra-ci-plugins >>>
# 本段由 PonWrt Builder 自动维护：独立于 PLUGINS 表与插件档位，
# 即使 plugins=none 也会在「模式分流」之前执行，确保所选主题/外部插件源码被注入。
if [ ! -f "package/feeds/luci/luci-theme-aurora/Makefile" ] && ! pkg_present "luci-theme-aurora"; then
  _pb_tmp="$(mktemp -d)/luci-theme-aurora"
  if clone "https://github.com/eamonxg/luci-theme-aurora" "$_pb_tmp" "master"; then
    _pb_src=""
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/luci-theme-aurora/Makefile" ] && _pb_src="$_pb_tmp/luci-theme-aurora"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/Makefile" ] && _pb_src="$_pb_tmp"
    if [ -n "$_pb_src" ]; then inject_luci_pkg "$_pb_src" "luci-theme-aurora"; else echo "::warning::luci-theme-aurora 未找到 Makefile，跳过"; fi
  else
    echo "::warning::luci-theme-aurora 源码拉取失败，跳过"
  fi
fi
if [ ! -f "package/feeds/luci/luci-app-mosdns/Makefile" ] && ! pkg_present "luci-app-mosdns"; then
  _pb_tmp="$(mktemp -d)/luci-app-mosdns"
  if clone "https://github.com/sbwml/luci-app-mosdns" "$_pb_tmp" "v5"; then
    _pb_src=""
    [ -f "$_pb_tmp/luci-app-mosdns/Makefile" ] && _pb_src="$_pb_tmp/luci-app-mosdns"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/luci-app-mosdns/Makefile" ] && _pb_src="$_pb_tmp/luci-app-mosdns"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/Makefile" ] && _pb_src="$_pb_tmp"
    if [ -n "$_pb_src" ]; then inject_luci_pkg "$_pb_src" "luci-app-mosdns"; else echo "::warning::luci-app-mosdns 未找到 Makefile，跳过"; fi
  else
    echo "::warning::luci-app-mosdns 源码拉取失败，跳过"
  fi
fi
if [ ! -f "package/feeds/luci/luci-app-tailscale/Makefile" ] && ! pkg_present "luci-app-tailscale"; then
  _pb_tmp="$(mktemp -d)/luci-app-tailscale"
  if clone "https://github.com/asvow/luci-app-tailscale" "$_pb_tmp" "main"; then
    _pb_src=""
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/luci-app-tailscale/Makefile" ] && _pb_src="$_pb_tmp/luci-app-tailscale"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/Makefile" ] && _pb_src="$_pb_tmp"
    if [ -n "$_pb_src" ]; then inject_luci_pkg "$_pb_src" "luci-app-tailscale"; else echo "::warning::luci-app-tailscale 未找到 Makefile，跳过"; fi
  else
    echo "::warning::luci-app-tailscale 源码拉取失败，跳过"
  fi
fi
if [ ! -f "package/feeds/luci/luci-app-ddns-go/Makefile" ] && ! pkg_present "luci-app-ddns-go"; then
  _pb_tmp="$(mktemp -d)/luci-app-ddns-go"
  if clone "https://github.com/xxosdev/luci-app-ddns-go" "$_pb_tmp" "main"; then
    _pb_src=""
    [ -f "$_pb_tmp/luci-app-ddns-go/Makefile" ] && _pb_src="$_pb_tmp/luci-app-ddns-go"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/luci-app-ddns-go/Makefile" ] && _pb_src="$_pb_tmp/luci-app-ddns-go"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/Makefile" ] && _pb_src="$_pb_tmp"
    if [ -n "$_pb_src" ]; then inject_luci_pkg "$_pb_src" "luci-app-ddns-go"; else echo "::warning::luci-app-ddns-go 未找到 Makefile，跳过"; fi
  else
    echo "::warning::luci-app-ddns-go 源码拉取失败，跳过"
  fi
fi
if [ ! -f "package/feeds/luci/luci-app-watchdog/Makefile" ] && ! pkg_present "luci-app-watchdog"; then
  _pb_tmp="$(mktemp -d)/luci-app-watchdog"
  if clone "https://github.com/sirpdboy/luci-app-watchdog" "$_pb_tmp" "main"; then
    _pb_src=""
    [ -f "$_pb_tmp/luci-app-watchdog/Makefile" ] && _pb_src="$_pb_tmp/luci-app-watchdog"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/luci-app-watchdog/Makefile" ] && _pb_src="$_pb_tmp/luci-app-watchdog"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/Makefile" ] && _pb_src="$_pb_tmp"
    if [ -n "$_pb_src" ]; then inject_luci_pkg "$_pb_src" "luci-app-watchdog"; else echo "::warning::luci-app-watchdog 未找到 Makefile，跳过"; fi
  else
    echo "::warning::luci-app-watchdog 源码拉取失败，跳过"
  fi
fi
if [ ! -f "package/feeds/luci/luci-app-taskplan/Makefile" ] && ! pkg_present "luci-app-taskplan"; then
  _pb_tmp="$(mktemp -d)/luci-app-taskplan"
  if clone "https://github.com/sirpdboy/luci-app-taskplan" "$_pb_tmp" "main"; then
    _pb_src=""
    [ -f "$_pb_tmp/luci-app-taskplan/Makefile" ] && _pb_src="$_pb_tmp/luci-app-taskplan"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/luci-app-taskplan/Makefile" ] && _pb_src="$_pb_tmp/luci-app-taskplan"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/Makefile" ] && _pb_src="$_pb_tmp"
    if [ -n "$_pb_src" ]; then inject_luci_pkg "$_pb_src" "luci-app-taskplan"; else echo "::warning::luci-app-taskplan 未找到 Makefile，跳过"; fi
  else
    echo "::warning::luci-app-taskplan 源码拉取失败，跳过"
  fi
fi
if [ ! -f "package/feeds/luci/luci-app-owq-wol/Makefile" ] && ! pkg_present "luci-app-owq-wol"; then
  _pb_tmp="$(mktemp -d)/luci-app-owq-wol"
  if clone "https://github.com/isalikai/luci-app-owq-wol" "$_pb_tmp" "main"; then
    _pb_src=""
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/luci-app-owq-wol/Makefile" ] && _pb_src="$_pb_tmp/luci-app-owq-wol"
    [ -z "$_pb_src" ] && [ -f "$_pb_tmp/Makefile" ] && _pb_src="$_pb_tmp"
    if [ -n "$_pb_src" ]; then inject_luci_pkg "$_pb_src" "luci-app-owq-wol"; else echo "::warning::luci-app-owq-wol 未找到 Makefile，跳过"; fi
  else
    echo "::warning::luci-app-owq-wol 源码拉取失败，跳过"
  fi
fi
# <<< ponwrt-builder: extra-ci-plugins <<<

# 第三部分：模式分流
# ================================================================
if [ "$MODE" = "none" ] || [ -z "$MODE" ]; then
  echo "none 模式：仅注入 xxstyle 主题套件 + IPTV 依赖 + ZMesh 套件，不拉任何可选插件"
  exit 0
fi

# ================================================================
# 第四部分：common / all 层
# ================================================================

# ---- 4.1 KMS（vlmcsd）—— common / all ----
# lyq 源的 openwrt feed 不带，从 immortalwrt 官方源补齐前后端。
# 前端进 luci feed、后端进 packages feed； ImmortalWrt 源自带则跳过。
case "$MODE" in
  common|all)
    if ! pkg_present luci-app-vlmcsd || ! pkg_present vlmcsd; then
      vltmp="$(mktemp -d)/vlmcsd"
      if clone "https://github.com/immortalwrt/luci" "$vltmp/luci" "master"; then
        inject_luci_pkg "$vltmp/luci/applications/luci-app-vlmcsd" luci-app-vlmcsd
      fi
      if clone "https://github.com/immortalwrt/packages" "$vltmp/pkgs" "master"; then
        inject_packages_pkg "$vltmp/pkgs/net/vlmcsd" vlmcsd net
      fi
    fi
    ;;
esac

# ---- 4.2 lumen —— common / all ----
# 与 xxstyle 同走 luci feed，不能放 package/custom。
case "$MODE" in
  common|all)
    if [ ! -f "package/feeds/luci/luci-app-lumen/Makefile" ]; then
      lmtmp="$(mktemp -d)/lumen"
      if clone "https://github.com/xxosdev/luci-app-lumen" "$lmtmp" "main"; then
        inject_luci_pkg "$lmtmp" "luci-app-lumen"
      else
        echo "::warning::luci-app-lumen 拉取失败，跳过"
      fi
    fi
    ;;
esac

# ---- 4.3 ddns-go —— 仅 all ----
# xxosdev monorepo，含前端 luci-app-ddns-go + 后端 ddns-go；lyq 源不带，
# immortalwrt 源自带会跳过。
if [ "$MODE" = "all" ]; then
  if ! pkg_present luci-app-ddns-go || ! pkg_present ddns-go; then
    ddtmp="$(mktemp -d)/ddnsgo"
    if clone "https://github.com/xxosdev/luci-app-ddns-go" "$ddtmp" "main"; then
      inject_luci_pkg "$ddtmp/luci-app-ddns-go" luci-app-ddns-go
      inject_packages_pkg "$ddtmp/ddns-go" ddns-go net
    else
      echo "::warning::ddns-go 拉取失败，跳过"
    fi
  fi
fi

# ---- 4.4 插件清单：名称|仓库|分支|子目录（可空）----
# all 模式全量启用；common 模式只拉 lucky；自定义包名模式只拉显式列出的包。
PLUGINS="
luci-app-openclash|https://github.com/vernesong/OpenClash|master|luci-app-openclash
luci-app-mosdns|https://github.com/sbwml/luci-app-mosdns|v5|luci-app-mosdns
luci-app-smartdns|https://github.com/pymumu/luci-app-smartdns|master|
luci-app-tailscale|https://github.com/asvow/luci-app-tailscale|main|
luci-app-openlist2|https://github.com/sbwml/luci-app-openlist2|main|luci-app-openlist2
luci-app-lucky|https://github.com/sirpdboy/luci-app-lucky|main|luci-app-lucky
luci-app-owq-wol|https://github.com/isalikai/luci-app-owq-wol|main|
luci-app-watchdog|https://github.com/sirpdboy/luci-app-watchdog|main|luci-app-watchdog
luci-app-taskplan|https://github.com/sirpdboy/luci-app-taskplan|main|luci-app-taskplan
luci-app-easytier|https://github.com/EasyTier/luci-app-easytier|main|luci-app-easytier
luci-app-nikki|https://github.com/nikkinikki-org/OpenWrt-nikki|main|luci-app-nikki
"

case "$MODE" in
  common) ENABLED="luci-app-lucky" ;;
  all)    ENABLED=$(printf '%s\n' "$PLUGINS" | cut -d'|' -f1 | tr '\n' ' ') ;;
  *)      ENABLED="$MODE" ;;   # 自定义包名模式
esac

# 插件表全是 luci-app-* 前端，统一注入 luci feed（源码树已有同名包则 inject 内部跳过）
add_plugin() {
  local name="$1" url="$2" br="$3" sub="$4"
  if [ -f "package/feeds/luci/$name/Makefile" ] || pkg_present "$name"; then
    echo "跳过 $name：源码树已存在同名包"
    return 0
  fi
  local tmp src=""
  tmp="$(mktemp -d)/src"
  if ! clone "$url" "$tmp" "$br"; then
    echo "::warning::$name 拉取失败，跳过"
    return 0
  fi
  if [ -n "$sub" ] && [ -f "$tmp/$sub/Makefile" ]; then
    src="$tmp/$sub"
  elif [ -f "$tmp/$name/Makefile" ]; then
    src="$tmp/$name"
  elif [ -f "$tmp/Makefile" ]; then
    src="$tmp"
  fi
  if [ -z "$src" ]; then
    echo "::warning::$name 未找到 Makefile，跳过"
    return 0
  fi
  inject_luci_pkg "$src" "$name"
}

while IFS='|' read -r name url br sub; do
  [ -z "$name" ] && continue
  case " $ENABLED " in
    *" $name "*) add_plugin "$name" "$url" "$br" "$sub" ;;
  esac
done <<EOF
$PLUGINS
EOF

# ---- 4.5 monorepo 后端依赖（packages feed）----
# 这几个前端的 LUCI_DEPENDS 指向同仓库的后端包，需一并注入。
# lucky：前端 LUCI_DEPENDS:=+lucky
case " $ENABLED " in
  *" luci-app-lucky "*)
    tmp="$(mktemp -d)/lucky"
    if clone https://github.com/sirpdboy/luci-app-lucky "$tmp" main \
       && [ -f "$tmp/lucky/Makefile" ]; then
      inject_packages_pkg "$tmp/lucky" lucky net
    fi
    ;;
esac

# watchdog：前端依赖 watchdog 本体
case " $ENABLED " in
  *" luci-app-watchdog "*)
    tmp="$(mktemp -d)/wd"
    if clone https://github.com/sirpdboy/luci-app-watchdog "$tmp" main \
       && [ -f "$tmp/watchdog/Makefile" ]; then
      inject_packages_pkg "$tmp/watchdog" watchdog net
    fi
    ;;
esac

# nikki：luci-app-nikki -> nikki -> mihomo 虚拟包，需 nikki 核心 + mihomo-meta
case " $ENABLED " in
  *" luci-app-nikki "*)
    tmp="$(mktemp -d)/nikki"
    if clone https://github.com/nikkinikki-org/OpenWrt-nikki "$tmp" main; then
      for p in nikki mihomo-meta; do
        inject_packages_pkg "$tmp/$p" "$p" net
      done
    else
      echo "::warning::nikki 依赖包拉取失败，luci-app-nikki 可能编译失败"
    fi
    ;;
esac

echo "diy-part1.sh 完成"

# >>> ponwrt-builder: istore >>>
# iStore 应用商店（linkease/istore）：仅当 configs/plugins-all.config 选中 luci-app-store 时注入源码树。
# 由 PonWrt Builder 自动追加；取消勾选 iStore 后本段会自动跳过，可保留。
if grep -q "^CONFIG_PACKAGE_luci-app-store=y" "$SCRIPT_DIR/configs/plugins-all.config" 2>/dev/null; then
  if [ ! -f "package/feeds/luci/luci-app-store/Makefile" ]; then
    istore_tmp="$(mktemp -d)/istore"
    if clone "https://github.com/linkease/istore" "$istore_tmp" "main" || clone "https://github.com/linkease/istore" "$istore_tmp" "master"; then
      for p in luci-app-store luci-lib-taskd luci-lib-xterm; do
        [ -f "$istore_tmp/luci/$p/Makefile" ] && inject_luci_pkg "$istore_tmp/luci/$p" "$p" "feeds/luci/istore-suite"
      done
      [ -f "$istore_tmp/luci/taskd/Makefile" ] && inject_packages_pkg "$istore_tmp/luci/taskd" "taskd" "utils"
    else
      echo "::warning::iStore 源码拉取失败，固件将不含 iStore"
    fi
  fi
fi
# <<< ponwrt-builder: istore <<<

# >>> ponwrt-builder: geo2txt >>>
# luci-app-mosdns（sbwml/luci-app-mosdns v5）的 LUCI_DEPENDS 含 +geo2txt，而 geo2txt 只存在于
# 同一仓库的 geo2txt/ 子目录，未一起注入会导致镜像打包阶段 apk 报 "geo2txt (no such package)"。
# 这里按需补注入（纯 C 小工具，无额外依赖）。
if [ ! -f "package/feeds/packages/geo2txt/Makefile" ] && [ ! -f "package/feeds/luci/geo2txt/Makefile" ]; then
  if [ -f "package/feeds/luci/luci-app-mosdns/Makefile" ] \
     || grep -q "^CONFIG_PACKAGE_luci-app-mosdns=y" configs/*.config .config 2>/dev/null; then
    _pb_g2t="$(mktemp -d)/geo2txt-repo"
    if clone "https://github.com/sbwml/luci-app-mosdns" "$_pb_g2t" "v5" && [ -f "$_pb_g2t/geo2txt/Makefile" ]; then
      inject_packages_pkg "$_pb_g2t/geo2txt" "geo2txt" "utils"
    else
      echo "::warning::geo2txt 注入失败，luci-app-mosdns 打包阶段可能缺少依赖"
    fi
  fi
fi
# <<< ponwrt-builder: geo2txt <<<

# >>> ponwrt-builder: pkg-compat >>>
# 第三方 LuCI 插件与其后端包的安装文件冲突处理（apk 不允许跨包覆盖同名文件）：
# 1) luci-app-mosdns（sbwml v5）自带 /etc/init.d/mosdns 与 UCI 配置方案，配套的是同仓库带补丁的
#    mosdns 包（只装二进制）；feeds 原版 mosdns 会安装自己的 /etc/init.d/mosdns，必然冲突。
#    选中 luci-app-mosdns 时用 sbwml 的 mosdns 包替换 feeds 中的原版。
# 2) luci-app-tailscale（asvow）自带 /etc/config/tailscale 与 /etc/init.d/tailscale，
#    按作者 README 从 feeds 的 tailscale Makefile 中删掉这两行的安装/注册规则。
if [ -f "package/feeds/luci/luci-app-mosdns/Makefile" ]; then
  _pb_mos_tmp="$(mktemp -d)/mosdns-repo"
  if clone "https://github.com/sbwml/luci-app-mosdns" "$_pb_mos_tmp" "v5" && [ -f "$_pb_mos_tmp/mosdns/Makefile" ]; then
    for _pb_md in $(find feeds -maxdepth 3 -type d -name mosdns 2>/dev/null); do
      if grep -q '^PKG_NAME:=mosdns$' "$_pb_md/Makefile" 2>/dev/null; then
        rm -rf "$_pb_md"
        cp -r "$_pb_mos_tmp/mosdns" "$_pb_md"
        echo "✅ 替换 feed mosdns -> sbwml 补丁版 ($_pb_md)"
      fi
    done
  else
    echo "::warning::sbwml mosdns 包拉取失败，luci-app-mosdns 打包/运行可能异常"
  fi
fi

if [ -f "package/feeds/luci/luci-app-tailscale/Makefile" ]; then
  for _pb_ts in $(find feeds -maxdepth 4 -type f -path '*/tailscale/Makefile' 2>/dev/null); do
    if grep -q '^PKG_NAME:=tailscale$' "$_pb_ts" 2>/dev/null; then
      sed -i '/\/etc\/init\.d\/tailscale/d;/\/etc\/config\/tailscale/d;' "$_pb_ts"
      echo "✅ 已从 $_pb_ts 去除 tailscale 自带 init/config 安装规则"
    fi
  done
fi
# <<< ponwrt-builder: pkg-compat <<<
