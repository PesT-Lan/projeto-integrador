#!/usr/bin/env bash
#
# Instalador reproduzível CORE 4.8 + Quagga/OSPF-MDR + consoles PTY corrigidos
# para Ubuntu 22.04 amd64.
#
# Esta versão mantém a GUI do CORE para o usuário que executará o laboratório,
# usa xterm por padrão para os consoles dos nós e inicia o daemon em foreground
# sob o systemd. O host deve ter uma sessão gráfica quando a GUI for usada.
#
# Motivo da escolha do stack:
#   CORE 4.8 é legado e foi escrito para Python 2.6/2.7. O serviço de roteamento
#   também é legado: ele gera Quagga.conf, usa quaggaboot.sh e chama vtysh -b.
#   Por isso, FRR não é usado como substituto transparente do OSPF-MDR.
#
# Correção moderna incorporada:
#   o vcmd original usa ptsname() sem garantir o protótipo POSIX. Em hosts
#   64-bit isso pode truncar o ponteiro e quebrar somente o modo interativo,
#   com "open() failed: Bad address". O build define os feature-test macros
#   corretos e troca ptsname() por ptsname_r().
#
# O instalador coloca o Quagga/OSPF-MDR em /usr/local e mantém os sockets em
# /var/run/quagga, exatamente nos caminhos esperados pelo CORE 4.8.
#
# Uso:
#   chmod +x core_lab_install.sh
#   ./core_lab_install.sh
#
# Variáveis úteis:
#   WORKDIR=/opt/core-lab-src
#   JOBS=4
#   PYTHON2=/caminho/para/python2.7       # opcional; se omitido, compila 2.7.18
#   ALLOW_UNSUPPORTED_UBUNTU=1            # somente após testar conscientemente
#   ENABLE_CORE_SERVICE=1                 # habilita e inicia o serviço com --now
#   START_CORE_DAEMON=1                   # inicia/reinicia o daemon após a instalação
#   TERMINAL_PROGRAM=xterm                # xterm (padrão), gnome-terminal ou auto
#   CORE_GUI_USER=usuario                 # usuário dono de ~/.core; detectado via sudo
#   INSTALL_EMANE=1                       # opcional; não é necessário para OSPF em WLAN CORE
#   CORE_PTY_FIX=1                        # corrige o PTY interativo do vcmd (padrão)
#
# Importante: não instalar FRR dentro dos nós CORE 4.8. O vtysh e os daemons
# usados pelos nós devem ser da mesma árvore Quagga/OSPF-MDR.

set -Eeuo pipefail
IFS=$'\n\t'
umask 022

trap 'printf "\n[FALHA] linha %s: %s\n" "${BASH_LINENO[0]}" "${BASH_COMMAND}" >&2' ERR

SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_NAME
readonly CORE_URL="https://github.com/coreemu/core.git"
readonly OSPF_MDR_URL="https://github.com/USNavalResearchLaboratory/ospf-mdr.git"
readonly PYTHON_URL_BASE="https://www.python.org/ftp/python"
readonly EMANE_DOWNLOAD_BASE="https://adjacentlink.com/downloads/emane"

# Releases estáveis e commits conhecidos no momento da preparação deste script.
CORE_VERSION="${CORE_VERSION:-4.8}"
CORE_REF="${CORE_REF:-f4d22d616b484053cb03ae2dc51523e5411009a2}"
OSPF_MDR_VERSION="${OSPF_MDR_VERSION:-0.99.21mr2.2}"
OSPF_MDR_REF="${OSPF_MDR_REF:-49f78aec084fea646f70e6787d5039303ce66700}"
PYTHON2_VERSION="${PYTHON2_VERSION:-2.7.18}"
PYTHON2_PREFIX="${PYTHON2_PREFIX:-/opt/core/python2.7}"
CORE_PREFIX="${CORE_PREFIX:-/usr/local}"
QUAGGA_CONF_DIR="${QUAGGA_CONF_DIR:-/usr/local/etc/quagga}"
QUAGGA_STATE_DIR="${QUAGGA_STATE_DIR:-/var/run/quagga}"
WORKDIR="${WORKDIR:-${HOME}/core-lab-src}"
JOBS="${JOBS:-$(nproc)}"
CORE_CFLAGS="${CORE_CFLAGS:--O2 -g -Wno-error}"
CORE_PTY_CFLAGS="${CORE_PTY_CFLAGS:--D_GNU_SOURCE -D_DEFAULT_SOURCE -D_XOPEN_SOURCE=600}"
OSPF_CFLAGS="${OSPF_CFLAGS:--O2 -g}"
ALLOW_UNSUPPORTED_UBUNTU="${ALLOW_UNSUPPORTED_UBUNTU:-0}"
ENABLE_CORE_SERVICE="${ENABLE_CORE_SERVICE:-1}"
START_CORE_DAEMON="${START_CORE_DAEMON:-0}"
INSTALL_EMANE="${INSTALL_EMANE:-0}"
CORE_PTY_FIX="${CORE_PTY_FIX:-1}"
EMANE_VERSION="${EMANE_VERSION:-1.5.1}"
EMANE_RELEASE_INDEX="${EMANE_RELEASE_INDEX:-1}"
VERIFY_EMANE_SIGNATURE="${VERIFY_EMANE_SIGNATURE:-0}"
TERMINAL_PROGRAM="${TERMINAL_PROGRAM:-xterm}"
CORE_GUI_USER="${CORE_GUI_USER:-${SUDO_USER:-}}"
GUI_USER=""
GUI_HOME=""
SELECTED_TERMINAL_CMD=""

CORE_SOURCE_DIR="${WORKDIR}/core-${CORE_VERSION}"
OSPF_SOURCE_DIR="${WORKDIR}/ospf-mdr-${OSPF_MDR_VERSION}"
PYTHON_SOURCE_DIR="${WORKDIR}/Python-${PYTHON2_VERSION}"
PYTHON2_BIN="${PYTHON2:-${PYTHON2_PREFIX}/bin/python2.7}"
CORE_CONF_FILE="/etc/core/core.conf"
CORE_DAEMON_BIN="${CORE_PREFIX}/sbin/core-daemon"
CORE_GUI_BIN="${CORE_PREFIX}/bin/core-gui"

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

as_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        command -v sudo >/dev/null 2>&1 || fail 'sudo não foi encontrado e o script precisa de privilégios administrativos.'
        sudo "$@"
    fi
}

as_root_env() {
    if (( EUID == 0 )); then
        env "$@"
    else
        command -v sudo >/dev/null 2>&1 || fail 'sudo não foi encontrado e o script precisa de privilégios administrativos.'
        sudo env "$@"
    fi
}

