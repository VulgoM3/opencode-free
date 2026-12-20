# opencode-free

Roda o OpenCode através de um túnel Cloudflare WARP em userspace (sem root) e
troca a identidade de saída quando o pool grátis do OpenCode recusa por cota.
O próprio plugin do OpenCode detecta o erro `Free usage limit reached`, chama a
rotação, espera o proxy voltar com IP novo e manda o OpenCode repetir a mesma
requisição — sem trocar de modelo e sem perder o contexto.

## Instalação

Requisitos: Linux, OpenCode v2 com suporte a plugins de servidor (V2), `curl`,
`flock` e `timeout`; `unzip` ou `python3` para extrair o `usque`.

```bash
git clone https://github.com/VulgoM3/opencode-free.git
cd opencode-free
./install.sh
source ~/.bashrc    # ou abra um terminal novo
opencode-free       # sobe o WARP, registra se preciso e abre o OpenCode
```

O instalador coloca os arquivos em:

- `~/.local/bin/opencode-free` — wrapper/CLI
- `~/.local/share/opencode-free/rotate.sh` — registra de novo no WARP e sobe o proxy
- `~/.local/share/opencode-free/bin/usque` — cliente WARP userspace (MASQUE, baixado do release v5.0.0)
- `${XDG_CONFIG_HOME:-~/.config}/opencode/plugins/opencode-free-rotate.ts` — plugin V2 com hook `retry`

e adiciona ao `~/.bashrc` o `~/.local/bin` no `PATH` e
`alias opencode='opencode-free'`.

## Uso

```bash
opencode-free                 # abre a TUI via WARP + auto-rotação
opencode-free ~/projeto       # abre a TUI em um diretório
opencode-free run "..."       # modo run normal
opencode-free rotate          # força nova identidade WARP agora
opencode-free status          # estado do proxy, IP atual e últimas rotações
opencode-free stop            # desliga o proxy
opencode-free use-service     # configura o serviço compartilhado do opencode
opencode-free unuse-service   # remove o proxy do serviço compartilhado
```

O `opencode-free` sobe o proxy local em `127.0.0.1:18080`, exporta
`HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY` e executa `opencode --standalone`. A porta
pode ser trocada com `OPENCODE_FREE_PORT=18081`.

## Como funciona

- `usque` (MASQUE, userspace) mantém o túnel WARP e expõe um proxy HTTP local.
- Quando chega `Free usage limit reached`, o plugin chama
  `rotate.sh rotate`: registra um dispositivo WARP novo num config temporário,
  derruba o proxy antigo só depois do registro dar certo, sobe o proxy com a
  identidade nova e deixa o OpenCode repetir a requisição.
- Erros de conexão/túnel (`ECONNREFUSED`, `ECONNRESET`, `ERR_PROXY_TUNNEL`)
  disparam `rotate.sh ensure`, que religa o proxy com o config atual e repete a
  requisição.
- Se o registro falhar, o proxy atual continua de pé no IP antigo. Se o proxy
  novo não subir, o config anterior é restaurado.

## Limites e detalhes

- Até 2 rotações por sessão em 90s e 20 por hora; até 3 recuperações de conexão
  por sessão a cada 60s. Execuções do rotator são serializadas (duas sessões
  batendo no limite juntas disparam uma rotação só).
- `opencode-free stop` grava `run/manual-stop` e o plugin respeita isso: o proxy
  fica desligado de verdade mesmo com uma sessão aberta. `opencode-free`,
  `opencode-free rotate` ou `opencode-free use-service` removem o marcador.
- `usque register` pode ser rate-limited pela Cloudflare; o script tenta 3 vezes
  com timeout de 20s por tentativa e `opencode-free rotate` força nova tentativa.

O plugin só age quando `OPENCODE_FREE_ROTATE=1` (definido pelo wrapper), então
não interfere em sessões abertas com o `opencode` normal/serviço compartilhado.

## Arquivos

- `opencode-free` — wrapper/CLI
- `rotate.sh` — registra de novo no WARP e sobe/derruba o proxy
- `plugin/opencode-free-rotate.ts` — plugin V2 com hook `retry`
- `install.sh` — instalador
- `~/.local/share/opencode-free/logs/` — `rotate.log`, `plugin.log`, `usque.log`, `register.log`
- `~/.local/share/opencode-free/warp/config.json` — credenciais do dispositivo WARP (chmod 600, não versionar)

## Camadas extras (opcional)

Além do pool free do OpenCode, dá para plugar provedores com tier grátis e usar
o plugin `opencode-runtime-fallback` como fallback caso o WARP falhe:

- OpenRouter (`:free`, 50 req/dia; 1000/dia com US$10 de crédito)
- Google Gemini API free tier
- Groq free tier
- Cerebras free tier
- Mistral free tier (plano Experiment)
- GitHub Models (PAT do GitHub)
- NVIDIA NIM (créditos grátis)
- Z.AI (`glm-4.7-flash` grátis)
- Cloudflare Workers AI (10k neurons/dia)
- Pollinations (`https://text.pollinations.ai/openai`, sem chave; anônimo limita 1 resposta/45s)

Instalação do fallback (quando tiver chaves):

```bash
opencode plugin add opencode-runtime-fallback
```

E em `~/.config/opencode/opencode-fallback.jsonc`:

```jsonc
{
  "fallback_models": ["pollinations/openai-fast"],
  "retryable_error_patterns": ["FreeUsageLimit", "free usage limit"],
  "cooldown_seconds": 60
}
```
