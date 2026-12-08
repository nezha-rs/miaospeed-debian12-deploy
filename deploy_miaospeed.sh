#!/usr/bin/env bash

set -Eeuo pipefail

readonly REPO="AirportR/miaospeed"
readonly GITHUB_API="https://api.github.com/repos/${REPO}/releases/latest"
readonly SERVICE_NAME="miaospeed"
readonly INSTALL_DIR="/usr/local/lib/miaospeed"
readonly STATE_DIR="/var/lib/miaospeed"
readonly CONFIG_DIR="/etc/miaospeed"
readonly CONFIG_FILE="${CONFIG_DIR}/miaospeed.env"
readonly SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
WORK_DIR=""

log() {
    printf '[miaospeed] %s\n' "$*"
}

die() {
    printf '[miaospeed] 错误: %s\n' "$*" >&2
    exit 1
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || die '请使用 root 运行，例如：sudo bash deploy_miaospeed.sh'
}

check_os() {
    [[ -r /etc/os-release ]] || die '找不到 /etc/os-release，无法识别操作系统'

    # shellcheck disable=SC1091
    . /etc/os-release
    [[ "${ID:-}" == 'debian' ]] || die "此脚本面向 Debian，当前系统为 ${ID:-未知}"

    local major_version="${VERSION_ID:-0}"
    major_version="${major_version%%.*}"
    [[ "${major_version}" -ge 12 ]] || die "需要 Debian 12 或更高版本，当前为 ${VERSION_ID:-未知}"
}

install_dependencies() {
    log '安装运行依赖'
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends ca-certificates curl iproute2 openssl passwd tar
}

random_hex() {
    # 8 bytes -> 16 个十六进制字符
    openssl rand -hex 8
}

port_is_free() {
    local port="$1"
    ss -H -ltn | awk -v port="${port}" '$4 ~ (":" port "$") { found = 1 } END { exit found }'
}

random_port() {
    local port
    for _ in {1..50}; do
        port="$(shuf -i 20000-60000 -n 1)"
        if port_is_free "${port}"; then
            printf '%s\n' "${port}"
            return 0
        fi
    done
    die '无法找到可用的随机端口'
}

detect_arch() {
    case "$(uname -m)" in
        x86_64) printf 'amd64\n' ;;
        aarch64|arm64) printf 'arm64\n' ;;
        armv7l) printf 'armv7\n' ;;
        armv6l) printf 'armv6\n' ;;
        armv5l) printf 'armv5\n' ;;
        i386|i686) printf '386\n' ;;
        riscv64) printf 'riscv64\n' ;;
        loongarch64) printf 'loong64\n' ;;
        *) die "暂不支持的 CPU 架构：$(uname -m)" ;;
    esac
}

download_binary() {
    local arch="$1"
    local work_dir="$2"
    local release_json asset_url archive binary

    log '获取最新版本信息'
    release_json="$(curl -fsSL --retry 3 --connect-timeout 10 "${GITHUB_API}")" \
        || die '无法访问 GitHub Releases API'

    # 只匹配通用架构包，例如 amd64，不会误选 amd64-v3。
    asset_url="$(printf '%s\n' "${release_json}" \
        | sed -nE 's#^[[:space:]]*"browser_download_url":[[:space:]]*"([^"]+)"[,]?$#\1#p' \
        | grep -E -m1 "/miaospeed-linux-${arch}-[0-9][^/]*\.tar\.gz$" || true)"
    [[ -n "${asset_url}" ]] || die "没有找到 ${arch} 架构的预编译文件"

    archive="${work_dir}/miaospeed.tar.gz"
    log "下载 ${asset_url}"
    curl -fL --retry 3 --connect-timeout 10 "${asset_url}" -o "${archive}" \
        || die '下载 miaospeed 失败'
    tar -tzf "${archive}" >/dev/null \
        || die '下载的文件不是有效的 tar.gz 压缩包'
    tar -xzf "${archive}" -C "${work_dir}"

    binary="$(find "${work_dir}" -maxdepth 2 -type f -name 'miaospeed*' \
        ! -name '*.tar.gz' ! -name 'LICENSE' -print -quit)"
    [[ -n "${binary}" ]] || die '压缩包中没有找到 miaospeed 可执行文件'

    install -d -m 0755 "${INSTALL_DIR}"
    install -m 0755 "${binary}" "${INSTALL_DIR}/miaospeed"
}

create_service_user() {
    if ! getent group miaospeed >/dev/null 2>&1; then
        groupadd --system miaospeed
    fi

    if ! id -u miaospeed >/dev/null 2>&1; then
        useradd --system --home-dir "${STATE_DIR}" --no-create-home \
            --gid miaospeed --shell /usr/sbin/nologin miaospeed
    fi

    install -d -o miaospeed -g miaospeed -m 0750 "${STATE_DIR}"
}

write_configuration() {
    local port="$1"
    local token="$2"
    local path="$3"

    install -d -m 0755 "${CONFIG_DIR}"
    umask 077
    cat > "${CONFIG_FILE}" <<EOF
MIAOSPEED_PORT=${port}
MIAOSPEED_TOKEN=${token}
MIAOSPEED_PATH=${path}
EOF
    chmod 0600 "${CONFIG_FILE}"
}

write_service() {
    cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=MiaoSpeed backend server
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=miaospeed
Group=miaospeed
WorkingDirectory=${STATE_DIR}
EnvironmentFile=${CONFIG_FILE}
ExecStart=${INSTALL_DIR}/miaospeed server -bind 0.0.0.0:\${MIAOSPEED_PORT} -mtls -token \${MIAOSPEED_TOKEN} -path \${MIAOSPEED_PATH} -ipv6
Restart=on-failure
RestartSec=5s
LimitNOFILE=65535
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=${STATE_DIR}

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "${SERVICE_FILE}"
}

main() {
    require_root
    check_os
    command -v systemctl >/dev/null 2>&1 || die '当前系统没有 systemctl，无法创建 systemd 服务'

    install_dependencies

    local port token path arch
    port="$(random_port)"
    token="$(random_hex)"
    path="$(random_hex)"
    arch="$(detect_arch)"
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf -- "${WORK_DIR}"' EXIT

    log "随机端口：${port}"
    log "随机 token：${token}"
    log "随机 path：${path}"

    create_service_user
    download_binary "${arch}" "${WORK_DIR}"
    write_configuration "${port}" "${token}" "${path}"
    write_service

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}"
    if systemctl is-active --quiet "${SERVICE_NAME}"; then
        systemctl restart "${SERVICE_NAME}"
    else
        systemctl start "${SERVICE_NAME}"
    fi
    if ! systemctl is-active --quiet "${SERVICE_NAME}"; then
        systemctl --no-pager --full status "${SERVICE_NAME}" || true
        die '服务启动失败，请查看 journalctl -u miaospeed'
    fi

    cat <<EOF

部署完成
端口：${port}
Token：${token}
Path：${path}

配置文件：${CONFIG_FILE}
查看状态：systemctl status ${SERVICE_NAME}
查看日志：journalctl -u ${SERVICE_NAME} -f

请在 VPS 或云平台防火墙中放行 TCP ${port} 端口。
EOF
}

main "$@"
