# Projeto Integrador — CORE 4.8 no Ubuntu 22.04 LTS

Materiais do estudo de caso sobre a montagem de um laboratório didático com **CORE 4.8, Python 2.7.18 e Quagga/OSPF-MDR**.

> **Requisito obrigatório:** os scripts deste projeto foram preparados para **Ubuntu 22.04 LTS, arquitetura amd64**. Não execute a instalação em outras versões ou distribuições. Não use opções para ignorar a verificação de plataforma.

## Conteúdo

- [`scripts/core_lab_install_v2_4.sh`](scripts/core_lab_install_v2_4.sh): instalador do CORE 4.8, Python 2.7 isolado, Quagga/OSPF-MDR e correção do shell interativo dos nós.
- [`scripts/setup_network_lab_tools.sh`](scripts/setup_network_lab_tools.sh): instalador complementar de Wireshark/TShark, Tcpdump e utilitários de rede; não substitui nem reinstala o stack CORE/Quagga.
- [`docs/instalacao-ubuntu-22.04.md`](docs/instalacao-ubuntu-22.04.md): manual breve com compatibilidade obrigatória, sequência de instalação e verificações.
- [`artigo/Artigo_CORE48_Ubuntu2204.pdf`](artigo/Artigo_CORE48_Ubuntu2204.pdf): artigo do estudo de caso em PDF.

## Instalação em resumo

Em Ubuntu 22.04 LTS amd64, execute primeiro `core_lab_install_v2_4.sh` como usuário normal com acesso a `sudo`. Depois, se desejar instalar utilitários de rede, execute `setup_network_lab_tools.sh --no-wireshark-ppa`. Consulte o [manual de instalação](docs/instalacao-ubuntu-22.04.md) antes de começar.

## Escopo e ressalvas

O instalador principal configura o daemon do CORE para iniciar pelo systemd e corrige a abertura interativa de shell dos nós. Os materiais do estudo registram a validação do OSPFv2 e o uso do script complementar. Para o cenário de acesso à rede externa, o teste documentado usa uma segunda interface do Ubuntu; a causa do conflito com a interface principal do host permanece em investigação.

A versão do CORE é legada e foi testada neste trabalho em Ubuntu 22.04 LTS. Isso não representa suporte oficial do projeto CORE à combinação. O script de ferramentas pode adicionar o PPA estável do Wireshark por padrão; para não adicionar esse repositório, use `--no-wireshark-ppa`, conforme indicado no manual.
