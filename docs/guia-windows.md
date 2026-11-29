# Guia de uso no Windows

## Instalação

1. Abra a [release v2.46](https://github.com/cprime7113-cmd/frankenstein-runtime/releases/tag/v2.46) com sua conta do GitHub e baixe **Frankenstein-v2.46-Windows-x64.zip** em **Assets**.
2. Extraia em uma pasta gravável no SSD. Mantenha **Frankenstein.exe**, **app**, **scripts** e **target** juntos.
3. Abra **Frankenstein.exe**. Na engrenagem, escolha a pasta da sua cópia do jogo. Ela deve conter **game_scarlett_master.exe**, diretamente ou dentro de **Content**.
4. Use **Preparar rápido** na primeira execução. Selecione **Auto** e clique em **Jogar**.

O pacote inclui o launcher e o runtime compilado. Requer Windows 10/11 x64, CPU AVX2 e GPU compatível com Direct3D 12. Recomenda-se SSD e 32 GB de RAM. A compatibilidade depende da cópia do jogo, da GPU e do driver. Cada pessoa fornece o próprio jogo. Os scripts incluídos obtêm os SDKs opcionais diretamente dos fornecedores.

## Controles e desempenho

Com mouse e teclado ativos, use **WASD** para andar e o mouse para olhar. **F2** solta ou recaptura o cursor. **F1** abre as opções de renderização. O perfil **Leve** dispensa Frame Generation. A engrenagem permite ajustar teclas e sensibilidade.

**Preparar completo** é opcional e pode demorar mais. A compactação de pipelines reduz o catálogo em disco. [Relatório de desempenho](medicao-sem-frame-generation.md)

## Se o launcher não iniciar

Confirme que abriu o EXE na pasta extraída. Na interface, verifique o caminho do jogo e use **Abrir logs** para identificar o erro. O launcher grava logs em **app\logs**. O modo portátil guarda dados e cache em **app\frankenstein**. Fora desse modo, os dados ficam em **%LOCALAPPDATA%\victory**.

## Verificar o download

Na pasta do download, execute o comando abaixo no PowerShell. Compare o resultado com **SHA256SUMS.txt**, publicado junto do ZIP.

    Get-FileHash .\Frankenstein-v2.46-Windows-x64.zip -Algorithm SHA256

Os executáveis desta edição não têm assinatura Authenticode. O SHA-256 verifica se o ZIP coincide com o publicado. [Política de segurança](../SECURITY.md)
