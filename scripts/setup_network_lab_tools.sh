#!/usr/bin/env bash
#
# Instala ferramentas de laboratório de redes no Ubuntu 22.04 sem substituir
# o CORE 4.8, o Python 2.7 privado ou a pilha Quagga/OSPF-MDR.
#
# O Packet Tracer é proprietário. Este script não baixa arquivos por meios não
# oficiais: use --packet-tracer /caminho/CiscoPacketTracer_*.deb com o pacote
# obtido no Resource Hub oficial da Cisco/NetAcad.
#
# Exemplos:
#   ./setup_network_lab_tools.sh
#   ./setup_network_lab_tools.sh --packet-tracer "$HOME/Downloads/CiscoPacketTracer_*.deb"
#   ./setup_network_lab_tools.sh --dry-run
#
# Opções:
#   --packet-tracer ARQUIVO.deb  instala o .deb oficial do Packet Tracer
#   --no-wireshark-ppa           não adiciona o PPA estável do Wireshark
#   --allow-unsupported-ubuntu   permite Ubuntu diferente de 22.04
#   --dry-run                    mostra o plano sem modificar o sistema
#
set -Eeuo pipefail
IFS=$'\n\t'
umask 022

trap 'printf "\n[ERRO] linha %s: %s\n" "${BASH_LINENO[0]}" "${BASH_COMMAND}" >&2' ERR

readonly SCRIPT_NAME="$(basename "$0")"
readonly WIRESHARK_PPA='ppa:wireshark-dev/stable'
readonly PACKET_TRACER_URL='https://www.netacad.com/resources/lab-downloads'
readonly CORE_SERVICE='core-daemon.service'

USE_WIRESHARK_PPA="${USE_WIRESHARK_PPA:-1}"
ALLOW_UNSUPPORTED_UBUNTU="${ALLOW_UNSUPPORTED_UBUNTU:-0}"
DRY_RUN="${DRY_RUN:-0}"
PACKET_TRACER_DEB="${PACKET_TRACER_DEB:-}"
TARGET_USER="${TARGET_USER:-${SUDO_USER:-${USER:-}}}"

# Não instalar FRR, Quagga, BIRD, zebra, ospfd ou Python/Tcl/Tk neste script.
# Eles pertencem ao stack do CORE e devem permanecer isolados no instalador CORE.
readonly NETWORK_PACKAGES=(
    arp-scan
    bridge-utils
    bmon
    ca-certificates
    conntrack
    curl
    dnsutils
    ethtool
    git
    htop
    iftop
    iperf3
    iproute2
    iptraf-ng
    iputils-ping
    jq
    lsof
    mtr-tiny
    nano
    net-tools
    netcat-openbsd
    nload
    nmap
    openssh-client
    openssl
    pciutils
    procps
    socat
    tcpdump
    tshark
    traceroute
    tree
    unzip
    vim-tiny
    whois
    wireshark
    wget
    libcap2-bin
)

log() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[AVISO] %s\n' "$*" >&2
}

fail() {
    printf '[ERRO] %s\n' "$*" >&2
    exit 1
}

usage() {
    sed -n '1,35p' "$0"
}

run_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        command -v sudo >/dev/null 2>&1 || fail 'sudo não foi encontrado.'
        sudo "$@"
    fi
}

run_root_env() {
    if (( EUID == 0 )); then
        env "$@"
    else
        command -v sudo >/dev/null 2>&1 || fail 'sudo não foi encontrado.'
        sudo env "$@"
    fi
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || fail "Comando obrigatório não encontrado: $1"
}

apt_install() {
    if [[ "$DRY_RUN" == '1' ]]; then
        log "[dry-run] apt-get install --no-remove --no-install-recommends $*"
        return 0
    fi
    run_root_env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
        apt-get install -y --no-remove --no-install-recommends "$@"
}