apt_install() {
    as_root env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y --no-install-recommends "$@"
}

need_command() {
    command -v "$1" >/dev/null 2>&1 || fail "Comando obrigatório não encontrado: $1"
}

download() {
    local url="$1"
    local output="$2"
    local temporary="${output}.part"

    log "Baixando: $url"
    rm -f "$temporary"
    curl --fail --location --retry 4 --retry-all-errors --connect-timeout 20 \
        --output "$temporary" "$url"
    [[ -s "$temporary" ]] || fail "Download vazio: $url"
    mv -f "$temporary" "$output"
}

check_platform() {
    [[ -r /etc/os-release ]] || fail 'Não foi possível ler /etc/os-release.'
    # shellcheck disable=SC1091
    source /etc/os-release

    [[ "${ID:-}" == 'ubuntu' ]] || fail "Sistema não suportado: ${ID:-desconhecido}. Use Ubuntu 22.04 LTS."
    if [[ "${VERSION_ID:-}" != '22.04' && "$ALLOW_UNSUPPORTED_UBUNTU" != '1' ]]; then
        fail "Esta versão foi preparada para Ubuntu 22.04. Detectado Ubuntu ${VERSION_ID:-desconhecido}. Use ALLOW_UNSUPPORTED_UBUNTU=1 somente após testar conscientemente."
    fi
    if [[ "${VERSION_ID:-}" != '22.04' ]]; then
        warn "Ubuntu ${VERSION_ID:-desconhecido} não é o alvo principal; a compatibilidade de Python 2/Quagga não é garantida."
    fi

    local architecture
    architecture="$(dpkg --print-architecture)"
    [[ "$architecture" == 'amd64' ]] || fail "Arquitetura não suportada: $architecture. O instalador usa artefatos amd64."

    (( EUID == 0 )) || need_command sudo
    need_command dpkg
    need_command nproc
}

clone_or_checkout() {
    local url="$1"
    local directory="$2"
    local ref="$3"

    if [[ -d "$directory/.git" ]]; then
        log "Atualizando repositório existente: $directory"
        git -C "$directory" fetch --all --tags --prune
    elif [[ -e "$directory" ]]; then
        fail "O caminho existe, mas não é um repositório Git: $directory"
    else
        log "Clonando $url em $directory"
        git clone "$url" "$directory"
    fi

    git -C "$directory" checkout --force --detach "$ref"
    log "Usando $(git -C "$directory" rev-parse --short=12 HEAD) em $directory."
}

install_system_packages() {
    log 'Atualizando índices APT.'
    as_root apt-get update

    log 'Instalando dependências do CORE 4.8, Python 2.7 e Quagga/OSPF-MDR.'
    apt_install \
        autoconf \
        automake \
        bash \
        bridge-utils \
        build-essential \
        ca-certificates \
        curl \
        ebtables \
        gnupg \
        ethtool \
        gawk \
        gcc \
        g++ \
        git \
        help2man \
        imagemagick \
        iproute2 \
        iputils-ping \
        util-linux \
        libbz2-dev \
        libc6-dev \
        libdb-dev \
        libev-dev \
        libffi-dev \
        libgdbm-dev \
        liblzma-dev \
        libncurses-dev \
        libpcre3-dev \
        libreadline-dev \
        libsqlite3-dev \
        libssl-dev \
        libtool \
        libtk-img \
        libxml2-dev \
        make \
        net-tools \
        pkg-config \
        procps \
        python3 \
        tar \
        tcl \
        tcl-dev \
        tk \
        tk-dev \
        unzip \
        uuid-dev \
        wget \
        xterm \
        zlib1g-dev

    case "$TERMINAL_PROGRAM" in
        xterm|auto)
            ;;
        gnome-terminal)
            log 'TERMINAL_PROGRAM=gnome-terminal: instalando o terminal GNOME.'
            apt_install gnome-terminal
            ;;
        *)
            fail "TERMINAL_PROGRAM inválido: $TERMINAL_PROGRAM. Use xterm, gnome-terminal ou auto."
            ;;
    esac

    local tool
    for tool in ifconfig netstat route; do
        command -v "$tool" >/dev/null 2>&1 || \
            fail "O pacote net-tools foi solicitado, mas o executável $tool não foi encontrado."
    done
    log 'net-tools validado: ifconfig, netstat e route estão disponíveis.'

    if ! dpkg-query -W -f='${Status}' libtk-img 2>/dev/null | grep -q 'install ok installed'; then
        fail 'libtk-img foi solicitado, mas não está instalado.'
    fi
    local img_index
    img_index="$(dpkg -L libtk-img 2>/dev/null | awk '/\/Img[0-9.]*\/pkgIndex\.tcl$/ { print; exit }')"
    [[ -n "$img_index" && -f "$img_index" ]] || \
        fail 'libtk-img está instalado, mas o pkgIndex.tcl do TkImg não foi encontrado.'
    log "TkImg validado sem DISPLAY: $img_index"

    if [[ "$INSTALL_EMANE" == '1' ]]; then

        log 'INSTALL_EMANE=1: serão instalados os pacotes binários do EMANE 1.5.1.'
        warn 'O EMANE é opcional e não é necessário para validar OSPF-MDR em WLAN CORE. Os bindings Python do EMANE não são misturados com o Python 2 do CORE 4.8.'
    fi
}

configure_python2_environment() {
    export PATH="${PYTHON2_PREFIX}/bin:${CORE_PREFIX}/bin:${CORE_PREFIX}/sbin:${PATH}"
    export LD_LIBRARY_PATH="${PYTHON2_PREFIX}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"
    export PYTHONPATH="${CORE_PREFIX}/lib/python2.7/site-packages:${PYTHON2_PREFIX}/lib/python2.7/site-packages${PYTHONPATH:+:${PYTHONPATH}}"
}

python2_version_ok() {
    [[ -x "$PYTHON2_BIN" ]] || return 1
    local version
    version="$({ "$PYTHON2_BIN" -c 'import sys; print "%s.%s" % (sys.version_info[0], sys.version_info[1])'; } 2>/dev/null || true)"
    [[ "$version" == '2.7' ]]
}

