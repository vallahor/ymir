# Entrega #1551 — codemode, harness e política

**Não integrar em `main`.** Todos os 923 IDs da lista de descoberta receberam uma disposição.
Isso não significa paridade: faltam conjuntos de asserções para 793 IDs na união dos quatro
escopos. Há duas diferenças observadas no texto entregue ao provedor. Não são 793 falhas de
execução.

## Cobertura

<table>
<tr>
<th scope="col">Escopo</th>
<th scope="col">Inventário revisto / descoberto ou unido</th>
<th scope="col">Verificado / exige comportamento igual</th>
<th scope="col">Sem asserções equivalentes</th>
<th scope="col">Decisão de diferença</th>
<th scope="col">Excluído</th>
<th scope="col">Bloqueado</th>
</tr>
<tr>
<th scope="row">Codemode</th>
<td>258/258</td>
<td>9/258</td>
<td>249</td>
<td>0</td>
<td>0</td>
<td>0</td>
</tr>
<tr>
<th scope="row">Harness</th>
<td>422/422</td>
<td>15/420</td>
<td>405</td>
<td>0</td>
<td>2</td>
<td>0</td>
</tr>
<tr>
<th scope="row">Política</th>
<td>390/390</td>
<td>251/389</td>
<td>138</td>
<td>0</td>
<td>1</td>
<td>0</td>
</tr>
<tr>
<th scope="row">Lua no escopo</th>
<td>71/71</td>
<td>32/34</td>
<td>1</td>
<td>37</td>
<td>0</td>
<td>1</td>
</tr>
<tr>
<th scope="row">Projeto Zig, fora da paridade</th>
<td>5/5</td>
<td>5/5</td>
<td>0</td>
<td>0</td>
<td>0</td>
<td>0</td>
</tr>
</table>

**Mapeado e não executado:** 0 nesta união. **Não revisto:** 0 nesta união. Cada TSV identifica
o caso, a entrada, as asserções e a evidência. Para dividir o trabalho, selecionar a coluna 6
`missing` e agrupar pelo procedimento na coluna 2. O gate estrutural valida os nomes dos testes;
não infere equivalência a partir deles. Um teste que cobre apenas parte de um procedimento não
verifica o procedimento.

A lista de 923 consiste em 258 IDs de codemode, 422 de harness, 183 de política e 60 de VM. Os 390
de política já incluem a união com os casos por entrada e por rota; não somar 183 novamente. Os
71 de Lua incluem os 60 de VM e 11 procedimentos. Oito destes procedimentos apontam para um caso de
VM: não são oito execuções adicionais. Os 60 têm 31 resultados equivalentes e 29 com decisão
documentada no teste com host simulado. As duas exclusões de harness são `harness/test_peak`
(texto de fixture) e `testdata/scout_query/tests/price_test` (aritmética de fixture). Não excluir
procedimentos por serem lentos nem converter skips em passes.

Inventário global de origem `0ff4233`, não validado nesta execução: 3.368 procedimentos, 827
entradas de tabela, 302 scripts headless, 60 VM, 22 de conformidade, 19 hostlink e 33 scripts de
ferramentas. São denominadores diferentes; esta entrega não verifica o projeto todo. Pin de
código `65c4b63f8d29afa775b10b0654ff8569d5ca18d3`; referência `main` observada
`2b6ac804915d9451f3e9d76b622e6df3fceb7ba6`. Apenas quatro documentos mudaram, não os testes nem o
código (`ref_delta.log`). A extração original não registrou seu próprio SHA da referência.
`8bf72455a` e `c56297da0` são decisões de projeto posteriores ao pin.

## Matriz de contrato