check_platform() {
    [[ -r /etc/os-release ]] || fail 'Não foi possível ler /etc/os-release.'
    # shellcheck disable=SC1091
    source /etc/os-release

    [[ "${ID:-}" == 'ubuntu' ]] || \
        fail "Sistema não suportado: ${ID:-desconhecido}. O alvo é Ubuntu 22.04 amd64."
    if [[ "${VERSION_ID:-}" != '22.04' && "$ALLOW_UNSUPPORTED_UBUNTU" != '1' ]]; then
        fail "Detectado Ubuntu ${VERSION_ID:-desconhecido}; use Ubuntu 22.04 ou --allow-unsupported-ubuntu após testar."
    fi
    if [[ "${VERSION_ID:-}" != '22.04' ]]; then
        warn "Ubuntu ${VERSION_ID:-desconhecido} não é o alvo principal. O CORE não será alterado, mas a compatibilidade dos pacotes deve ser testada."
    fi

    [[ "$(dpkg --print-architecture)" == 'amd64' ]] || \
        fail 'Este instalador foi preparado para Ubuntu amd64.'
    (( EUID == 0 )) || need_command sudo
    need_command apt-get
    need_command dpkg-query
    need_command systemctl
    need_command ss
}

resolve_target_user() {
    if [[ -z "$TARGET_USER" || "$TARGET_USER" == 'root' ]]; then
        if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != 'root' ]]; then
            TARGET_USER="$SUDO_USER"
        elif (( EUID != 0 )); then
            TARGET_USER="$(id -un)"
        else
            warn 'O script está sendo executado diretamente como root; o grupo wireshark não será associado a um usuário comum.'
            TARGET_USER=''
            return 0
        fi
    fi
    id "$TARGET_USER" >/dev/null 2>&1 || fail "Usuário alvo não encontrado: $TARGET_USER"
}