build_python2() {
    if python2_version_ok; then
        log "Python 2.7 já disponível em $PYTHON2_BIN."
        configure_python2_environment
        return
    fi

    [[ "$PYTHON2_BIN" == "${PYTHON2_PREFIX}/bin/python2.7" ]] || \
        fail "PYTHON2=$PYTHON2_BIN não existe ou não é Python 2.7. Informe um interpretador funcional."

    local archive="${WORKDIR}/Python-${PYTHON2_VERSION}.tgz"
    local archive_url="${PYTHON_URL_BASE}/${PYTHON2_VERSION}/Python-${PYTHON2_VERSION}.tgz"

    if [[ ! -s "$archive" ]]; then
        download "$archive_url" "$archive"
    else
        log "Arquivo Python 2.7 já existe; mantendo: $archive"
    fi

    if [[ ! -d "$PYTHON_SOURCE_DIR" ]]; then
        tar -xzf "$archive" -C "$WORKDIR"
    fi
    [[ -d "$PYTHON_SOURCE_DIR" ]] || fail "Árvore do Python não encontrada: $PYTHON_SOURCE_DIR"

    log "Compilando Python ${PYTHON2_VERSION} isolado em ${PYTHON2_PREFIX}."
    pushd "$PYTHON_SOURCE_DIR" >/dev/null
    if [[ ! -f Makefile ]]; then
        LDFLAGS="${PYTHON_LDFLAGS:--Wl,-rpath,${PYTHON2_PREFIX}/lib}" \
        CFLAGS="${PYTHON_CFLAGS:--O2 -fPIC}" \
        ./configure \
            --prefix="$PYTHON2_PREFIX" \
            --enable-shared \
            --with-ensurepip=no
    fi
    make -j"$JOBS"
    as_root_env LD_LIBRARY_PATH="${PYTHON2_PREFIX}/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" \
        make altinstall
    popd >/dev/null

    as_root sh -c "printf '%s\\n' '${PYTHON2_PREFIX}/lib' > /etc/ld.so.conf.d/core-python2.conf"
    as_root ldconfig
    configure_python2_environment
    python2_version_ok || fail 'O Python 2.7 foi compilado, mas não pôde ser executado.'
}

validate_python2_runtime() {
    log 'Validando os módulos Python 2 requeridos pelo CORE 4.8.'
    "$PYTHON2_BIN" -c 'import bz2, ctypes, hashlib, readline, ssl, _sqlite3, Tkinter, zlib' \
        || fail 'O Python 2.7 não possui todos os módulos requeridos (bz2, ctypes, hashlib, readline, ssl, sqlite3, Tkinter ou zlib).'
    log 'Módulos Python 2 do CORE validados.'
}

elf_has_symbol() {
    local binary="$1"
    local symbol="$2"

    [[ -r "$binary" ]] || return 1
    if command -v readelf >/dev/null 2>&1; then
        readelf -Ws --wide "$binary" 2>/dev/null | awk -v wanted="$symbol" '
            {
                for (i = 1; i <= NF; i++) {
                    token = $i
                    sub(/@.*/, "", token)
                    if (token == wanted) found = 1
                }
            }
            END { exit !found }
        '
    elif command -v nm >/dev/null 2>&1; then
        nm -D "$binary" 2>/dev/null | awk -v wanted="$symbol" '
            {
                token = $NF
                sub(/@.*/, "", token)
                if (token == wanted) found = 1
            }
            END { exit !found }
        '
    else
        return 1
    fi
}

patch_core_pty_source() {
    [[ "$CORE_PTY_FIX" == '1' ]] || {
        warn 'CORE_PTY_FIX=0: a correção de PTY interativo foi desativada.'
        return 0
    }

    local source_file="${CORE_SOURCE_DIR}/daemon/src/vnode_io.c"
    [[ -f "$source_file" ]] || fail "Fonte de PTY do CORE não encontrada: $source_file"

    if grep -Fq 'CORE48_PTY_FIX_PTSNAME_R' "$source_file"; then
        log 'Correção PTY já aplicada em vnode_io.c.'
        return 0
    fi

    log 'Aplicando correção de PTY: feature-test macros e ptsname_r().'
    local temporary
    temporary="$(mktemp)"
    awk '
        BEGIN { inserted=0; replaced=0; skip_old=0 }
        /^#include <unistd\.h>/ && !inserted {
            print "/* CORE48_PTY_FIX_PTSNAME_R: expose POSIX PTY declarations on modern glibc. */"
            print "#ifndef _GNU_SOURCE"
            print "#define _GNU_SOURCE"
            print "#endif"
            print "#ifndef _DEFAULT_SOURCE"
            print "#define _DEFAULT_SOURCE"
            print "#endif"
            print "#ifndef _XOPEN_SOURCE"
            print "#define _XOPEN_SOURCE 600"
            print "#endif"
            print "#include <limits.h>"
            inserted=1
        }
        skip_old {
            if ($0 ~ /^[[:space:]]*}[[:space:]]*$/) { skip_old=0 }
            next
        }
        /if \(\(slavefd = open\(ptsname\(masterfd\), O_RDWR \| O_NOCTTY\)\) < 0\)/ {
            print "  char slave_name[PATH_MAX];"
            print ""
            print "  if (ptsname_r(masterfd, slave_name, sizeof(slave_name)))"
            print "  {"
            print "    WARN(\"ptsname_r() failed\");"
            print "    close(masterfd);"
            print "    return -1;"
            print "  }"
            print ""
            print "  if ((slavefd = open(slave_name, O_RDWR | O_NOCTTY)) < 0)"
            print "  {"
            print "    WARN(\"open() failed\");"
            print "    close(masterfd);"
            print "    return -1;"
            print "  }"
            replaced=1
            skip_old=1
            next
        }
        { print }
        END {
            if (!inserted) exit 20
            if (!replaced) exit 21
        }
    ' "$source_file" > "$temporary" || {
        rm -f "$temporary"
        fail "Não foi possível aplicar a correção PTY em $source_file"
    }
    as_root install -m 0644 "$temporary" "$source_file"
    rm -f "$temporary"

    grep -Fq 'CORE48_PTY_FIX_PTSNAME_R' "$source_file" || fail 'Marcador da correção PTY não foi encontrado após a aplicação.'
    grep -Fq 'ptsname_r(masterfd' "$source_file" || fail 'ptsname_r não foi inserido no código do vcmd.'
}

