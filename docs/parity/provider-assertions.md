# Asserções sobre o texto entregue ao provedor

**Revisão seguinte:** [Gate por asserção e resultados dos casos 42 e 43](provider-gate.md). A análise abaixo registra as capturas anteriores à correção.

**Resultado:** não há base para aceitar as duas diferenças integrais. No caso 42, B3 permite atualizar a descrição de um nome conhecido, não transformá-lo em desconhecido sem justificar a resolução do nome. No caso 43, B9 explica quatro mudanças de validação. B6 explica a troca de rota, mas não especifica, por si só, os cinco resultados de Git nem todos os bytes do rastreio.

As entradas são `65c4b63f8:testdata/native_eval/vm_golden.jsonl:42–43` no repositório Odin. A norma citada abaixo é `2b6ac8049:docs/design/zig-port/03-codemode-harness.md`, § 2.12. As capturas são do servidores reais com provedor simulado no ensaio isolado, não do catálogo fictício desse JSONL. `R` e `Z` indicam linhas físicas inclusivas de `vm_N.ref.txt` e `vm_N.zig.txt` em `.ymir/local/runs/yw_b93885aadffaac3d/provider_bytes_final/`. A comparação inclui as continuações, o JSON, linhas vazias e o guia até o fim do arquivo. Não se normalizou o conteúdo. `differential_final.log:2,7` registra `is_error=false` em ambos os lados nos dois casos; isso não torna iguais os resultados de `pcall` dentro do script.

| Caso | Bytes R / Z | SHA-256 de R / Z |
|---|---:|---|
| 42 | 35662 / 16094 | `aa3f9e2639027d44d07c949ed69d30912d3b2f8af11613c202e3c59f8a109fac` / `ae7e6cb9bf79f67af919a161908a886b9dcd867a3401e32163517d99b95aa2ee` |
| 43 | 4609 / 4336 | `0ceb3c03881b362eca915e6c612fe8ea1b8dece3162a42aff7a3fbffe2153fba` / `2b810edb9273c35f42938c95247f37ae197e557fb33b4cd6416a14cd0f8cdb48` |

## `native_eval/vm_golden/42` — descoberta (B3)

B3: linhas 250–261 (catálogo desta execução, erro exato para nome ausente, formas e campos atuais para nome conhecido) e 265–275 (aliases). **Forma** abaixo significa que B3 permite a categoria da mudança, mas não que o texto observado, os campos, sua ordem, a descrição e cada valor de retorno foram demonstrados por um esquema independente. Para fechar essas linhas é preciso o contrato do helper ou o esquema público vigente **deste catálogo**. O texto de Z não serve de valor esperado. Em particular, B3 não dispensa `tools.check` só porque `check` continua presente. Também não se deve contar um novo erro como um dos erros que permaneceram iguais.