<table>
<tr>
<th scope="col">Doc section</th>
<th scope="col">Required behavior</th>
<th scope="col">Production path</th>
<th scope="col">Test/evidence</th>
<th scope="col">Status</th>
<th scope="col">Next action</th>
</tr>
<tr>
<th scope="row">03 §2.12 B1/B2/B6</th>
<td>Preservar as janelas de leitura, chamadas ordenadas e erros pertinentes</td>
<td>
<code>codemode/helpers.zig</code>, <code>codemode/codemode.zig</code>,
<code>harness/read_defs.zig</code>, <code>harness/files.zig:open_error</code>
</td>
<td>
Casos 9 e 43; <code>vm_codemode_metrics.log</code>; no host, os erros de leitura de 43 coincidem
até a última sugestão
</td>
<td>✓ leitura; ✗ caso 43 integral</td>
<td>Verificar os resultados de Git e o rastreio, não apagar as linhas</td>
</tr>
<tr>
<th scope="row">03 §2.12 e #447</th>
<td>
Reescrever 35/52 com <code>wait</code>, <code>plan</code>, <code>start</code>;
<code>tools.read_mail</code> ausente; manter provas de recusa e paginação
</td>
<td><code>codemode/codemode.zig:lua_coordination</code>, <code>runner/process.zig</code></td>
<td>
<code>control-assertions.md</code>: 51 sondas originais de 35; casos 35/52 e testes de produção
</td>
<td>✓ casos da VM</td>
<td>Manter as asserções de erro independentes das de sucesso</td>
</tr>
<tr>
<th scope="row">03 §2.12 B3</th>
<td>Assinaturas públicas atuais para nomes existentes; erro exato para nomes ausentes</td>
<td><code>codemode/helpers.zig</code>, registro do catálogo</td>
<td>VM 42/56; no host, primeiro byte diferente de 42: 23</td>
<td>✓ VM; ✗ provedor 42</td>
<td>
<code>provider-assertions.md</code>: resolver <code>tools.check</code> e as consultas aos nomes
removidos; B3 não autoriza o caso inteiro
</td>
</tr>
<tr>
<th scope="row">03 §2.12 B4, <code>c56297da0</code></th>
<td>
57–59: falha real de parser, duas falhas em cinco, com e sem frame; marcador privado
<code>-</code>, resultado do job inteiro inalterado; 60 sem exceção adicional
</td>
<td>Opções dos runners e parser em <code>codemode</code> e <code>checks</code></td>
<td>
<code>ledger_vm.tsv</code> 57–60; <code>differential_final.log</code>: 57 só retira o
<code>test_run</code> interno e renumera
</td>
<td>✓ no escopo ensaiado</td>
<td>Manter o mesmo script e comparar o resto da resposta</td>
</tr>
<tr>
<th scope="row">03 §2.12 B5</th>
<td>Manter o número 17, sem <code>parallel</code>, antes de qualquer efeito</td>
<td>Verificação prévia do avaliador</td>
<td>VM 17 e resposta exata do provedor, com <code>is_error</code> diferente</td>
<td>✓ diferença intencional</td>
<td>Não acrescentar alias; o comparador consulta o texto da fixture revisada</td>
</tr>
<tr>
<th scope="row">03 §2.12 B6/B9 e 03b §8</th>
<td>Manter resultados e traços salvo exceções expressas</td>
<td>
Wrappers de <code>git</code>, <code>search</code>, <code>lesson</code>, <code>claim</code> e
catálogo de sessão
</td>
<td>
Host 43: byte 1081; 4 mudanças de validação explicadas. Os cinco resultados Git e nove entradas
<code>bash</code> não estão justificados byte a byte
</td>
<td>✗</td>
<td>
Fixar a expectativa por operação ou obter decisão explícita; não usar a saída Zig como
oráculo
</td>
</tr>
<tr>
<th scope="row">03b §8</th>
<td>Texto normalizado e <code>is_error</code> dos casos do provedor</td>
<td><code>runner/codemode_text_golden_test.zig</code> exercita o lote do agente</td>
<td>
40/40 na rota normal; mesmo blob de entrada <code>daa7557d3b60a9574ed669d989867445c4b15e6b</code>
</td>
<td>✓ rota normal; ✗ procedimento completo</td>
<td>
Verificar presença individual dos casos e asserção do modo de escrita sem gravar na referência
</td>
</tr>
<tr>
<th scope="row">03c, Lua nativa</th>
<td>Igualdade de valores, não só número de linhas; recusar efeitos sem host</td>
<td><code>codemode/native_eval_test.zig</code> e registro de efeitos</td>
<td>
<code>lua:87</code>: 2.940 bytes, SHA-256
<code>714b7dd8463c0965d581e025d019af383423e0b98854318596e0250d554860e4</code>; <code>lua:86</code>:
166 linhas, sem comparação de conteúdo com Lua 5.4
</td>
<td>✓ 87; ✗ 86 bloqueado; ✗ uma asserção de registro ausente</td>
<td>Usar Lua 5.4 confiável e testar todas as entradas de efeito sem host</td>
</tr>
<tr>
<th scope="row">07, política de sessão e hard locks</th>
<td>
Recusar literal antes de efeitos; verificar chamada calculada no despacho; conservar layer e rule;
proteger home de sessão e de conta
</td>
<td>
<code>policy/check.zig</code>, <code>policy/gate.zig</code>, <code>policy/bash.zig</code>,
<code>platform/paths.zig</code>, <code>runner/process.zig</code>
</td>
<td>
<code>policy_integrated.log</code>, <code>six_routes.log</code>, <code>hint_dispatch.log</code>,
<code>account_route.log</code>; seis formas pelos dois caminhos, nenhum marcador
</td>
<td>✓ casos listados; ✗ 138 conjuntos ausentes</td>
<td>
Priorizar eventos serializados, rastreamento do utilitário de projeto, saída comum e gate padrão.
O teste de mensagem tipada não verifica o JSON de fio
</td>
</tr>
<tr>
<th scope="row">07 §§3, 7, 14, só relatório</th>
<td>Confinar a abertura, inclusive após troca de link</td>
<td>
<code>server/src/search/confine.zig</code> ausente; resolução atual em
<code>policy/bash.zig:real_path</code>
</td>
<td>Testes de symlink antes da abertura; nenhuma prova da abertura final após troca</td>
<td>✗</td>
<td>
Atribuir a correção e o teste de corrida ao responsável. Não confundir <code>real_path</code>
com garantia no <code>open</code>
</td>
</tr>
<tr>
<th scope="row">01 §3.1 e 08 §4.1, só relatório</th>
<td>Lista vazia de métodos anuncia nenhum; expor cinco métodos de gestão de plugins</td>
<td><code>ui/client/client.zig:135–145</code> (<code>served_of</code>); host/plugin</td>
<td>
No baseline, vazia vira <code>full</code>;
<code>x-ymir/plugin/{list,install,enable,disable,remove}</code> pendentes no acompanhamento
<code>9d582e64d</code>
</td>
<td>✗ cliente; ✗ cinco métodos</td>
<td>Encaminhar aos responsáveis; nenhuma mudança nessas rotas aqui</td>
</tr>
</table>

