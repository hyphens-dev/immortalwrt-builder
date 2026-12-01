#!/usr/bin/env bash
# build.sh — ImmortalWrt PVE/KVM (x86_64) 自动化构建主脚本
# ---------------------------------------------------------------------------
# 流程：
#   1. 校验 config.yml（scripts/utils.sh + yq-compatible.mjs）
#   2. 克隆/更新 ImmortalWrt 源码（浅克隆，可 pin tag）
#   3. 安装 feeds（官方 feeds + custom/feeds.conf 附加 feed）
#   4. 注入本仓库的自定义内核模块（fs-virtiofs.mk）与 files/ overlay
#   5. 依据 config.yml 生成 .config（内核选项 + 包选择）
#   6. make download / make -j / make install / make image
#   7. 输出 manifest.json 供 CI 归档
#
# 环境变量：
#   SKIP_CLONE=1   跳过源码克隆（假定 openwrt/ 已存在，CI 缓存场景）
#   OUT_DIR=<dir>  产物复制目标目录（默认 dist/）
# ---------------------------------------------------------------------------

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/utils.sh
source "${SCRIPT_DIR}/utils.sh"

SRC_DIR="${SRC_DIR:-${REPO_ROOT}/openwrt}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/dist}"

# 渲染 custom/files overlay 里的占位符。
#
# 关键点：接口一律不写死。写死一个与用户网桥不同网段的地址，会表现为
# "SSH 连不上、Web 打不开"，看起来就像服务没启动。
#
# 两种网口布局（build.nic_layout）：
#   router : eth0 -> wan，eth1 -> lan
#            PVE 里对应 net0=vmbr0(WAN)、net1=vmbr1(LAN)
#   single : eth0 -> lan（单网卡旁路由，无独立 WAN）
#
# 模板占位符必须"整行精确匹配"替换：文件头的说明里也会提到这些占位符，
# 用子串匹配会把内容插到注释行处（踩过）。
render_overlay() {
  local hostname="$1"
  local layout root_pw

  layout="$(cfg build.nic_layout "router")"

  local lan_ip lan_netmask lan_prefix lan_start lan_limit
  lan_ip="$(cfg build.lan_ip "10.10.10.254")"
  lan_netmask="$(cfg build.lan_netmask "255.255.255.0")"
  lan_prefix="$(netmask_to_prefix "${lan_netmask}")"
  lan_start="$(cfg build.lan_dhcp_start "100")"
  lan_limit="$(cfg build.lan_dhcp_limit "150")"

  local wan_mode wan_ip wan_netmask wan_prefix wan_gateway wan6
  wan_mode="$(cfg build.wan_mode "dhcp")"
  wan_ip="$(cfg build.wan_ip "")"
  wan_netmask="$(cfg build.wan_netmask "255.255.255.0")"
  wan_prefix="$(netmask_to_prefix "${wan_netmask}")"
  wan_gateway="$(cfg build.wan_gateway "")"
  wan6="$(cfg build.wan6_mode "dhcpv6")"

  # ---------------- LAN：网桥端口 ----------------
  local lan_ports lan_addrs
  case "${layout}" in
    router)
      lan_ports="$(printf '\tlist ports %s' eth1)"
      ;;
    single)
      # 单网卡：eth0 直接进 br-lan，不存在独立 WAN
      lan_ports="$(printf '\tlist ports %s' eth0)"
      wan_mode="none"
      ;;
    *)
      log_warn "未知 build.nic_layout='${layout}'，按 router 处理"
      lan_ports="$(printf '\tlist ports %s' eth1)"
      ;;
  esac

  # ---------------- LAN：地址 ----------------
  # 作为主路由时 LAN 必须 static —— 它要给下游设备提供 DHCP。
  lan_addrs="$(printf '\tlist ipaddr %s/%s' "${lan_ip}" "${lan_prefix}")"

  # ---------------- WAN ----------------
  local wan_block="" d
  if [[ "${wan_mode}" != "none" ]]; then
    wan_block="config interface 'wan'"$'\n'
    wan_block+="$(printf '\toption device %s' eth0)"$'\n'
    wan_block+="$(printf '\toption proto %s' "${wan_mode}")"$'\n'

    if [[ "${wan_mode}" == "static" ]]; then
      if [[ -z "${wan_ip}" ]]; then
        log_err "build.wan_mode=static 但 build.wan_ip 为空"
        exit 1
      fi
      wan_block+="$(printf '\tlist ipaddr %s/%s' "${wan_ip}" "${wan_prefix}")"$'\n'
      if [[ -n "${wan_gateway}" ]]; then
        wan_block+="$(printf '\toption gateway %s' "${wan_gateway}")"$'\n'
      fi
    fi

    # WAN 侧 DNS 可以给多个
    while IFS= read -r d; do
      [[ -z "${d}" ]] && continue
      wan_block+="$(printf '\tlist dns %s' "${d}")"$'\n'
    done < <(cfg_list build.wan_dns 2>/dev/null || true)

    if [[ "${wan6}" == "dhcpv6" ]]; then
      wan_block+=$'\n'
      wan_block+="config interface 'wan6'"$'\n'
      wan_block+="$(printf '\toption device %s' eth0)"$'\n'
      wan_block+="$(printf '\toption proto %s' dhcpv6)"$'\n'
      wan_block+="$(printf '\toption reqaddress %s' try)"$'\n'
      wan_block+="$(printf '\toption reqprefix %s' auto)"$'\n'
      wan_block+="$(printf '\toption norelease %s' 1)"$'\n'
    fi
  fi

  substitute_block files/etc/config/network "@LAN_PORTS@" "${lan_ports}"
  substitute_block files/etc/config/network "@LAN_ADDRS@" "${lan_addrs}"
  substitute_block files/etc/config/network "@WAN_BLOCK@" "${wan_block}"

  # ---------------- dhcp 地址池 ----------------
  # 地址池的 start/limit 是相对网段的主机号，必须跟随 lan_ip 的网段，
  # 否则客户端会拿到不可达的地址（"连上了但上不了网"）。
  if [[ -f files/etc/config/dhcp ]]; then
    sed -i "s/@LAN_DHCP_START@/${lan_start}/g" files/etc/config/dhcp
    sed -i "s/@LAN_DHCP_LIMIT@/${lan_limit}/g" files/etc/config/dhcp
  fi

  # ---------------- hostname ----------------
  if [[ -f files/etc/config/system ]]; then
    sed -i "s/@HOSTNAME@/${hostname}/g" files/etc/config/system
  fi

  # ---------------- WAN 侧私有网段放行 ----------------
  # 上游 wan zone 是 input/forward REJECT。当 WAN 接的是内网路由器时，
  # 管理机在 WAN 侧会被挡住（表现：LuCI 打不开、SSH 连不上）。
  local wan_allow cidrs
  # utils.sh 只提供 cfg_bool（返回退出码），没有 to_bool，别写错
  if cfg_bool features.firewall.allow_wan_private; then
    wan_allow="true"
  else
    wan_allow="false"
  fi
  cidrs="$(cfg_list features.firewall.wan_private_cidrs 2>/dev/null || true)"
  if [[ -f files/etc/uci-defaults/99-pve-defaults ]]; then
    sed -i "s|@ALLOW_WAN_PRIVATE@|${wan_allow}|g" files/etc/uci-defaults/99-pve-defaults
    # 注意：@WAN_PRIVATE_CIDRS@ 嵌在 printf '...' 的这一行内部，
    # 不是独占一行，substitute_block（整行匹配）不适用，必须用 sed。
    local cidrs_sp
    cidrs_sp="$(echo "${cidrs}" | tr '\n' ' ' | sed 's/  */ /g; s/^ //; s/ $//')"
    sed -i "s|@WAN_PRIVATE_CIDRS@|${cidrs_sp}|g" files/etc/uci-defaults/99-pve-defaults
    if [[ "${wan_allow}" == "true" && -n "${cidrs}" ]]; then
      log_info "WAN 侧私有网段放行: $(echo "${cidrs}" | tr '\n' ' ')"
    fi
  fi

  # ---------------- nikki 第三方 apk 源 ----------------
  # apk（25.12 起）装第三方源必须同时有「源公钥」和「源地址条目」。
  # 公钥已随 custom/files/etc/apk/keys/nikki.pem 固化；这里只渲染源 URL。
  # 关闭 features.proxy.nikki 时把两者都从 overlay 删掉。
  if cfg_bool features.proxy.nikki; then
    local nikki_base nikki_arch nikki_url
    nikki_base="$(cfg features.proxy.nikki_repo_base "https://nikkinikki.pages.dev")"
    # 源目录名与 OpenWrt 的 pkgarch 一致（本项目为 x86_64）
    nikki_arch="$(cfg target.arch "x86_64")"
    nikki_url="${nikki_base}/SNAPSHOT/${nikki_arch}/nikki"

    if [[ -f files/etc/apk/repositories.d/nikki.list ]]; then
      substitute_block files/etc/apk/repositories.d/nikki.list \
        "@NIKKI_REPO_URL@" "${nikki_url}"
      log_info "nikki 源已配置: ${nikki_url}"
      log_info "  apk 公钥: /etc/apk/keys/nikki.pem"
    else
      log_warn "缺少 custom/files/etc/apk/repositories.d/nikki.list，跳过 nikki 源配置"
    fi
  else
    rm -f files/etc/apk/repositories.d/nikki.list
    rm -f files/etc/apk/keys/nikki.pem
    # 目录空了也删掉，避免镜像里留一个无意义的空 repositories.d/keys
    rmdir files/etc/apk/repositories.d 2>/dev/null || true
    rmdir files/etc/apk/keys 2>/dev/null || true
    rmdir files/etc/apk 2>/dev/null || true
  fi

  # ---------------- root 密码 ----------------
  root_pw="$(cfg build.root_password "")"
  if [[ -n "${root_pw}" ]]; then
    sed -i "s|@ROOT_PASSWORD@|${root_pw}|g" files/etc/uci-defaults/99-pve-defaults
    log_info "已设置首次启动的 root 密码（请登录后立即 passwd 修改）"
  else
    rm -f files/etc/uci-defaults/99-pve-defaults
    log_warn "build.root_password 为空：root 将无密码，dropbear 会拒绝密码登录"
    log_warn "此时请通过 LuCI 或 PVE 串口控制台设置密码后再 SSH"
  fi

  log_info "overlay 已渲染: layout=${layout}, wan=${wan_mode}, lan=${lan_ip}/${lan_prefix}"
}