| Chamada | R | Z | Comparação |
|---|---:|---:|---|
| `signature(claim)` | 1 | 1 | Forma: uso e explicação do conflito. |
| `signature(tools.read)` | 2–4 | 2 | Forma: assinatura, campos e notas de leitura. |
| `signature(async.read)` | 5–7 | 3 | Forma: mesma consulta a read, com prefixo async. |
| `signature(re.find)` | 8 | 4 | Idêntico, byte a byte. |
| `signature(string.format)` | 9 | 5 | Forma: descrição do formato e dos tipos aceitos. |
| `signature(lsp)` | 10 | 6 | Forma: campos, ações e tipos de lsp. |
| `signature(plan)` | 11–12 | 7 | Forma: variantes do helper plan. |
| `signature(tools.plan)` | 13–15 | 8 | Forma: esquema e ações da ferramenta plan. |
| `signature(offline)` | 16 | 9 | Idêntico, byte a byte. |
| `signature(bare)` | 17 | 10 | Idêntico, byte a byte. |
| `signature(tools.check)` | 18 | 11 | Não comprovado: de sucesso para erro de nome ausente; ver alias abaixo. |
| `signature(check)` | 19–20 | 12 | Forma: argumentos e três retornos do helper. |
| `signature(tests)` | 21–22 | 13 | Forma: opções e campos do resultado de tests. |
| `signature(pick)` | 23–24 | 14 | Forma: entradas e resultado de pick. |
| `signature(git_data)` | 25–26 | 15 | Forma: campos e resultado de git_data. |
| `signature(nomodel)` | 27 | 16 | Idêntico, byte a byte. |
| `signature(grep)` | 28–30 | 17 | Forma: esquema, retorno e notas de grep. |
| `signature(5)` | 31 | 18 | Idêntico, byte a byte. |
| `signature()` | 32 | 19 | Idêntico, byte a byte. |
| `contract(read)` | 33–37 | 20 | Forma: esquema de read e variantes de retorno (texto e JSON). |
| `contract(tools.read)` | 38–42 | 21 | Forma: mesmo contrato, com prefixo tools. |
| `contract(async.read)` | 43–47 | 22 | Forma: mesmo contrato, com prefixo async. |
| `contract(check)` | 48–49 | 23 | Forma: contrato do helper check e forma dos três retornos. |
| `contract(tools.check)` | 50–52 | 24 | Não comprovado: de sucesso para erro de nome ausente; ver alias abaixo. |
| `contract(pick)` | 53–54 | 25 | Forma: contrato de pick e estrutura JSON. |
| `contract(wait_mail)` | 55–56 | 26 | Nome antigo: de contrato válido para desconhecido; ver #447 abaixo. |
| `contract(claim)` | 57–59 | 27 | Forma: claim descrito como helper, não como esquema nativo. |
| `contract(nope)` | 60 | 28 | Idêntico, byte a byte. |
| `contract(tools.nope)` | 61 | 29 | Idêntico, byte a byte. |
| `contract(lsp)` | 62–64 | 30 | Forma: contrato de lsp, esquema e retorno estruturado. |
| `contract(json)` | 65–66 | 31–32 | Idêntico, byte a byte. |
| `contract(offline)` | 67 | 33 | Idêntico, byte a byte. |
| `contract(step_done)` | 68–69 | 34 | Nome antigo: de contrato válido para desconhecido; ver #447 abaixo. |
| `contract(wait_workers)` | 70–71 | 35 | Nome antigo: de contrato válido para desconhecido; ver #447 abaixo. |
| `contract(scout)` | 72–78 | 36–37 | Forma: consultas, variantes e paginação de scout. |
| `contract(git)` | 79–80 | 38 | Forma: variantes e lista de campos de git. |
| `contract(bare)` | 81 | 39 | Idêntico, byte a byte. |
| `contract(plan)` | 82–85 | 40 | Forma: variantes e campos de plan. |
| `contract(5)` | 86 | 41 | Idêntico, byte a byte. |
| Guia final | 87 | 42 | Idêntico, byte a byte. |
- Os nove erros de descoberta/contrato para `offline`, `bare`, `nomodel`, `5`, `nil`, `nope` e `tools.nope` que já eram erros em R mantêm seu texto; a chamada de `contract` com número também mantém o diagnóstico de argumento. As duas consultas de `tools.check` **não** pertencem a esse conjunto. B3:271 diz que `tools.H` designa o helper; B3:260–261 exige descrever nomes conhecidos. Falta demonstrar se a descoberta com prefixo deve consultar apenas o catálogo, mesmo quando a chamada por alias existe. Não aceitar esses dois erros por semelhança textual com um erro permitido.
- #447 autoriza os novos nomes (`03`:218–227; `2b6ac8049:docs/design/coordination-api.md:338–340,420–421`: `wait_mail` → `wait`, `step_done` → `close`, `wait_workers` → `wait`). Isso explica a mudança de API, mas não prova por si só que a descoberta deva rejeitar os três aliases antigos: o segundo documento também os lista como aliases. Distinguir a remoção do nome do conteúdo do diagnóstico.

## `native_eval/vm_golden/43` — helpers e rastreio (B6/B9)

B6:331–344 permite trocar ferramentas internas por públicas; para busca e lições, indica a interface de coordenação e os textos das ferramentas reais. B9:367–379 exige corrigir a transposição quando o campo correto está ausente e rejeitar campos desconhecidos de helpers. As regras não autorizam ignorar resultados, alterar o script nem aceitar qualquer erro de `git`. A tabela separa o que a regra prevê daquilo que o artefato apenas mostra.