parse_args() {
    while (($# > 0)); do
        case "$1" in
            --packet-tracer)
                (($# >= 2)) || fail '--packet-tracer exige o caminho de um arquivo .deb.'
                PACKET_TRACER_DEB="$2"
                shift 2
                ;;
            --no-wireshark-ppa)
                USE_WIRESHARK_PPA=0
                shift
                ;;
            --allow-unsupported-ubuntu)
                ALLOW_UNSUPPORTED_UBUNTU=1
                shift
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                fail "Opção desconhecida: $1. Use --help."
                ;;
        esac
    done
}

core_state_before=''
core_port_before=''
core_daemon_hash_before=''
core_gui_hash_before=''
core_conf_hash_before=''

hash_if_present() {
    local path="$1"
    if [[ -f "$path" ]]; then
        sha256sum "$path" | awk '{ print $1 }'
    fi
}

capture_core_state() {
    core_state_before="$(run_root systemctl is-active "$CORE_SERVICE" 2>/dev/null || true)"
    core_port_before="$(ss -ltnH 2>/dev/null | awk '$4 ~ /:4038$/ { print; exit }' || true)"
    core_daemon_hash_before="$(hash_if_present /usr/local/sbin/core-daemon)"
    core_gui_hash_before="$(hash_if_present /usr/local/bin/core-gui)"
    core_conf_hash_before="$(hash_if_present /etc/core/core.conf)"
    log "Estado inicial do ${CORE_SERVICE}: ${core_state_before:-inativo/não instalado}."
    [[ -n "$core_port_before" ]] && log 'Porta TCP 4038 do CORE detectada antes da instalação.' || true
}

assert_core_preserved() {
    [[ "$DRY_RUN" == '1' ]] && return 0
    local core_state_after core_port_after
    core_state_after="$(run_root systemctl is-active "$CORE_SERVICE" 2>/dev/null || true)"
    core_port_after="$(ss -ltnH 2>/dev/null | awk '$4 ~ /:4038$/ { print; exit }' || true)"
    local core_daemon_hash_after core_gui_hash_after core_conf_hash_after
    core_daemon_hash_after="$(hash_if_present /usr/local/sbin/core-daemon)"
    core_gui_hash_after="$(hash_if_present /usr/local/bin/core-gui)"
    core_conf_hash_after="$(hash_if_present /etc/core/core.conf)"

    if [[ "$core_state_before" == 'active' && "$core_state_after" != 'active' ]]; then
        fail "O ${CORE_SERVICE} estava ativo antes da instalação e não está ativo agora. Nenhuma correção automática foi aplicada; verifique o serviço antes de continuar."
    fi
    if [[ -n "$core_port_before" && -z "$core_port_after" ]]; then
        fail 'A porta 4038 do CORE estava aberta antes da instalação e não está aberta agora.'
    fi
    if [[ -n "$core_daemon_hash_before" && "$core_daemon_hash_before" != "$core_daemon_hash_after" ]]; then
        fail 'O binário /usr/local/sbin/core-daemon mudou durante a instalação; a operação foi interrompida para proteger o CORE.'
    fi
    if [[ -n "$core_gui_hash_before" && "$core_gui_hash_before" != "$core_gui_hash_after" ]]; then
        fail 'O binário /usr/local/bin/core-gui mudou durante a instalação; a operação foi interrompida para proteger o CORE.'
    fi
    if [[ -n "$core_conf_hash_before" && "$core_conf_hash_before" != "$core_conf_hash_after" ]]; then
        fail 'O arquivo /etc/core/core.conf mudou durante a instalação; a operação foi interrompida para proteger o CORE.'
    fi
    log "Proteção do CORE confirmada: estado final ${core_state_after:-inativo/não instalado}."
}

add_wireshark_ppa() {
    [[ "$USE_WIRESHARK_PPA" == '1' ]] || {
        warn 'PPA do Wireshark desativado; a versão virá dos repositórios Ubuntu configurados.'
        return 0
    }

    if grep -Rqs 'ppa.launchpadcontent.net/wireshark-dev/stable' \
        /etc/apt/sources.list /etc/apt/sources.list.d 2>/dev/null; then
        log 'PPA estável do Wireshark já está configurado.'
        return 0
    fi

    if [[ "$DRY_RUN" == '1' ]]; then
        log "[dry-run] add-apt-repository $WIRESHARK_PPA"
        return 0
    fi

    apt_install software-properties-common
    run_root add-apt-repository "$WIRESHARK_PPA" -y
    log 'PPA estável do Wireshark adicionado.'
}

install_system_packages() {
    log 'Atualizando índices APT.'
    [[ "$DRY_RUN" == '1' ]] || run_root apt-get update

    add_wireshark_ppa
    if [[ "$DRY_RUN" != '1' && "$USE_WIRESHARK_PPA" == '1' ]]; then
        run_root apt-get update
    fi

    if [[ "$DRY_RUN" != '1' ]]; then
        printf '%s\n' 'wireshark-common wireshark-common/install-setuid boolean true' | \
            run_root debconf-set-selections
    fi

    log 'Instalando ferramentas de diagnóstico sem instalar FRR/Quagga/Python/Tcl/Tk.'
    apt_install "${NETWORK_PACKAGES[@]}"

}

configure_wireshark_capture() {
    [[ "$DRY_RUN" == '1' ]] && {
        log '[dry-run] criaria o grupo wireshark e associaria o usuário alvo.'
        return 0
    }

    run_root groupadd -f wireshark
    if [[ -n "$TARGET_USER" ]]; then
        run_root usermod -aG wireshark "$TARGET_USER"
        log "Usuário $TARGET_USER adicionado ao grupo wireshark."
    fi

    local dumpcap='/usr/bin/dumpcap'
    if [[ -x "$dumpcap" ]]; then
        run_root chown root:wireshark "$dumpcap"
        run_root chmod 0750 "$dumpcap"
        if command -v setcap >/dev/null 2>&1; then
            run_root setcap cap_net_raw,cap_net_admin=eip "$dumpcap" || \
                warn 'Não foi possível aplicar capabilities ao dumpcap; o Wireshark poderá solicitar privilégios administrativos para capturar.'
        fi
    else
        warn 'dumpcap não foi encontrado; verifique a instalação do Wireshark.'
    fi
}

version_of() {
    local command_name="$1"
    "$command_name" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true
}

verify_tools() {
    if [[ "$DRY_RUN" == '1' ]]; then
        log '[dry-run] verificação de executáveis adiada; nenhum pacote foi instalado.'
        return 0
    fi

    local command_name
    local -a required=(
        ip ss ping tcpdump tshark wireshark nmap arp-scan traceroute
        mtr iperf3 ethtool iftop bmon nload iptraf-ng lsof socat dig
    )
    local missing=()

    for command_name in "${required[@]}"; do
        command -v "$command_name" >/dev/null 2>&1 || missing+=("$command_name")
    done
    if ((${#missing[@]} > 0)); then
        fail "Ferramentas ausentes após a instalação: ${missing[*]}"
    fi

    local wireshark_version
    wireshark_version="$(version_of wireshark || true)"
    log "Wireshark detectado: ${wireshark_version:-versão não identificada}."
    if [[ "$wireshark_version" != 4.6.* ]]; then
        warn 'A versão detectada não é 4.6.x. Confira apt policy wireshark; o PPA pode ainda não estar selecionado pelo APT.'
    fi

    log "tshark: $(version_of tshark || true)"
    log "nmap: $(nmap --version 2>/dev/null | awk 'NR == 1 { print; exit }')"
    log "tcpdump: $(tcpdump --version 2>/dev/null | awk 'NR == 1 { print; exit }')"
}

find_packet_tracer_deb() {
    [[ -n "$PACKET_TRACER_DEB" ]] && return 0
    [[ -n "$TARGET_USER" ]] || return 0

    local target_home
    target_home="$(getent passwd "$TARGET_USER" | awk -F: 'NR == 1 { print $6 }')"
    [[ -n "$target_home" ]] || return 0

    shopt -s nullglob
    local -a candidates=("$target_home"/Downloads/CiscoPacketTracer*.deb)
    shopt -u nullglob
    if ((${#candidates[@]} == 1)); then
        PACKET_TRACER_DEB="${candidates[0]}"
    elif ((${#candidates[@]} > 1)); then
        warn 'Mais de um .deb do Packet Tracer foi encontrado; use --packet-tracer para escolher um.'
    fi
}

install_packet_tracer() {
    find_packet_tracer_deb
    if [[ -z "$PACKET_TRACER_DEB" ]]; then
        warn 'Packet Tracer não instalado nesta etapa: nenhum .deb oficial foi informado.'
        printf '%s\n' "Baixe o pacote oficial em: $PACKET_TRACER_URL" >&2
        printf '%s\n' 'Depois execute novamente com: --packet-tracer /caminho/CiscoPacketTracer_*.deb' >&2
        return 0
    fi

    [[ "${PACKET_TRACER_DEB##*.}" == 'deb' ]] || fail 'O Packet Tracer deve ser fornecido como arquivo .deb.'
    if [[ "$DRY_RUN" == '1' ]]; then
        log "[dry-run] verificaria e instalaria o .deb oficial: $PACKET_TRACER_DEB"
        return 0
    fi

    [[ -f "$PACKET_TRACER_DEB" ]] || fail "Arquivo Packet Tracer não encontrado: $PACKET_TRACER_DEB"
    need_command dpkg-deb

    local package_name package_version
    package_name="$(dpkg-deb -f "$PACKET_TRACER_DEB" Package 2>/dev/null || true)"
    package_version="$(dpkg-deb -f "$PACKET_TRACER_DEB" Version 2>/dev/null || true)"
    [[ -n "$package_name" ]] || fail 'O arquivo informado não é um pacote Debian válido.'
    log "Packet Tracer encontrado: $package_name $package_version."

    warn 'A instalação oficial exibirá o contrato de licença Cisco. Leia e aceite somente se concordar.'
    local package_dir package_file
    package_dir="$(dirname "$PACKET_TRACER_DEB")"
    package_file="$(basename "$PACKET_TRACER_DEB")"
    pushd "$package_dir" >/dev/null
    run_root apt-get --no-remove install "./$package_file"
    popd >/dev/null

    command -v packettracer >/dev/null 2>&1 || \
        warn 'O pacote foi processado, mas o comando packettracer não foi encontrado no PATH atual.'
}

print_summary() {
    cat <<EOF

[OK] Ferramentas de laboratório instaladas sem substituir o stack do CORE.

Ferramentas principais:
  Wireshark/tshark, tcpdump, nmap, arp-scan, iperf3, mtr,
  traceroute, iproute2, net-tools, ethtool, socat, iftop,
  bmon, nload, iptraf-ng, lsof, dnsutils e utilitários auxiliares.

CORE:
  Não foram instalados FRR, Quagga, BIRD, zebra, ospfd,
  Python, Tcl ou Tk por este script.
  O serviço ${CORE_SERVICE} foi monitorado antes e depois da instalação.

Wireshark:
  Feche e abra a sessão do usuário ou execute 'newgrp wireshark'
  para que a associação ao grupo de captura entre em vigor.
  Não execute o Wireshark como root por padrão.

Packet Tracer:
  Para instalar depois, use:
  $0 --packet-tracer /caminho/CiscoPacketTracer_versao_Ubuntu_64bit.deb

EOF
}

main() {
    parse_args "$@"
    check_platform
    resolve_target_user
    capture_core_state
    install_system_packages
    configure_wireshark_capture
    install_packet_tracer
    verify_tools
    assert_core_preserved
    print_summary
}

main "$@"
