# Asserções sobre o texto entregue ao provedor

**Revisão seguinte:** [Gate por asserção e resultados dos casos 42 e 43](provider-gate.md). A
análise abaixo registra as capturas anteriores à correção.

**Resultado:** não há base para aceitar as duas diferenças integrais. No caso 42, B3 permite
atualizar a descrição de um nome conhecido, não transformá-lo em desconhecido sem justificar a
resolução do nome. No caso 43, B9 explica quatro mudanças de validação. B6 explica a troca de
rota, mas não especifica, por si só, os cinco resultados de Git nem todos os bytes do rastreio.

As entradas são `65c4b63f8:testdata/native_eval/vm_golden.jsonl:42–43` no repositório Odin. A
norma citada abaixo é `2b6ac8049:docs/design/zig-port/03-codemode-harness.md`, § 2.12. As capturas
são do servidores reais com provedor simulado no ensaio isolado, não do catálogo fictício desse
JSONL. `R` e `Z` indicam linhas físicas inclusivas de `vm_N.ref.txt` e `vm_N.zig.txt` em
`.ymir/local/runs/yw_b93885aadffaac3d/provider_bytes_final/`. A comparação inclui as
continuações, o JSON, linhas vazias e o guia até o fim do arquivo. Não se normalizou o
conteúdo. `differential_final.log:2,7` registra `is_error=false` em ambos os lados nos dois casos;
isso não torna iguais os resultados de `pcall` dentro do script.

<table>
<tr>
<th scope="col">Caso</th>
<th scope="col">Bytes R / Z</th>
<th scope="col">SHA-256 de R / Z</th>
</tr>
<tr>
<th scope="row">42</th>
<td>35662 / 16094</td>
<td>
<code>aa3f9e2639027d44d07c949ed69d30912d3b2f8af11613c202e3c59f8a109fac</code> /
<code>ae7e6cb9bf79f67af919a161908a886b9dcd867a3401e32163517d99b95aa2ee</code>
</td>
</tr>
<tr>
<th scope="row">43</th>
<td>4609 / 4336</td>
<td>
<code>0ceb3c03881b362eca915e6c612fe8ea1b8dece3162a42aff7a3fbffe2153fba</code> /
<code>2b810edb9273c35f42938c95247f37ae197e557fb33b4cd6416a14cd0f8cdb48</code>
</td>
</tr>
</table>

## `native_eval/vm_golden/42` — descoberta (B3)

B3: linhas 250–261 (catálogo desta execução, erro exato para nome ausente, formas e campos
atuais para nome conhecido) e 265–275 (aliases). **Forma** abaixo significa que B3 permite a
categoria da mudança, mas não que o texto observado, os campos, sua ordem, a descrição e cada
valor de retorno foram demonstrados por um esquema independente. Para fechar essas linhas é preciso
o contrato do helper ou o esquema público vigente **deste catálogo**. O texto de Z não serve de
valor esperado. Em particular, B3 não dispensa `tools.check` só porque `check` continua presente.
Também não se deve contar um novo erro como um dos erros que permaneceram iguais.