| Grupo | R | Z | Comparação |
|---|---:|---:|---|
| `o1–o4` (outline), `r1–r4` (region), `s1–s7` (stacks) | 1–6; 7–12; 13–19 | 1–6; 7–12; 13–19 | Idênticos, inclusive as sugestões de caminhos e os erros de argumentos/pid. A rota de stacks aparece separadamente no rastreio. |
| `g1`, `g7` (git sem opções efetivas) | 20–25; 35–40 | 20–22; 30–32 | Mesmo ramo e commit. Em vez do resumo com estado, contagens e `check: clean`, aparecem a saída curta do Git e uma linha vazia. Rota pública permitida por B6; não há nessas linhas da norma um formato exato para esses dois resultados. |
| `g2` (pasta `d` ausente) | 26 | 23–25 | Ambos falham. O erro de status em `ROOT/d` dá lugar a stderr de Git sobre `d` e uma linha vazia. Mensagem, caminho e quebra final não comprovados por B6. |
| `g3`, `g5`, `g6` | 27; 33–34 | 26; 28–29 | Idênticos: conflito com `cwd`, campo `zzz` e argumento não tabular. |
| `g4` (`hunks=true, bse='main'`) | 28–32 | 27 | Ambos têm sucesso. Desaparecem ramo/base, estado, resumo, verificação e `hunks: 0`; resta a string vazia. B9 explica a correção do nome `bse`, não a perda do conteúdo. Resultado não comprovado. |
| `d1`, `d2` (git_data) | 41; 42 | 33–35; 36 | `d1`: ambos falham, mas `unknown commit "r"` muda para stderr de Git e uma linha vazia; bytes não comprovados. `d2`: erro de campo idêntico. |
| `q1–q2`, `q4–q6` (search) | 43–46; 50–54 | 37–40; 42–46 | Idênticos, inclusive JSON, erros de consulta e a correção `qeury` → `query`. |
| `q3` | 47–49 | 41 | Autorizado por B9: `zz` não é campo do helper. R ignora a chave e devolve tabela; a regra exige erro, não pesquisa com aviso. |
| `l1–l5` (lessons) | 55–59 | 47–51 | Idênticos: texto, consultas por id e tabela vazia. |
| `l6` | 60 | 52 | B9 exige rejeitar `zzz`; R chegava à validação de `since=1.5`. Não confundir o erro de campos com um novo formato permitido de data. |
| `l7` | 61–62 | 53–54 | B9: `abuot` → `about`, com aviso. A chave corrigida leva `x`, não a consulta padrão. B6:341–343 dá a forma `no lesson about X`. |
| `w1–w2`, `w4–w5` (lesson) | 63–64; 66–67 | 55–56; 58–59 | Idênticos, inclusive o erro de `concat`. |
| `w3` | 65 | 57 | B9 exige erro para `zz`. R chegava à falta de `symptom`; a validação dos campos precede a operação em B9:360–361. |
| `c1–c7` (claim) | 68–74 | 60–66 | Idênticos, inclusive o tipo booleano, os dois erros e o caso `busy`. |
| Separador e cabeçalho do rastreio | 75–76 | 67–68 | Linha vazia idêntica; a contagem sobe de 12 para 21. |
| Chamadas extras | — | 69–77 | Nove chamadas `bash`: linhas do script 15, 16, 17, 21 (`s1,s2,s3,s7`), 22, 23, 25, 28 (`g1,g2,g4,g7`), 29 (`d1`). Sete `ok` e duas `expected fail` (23 e 29); nenhum efeito registrado. B6 permite a rota pública; não fixa sozinho a contagem, a ordem, o rótulo de falha nem o texto dos resultados. |
| Chamadas preservadas | 77–88 | 78–89 | As 5 linhas de `lesson` e as 7 de `claim` são idênticas e mantêm a ordem e os resultados. |
| Saldo, verificação e guia | 89–91 | 90–92 | Idênticos até o último byte. |

As coordenadas acima cobrem o texto completo de cada arquivo, não um prefixo do primeiro desvio. A captura prova o que chegou ao provedor; não prova que os argumentos internos da coordenação são iguais quando não aparecem no rastreio (B6:337–340). Nenhum valor esperado, filtro diferencial ou estado do inventário foi alterado.
