# Tutorial de instalação — Ubuntu 22.04 LTS

## Compatibilidade obrigatória

A instalação deste laboratório deve ser feita **somente em Ubuntu 22.04 LTS amd64**. Os scripts rejeitam outras versões por padrão, mas contêm opções técnicas para ignorar essa barreira; **não use** `ALLOW_UNSUPPORTED_UBUNTU=1` nem `--allow-unsupported-ubuntu`.

Confirme o sistema antes de prosseguir:

```bash
. /etc/os-release
printf '%s %s\n' "$NAME" "$VERSION_ID"
dpkg --print-architecture
```

O resultado esperado é Ubuntu `22.04` e arquitetura `amd64`. Use uma máquina virtual ou instalação de laboratório com acesso à Internet, espaço para compilar dependências e uma sessão gráfica para usar a GUI do CORE. Faça backup de trabalhos importantes antes de instalar pacotes.

## 1. Instalar CORE 4.8, Quagga/OSPF-MDR e shell interativo

Entre na pasta onde os scripts foram colocados. Execute como **usuário normal com sudo**, não como uma sessão root direta:

```bash
cd scripts
chmod +x core_lab_install_v2_4.sh
./core_lab_install_v2_4.sh
```

O instalador solicitará privilégios administrativos quando necessário. Por padrão, compila Python 2.7.18 em `/opt/core/python2.7`, instala CORE 4.8 e a pilha Quagga/OSPF-MDR em `/usr/local`, configura o serviço `core-daemon` no systemd e seleciona `xterm` para os terminais dos nós. A correção do PTY interativo com `ptsname_r()` fica ativada por padrão. A compilação pode levar algum tempo e requer conexão à Internet.

Confira o daemon após a instalação:

```bash
sudo systemctl status core-daemon --no-pager
ss -ltn | grep ':4038'
```

Abra a interface gráfica como o mesmo usuário da sessão desktop, **sem `sudo`**:

```bash
/usr/local/bin/core-gui-session
```

O script também grava notas adicionais de operação em `~/core-lab-src/docs/README-CORE48-OSPF-VTYSH.md` (se `WORKDIR` não tiver sido alterado).

## 2. Instalar ferramentas de rede complementares (opcional)

Este passo instala Wireshark/TShark, Tcpdump e utilitários de rede, sem substituir CORE, Python 2.7 ou Quagga/OSPF-MDR. Para evitar adicionar o PPA do Wireshark — que pode alterar a origem das atualizações APT — execute explicitamente `--no-wireshark-ppa`:

```bash
chmod +x setup_network_lab_tools.sh
./setup_network_lab_tools.sh --dry-run --no-wireshark-ppa
./setup_network_lab_tools.sh --no-wireshark-ppa
```

A primeira chamada apenas exibe o plano; a segunda instala os pacotes dos repositórios já configurados no Ubuntu. Sem `--no-wireshark-ppa`, o script adiciona por padrão o PPA estável `ppa:wireshark-dev/stable`. Não use essa opção padrão se quiser manter a lista de repositórios sem esse PPA.

Após a instalação, encerre e abra novamente a sessão do usuário para aplicar o grupo de captura do Wireshark. O instalador recomenda não executar a interface do Wireshark como root.

## 3. Verificações de uso

No CORE, crie e inicie uma topologia de teste. Em um nó com o serviço OSPFv2 habilitado, consulte o estado por meio do terminal do nó:

```bash
vtysh -c 'show version'
vtysh -c 'show ip ospf neighbor'
vtysh -c 'show ip route'
```

Para uma captura inicial em ambiente didático, use uma interface virtual do cenário e um filtro apropriado no Wireshark/TShark. Guarde também o arquivo PCAP/PCAPNG, a versão da ferramenta, a interface observada e os filtros para que o ensaio possa ser reproduzido.

Para consultar o serviço em caso de falha:

```bash
sudo journalctl -u core-daemon -n 100 --no-pager
```

## Limite do cenário com rede externa

A evidência documentada para acesso à rede real usa uma **segunda interface de rede do Ubuntu**, separada da interface principal do host. A causa do conflito que motivou essa configuração permanece em investigação. Faça essa integração separadamente e verifique a topologia, os endereços e as rotas antes de conectar o laboratório à sua rede.

## Packet Tracer

O Packet Tracer não acompanha o repositório. Se necessário, obtenha o pacote `.deb` somente pelo portal oficial Cisco Networking Academy, leia e aceite a licença por conta própria e, então, use a opção `--packet-tracer /caminho/arquivo.deb` do script de ferramentas.