<table>
<tr>
<th scope="col">Chamada</th>
<th scope="col">R</th>
<th scope="col">Z</th>
<th scope="col">Comparação</th>
</tr>
<tr>
<th scope="row"><code>signature(claim)</code></th>
<td>1</td>
<td>1</td>
<td>Forma: uso e explicação do conflito.</td>
</tr>
<tr>
<th scope="row"><code>signature(tools.read)</code></th>
<td>2–4</td>
<td>2</td>
<td>Forma: assinatura, campos e notas de leitura.</td>
</tr>
<tr>
<th scope="row"><code>signature(async.read)</code></th>
<td>5–7</td>
<td>3</td>
<td>Forma: mesma consulta a read, com prefixo async.</td>
</tr>
<tr>
<th scope="row"><code>signature(re.find)</code></th>
<td>8</td>
<td>4</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>signature(string.format)</code></th>
<td>9</td>
<td>5</td>
<td>Forma: descrição do formato e dos tipos aceitos.</td>
</tr>
<tr>
<th scope="row"><code>signature(lsp)</code></th>
<td>10</td>
<td>6</td>
<td>Forma: campos, ações e tipos de lsp.</td>
</tr>
<tr>
<th scope="row"><code>signature(plan)</code></th>
<td>11–12</td>
<td>7</td>
<td>Forma: variantes do helper plan.</td>
</tr>
<tr>
<th scope="row"><code>signature(tools.plan)</code></th>
<td>13–15</td>
<td>8</td>
<td>Forma: esquema e ações da ferramenta plan.</td>
</tr>
<tr>
<th scope="row"><code>signature(offline)</code></th>
<td>16</td>
<td>9</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>signature(bare)</code></th>
<td>17</td>
<td>10</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>signature(tools.check)</code></th>
<td>18</td>
<td>11</td>
<td>Não comprovado: de sucesso para erro de nome ausente; ver alias abaixo.</td>
</tr>
<tr>
<th scope="row"><code>signature(check)</code></th>
<td>19–20</td>
<td>12</td>
<td>Forma: argumentos e três retornos do helper.</td>
</tr>
<tr>
<th scope="row"><code>signature(tests)</code></th>
<td>21–22</td>
<td>13</td>
<td>Forma: opções e campos do resultado de tests.</td>
</tr>
<tr>
<th scope="row"><code>signature(pick)</code></th>
<td>23–24</td>
<td>14</td>
<td>Forma: entradas e resultado de pick.</td>
</tr>
<tr>
<th scope="row"><code>signature(git_data)</code></th>
<td>25–26</td>
<td>15</td>
<td>Forma: campos e resultado de git_data.</td>
</tr>
<tr>
<th scope="row"><code>signature(nomodel)</code></th>
<td>27</td>
<td>16</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>signature(grep)</code></th>
<td>28–30</td>
<td>17</td>
<td>Forma: esquema, retorno e notas de grep.</td>
</tr>
<tr>
<th scope="row"><code>signature(5)</code></th>
<td>31</td>
<td>18</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>signature()</code></th>
<td>32</td>
<td>19</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>contract(read)</code></th>
<td>33–37</td>
<td>20</td>
<td>Forma: esquema de read e variantes de retorno (texto e JSON).</td>
</tr>
<tr>
<th scope="row"><code>contract(tools.read)</code></th>
<td>38–42</td>
<td>21</td>
<td>Forma: mesmo contrato, com prefixo tools.</td>
</tr>
<tr>
<th scope="row"><code>contract(async.read)</code></th>
<td>43–47</td>
<td>22</td>
<td>Forma: mesmo contrato, com prefixo async.</td>
</tr>
<tr>
<th scope="row"><code>contract(check)</code></th>
<td>48–49</td>
<td>23</td>
<td>Forma: contrato do helper check e forma dos três retornos.</td>
</tr>
<tr>
<th scope="row"><code>contract(tools.check)</code></th>
<td>50–52</td>
<td>24</td>
<td>Não comprovado: de sucesso para erro de nome ausente; ver alias abaixo.</td>
</tr>
<tr>
<th scope="row"><code>contract(pick)</code></th>
<td>53–54</td>
<td>25</td>
<td>Forma: contrato de pick e estrutura JSON.</td>
</tr>
<tr>
<th scope="row"><code>contract(wait_mail)</code></th>
<td>55–56</td>
<td>26</td>
<td>Nome antigo: de contrato válido para desconhecido; ver #447 abaixo.</td>
</tr>
<tr>
<th scope="row"><code>contract(claim)</code></th>
<td>57–59</td>
<td>27</td>
<td>Forma: claim descrito como helper, não como esquema nativo.</td>
</tr>
<tr>
<th scope="row"><code>contract(nope)</code></th>
<td>60</td>
<td>28</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>contract(tools.nope)</code></th>
<td>61</td>
<td>29</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>contract(lsp)</code></th>
<td>62–64</td>
<td>30</td>
<td>Forma: contrato de lsp, esquema e retorno estruturado.</td>
</tr>
<tr>
<th scope="row"><code>contract(json)</code></th>
<td>65–66</td>
<td>31–32</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>contract(offline)</code></th>
<td>67</td>
<td>33</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>contract(step_done)</code></th>
<td>68–69</td>
<td>34</td>
<td>Nome antigo: de contrato válido para desconhecido; ver #447 abaixo.</td>
</tr>
<tr>
<th scope="row"><code>contract(wait_workers)</code></th>
<td>70–71</td>
<td>35</td>
<td>Nome antigo: de contrato válido para desconhecido; ver #447 abaixo.</td>
</tr>
<tr>
<th scope="row"><code>contract(scout)</code></th>
<td>72–78</td>
<td>36–37</td>
<td>Forma: consultas, variantes e paginação de scout.</td>
</tr>
<tr>
<th scope="row"><code>contract(git)</code></th>
<td>79–80</td>
<td>38</td>
<td>Forma: variantes e lista de campos de git.</td>
</tr>
<tr>
<th scope="row"><code>contract(bare)</code></th>
<td>81</td>
<td>39</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr>
<th scope="row"><code>contract(plan)</code></th>
<td>82–85</td>
<td>40</td>
<td>Forma: variantes e campos de plan.</td>
</tr>
<tr>
<th scope="row"><code>contract(5)</code></th>
<td>86</td>
<td>41</td>
<td>Idêntico, byte a byte.</td>
</tr>
<tr><th scope="row">Guia final</th><td>87</td><td>42</td><td>Idêntico, byte a byte.</td></tr>
</table>
- Os nove erros de descoberta/contrato para `offline`, `bare`, `nomodel`, `5`, `nil`, `nope` e
  `tools.nope` que já eram erros em R mantêm seu texto; a chamada de `contract` com número
  também mantém o diagnóstico de argumento. As duas consultas de `tools.check` **não** pertencem
  a esse conjunto. B3:271 diz que `tools.H` designa o helper; B3:260–261 exige descrever nomes
  conhecidos. Falta demonstrar se a descoberta com prefixo deve consultar apenas o catálogo, mesmo
  quando a chamada por alias existe. Não aceitar esses dois erros por semelhança textual com um
  erro permitido.