build_core48() {
    log "Compilando CORE ${CORE_VERSION} com o interpretador ${PYTHON2_BIN}."
    clone_or_checkout "$CORE_URL" "$CORE_SOURCE_DIR" "$CORE_REF"

    pushd "$CORE_SOURCE_DIR" >/dev/null
    # Não reutilizar objetos produzidos antes da correção PTY. Em uma VM que
    # recebeu uma tentativa anterior, make pode deixar o vcmd legado instalado
    # mesmo depois de a fonte ter sido corrigida.
    if [[ -f Makefile ]]; then
        log 'Limpando artefatos anteriores do CORE antes da recompilação.'
        make distclean >/dev/null 2>&1 || make clean >/dev/null 2>&1 || true
    fi
    ./bootstrap.sh
    patch_core_pty_source

    # O configure.ac legado adiciona -Werror. A variável CFLAGS passada ao make
    # abaixo evita que warnings de GCC moderno interrompam o build sem modificar
    # o código upstream.
    PYTHON="$PYTHON2_BIN" \
    PYTHON_PREFIX="$PYTHON2_PREFIX" \
    ./configure \
        --prefix="$CORE_PREFIX" \
        --sysconfdir=/etc \
        --localstatedir=/var \
        --with-startup=systemd

    # O clean acima já invalida os objetos antigos. Use uma única invocação
    # do make recursivo: -B em conjunto com -j faz o Autotools regenerar
    # config.status em paralelo e pode corromper confdefs.h.
    log 'Compilando o CORE uma única vez com a correção PTY.'
    make -j"$JOBS" CFLAGS="$CORE_CFLAGS $CORE_PTY_CFLAGS"
    local built_vcmd="${CORE_SOURCE_DIR}/daemon/src/vcmd"
    [[ -x "$built_vcmd" ]] || fail "vcmd não foi produzido no build: $built_vcmd"
    if [[ "$CORE_PTY_FIX" == '1' ]]; then
        elf_has_symbol "$built_vcmd" ptsname_r || \
            fail 'O vcmd produzido pelo build não referencia ptsname_r(); a fonte corrigida não foi usada.'
    fi
    log "vcmd corrigido produzido em $built_vcmd."
    as_root make install CFLAGS="$CORE_CFLAGS $CORE_PTY_CFLAGS"
    popd >/dev/null

    [[ -x "$CORE_DAEMON_BIN" ]] || fail "CORE daemon não foi instalado em $CORE_DAEMON_BIN"
    [[ -x "$CORE_GUI_BIN" ]] || fail "CORE GUI não foi instalada em $CORE_GUI_BIN"
}

patch_core_python_launchers() {
    log 'Ajustando os lançadores Python do CORE 4.8 para o Python 2.7 privado.'

    local path
    for path in \
        "$CORE_DAEMON_BIN" \
        "${CORE_PREFIX}/sbin/core-cleanup" \
        "${CORE_PREFIX}/sbin/core-manage" \
        "${CORE_PREFIX}/sbin/core-xen-cleanup" \
        "${CORE_PREFIX}/sbin/coresendmsg"; do
        if [[ -f "$path" ]]; then
            as_root sed -i "1c#!${PYTHON2_BIN}" "$path"
            as_root chmod 0755 "$path"
        fi
    done

    # O configure legado instala o pacote CORE sob CORE_PREFIX/lib/python2.7/site-packages,
    # enquanto o interpretador privado procura primeiro o próprio site-packages. O .pth
    # torna essa localização persistente para core-daemon, core-gui e systemd.
    local core_python_dir="${CORE_PREFIX}/lib/python2.7/site-packages"
    local private_python_dir="${PYTHON2_PREFIX}/lib/python2.7/site-packages"
    as_root install -d -m 0755 "$private_python_dir"
    printf '%s\n' "$core_python_dir" | as_root tee "$private_python_dir/core48-core.pth" >/dev/null
    as_root chmod 0644 "$private_python_dir/core48-core.pth"
    configure_python2_environment

    "$PYTHON2_BIN" -c 'import core; print "CORE Python carregado de %s" % core.__file__' \
        || fail 'O módulo Python do CORE 4.8 não pode ser importado pelo Python 2.7.'
}

resolve_gui_user() {
    if [[ -z "$CORE_GUI_USER" ]]; then
        if [[ -n "${SUDO_USER:-}" ]]; then
            CORE_GUI_USER="$SUDO_USER"
        elif (( EUID != 0 )); then
            CORE_GUI_USER="$(id -un)"
        else
            CORE_GUI_USER="root"
            warn 'O instalador foi executado diretamente como root; execute a GUI como um usuário normal.'
        fi
    fi

    GUI_HOME="$(getent passwd "$CORE_GUI_USER" | awk -F: 'NR == 1 { print $6 }')"
    [[ -n "$GUI_HOME" && -d "$GUI_HOME" ]] || \
        fail "Não foi possível localizar o diretório HOME do usuário da GUI: $CORE_GUI_USER"
    GUI_USER="$CORE_GUI_USER"
}

select_terminal_program() {
    case "$TERMINAL_PROGRAM" in
        xterm)
            command -v xterm >/dev/null 2>&1 || \
                fail 'TERMINAL_PROGRAM=xterm foi solicitado, mas xterm não está instalado.'
            SELECTED_TERMINAL_CMD='xterm -e'
            ;;
        gnome-terminal)
            command -v gnome-terminal >/dev/null 2>&1 || \
                fail 'TERMINAL_PROGRAM=gnome-terminal foi solicitado, mas gnome-terminal não está instalado.'
            SELECTED_TERMINAL_CMD='gnome-terminal --'
            ;;
        auto)
            if command -v xterm >/dev/null 2>&1; then
                SELECTED_TERMINAL_CMD='xterm -e'
            elif command -v gnome-terminal >/dev/null 2>&1; then
                SELECTED_TERMINAL_CMD='gnome-terminal --'
            else
                fail 'Nenhum terminal suportado foi encontrado. Instale xterm ou gnome-terminal.'
            fi
            ;;
        *)
            fail "TERMINAL_PROGRAM inválido: $TERMINAL_PROGRAM. Use xterm, gnome-terminal ou auto."
            ;;
    esac
    log "Terminal selecionado para os consoles dos nós: ${SELECTED_TERMINAL_CMD}."
}

validate_gui_terminal() {
    resolve_gui_user
    select_terminal_program

    local wish_bin=''
    for wish_bin in /usr/bin/wish8.6 /usr/local/bin/wish8.5 /usr/bin/wish8.5; do
        if [[ -x "$wish_bin" ]]; then
            break
        fi
        wish_bin=''
    done
    [[ -n "$wish_bin" ]] || fail 'Nenhum interpretador wish compatível foi encontrado para a GUI Tcl/Tk.'

    if [[ -z "${DISPLAY:-}" && -z "${WAYLAND_DISPLAY:-}" ]]; then
        warn 'DISPLAY/WAYLAND_DISPLAY não está definido nesta sessão. A instalação pode continuar, mas a GUI deve ser executada dentro de uma sessão gráfica.'
    fi
}

