# Medição sem Frame Generation

Teste na RTX 5070 12 GB e Ryzen 9 5900X, com 32 GB de RAM, Series X a 1440p e DLSS Quality. A medição usou o build de diagnóstico da v2.46 e o registro de quadros renderizados. As janelas analisadas têm 90 segundos.

| Sessão | FPS renderizados na mediana | p95 | p99 | Mediana de draws |
|---|---:|---:|---:|---:|
| Referência 1 | 12,06 | 105,1 ms | 114,4 ms | 7.005 |
| Candidato 1 | 12,34 | 102,5 ms | 117,3 ms | 7.065 |
| Referência 2 | 12,48 | 109,4 ms | 120,1 ms | 7.066 |
| Candidato 2 | 13,47 | 102,5 ms | 130,0 ms | 5.286 |

A segunda execução do candidato carregou outro enquadramento, com uma carga de renderização menor. O primeiro par teve geração de quadros inativa segundo o log do runtime. O segundo par também desativou a inicialização de DLSS Frame Generation e FSR Frame Generation.

O candidato avaliava os bits dos guardas de memória por palavra de 64 bits, preservando os testes de proteção. No primeiro par, o p99 subiu 2,9 ms e o pico de memória privada caiu 34 MiB. O tempo total por quadro somado entre threads à espera dos guardas ficou em 26,2–26,3 ms. Cada execução registrou uma recusa de pipeline D3D12 com código 0x8007000E no carregamento. A otimização experimental ficou fora desta edição.

O compactador existente de pipelines comprime o catálogo local no disco. **victory cache --status** informa a cobertura e **victory cache --compact** estima a compactação sem aplicar. A economia do catálogo em disco é medida separadamente da RAM privada e dos tempos de quadro.