- #447 autoriza os novos nomes (`03`:218–227;
  `2b6ac8049:docs/design/coordination-api.md:338–340,420–421`: `wait_mail` → `wait`,
  `step_done` → `close`, `wait_workers` → `wait`). Isso explica a mudança de API, mas não
  prova por si só que a descoberta deva rejeitar os três aliases antigos: o segundo documento
  também os lista como aliases. Distinguir a remoção do nome do conteúdo do diagnóstico.

## `native_eval/vm_golden/43` — helpers e rastreio (B6/B9)

B6:331–344 permite trocar ferramentas internas por públicas; para busca e lições, indica a
interface de coordenação e os textos das ferramentas reais. B9:367–379 exige corrigir a
transposição quando o campo correto está ausente e rejeitar campos desconhecidos de helpers. As
regras não autorizam ignorar resultados, alterar o script nem aceitar qualquer erro de `git`. A
tabela separa o que a regra prevê daquilo que o artefato apenas mostra.

<table>
<tr>
<th scope="col">Grupo</th>
<th scope="col">R</th>
<th scope="col">Z</th>
<th scope="col">Comparação</th>
</tr>
<tr>
<th scope="row">
<code>o1–o4</code> (outline), <code>r1–r4</code> (region), <code>s1–s7</code> (stacks)
</th>
<td>1–6; 7–12; 13–19</td>
<td>1–6; 7–12; 13–19</td>
<td>
Idênticos, inclusive as sugestões de caminhos e os erros de argumentos/pid. A rota de stacks
aparece separadamente no rastreio.
</td>
</tr>
<tr>
<th scope="row"><code>g1</code>, <code>g7</code> (git sem opções efetivas)</th>
<td>20–25; 35–40</td>
<td>20–22; 30–32</td>
<td>
Mesmo ramo e commit. Em vez do resumo com estado, contagens e <code>check: clean</code>, aparecem a
saída curta do Git e uma linha vazia. Rota pública permitida por B6; não há nessas linhas da
norma um formato exato para esses dois resultados.
</td>
</tr>
<tr>
<th scope="row"><code>g2</code> (pasta <code>d</code> ausente)</th>
<td>26</td>
<td>23–25</td>
<td>
Ambos falham. O erro de status em <code>ROOT/d</code> dá lugar a stderr de Git sobre <code>d</code>
e uma linha vazia. Mensagem, caminho e quebra final não comprovados por B6.
</td>
</tr>
<tr>
<th scope="row"><code>g3</code>, <code>g5</code>, <code>g6</code></th>
<td>27; 33–34</td>
<td>26; 28–29</td>
<td>Idênticos: conflito com <code>cwd</code>, campo <code>zzz</code> e argumento não tabular.</td>
</tr>
<tr>
<th scope="row"><code>g4</code> (<code>hunks=true, bse='main'</code>)</th>
<td>28–32</td>
<td>27</td>
<td>
Ambos têm sucesso. Desaparecem ramo/base, estado, resumo, verificação e <code>hunks: 0</code>;
resta a string vazia. B9 explica a correção do nome <code>bse</code>, não a perda do conteúdo.
Resultado não comprovado.
</td>
</tr>
<tr>
<th scope="row"><code>d1</code>, <code>d2</code> (git_data)</th>
<td>41; 42</td>
<td>33–35; 36</td>
<td>
<code>d1</code>: ambos falham, mas <code>unknown commit "r"</code> muda para stderr de Git e uma
linha vazia; bytes não comprovados. <code>d2</code>: erro de campo idêntico.
</td>
</tr>
<tr>
<th scope="row"><code>q1–q2</code>, <code>q4–q6</code> (search)</th>
<td>43–46; 50–54</td>
<td>37–40; 42–46</td>
<td>
Idênticos, inclusive JSON, erros de consulta e a correção <code>qeury</code> →
<code>query</code>.
</td>
</tr>
<tr>
<th scope="row"><code>q3</code></th>
<td>47–49</td>
<td>41</td>
<td>
Autorizado por B9: <code>zz</code> não é campo do helper. R ignora a chave e devolve tabela; a
regra exige erro, não pesquisa com aviso.
</td>
</tr>
<tr>
<th scope="row"><code>l1–l5</code> (lessons)</th>
<td>55–59</td>
<td>47–51</td>
<td>Idênticos: texto, consultas por id e tabela vazia.</td>
</tr>
<tr>
<th scope="row"><code>l6</code></th>
<td>60</td>
<td>52</td>
<td>
B9 exige rejeitar <code>zzz</code>; R chegava à validação de <code>since=1.5</code>. Não
confundir o erro de campos com um novo formato permitido de data.
</td>
</tr>
<tr>
<th scope="row"><code>l7</code></th>
<td>61–62</td>
<td>53–54</td>
<td>
B9: <code>abuot</code> → <code>about</code>, com aviso. A chave corrigida leva <code>x</code>,
não a consulta padrão. B6:341–343 dá a forma <code>no lesson about X</code>.
</td>
</tr>
<tr>
<th scope="row"><code>w1–w2</code>, <code>w4–w5</code> (lesson)</th>
<td>63–64; 66–67</td>
<td>55–56; 58–59</td>
<td>Idênticos, inclusive o erro de <code>concat</code>.</td>
</tr>
<tr>
<th scope="row"><code>w3</code></th>
<td>65</td>
<td>57</td>
<td>
B9 exige erro para <code>zz</code>. R chegava à falta de <code>symptom</code>; a validação dos
campos precede a operação em B9:360–361.
</td>
</tr>
<tr>
<th scope="row"><code>c1–c7</code> (claim)</th>
<td>68–74</td>
<td>60–66</td>
<td>Idênticos, inclusive o tipo booleano, os dois erros e o caso <code>busy</code>.</td>
</tr>
<tr>
<th scope="row">Separador e cabeçalho do rastreio</th>
<td>75–76</td>
<td>67–68</td>
<td>Linha vazia idêntica; a contagem sobe de 12 para 21.</td>
</tr>
<tr>
<th scope="row">Chamadas extras</th>
<td>—</td>
<td>69–77</td>
<td>
Nove chamadas <code>bash</code>: linhas do script 15, 16, 17, 21 (<code>s1,s2,s3,s7</code>), 22, 23,
25, 28 (<code>g1,g2,g4,g7</code>), 29 (<code>d1</code>). Sete <code>ok</code> e duas <code>expected
fail</code> (23 e 29); nenhum efeito registrado. B6 permite a rota pública; não fixa sozinho a
contagem, a ordem, o rótulo de falha nem o texto dos resultados.
</td>
</tr>
<tr>
<th scope="row">Chamadas preservadas</th>
<td>77–88</td>
<td>78–89</td>
<td>
As 5 linhas de <code>lesson</code> e as 7 de <code>claim</code> são idênticas e mantêm a ordem e
os resultados.
</td>
</tr>
<tr>
<th scope="row">Saldo, verificação e guia</th>
<td>89–91</td>
<td>90–92</td>
<td>Idênticos até o último byte.</td>
</tr>
</table>

As coordenadas acima cobrem o texto completo de cada arquivo, não um prefixo do primeiro desvio. A
captura prova o que chegou ao provedor; não prova que os argumentos internos da coordenação são
iguais quando não aparecem no rastreio (B6:337–340). Nenhum valor esperado, filtro diferencial ou
estado do inventário foi alterado.