patch_gui_terminal_command() {
    local util_file="${CORE_PREFIX}/lib/core/util.tcl"
    [[ -f "$util_file" ]] || {
        warn "util.tcl não encontrado em $util_file; a correção automática do terminal será ignorada."
        return 0
    }

    log "Configurando a lista de terminais da GUI para ${SELECTED_TERMINAL_CMD}."
    as_root sed -i \
        -e 's/{gnome-terminal -x}/{gnome-terminal --}/g' \
        -e 's/set arg "-x"/set arg "--"/g' \
        -e 's/needs -x/uses --/' \
        "$util_file"

    local terms_line
    if [[ "$SELECTED_TERMINAL_CMD" == 'gnome-terminal --' ]]; then
        terms_line='set TERMS "{gnome-terminal --} {xterm -e} {lxterminal -e} {konsole -e} {aterm -e} {eterm -e} {rxvt -e} {xfce4-terminal -e}"'
    else
        terms_line='set TERMS "{xterm -e} {gnome-terminal --} {lxterminal -e} {konsole -e} {aterm -e} {eterm -e} {rxvt -e} {xfce4-terminal -e}"'
    fi

    local temporary
    temporary="$(mktemp)"
    awk -v replacement="$terms_line" '
        /^set TERMS / {
            if (!done) { print replacement; done=1 }
            next
        }
        { print }
    ' "$util_file" > "$temporary"
    as_root install -m 0644 "$temporary" "$util_file"
    rm -f "$temporary"

    grep -Fq "$SELECTED_TERMINAL_CMD" "$util_file" || \
        fail "Não foi possível registrar o terminal selecionado em $util_file"
    log "Lista de terminais atualizada em ${util_file}."
}

configure_gui_preferences() {
    resolve_gui_user
    local prefs_file="${GUI_HOME}/.core/prefs.conf"
    [[ -f "$prefs_file" ]] || {
        log "Preferências da GUI ainda não existem; o primeiro core-gui criará ${GUI_HOME}/.core."
        return 0
    }

    local backup
    backup="${prefs_file}.core48.$(date +%Y%m%d%H%M%S).bak"
    as_root cp -a "$prefs_file" "$backup"
    as_root sed -i -E \
        "s|^[[:space:]]*gui_term_prog[[:space:]]+.*$|\tgui_term_prog\t\t\"${SELECTED_TERMINAL_CMD}\"|" \
        "$prefs_file"
    if ! grep -Eq '^[[:space:]]*gui_term_prog[[:space:]]+' "$prefs_file"; then
        warn "Não foi encontrada a preferência gui_term_prog em ${prefs_file}; mantenha ${SELECTED_TERMINAL_CMD} no menu Preferences da GUI."
    fi

    local gui_group
    gui_group="$(id -gn "$GUI_USER")"
    as_root chown "$GUI_USER:$gui_group" "$prefs_file"
    log "Preferência de terminal atualizada em ${prefs_file}; backup: ${backup}."
}

install_core_config() {
    [[ -f "$CORE_CONF_FILE" ]] || fail "Arquivo de configuração do CORE não encontrado: $CORE_CONF_FILE"

    log "Configurando a busca dos daemons Quagga no CORE: $CORE_CONF_FILE"
    local backup="${CORE_CONF_FILE}.core48.$(date +%Y%m%d%H%M%S).bak"
    as_root cp -a "$CORE_CONF_FILE" "$backup"
    local temporary
    temporary="$(mktemp)"
    awk '
        BEGIN { bin=0; sbin=0 }
        /^quagga_bin_search[[:space:]]*=/ {
            print "quagga_bin_search = \"/usr/local/bin /usr/bin\""; bin=1; next
        }
        /^quagga_sbin_search[[:space:]]*=/ {
            print "quagga_sbin_search = \"/usr/local/sbin /usr/sbin\""; sbin=1; next
        }
        { print }
        END {
            if (!bin) print "quagga_bin_search = \"/usr/local/bin /usr/bin\""
            if (!sbin) print "quagga_sbin_search = \"/usr/local/sbin /usr/sbin\""
        }
    ' "$CORE_CONF_FILE" > "$temporary"
    as_root install -m 0644 "$temporary" "$CORE_CONF_FILE"
    rm -f "$temporary"
    log "Backup da configuração original: $backup"
}

validate_core_namespace_tools() {
    local tool
    for tool in "${CORE_PREFIX}/sbin/vnoded" "${CORE_PREFIX}/sbin/vcmd"; do
        [[ -x "$tool" ]] || fail "Ferramenta de namespace não encontrada ou não executável: $tool"
    done
    command -v ip >/dev/null 2>&1 || fail 'O comando ip não foi encontrado; o CORE não conseguirá criar interfaces virtuais.'
    "${CORE_PREFIX}/sbin/vnoded" -V >/dev/null 2>&1 || \
        fail 'vnoded não conseguiu executar a verificação de versão; confira permissões e bibliotecas.'
    log 'Ferramentas de namespace validadas: vnoded, vcmd e ip.'
}

validate_core_pty_fix() {
    [[ "$CORE_PTY_FIX" == '1' ]] || return 0

    local source_file="${CORE_SOURCE_DIR}/daemon/src/vnode_io.c"
    local vcmd_bin="${CORE_PREFIX}/sbin/vcmd"
    grep -Fq 'CORE48_PTY_FIX_PTSNAME_R' "$source_file" || \
        fail "A fonte $source_file não contém o marcador da correção PTY."
    grep -Fq 'ptsname_r(masterfd' "$source_file" || \
        fail "A fonte $source_file não contém ptsname_r()."

    elf_has_symbol "$vcmd_bin" ptsname_r || \
        fail "O binário $vcmd_bin não referencia ptsname_r(); o vcmd interativo não foi recompilado com a correção."
    log 'Correção PTY validada: vcmd foi compilado com ptsname_r().'
}

