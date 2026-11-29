# Frankenstein NVIDIA

Frankenstein reúne o runtime VIctory-NVIDIA, um launcher em português e perfis de renderização para Windows. O runtime usa Direct3D 12 e oferece integração opcional com DLSS e FSR. A base deste repositório é a edição v2.49.

## Baixar para Windows

Baixe **Frankenstein-v2.49-Windows-x64.zip** na release, extraia e abra **Frankenstein.exe**. Selecione a pasta da sua cópia do jogo e use **Preparar rápido** na primeira vez. [Download da v2.49](https://github.com/cprime7113-cmd/frankenstein-nvidia/releases/tag/v2.49) · [Guia de uso e verificação](docs/guia-windows.md)

## Executar a partir do código-fonte

Requer Windows x64, GPU compatível com Direct3D 12 e uma cópia do jogo fornecida por você. Para compilar, instale Rust via rustup e o Visual Studio Build Tools com a carga de trabalho de C++ para desktop. A versão do Rust está fixada em [rust-toolchain.toml](source/VIctory-NVIDIA/rust-toolchain.toml).

Execute os comandos abaixo na raiz do repositório. A pasta informada deve conter o executável do jogo ou um subdiretório **Content** com esse executável.

    $env:VICTORY_GAME_DIR = 'D:\MinhaCopia'
    .\scripts\play-auto.ps1 -NoFrameGen

O script compila o runtime na primeira execução. Para usar a interface gráfica, execute **app\Frankenstein.ps1** após compilar e selecione a pasta do jogo no launcher. Os SDKs opcionais podem ser obtidos com **Get-NVIDIA-DLSS.cmd** e **Get-AMD-FSR.cmd**.

## Compilar manualmente

    Push-Location .\source\VIctory-NVIDIA
    cargo build --locked --release -p victory
    Pop-Location
    New-Item -ItemType Directory -Force .\target\release | Out-Null
    Copy-Item .\source\VIctory-NVIDIA\target\release\victory.exe .\target\release\victory.exe

## Nesta versão

A v2.49 reúne o painel de instalação, a recomendação do Auto, o diagnóstico de logs, a proteção de saves e as estatísticas da janela. O overlay opcional pode ser aberto com **Overlay-Victory.cmd**. [Mudanças por versão](CHANGELOG.md)

## Conteúdo

| Pasta | Conteúdo |
|---|---|
| [app](app/) | Launcher, ícone e interface |
| [scripts](scripts/) | Perfis de execução, instalação de SDKs e estatísticas de quadro |
| [source/VIctory-NVIDIA](source/VIctory-NVIDIA/) | Workspace Rust do runtime |
| [docs](docs/) | Medições e política de arquivos |

O repositório reúne código e documentação. Arquivos do jogo, saves, caches, logs e SDKs proprietários ficam na máquina de quem executa o projeto. [Política de arquivos](docs/asset-policy.md)

## Desempenho

Faixa indicativa informada para a v2.49: **15 a 24 FPS renderizados**. Os resultados variam com a cena, o hardware e o perfil. Com Frame Generation, a taxa exibida pode ser maior. [Benchmark histórico da v2.46](docs/medicao-sem-frame-generation.md)

## Licença e créditos

O código do runtime é distribuído sob GPL-3.0-or-later. Os créditos registram a linhagem VIctory, foxhound e VIctory-NVIDIA, além das contribuições e das condições aplicáveis aos SDKs opcionais. [Licença](LICENSE-GPL-3.0.txt) · [Créditos](LICENCA-e-CREDITOS.txt)