# 把模板里的"整行"占位符替换成多行内容
# 用法: substitute_block <文件> <占位符> <内容>
substitute_block() {
  local file="$1" placeholder="$2" content="$3"
  local tmp_content tmp_out

  tmp_content="$(mktemp)"
  tmp_out="$(mktemp)"

  # 内容为空时保留空文件，即删除该占位符所在行
  if [[ -n "${content}" ]]; then
    printf '%s\n' "${content}" > "${tmp_content}"
  fi

  awk -v want="${placeholder}" -v src="${tmp_content}" '
    $0 == want { while ((getline line < src) > 0) print line; next }
    { print }
  ' "${file}" > "${tmp_out}"

  mv "${tmp_out}" "${file}"
  rm -f "${tmp_content}"
}

# "255.255.255.0" -> 24
netmask_to_prefix() {
  local mask="$1" prefix=0 octet
  local IFS=.
  for octet in ${mask}; do
    case "${octet}" in
      255) prefix=$((prefix + 8)) ;;
      254) prefix=$((prefix + 7)) ;;
      252) prefix=$((prefix + 6)) ;;
      248) prefix=$((prefix + 5)) ;;
      240) prefix=$((prefix + 4)) ;;
      224) prefix=$((prefix + 3)) ;;
      192) prefix=$((prefix + 2)) ;;
      128) prefix=$((prefix + 1)) ;;
      0) ;;
      *) log_warn "非标准子网掩码 ${mask}，按 /24 处理"; printf '24'; return 0 ;;
    esac
  done
  printf '%s' "${prefix}"
}