install_core_gui_launcher() {
    local temporary
    temporary="$(mktemp)"
    cat > "$temporary" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

CORE_GUI_BIN="${CORE_GUI_BIN:-$(command -v core-gui || echo /usr/local/bin/core-gui)}"

if [[ -z "${DISPLAY:-}" ]] && command -v loginctl >/dev/null 2>&1; then
    while read -r session_id _uid user _seat _tty; do
        [[ "$user" == "$(id -un)" ]] || continue
        session_type="$(loginctl show-session "$session_id" -p Type --value 2>/dev/null || true)"
        session_display="$(loginctl show-session "$session_id" -p Display --value 2>/dev/null || true)"
        session_remote="$(loginctl show-session "$session_id" -p Remote --value 2>/dev/null || true)"
        if [[ "$session_type" == x11 && -n "$session_display" && "$session_remote" != yes ]]; then
            export DISPLAY="$session_display"
            break
        fi
    done < <(loginctl list-sessions --no-legend 2>/dev/null || true)
fi

if [[ -z "${DISPLAY:-}" ]]; then
    echo '[ERRO] DISPLAY não foi encontrado. Abra um terminal dentro da sessão gráfica da VM.' >&2
    loginctl list-sessions 2>/dev/null || true
    exit 1
fi

if [[ -z "${XAUTHORITY:-}" || ! -r "${XAUTHORITY:-}" ]]; then
    for candidate in "/run/user/$(id -u)/gdm/Xauthority" "$HOME/.Xauthority"; do
        if [[ -r "$candidate" ]]; then
            export XAUTHORITY="$candidate"
            break
        fi
    done
fi

printf 'DISPLAY=%s XAUTHORITY=%s\n' "$DISPLAY" "${XAUTHORITY:-}"
[[ -x "$CORE_GUI_BIN" ]] || { echo "[ERRO] core-gui não encontrado: $CORE_GUI_BIN" >&2; exit 1; }
xterm -display "$DISPLAY" -title CORE48-DISPLAY-TEST -e /bin/sh -c 'sleep 1' >/tmp/core48-xterm-display-test.log 2>&1 || {
    echo '[ERRO] xterm não conseguiu abrir o display.' >&2
    cat /tmp/core48-xterm-display-test.log >&2 || true
    exit 1
}
exec "$CORE_GUI_BIN"
EOF
    as_root install -m 0755 "$temporary" "${CORE_PREFIX}/bin/core-gui-session"
    rm -f "$temporary"
    log "Launcher gráfico instalado em ${CORE_PREFIX}/bin/core-gui-session."
}

wait_for_core_daemon() {
    local attempts=0
    while (( attempts < 30 )); do
        attempts=$((attempts + 1))
        if as_root systemctl is-active --quiet core-daemon.service && \
           ss -ltnH 2>/dev/null | awk '$4 ~ /:4038$/ { found=1 } END { exit !found }'; then
            log 'core-daemon está ativo e escutando em 127.0.0.1:4038.'
            return 0
        fi
        sleep 1
    done

    as_root systemctl status core-daemon.service --no-pager || true
    as_root journalctl -u core-daemon.service -n 80 --no-pager || true
    fail 'core-daemon não iniciou ou não abriu a porta TCP 4038.'
}

install_legacy_init_wrapper() {
    local temporary
    temporary="$(mktemp)"
    cat > "$temporary" <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          core-daemon
# Required-Start:    $network
# Required-Stop:     $network
# Should-Start:
# Should-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: CORE 4.8 daemon compatibility wrapper
### END INIT INFO

case "$1" in
    start)   exec /bin/systemctl start core-daemon.service ;;
    stop)    exec /bin/systemctl stop core-daemon.service ;;
    restart) exec /bin/systemctl restart core-daemon.service ;;
    status)  exec /bin/systemctl status core-daemon.service ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}" >&2
        exit 2
        ;;
esac
EOF
    as_root install -m 0755 "$temporary" /etc/init.d/core-daemon
    rm -f "$temporary"
}

install_core_systemd_unit() {
    local temporary
    temporary="$(mktemp)"
    cat > "$temporary" <<EOF
[Unit]
Description=Common Open Research Emulator CORE 4.8
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Group=root
WorkingDirectory=/
Environment=PATH=${CORE_PREFIX}/sbin:${CORE_PREFIX}/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
Environment=LD_LIBRARY_PATH=${CORE_PREFIX}/lib:${PYTHON2_PREFIX}/lib
Environment=PYTHONPATH=${CORE_PREFIX}/lib/python2.7/site-packages:${PYTHON2_PREFIX}/lib/python2.7/site-packages
ExecStart=${PYTHON2_BIN} ${CORE_DAEMON_BIN}
KillSignal=SIGTERM
Restart=on-failure
RestartSec=2s
TimeoutStartSec=30
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
EOF
    as_root install -m 0644 "$temporary" /etc/systemd/system/core-daemon.service
    rm -f "$temporary"
    as_root systemctl daemon-reload
    install_legacy_init_wrapper

    if [[ "$ENABLE_CORE_SERVICE" == '1' ]]; then
        as_root systemctl enable --now core-daemon.service
        wait_for_core_daemon
        log 'Serviço core-daemon habilitado e iniciado; a GUI poderá conectar em 127.0.0.1:4038.'
    fi
}

build_ospf_mdr() {
    log "Compilando Quagga/OSPF-MDR ${OSPF_MDR_VERSION}."
    clone_or_checkout "$OSPF_MDR_URL" "$OSPF_SOURCE_DIR" "$OSPF_MDR_REF"

    pushd "$OSPF_SOURCE_DIR" >/dev/null
    # A tag oficial v0.99.21mr2.2 não contém bootstrap.sh. Ela distribui
    # configure/Makefile.in já gerados e também o utilitário legado
    # update-autotools. Use a árvore pré-gerada para manter a release fiel.
    if [[ -x ./bootstrap.sh ]]; then
        ./bootstrap.sh
    elif [[ -x ./configure ]]; then
        log 'bootstrap.sh não existe nesta release; usando ./configure pré-gerado.'
    elif [[ -x ./update-autotools ]]; then
        log 'configure não existe; regenerando o sistema Autotools com ./update-autotools.'
        ./update-autotools
    else
        fail 'A árvore OSPF-MDR não contém bootstrap.sh, configure ou update-autotools executável.'
    fi
    CFLAGS="$OSPF_CFLAGS" ./configure \
        --prefix="$CORE_PREFIX" \
        --sysconfdir="$QUAGGA_CONF_DIR" \
        --localstatedir="$QUAGGA_STATE_DIR" \
        --enable-user=root \
        --enable-group=root \
        --enable-vtysh \
        --enable-zebra \
        --enable-ospfd \
        --enable-ospf6d \
        --disable-doc \
        --disable-snmp
    make -j"$JOBS" CFLAGS="$OSPF_CFLAGS"
    as_root make install CFLAGS="$OSPF_CFLAGS"
    popd >/dev/null

    as_root install -d -m 0755 "$QUAGGA_CONF_DIR" "$QUAGGA_STATE_DIR"
    as_root sh -c "printf '%s\\n' 'service integrated-vtysh-config' > '${QUAGGA_CONF_DIR}/vtysh.conf'"
    as_root chmod 0644 "$QUAGGA_CONF_DIR/vtysh.conf"
    # Quagga/OSPF-MDR instala libzebra.so em ${CORE_PREFIX}/lib. O namespace
    # precisa enxergar essa biblioteca quando o daemon e o vtysh são iniciados.
    as_root sh -c "printf '%s\\n' '${CORE_PREFIX}/lib' > /etc/ld.so.conf.d/core48-quagga.conf"
    as_root ldconfig
}