## Verificação e reprodução

Branch `ymir/yw_b93885aadffaac3d`, base `262f410`, merge de integração `7efa787` com `400f677`.
Não houve push, merge em `main`, GUI, sessão real nem benchmark de modelo. Para revisar: abrir
`PolicyCall` e `run_policy_call` em `server/src/runner/process.zig`, depois o teste
`runner process: a computed inline-code call is refused at dispatch and starts nothing`. O mesmo
JSON vai para o bash direto e o script calculado; o teste verifica a ausência de `root/marker`
**entre** os dois despachos. A revisão de resultados do provedor tem as âncoras de todas as linhas
no [relatório dos casos 42 e 43](provider-assertions.md).

Logs persistentes: `.ymir/local/runs/yw_b93885aadffaac3d/` na raiz do projeto principal (`L`). `Z`
é `/Users/vallahor/.asdf/installs/zig/0.17.1/bin/zig`; `S` é o `ymir-server` de teste. Usar HOME,
estado, temporários e projeto privados. `policy_filters.command`, `harness_filters.command` e
`vm_codemode_filters.command` contêm os comandos completos com filtros. Não interpretar um resumo
de steps como quantidade de casos.

<table>
<tr><th scope="col">Comando ou seleção</th><th scope="col">Resultado e log</th></tr>
<tr>
<th scope="row">
<code>$Z build -j1 --summary all</code>; <code>$Z build check -j1 --summary all</code>
</th>
<td>
<code>06f4264</code>: 89/89 e 75/75 steps, <code>integrated_install.log</code>,
<code>integrated_native.log</code>
</td>
</tr>
<tr>
<th scope="row">
<code>$Z build check -j1 --summary all -Dtarget=x86_64-linux-gnu</code> e
<code>x86_64-windows-gnu</code>
</th>
<td>
76/76 e 37/37 steps em <code>06f4264</code>, antes dos ajustes de testes; não executados nesses
sistemas. ✗ runtime e contenção de ambas as plataformas não verificados
</td>
</tr>
<tr>
<th scope="row"><code>$Z build test -j1 --summary all</code></th>
<td>
✗ <code>06f4264</code>: 2.119/2.130 passaram, 9 skips sem identidade comprovada, 2 falharam
(<code>integrated_full.log</code>). <code>e6493be</code>: os dois testes corrigidos passaram na
seleção 20/20 (<code>control_fixed.log</code>). O resultado completo não ficou verde por
inferência; próxima suíte completa cabe à integração
</td>
</tr>
<tr>
<th scope="row">Seleções de política, despacho, harness, codemode/VM</th>
<td>
<code>3a146bd</code>: 55/55; <code>84907b4</code>: 19/19; <code>91e16ad</code>: 25/25 e 36/36,
nenhum skip. <code>vm_codemode_metrics.log</code>: VM 60/60, texto 40/40. Estes números incluem
testes das dependências da seleção
</td>
</tr>
<tr>
<th scope="row">
<code>$Z build conformance -j1 --summary all</code>; <code>$Z build doc_check -j1 --summary
all</code>
</th>
<td>
<code>e6493be</code>: ambos exit 0, 65/65 steps cada. <code>integrated_conformance.log</code>,
<code>integrated_docs.log</code>
</td>
</tr>
<tr>
<th scope="row">
<code>$S script tools/codemode_parity.lua REF ZIG --fake FAKE --out DIR vm/57 vm/42 vm/43
vm/17</code>
</th>
<td>
✗ Exit 1: 0 iguais, 2 diferenças autorizadas (17, 57), 2 não autorizadas como casos integrais
(42, 43), 0 não executados. <code>differential_final.log</code> e
<code>provider_bytes_final/</code>. Outros 104 dos 108 casos disponíveis não executados nesta
seleção. Seletor inexistente: exit 2
</td>
</tr>
<tr>
<th scope="row">
<code>$S script tools/parity_ledger.lua</code> com e sem <code>--scope</code> e
<code>--test-log</code>
</th>
<td>
Estrutura exit 0; ✗ <code>--scope policy</code> e <code>--scope codemode,harness,policy,lua</code>
exit 1 nas lacunas reais; ✗ log completo rejeitado mesmo com os dois testes posteriormente
corrigidos; <code>--scope ''</code> exit 2.
<code>final_ledger_{structure,policy,scope,skips,empty,no_case}.log</code>
</td>
</tr>
<tr>
<th scope="row">
<code>$Z fmt --check --exclude zig-pkg .</code>; <code>git diff --check 262f410..HEAD</code>
</th>
<td>
Ambos exit 0. As 26 linhas Zig acima do limite foram quebradas depois da auditoria: agora há zero
linhas acrescentadas acima de 100 colunas. <code>wrap_check.log</code>: 75/75 steps;
<code>wrap_tests.log</code>: 124/124 testes; VM 60/60 e texto 40/40.
<code>wrap_schema_bytes.log</code> compara os dois esquemas com a revisão anterior
</td>
</tr>
</table>

O binário Zig do diferencial é o de `06f4264` (SHA-256
`e270eb1331d62b5a4703b79920713dac91e7025ed3bafc56a6861237c097edf7`, UUID
`358DA045-694A-3C5B-8015-635FA1AB3468`). Depois dessa compilação só mudaram testes e quebras de
linha no código. As capturas identificam o binário original. A referência tem SHA-256
`f97e30355f03bf048b41778914af158653942940fb00ae22510312ff716af6e2`, UUID
`7BD67AFB-B0FF-39A1-AF1C-1F4080BFDA22`; o provedor simulado tem SHA-256
`d920b108bb94889cb3a4e876d70622e2fb3c0b1aedbee692d031aa110476f4a3`, UUID
`8559C488-87F3-34FE-BA6C-0BC87DE7FD7F`. As oito capturas permanecem nos artefatos. Os hashes
identificam o que rodou, não uma compilação posterior não testada.