# 构建前检查可用空间：全量 x86_64 + LuCI 构建需要约 12-18GB，
# 空间不足时应在 30 秒内明确失败，而不是编译两小时后
# 在 make install/image 阶段报 "No space left on device"。
check_disk_space() {
  local need_gb="${1:-12}"
  local avail_gb
  avail_gb="$(df -BG --output=avail "${SRC_DIR:-${REPO_ROOT}}" 2>/dev/null | tail -1 | tr -dc '0-9')"
  [[ -n "${avail_gb}" ]] || { log_warn "无法读取磁盘可用空间，跳过检查"; return 0; }
  log_info "磁盘可用空间: ${avail_gb}G（建议 >= ${need_gb}G）"
  df -h "${SRC_DIR:-${REPO_ROOT}}" | sed 's/^/        /' >&2
  if (( avail_gb < need_gb )); then
    log_err "磁盘空间不足: 可用 ${avail_gb}G < 需要 ${need_gb}G"
    log_err "处理方法：减少选择的软件包 / 关闭 features.* 项 / 使用更大磁盘的 runner"
    exit 1
  fi
}

main() {
  log_info "=== ImmortalWrt PVE Builder ==="
  validate_config
  check_disk_space "${BUILD_MIN_DISK_GB:-12}"

  local repo branch tag board subtarget profile hostname lan_ip
  repo="$(cfg_required source.repo)"
  branch="$(cfg_required source.branch)"
  tag="$(cfg source.tag "")"
  board="$(cfg_required target.board)"
  subtarget="$(cfg_required target.subtarget)"
  profile="$(cfg target.profile generic)"
  hostname="$(cfg build.hostname immortalwrt-pve)"
  lan_ip="$(cfg build.lan_ip 192.168.100.1)"

  # --------------------------------------------------------------- 1. clone
  if [[ "${SKIP_CLONE:-0}" != "1" ]]; then
    if [[ ! -d "${SRC_DIR}/.git" ]]; then
      log_info "克隆源码 ${repo} (${tag:-${branch}}) ..."
      git clone --depth=1 --branch "${tag:-${branch}}" "${repo}" "${SRC_DIR}"
    else
      log_info "复用已有源码树: ${SRC_DIR}"
    fi
  fi
  cd "${SRC_DIR}"

  # --------------------------------------------------------------- 2. feeds
  log_info "安装 feeds ..."
  # 追加而不是覆盖 custom/feeds.conf。
  # 上游 feeds.conf.default 在不同版本里格式不同：24.10 用 `;<branch>`，
  # 25.12 用 `^<commit>` 并多一个 video feed。整体覆盖会把旧版本的 feed
  # 塞进新源码树，导致 luci/packages 与内核不匹配。
  if [[ -f "${REPO_ROOT}/custom/feeds.conf" ]]; then
    log_info "追加自定义 feeds: ${REPO_ROOT}/custom/feeds.conf"
    while IFS= read -r line; do
      # 跳过空行与注释
      [[ -z "${line}" || "${line}" =~ ^[[:space:]]*# ]] && continue
      if grep -qxF "${line}" feeds.conf.default 2>/dev/null; then
        log_info "  feed 已存在，跳过: ${line}"
        continue
      fi
      printf '%s\n' "${line}" >> feeds.conf.default
      log_info "  已追加: ${line}"
    done < "${REPO_ROOT}/custom/feeds.conf"
  fi
  ./scripts/feeds update -a
  ./scripts/feeds install -a

  # -------------------------------------------------- 3. 自定义包 & overlay
  log_info "注入自定义包与文件 overlay ..."
  # 内核模块包必须放到 package/kernel/linux/modules/（OpenWrt 的
  # SCAN_DEPS=modules/*.mk 就是相对这个目录扫描的）。放到 package/kernel/
  # 下不会被扫描到，包静默不存在，.config 里的 CONFIG_PACKAGE_* 会被丢弃。
  mkdir -p package/kernel/linux/modules
  cp -f "${REPO_ROOT}"/package/kernel/linux/modules/*.mk         package/kernel/linux/modules/ 2>/dev/null || true
  # files overlay（sysctl、network、hotplug 等直接进 rootfs）
  rm -rf files
  cp -r "${REPO_ROOT}/custom/files" files

  render_overlay "${hostname}"

  # --------------------------------------------------------- 4. dotconfig
  log_info "生成 .config ..."
  generate_dotconfig

  # ------------------------------------------------------------ 5. build
  local jobs
  jobs="$(jobs_count)"
  log_info "下载构建依赖源码 (make download, -j${jobs}) ..."
  make download -j"${jobs}" || { log_warn "部分源码下载失败，重试一轮 ..."; make download -j1; }

  # NOTE: 不要使用 -k/-kB。-k（keep-going）会让某个包失败后继续调度其余所有
  # 目标，在 CI 上表现为海量 "Failed to remake makefile 'Makefile'" 噪音，
  # 并且失败的依赖会连锁拖垮后续阶段、白白耗尽 6 小时限时。
  # ccache 目录对齐：.config 里 CONFIG_CCACHE_DIR 留空时 OpenWrt 用
  # ~/.ccache，而 CI 缓存的是 ~/openwrt/.ccache，必须显式设置
  # CCACHE_DIR，否则缓存目录对不上、每次全量重编。
  if [[ -d "${SRC_DIR}/.ccache" ]]; then
    export CCACHE_DIR="${SRC_DIR}/.ccache"
    log_info "使用 ccache 目录: ${CCACHE_DIR}"
  fi

  # NOTE: OpenWrt 的 make 命令行本身携带数千个 CONFIG_* 环境变量，
  # 并行度过高时子进程 execve 会触发 "Argument list too long"（E2BIG），
  # 因此对 jobs 设上限。
  if (( jobs > 8 )); then
    log_warn "并行度 ${jobs} 过高，限制为 8（避免 E2BIG: Argument list too long）"
    jobs=8
  fi

  # 注意：OpenWrt 的详细度开关是 V=s（不是内核的 W=0）。这里不加 V，
  # 让默认的 -s 静默子 make 生效；失败时再回退到 V=s 单线程定位。
  log_info "开始编译 (make -j${jobs}) ..."
  if ! make -j"${jobs}" 2>&1 | tee "${SRC_DIR}/make.log"; then
    diagnose_build_failure "${SRC_DIR}/make.log"
    log_err "编译失败，详见上方的定位输出与 ${SRC_DIR}/make.log"
    exit 1
  fi

  # 不要再调用 `make install` 或 `make image`：OpenWrt 没有这两个顶层目标。
  # 裸 make 的默认目标就是 world（见仓库根 Makefile:133），而 world 已经包含
  #   target/stamp-compile package/stamp-compile
  #   package/stamp-install target/stamp-install   <- 这一步就在生成镜像
  #   package/index json_overview_image_info checksum
  # 所以上面 make 成功后镜像已经躺在 bin/targets/<board>/<subtarget>/ 里了。
  # 之前多出来的 `make install` 正是本次失败的根因：
  #   make -r install: build failed ... Error 1
  log_info "编译与镜像生成完成（world 已包含 target/stamp-install）"

  # ------------------------------------------------------------ 6. dist
  local tdir
  tdir="$(target_dir)"
  if [[ ! -d "${tdir}" ]]; then
    log_err "找不到产物目录 ${SRC_DIR}/${tdir}（检查 target.board/subtarget）"
    exit 1
  fi
  mkdir -p "${OUT_DIR}"

  # 逐类复制并统计，缺哪类就明确报错。之前用的是
  #   cp -f A/*.img.gz B/*.bin ... || cp -rf "${tdir}/." ...
  # 只要任一通配符没匹配到，整个 cp 就失败并退回"全目录复制"，
  # 于是 manifest/config.buildinfo 之外的东西也会混进 dist/，
  # 而且"镜像没生成"这种致命问题会被静默掩盖。
  local copied=0 pattern f
  for pattern in '*.img.gz' '*.bin' '*.manifest' 'config.buildinfo' 'sha256sums' '*.iso'; do
    # 用 find 而不是 glob：glob 在无匹配时会原样返回模式串，
    # 且必须不加引号才能展开（会触发 shellcheck SC2066）。
    while IFS= read -r -d '' f; do
      cp -f "${f}" "${OUT_DIR}/"
      copied=$((copied + 1))
    done < <(find "${tdir}" -maxdepth 1 -type f -name "${pattern}" -print0 2>/dev/null)
  done

  if (( copied == 0 )); then
    log_err "产物目录 ${SRC_DIR}/${tdir} 存在但为空——镜像未生成"
    log_err "请检查上面的 make 输出是否真的产出了 x86/64 镜像"
    exit 1
  fi
  log_info "已收集 ${copied} 个产物文件"

  # 打印最终的包清单。镜像目录里的 *.manifest 由 OpenWrt 在打包时生成，
  # 逐行列出实际装进 rootfs 的每个包，是判断"固件里到底有没有 dropbear /
  # luci / uhttpd"的唯一权威依据（比看 .config 可靠）。
  local pkg_manifest
  pkg_manifest="$(find "${tdir}" -maxdepth 1 -type f -name '*.manifest' -print -quit 2>/dev/null)"
  if [[ -n "${pkg_manifest}" ]]; then
    cp -f "${pkg_manifest}" "${OUT_DIR}/package-manifest.txt"
    local n_pkg
    n_pkg="$(wc -l < "${pkg_manifest}")"
    log_info "rootfs 内实际安装包数量: ${n_pkg}"
    local need
    for need in dropbear uhttpd luci-base; do
      if grep -qE "^-? *${need}( |$)" "${pkg_manifest}"; then
        log_info "  [有] ${need}"
      else
        log_warn "  [缺] ${need} —— 该固件可能无法 SSH / 打开 Web 界面"
      fi
    done
  else
    log_warn "未找到 *.manifest，无法核对 rootfs 内实际安装的包"
  fi

  write_manifest "${OUT_DIR}/manifest.json" "${board}" "${subtarget}" "${profile}"
  log_info "完成！产物位于 ${OUT_DIR}/"
  find "${OUT_DIR}" -maxdepth 1 -type f -printf '  %f %s bytes\n'
}

# defconfig 会静默丢弃"包不存在"的 CONFIG_PACKAGE_*_y（例如 luci feed 没装
# 成功时的 luci / uhttpd）。不校验的话构建依然"成功"，但产出的固件没有 Web、
# 没有 SSH，只能返工重烧。这里把关键包列成清单做硬断言。
verify_critical_packages() {
  local missing=() p
  local required=()

  # 基础系统与管理通道
  required+=(base-files busybox dropbear)
  if cfg_bool features.luci.enabled; then
    required+=(luci uhttpd uhttpd-mod-ubus firewall4)
  fi
  if cfg_bool features.network.wireguard; then
    required+=(kmod-wireguard)
  fi
  if cfg_bool features.virtiofs.enabled; then
    required+=(kmod-fs-virtiofs kmod-fuse)
  fi
  if cfg_bool features.luci.statistics; then
    required+=(luci-app-statistics)
  fi
  # LAN 侧要给下游设备发地址，dnsmasq（或 dnsmasq-full）必须在
  if [[ "$(cfg build.nic_layout router)" != "single" ]]; then
    required+=(dnsmasq)
  fi

  for p in "${required[@]}"; do
    # 允许 =y 或 =m；dnsmasq 可能由 dnsmasq-full 提供（虚拟包）
    if ! grep -qE "^CONFIG_PACKAGE_${p}(-full)?=(y|m)$" .config; then
      missing+=("${p}")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    log_err "以下关键包未被选中（defconfig 已经把对应 CONFIG_PACKAGE_* 丢弃）："
    for p in "${missing[@]}"; do log_err "  - ${p}"; done
    log_err "最常见原因：feeds 未安装完整（luci feed），或包名/版本不匹配。"
    log_err "请检查上面的 feeds 步骤输出，以及 ./scripts/feeds list 的结果。"
    exit 1
  fi
  log_info "关键包校验通过: ${required[*]}"
}

# 并行 make 失败后，OpenWrt 只会打印一句
#   "make -r world: build failed. Please re-run make with -j1 V=s ..."
# 真正的错误被静默子 make 吞掉。这里从日志里找出失败的具体包，
# 再用 V=s 单独重编它，把真实错误暴露出来——比整体 -j1 重编快几个数量级。
diagnose_build_failure() {
  local logfile="$1"

  log_warn "==== 构建失败诊断 ===="
  if [[ ! -f "${logfile}" ]]; then
    log_warn "找不到 ${logfile}，跳过诊断"
    return 0
  fi

  # 1) 直接打印日志尾部，这是信息量最大的一段
  log_warn "---- 日志最后 60 行 ----"
  tail -60 "${logfile}" >&2 || true

  # 2) 找出明确报错的包（多种日志格式都存在）
  local failed_pkg=""
  failed_pkg="$(grep -oE 'ERROR: package/[a-zA-Z0-9._/-]+ failed to build' "${logfile}" \
                 | tail -1 | sed -E 's|ERROR: ||; s| failed to build||')"
  if [[ -z "${failed_pkg}" ]]; then
    failed_pkg="$(grep -oE 'make\[[0-9]+\]: \*\*\* \[[^]]*: package/[a-zA-Z0-9._/-]+\]' "${logfile}" \
                   | tail -1 | sed -E 's|.*: (package/[a-zA-Z0-9._/-]+)\]|\1|')"
  fi
  if [[ -z "${failed_pkg}" ]]; then
    failed_pkg="$(grep -oE '^make\[[0-9]+\]: \*\*\* .*Error' "${logfile}" | tail -1)"
  fi

  if [[ -z "${failed_pkg}" ]]; then
    log_warn "未能从日志中识别失败目标，请查看上面的日志尾部"
    return 0
  fi

  log_warn "识别到失败目标: ${failed_pkg}"

  # 3) 单独用 V=s 重编该目标，真实错误会直接打印出来
  if [[ "${failed_pkg}" == package/* ]]; then
    log_warn "---- 单独重编 ${failed_pkg} (V=s) 以显示真实错误 ----"
    make "${failed_pkg}/compile" V=s 2>&1 | tail -80 >&2 || true
  fi

  # 4) 该包自己的 build log 通常有最详细的记录
  local f
  local found=0
  while IFS= read -r -d '' f; do
    found=1
    log_warn "---- ${f} (最后 40 行) ----"
    tail -40 "${f}" >&2 || true
  done < <(find "${SRC_DIR}/logs" -name '*.txt' -newermt '-2 hours' -print0 2>/dev/null)
  if (( found == 0 )); then
    log_warn "未找到包级日志（logs/*.txt）"
  fi
  log_warn "==== 诊断结束 ===="
}

generate_dotconfig() {
  local board subtarget
  board="$(cfg_required target.board)"
  subtarget="$(cfg_required target.subtarget)"
  # 基础：默认配置 + 关闭 initramfs-kernel（PVE 用不到），开启 gzip 镜像
  # 注意：不要写 CONFIG_USE_IMAGELIST —— 该符号在 openwrt-24.10 中不存在
  # （config/Config-build.in 里 0 处命中），会被 kconfig 静默丢弃。
  # CONFIG_TARGET_PROFILE 的取值来自 target/linux/x86/image/generic.mk 里的
  # `define Device/generic`。
  cat > .config <<EOF
CONFIG_TARGET_${board}=y
CONFIG_TARGET_${board}_${subtarget}=y
CONFIG_TARGET_PROFILE="DEVICE_generic"
EOF

  # 通用选项
  #
  # 刻意不开 CONFIG_ALL_KMODS：它会编译上游全部数千个内核模块（无线、ARM
  # 板级、各类 GPU/网卡），在 4 核 runner 上要 1.5h+ 且占用十几 GB 磁盘，
  # 是构建失败/超时的首要原因。PVE 场景只需要下面按 feature 选中的那些 kmod。
  # 同理不开 CONFIG_DEVEL：它会打开调试信息，staging/build_dir 体积翻倍。
  # rootfs 512MB 对路由器固件足够，1024MB 会让镜像组装多占一倍空间。
  cat >> .config <<'EOF'
CONFIG_CCACHE=y
CONFIG_COLLECT_KERNEL_DEBUG=n
CONFIG_TARGET_ROOTFS_PARTSIZE=512
CONFIG_TARGET_KERNEL_PARTSIZE=16
EOF

  cfg_bool kernel.lto && echo 'CONFIG_USE_LTO=y' >> .config

  # ------------------------------------------------------------- virtio
  # x86/64 目标内核已 built-in virtio-net/-blk/-scsi/-balloon/-rng/-console
  # （target/linux/x86/64/config-6.6 里均为 =y），上游也没有对应的
  # kmod-virtio-* 包。这里不需要选任何包，virtiofs 见下一节。
  if cfg_bool features.virtio.enabled; then
    log_info "virtio 设备驱动已 built-in 于 x86/64 内核，无需选择 kmod"
  fi

  # ---------------------------------------------------------- virtiofs
  if cfg_bool features.virtiofs.enabled; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_kmod-fs-virtiofs=y
CONFIG_PACKAGE_kmod-fuse=y
EOF
    cfg_bool features.virtiofs.fuse && \
      echo 'CONFIG_PACKAGE_fuse-utils=y' >> .config
  fi

  # -------------------------------------------------------------- p9fs
  if cfg_bool features.p9fs.enabled; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_kmod-fs-9p=y
CONFIG_PACKAGE_kmod-9pnet=y
CONFIG_PACKAGE_kmod-9pvirtio=y
EOF
  fi

  # ----------------------------------------------------------- network
  cfg_bool features.network.wireguard && cat >> .config <<'EOF'
CONFIG_PACKAGE_kmod-wireguard=y
CONFIG_PACKAGE_wireguard-tools=y
CONFIG_PACKAGE_luci-app-wireguard=y
EOF
  cfg_bool features.network.nftables && cat >> .config <<'EOF'
CONFIG_PACKAGE_nftables-json=y
CONFIG_PACKAGE_kmod-nft-core=y
CONFIG_PACKAGE_kmod-nft-bridge=y
CONFIG_PACKAGE_kmod-nft-tproxy=y
CONFIG_PACKAGE_kmod-nft-nat=y
CONFIG_PACKAGE_kmod-nft-fib=y
EOF
  cfg_bool features.network.iptables_nft && cat >> .config <<'EOF'
CONFIG_PACKAGE_iptables-nft=y
CONFIG_PACKAGE_ip6tables-nft=y
CONFIG_PACKAGE_kmod-ipt-nat=y
EOF
  if cfg_bool features.network.bridge; then
    cat >> .config <<'EOF'
CONFIG_PACKAGE_bridge-utils=y
EOF
    cfg_bool features.network.veth && echo 'CONFIG_PACKAGE_kmod-veth=y' >> .config
    cfg_bool features.network.tun  && cat >> .config <<'EOF'
CONFIG_PACKAGE_kmod-tun=y
CONFIG_PACKAGE_openssh-sftp-server=y
EOF
  fi

  # ------------------------------------------------------------- proxy
  cfg_bool features.proxy.smartdns  && cat >> .config <<'EOF'
CONFIG_PACKAGE_smartdns=y
CONFIG_PACKAGE_luci-app-smartdns=y
EOF
  cfg_bool features.proxy.adguardhome && cat >> .config <<'EOF'
CONFIG_PACKAGE_adguardhome=y
CONFIG_PACKAGE_luci-app-adguardhome=y
EOF
  # nikki/mihomo 只有在 feed 提供时才会安装成功；缺失时不阻塞整体构建。
  if cfg_bool features.proxy.nikki || cfg_bool features.proxy.mihomo; then
    if ./scripts/feeds list 2>/dev/null | grep -Eq 'luci-app-nikki|mihomo'; then
      cat >> .config <<'EOF'
CONFIG_PACKAGE_mihomo=y
CONFIG_PACKAGE_luci-app-nikki=y
EOF
    else
      log_warn "feed 中未找到 mihomo/luci-app-nikki，跳过安装（见 docs/nikki.md）"
    fi
  fi

  # -------------------------------------------------------- performance
  # BBR: 6.6 内核 TCP_CONG_BBR 为模块 CONFIG_TCP_CONG_BBR，OpenWrt 通过
  # kmod-tcp-bbr 暴露；同时内置 fq/fq_codel/cake 调度器。
  cfg_bool features.performance.bbr && cat >> .config <<'EOF'
CONFIG_PACKAGE_kmod-tcp-bbr=y
EOF
  cfg_bool features.performance.cake && cat >> .config <<'EOF'
CONFIG_PACKAGE_kmod-sched-cake=y
EOF
  cfg_bool features.performance.fq_codel && cat >> .config <<'EOF'
CONFIG_PACKAGE_kmod-sched-core=y
EOF
  cfg_bool features.performance.irqbalance && cat >> .config <<'EOF'
CONFIG_PACKAGE_irqbalance=y
EOF
  cfg_bool features.performance.sqm && cat >> .config <<'EOF'
CONFIG_PACKAGE_sqm-scripts=y
CONFIG_PACKAGE_luci-app-sqm=y
EOF

  # ------------------------------------------------- ssh（dropbear）
  # dropbear 属于 include/target.mk 的 DEFAULT_PACKAGES，但那是"默认值"，
  # 一旦 profile 展开或 feed 时序出问题就会被 defconfig 静默丢掉，
  # 结果固件能开机却无法 SSH 登录。这里显式选中，保证一定进镜像。
  cfg_bool features.ssh.enabled && cat >> .config <<'EOF'
CONFIG_PACKAGE_dropbear=y
CONFIG_PACKAGE_dropbearconvert=y
EOF

  # --------------------------------------------------------------- luci
  if cfg_bool features.luci.enabled; then
    # uhttpd 必须显式选中：luci 本身只是前端，Web 服务由 uhttpd 提供。
    # 只写 CONFIG_PACKAGE_luci=y 时，如果 luci feed 没装好，kconfig 会把
    # luci 和 uhttpd 一起丢掉，产出"没有 Web 界面"的固件。
    cat >> .config <<'EOF'
CONFIG_PACKAGE_luci=y
CONFIG_PACKAGE_luci-compat=y
CONFIG_PACKAGE_uhttpd=y
CONFIG_PACKAGE_uhttpd-mod-ubus=y
EOF
    case "$(cfg features.luci.theme bootstrap)" in
      material) echo 'CONFIG_PACKAGE_luci-theme-material=y' ;;
      editor)   echo 'CONFIG_PACKAGE_luci-theme-editor=y' ;;
      *)        echo 'CONFIG_PACKAGE_luci-theme-bootstrap=y' ;;  # 浅色主题
    esac >> .config
    if cfg_bool features.luci.translations; then
      cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-i18n-base-zh-cn=y
CONFIG_PACKAGE_luci-i18n-firewall-zh-cn=y
CONFIG_PACKAGE_default-settings-chn=y
EOF
    fi
    cfg_bool features.luci.statistics && cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-app-statistics=y
CONFIG_PACKAGE_collectd-mod-interface=y
CONFIG_PACKAGE_collectd-mod-iwinfo=n
CONFIG_PACKAGE_collectd-mod-load=y
CONFIG_PACKAGE_collectd-mod-memory=y
CONFIG_PACKAGE_collectd-mod-network=y
CONFIG_PACKAGE_collectd-mod-traffic=y
CONFIG_PACKAGE_luci-i18n-statistics-zh-cn=y
EOF
    cfg_bool features.luci.firewall && cat >> .config <<'EOF'
CONFIG_PACKAGE_luci-app-firewall=y
CONFIG_PACKAGE_firewall4=y
EOF
  fi

  # 让 defconfig 补齐所有缺省值。
  # 失败时不要静默：OpenWrt 的静默子 make 会把真正的编译错误吞掉
  # （只剩 "make -s -C scripts/config conf: build failed"），因此这里显式
  # 失败重跑一次并打开 V=s，把真实错误暴露出来。
  if ! make defconfig; then
    log_err "make defconfig 失败，用 V=s 重跑以显示真实错误 ..."
    make defconfig V=s
  fi
  log_info ".config 生成完毕（$(grep -c '^CONFIG_' .config) 个符号）"

  verify_critical_packages
}

write_manifest() {
  local out="$1" board="$2" subtarget="$3" profile="$4"
  local commit
  commit="$(git -C "${SRC_DIR}" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  cat > "${out}" <<EOF
{
  "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "upstream_commit": "${commit}",
  "target": "${board}/${subtarget}/${profile}",
  "kernel_version_metadata": "$(cfg kernel.version 6.6)",
  "features": {
    "virtio": $(cfg_bool features.virtio.enabled && echo true || echo false),
    "virtiofs": $(cfg_bool features.virtiofs.enabled && echo true || echo false),
    "wireguard": $(cfg_bool features.network.wireguard && echo true || echo false),
    "nftables": $(cfg_bool features.network.nftables && echo true || echo false),
    "bbr": $(cfg_bool features.performance.bbr && echo true || echo false),
    "cake": $(cfg_bool features.performance.cake && echo true || echo false),
    "fq_codel": $(cfg_bool features.performance.fq_codel && echo true || echo false),
    "irqbalance": $(cfg_bool features.performance.irqbalance && echo true || echo false),
    "nikki": $(cfg_bool features.proxy.nikki && echo true || echo false),
    "luci_zh_cn": $(cfg_bool features.luci.translations && echo true || echo false)
  }
}
EOF
}

main "$@"