install_emane_optional() {
    [[ "$INSTALL_EMANE" == '1' ]] || return 0

    local archive_name="emane-${EMANE_VERSION}-release-${EMANE_RELEASE_INDEX}.ubuntu-22_04.amd64.tar.gz"
    local archive_path="${WORKDIR}/${archive_name}"
    local archive_url="${EMANE_DOWNLOAD_BASE}/${archive_name}"
    local extracted_dir="${WORKDIR}/emane-${EMANE_VERSION}-release-${EMANE_RELEASE_INDEX}"
    local deb_dir="${extracted_dir}/debs/ubuntu-22_04/amd64"
    local signature_path="${archive_path}.asc"
    local -a debs=()

    if [[ ! -s "$archive_path" ]]; then
        download "$archive_url" "$archive_path"
    fi
    if [[ "$VERIFY_EMANE_SIGNATURE" == '1' ]]; then
        [[ -s "$signature_path" ]] || download "${archive_url}.asc" "$signature_path"
        gpg --verify "$signature_path" "$archive_path"
    else
        warn 'A assinatura GPG do EMANE não foi verificada. Use VERIFY_EMANE_SIGNATURE=1 somente após importar a chave oficial da Adjacent Link.'
    fi

    [[ -d "$extracted_dir" ]] || tar -xzf "$archive_path" -C "$WORKDIR"
    [[ -d "$deb_dir" ]] || fail "Pacotes EMANE não encontrados em $deb_dir"
    mapfile -t debs < <(find "$deb_dir" -maxdepth 1 -type f -name '*.deb' \
        ! -name '*dev*.deb' ! -name '*debug*.deb' \
        ! -name 'emane-spectrum-tools*.deb' ! -name 'emane-model-lte*.deb' -print | sort)
    (( ${#debs[@]} > 0 )) || fail 'Nenhum pacote EMANE elegível foi encontrado.'
    as_root dpkg -i "${debs[@]}" || as_root apt-get -f install -y

    warn 'EMANE foi instalado apenas como componente opcional. Não instale os bindings Python 3 no Python 2 do CORE 4.8 sem adaptar o código legado.'
}

command_path_or_empty() {
    local name="$1"
    command -v "$name" 2>/dev/null || true
}

validate_vtysh_stack() {
    log 'Validando o conjunto Quagga/OSPF-MDR e o vtysh que será executado dentro dos nós CORE.'

    configure_python2_environment
    local zebra_bin="${CORE_PREFIX}/sbin/zebra"
    local ospfd_bin="${CORE_PREFIX}/sbin/ospfd"
    local ospf6d_bin="${CORE_PREFIX}/sbin/ospf6d"
    local vtysh_bin="${CORE_PREFIX}/bin/vtysh"
    local path

    for path in "$zebra_bin" "$ospfd_bin" "$ospf6d_bin" "$vtysh_bin"; do
        [[ -x "$path" ]] || fail "Binário esperado não encontrado: $path"
    done

    "$zebra_bin" -v >/dev/null 2>&1 || fail 'zebra não executou a verificação de versão.'
    "$ospfd_bin" -v >/dev/null 2>&1 || fail 'ospfd não executou a verificação de versão.'
    "$ospf6d_bin" -v >/dev/null 2>&1 || fail 'ospf6d não executou a verificação de versão.'
    "$vtysh_bin" --help >/dev/null 2>&1 || \
        fail 'vtysh não executou a opção de ajuda do Quagga/OSPF-MDR.'

    [[ -s "${QUAGGA_CONF_DIR}/vtysh.conf" ]] || fail "vtysh.conf não encontrado em ${QUAGGA_CONF_DIR}"
    grep -qx 'service integrated-vtysh-config' "${QUAGGA_CONF_DIR}/vtysh.conf" || \
        fail 'vtysh.conf não habilita service integrated-vtysh-config.'

    local resolved_zebra resolved_ospfd resolved_ospf6d resolved_vtysh
    resolved_zebra="$(readlink -f "$zebra_bin")"
    resolved_ospfd="$(readlink -f "$ospfd_bin")"
    resolved_ospf6d="$(readlink -f "$ospf6d_bin")"
    resolved_vtysh="$(readlink -f "$vtysh_bin")"
    [[ "$resolved_zebra" == "$zebra_bin" ]] || fail "zebra aponta para outro stack: $resolved_zebra"
    [[ "$resolved_ospfd" == "$ospfd_bin" ]] || fail "ospfd aponta para outro stack: $resolved_ospfd"
    [[ "$resolved_ospf6d" == "$ospf6d_bin" ]] || fail "ospf6d aponta para outro stack: $resolved_ospf6d"
    [[ "$resolved_vtysh" == "$vtysh_bin" ]] || fail "vtysh aponta para outro stack: $resolved_vtysh"

    [[ -f "$CORE_CONF_FILE" ]] || fail 'A configuração do CORE desapareceu durante a instalação.'
    grep -Eq '^quagga_bin_search[[:space:]]*=[[:space:]]*"/usr/local/bin /usr/bin"$' "$CORE_CONF_FILE" || \
        fail 'quagga_bin_search não está apontando para os binários Quagga corretos.'
    grep -Eq '^quagga_sbin_search[[:space:]]*=[[:space:]]*"/usr/local/sbin /usr/sbin"$' "$CORE_CONF_FILE" || \
        fail 'quagga_sbin_search não está apontando para os binários Quagga corretos.'

    "$PYTHON2_BIN" "$CORE_DAEMON_BIN" --help >/dev/null 2>&1 || \
        fail 'core-daemon não iniciou sob Python 2.7.'

    if dpkg-query -W -f='${Status}' frr 2>/dev/null | grep -q 'install ok installed'; then
        warn 'O pacote FRR está instalado no host. Isso não impede o CORE, mas os nós devem continuar usando /usr/local/{sbin,bin} do OSPF-MDR.'
    fi

    log 'Validação concluída: CORE 4.8 encontrará zebra/ospfd/ospf6d/vtysh da mesma árvore Quagga-MDR.'
}

write_usage_notes() {
    local notes_dir="${WORKDIR}/docs"
    mkdir -p "$notes_dir"
    cat > "${notes_dir}/README-CORE48-OSPF-VTYSH.md" <<EOF
# CORE 4.8 + OSPF-MDR + vtysh no Ubuntu 22.04

O CORE 4.8 usa o serviço legado Quagga. Este instalador compila a variante OSPF-MDR e o **vtysh da mesma árvore**, em vez de tentar substituir o OSPF-MDR pelo FRR do Ubuntu.

O instalador instala \`net-tools\`, \`xterm\` e os demais utilitários de rede necessários ao CORE 4.8. O terminal selecionado para os consoles dos nós é **${SELECTED_TERMINAL_CMD}**. A instalação do Wireshark foi removida para evitar conflitos de dependências, problemas gráficos Qt e falhas causadas pela execução em ambientes sem display.

## Correção do console interativo

O CORE 4.8 original pode compilar \`ptsname()\` sem a declaração POSIX visível em hosts 64-bit modernos. Quando isso ocorre, o modo não interativo do \`vcmd -I\` funciona, mas o console interativo termina com \`open() failed: Bad address\`. Este instalador define \`_GNU_SOURCE\`, \`_DEFAULT_SOURCE\` e \`_XOPEN_SOURCE=600\` e altera o código para usar \`ptsname_r()\` com buffer explícito. O marcador da correção fica em \`daemon/src/vnode_io.c\` dentro de \`${WORKDIR}/core-${CORE_VERSION}\`.

## Inicialização

O daemon é habilitado e iniciado automaticamente por padrão com \`ENABLE_CORE_SERVICE=1\`. Para desativar o autostart durante uma instalação, use \`ENABLE_CORE_SERVICE=0\`. Para iniciá-lo manualmente:

\`\`\`bash
sudo systemctl start core-daemon
# Execute a GUI como o usuário que usará o laboratório, nunca com sudo.
${CORE_GUI_BIN}
\`\`\`

As preferências da GUI ficam em \`${GUI_HOME}/.core\`. O instalador não usa \`/etc/core\` para preferências do usuário. Se o arquivo \`prefs.conf\` já existia, foi criado um backup ao lado dele antes da atualização do terminal.

Também é possível iniciar em primeiro plano para depuração:

\`\`\`bash
sudo ${CORE_DAEMON_BIN}
\`\`\`

## Teste no próprio CORE

Crie uma topologia com dois nós \`router\`, selecione o serviço \`OSPFv2\` e inicie a sessão. Dentro de um nó, execute:

\`\`\`bash
vtysh -c 'show version'
vtysh -c 'show ip ospf neighbor'
vtysh -c 'show ip route'
\`\`\`

Para uma topologia sem fio com OSPF-MDR, use os nós \`mdr\`, inicie o serviço \`OSPFv3MDR\` e execute:

\`\`\`bash
vtysh -c 'show ipv6 ospf6 neighbor'
vtysh -c 'show ipv6 ospf6 mdrlevel'
vtysh -c 'show ipv6 route'
\`\`\`

O \`vtysh\` deve encontrar os sockets privados \`zebra.vty\`, \`ospfd.vty\` ou \`ospf6d.vty\` em \`${QUAGGA_STATE_DIR}\` dentro do namespace. Se aparecer \`failed to connect to any daemons\`, verifique primeiro se os processos foram iniciados e se os arquivos \`.vty\` existem.

## Diagnóstico de caminhos

No host, confirme:

\`\`\`bash
command -v vtysh
command -v zebra
command -v ospfd
command -v ospf6d
grep -E 'quagga_(bin|sbin)_search' ${CORE_CONF_FILE}
printf 'DISPLAY=%s WAYLAND_DISPLAY=%s\n' "\$DISPLAY" "\$WAYLAND_DISPLAY"
command -v ${SELECTED_TERMINAL_CMD%% *}
\`\`\`

Os binários corretos devem vir de \`${CORE_PREFIX}/bin\` e \`${CORE_PREFIX}/sbin\`. Não aponte o \`quagga_sbin_search\` para \`/usr/lib/frr\` e não misture o \`vtysh\` do FRR com \`ospfd\`/\`ospf6d\` do OSPF-MDR.

Para testar um console depois de iniciar uma topologia em modo Execute, localize um canal real. Não use abreviações como \`/tmp/pycore.../nX\`:

\`\`\`bash
CHANNEL=\$(find /tmp -maxdepth 3 -type s -path '/tmp/pycore.*/n[0-9]*' -printf '%p\\n' | sort | head -1)
vcmd -I -c "\$CHANNEL" -- /bin/sh -c 'echo VCMD_OK; id; hostname'
xterm -display "\$DISPLAY" -hold -e vcmd -c "\$CHANNEL" -- /bin/sh
\`\`\`

O primeiro comando confirma o namespace sem PTY. O segundo confirma a abertura do PTY interativo corrigido.

## Limitação importante

FRR é adequado para OSPFv2/OSPFv3 padrão, mas não é substituto transparente para as extensões OSPF-MDR usadas pelo serviço \`OSPFv3MDR\` do CORE 4.8. OSPF-MDR deve usar o Quagga modificado compilado por este instalador.
EOF
    log "Notas de operação gravadas em ${notes_dir}/README-CORE48-OSPF-VTYSH.md."
}

maybe_start_core() {
    [[ "$START_CORE_DAEMON" == '1' ]] || return 0
    log 'Iniciando o core-daemon conforme START_CORE_DAEMON=1.'
    as_root systemctl restart core-daemon.service
}

main() {
    log "Iniciando ${SCRIPT_NAME}: CORE=${CORE_VERSION}, OSPF-MDR=${OSPF_MDR_VERSION}, Python=${PYTHON2_VERSION}."
    check_platform
    need_command bash
    need_command curl
    need_command git
    need_command awk
    need_command sed
    need_command tar
    mkdir -p "$WORKDIR"

    install_system_packages
    build_python2
    validate_python2_runtime
    build_core48
    patch_core_python_launchers
    install_core_gui_launcher
    install_core_config
    validate_gui_terminal
    patch_gui_terminal_command
    configure_gui_preferences
    validate_core_namespace_tools
    validate_core_pty_fix
    build_ospf_mdr
    install_emane_optional
    validate_vtysh_stack
    install_core_systemd_unit
    write_usage_notes
    maybe_start_core

    cat <<EOF

[OK] Instalação concluída.

O core-daemon está configurado para iniciar com o sistema e escutar em 127.0.0.1:4038.
CORE daemon: ${CORE_DAEMON_BIN}
CORE GUI:    ${CORE_GUI_BIN}
GUI segura:  ${CORE_PREFIX}/bin/core-gui-session
Quagga conf: ${QUAGGA_CONF_DIR}
Quagga run:  ${QUAGGA_STATE_DIR}
Notas:       ${WORKDIR}/docs/README-CORE48-OSPF-VTYSH.md

Próximos passos:
  1. sudo systemctl start core-daemon
  2. ${CORE_PREFIX}/bin/core-gui-session # usuário normal, recupera DISPLAY quando possível
  3. Terminal dos nós: ${SELECTED_TERMINAL_CMD}
  4. Em um nó router: vtysh -c 'show ip ospf neighbor'
  5. Em um nó mdr:    vtysh -c 'show ipv6 ospf6 neighbor'
EOF
}

if [[ "${CORE_INSTALLER_NO_MAIN:-0}" != '1' ]]; then
    main "$@"
fi
