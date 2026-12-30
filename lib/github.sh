#!/usr/bin/env bash
# GitHub API helpers.
#
# Toda funcao que fala com a API de runners recebe um ALVO como primeiro
# argumento ("org:X" ou "repo:O/R"). O alvo decide duas coisas ao mesmo tempo:
# o prefixo da URL (/orgs/X/actions/... vs /repos/O/R/actions/...) e QUAL TOKEN
# usar. Os dois andam juntos de proposito — um PAT fine-grained tem um unico
# "Resource owner", entao usar o token da org num repo pessoal devolve 404
# (nao 403), que e indistinguivel de "repo nao existe". Amarrar token ao alvo
# torna esse erro impossivel de cometer por descuido.

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

GH_API="https://api.github.com"

# Prefixo da API para o alvo: /orgs/<org> ou /repos/<owner>/<repo>.
gh_base() {
  local t="$1"
  case "$(target_kind "$t")" in
    org)  echo "/orgs/$(target_name "$t")" ;;
    repo) echo "/repos/$(target_name "$t")" ;;
    *)    die "Alvo desconhecido: '$t'" ;;
  esac
}

# Emite o header de autorizacao do alvo como arquivo de config do curl, no
# stdout.
#
# O token NUNCA pode ir no argv: /proc/<pid>/cmdline e legivel por qualquer
# processo do host, e neste host rodam jobs de CI de PRs de fork (repo publico).
# Um `grep -h Bearer /proc/*/cmdline` em loop capturava o PAT com escopo `repo`.
# `curl --config -` le o header daqui pelo stdin, que nao aparece em lugar
# nenhum. require_env ja garantiu que o token nao tem `"` nem `\`, que
# quebrariam o parser do curl.
gh_auth_config() {
  printf 'header = "Authorization: Bearer %s"\n' "$(target_token "$1")"
}

# gh_curl <alvo> <metodo> <caminho> [args extras do curl...]
# O caminho e absoluto na API (ex.: "/orgs/X/actions/runners"), permitindo
# consultar tambem repos individuais de uma org com o token daquela org.
#
# Ecoa o corpo no stdout e devolve != 0 quando a chamada nao deu certo.
#
# A versao antiga ignorava o status HTTP por completo: um 401, 403 ou rate limit
# virava corpo de erro que o `jq` transformava em `[]`, e o chamador nao tinha
# como distinguir "nao ha runners" de "nao consegui perguntar". `cmd_clean`
# precisou de uma confirmacao dupla so por causa disso, e `remove_runner`
# continuava deixando registro pendurado no GitHub em silencio.
gh_curl() {
  local target="$1" method="$2" path="$3"
  shift 3
  local raw rc=0 body code
  raw=$(gh_auth_config "$target" | curl -sS --config - -m 30 -X "$method" \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        -w $'\n%{http_code}' \
        "$@" \
        "${GH_API}${path}") || rc=$?

  if (( rc != 0 )); then
    log_warn "GitHub: falha de rede em ${method} ${path} (curl rc=${rc})"
    return 1
  fi

  # `-w '\n%{http_code}'` cola o status como ultima linha; o corpo pode ter
  # quantas linhas quiser, entao a fatia e sempre a partir da ULTIMA quebra.
  code="${raw##*$'\n'}"
  body="${raw%$'\n'*}"

  if [[ ! "$code" =~ ^2[0-9][0-9]$ ]]; then
    log_warn "GitHub: HTTP ${code} em ${method} ${path}"
    return 1
  fi
  printf '%s\n' "$body"
}

# Igual a gh_curl, mas ecoa apenas o status HTTP (000 se a chamada nem saiu).
# Sempre devolve 0 — quem chama decide o que o codigo significa.
gh_curl_code() {
  local target="$1" method="$2" path="$3" code
  shift 3
  code=$(gh_auth_config "$target" | curl -sS --config - -o /dev/null -w '%{http_code}' -m 20 -X "$method" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$@" \
    "${GH_API}${path}" 2>/dev/null) || code="000"
  [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
  printf '%s\n' "$code"
}

# Fetch a fresh registration token (valid ~1h, single-use).
gh_registration_token() {
  local t="$1" resp token
  resp=$(gh_curl "$t" POST "$(gh_base "$t")/actions/runners/registration-token") \
    || die "Falha ao obter registration token para $(target_label "$t") — veja o HTTP acima"
  token=$(echo "$resp" | jq -r '.token // empty')
  [[ -n "$token" ]] || die "Falha ao obter registration token para $(target_label "$t"): resposta sem .token"
  echo "$token"
}

# Fetch a remove token (used to gracefully unregister).
gh_remove_token() {
  local t="$1" resp token
  resp=$(gh_curl "$t" POST "$(gh_base "$t")/actions/runners/remove-token") \
    || die "Falha ao obter remove token para $(target_label "$t") — veja o HTTP acima"
  token=$(echo "$resp" | jq -r '.token // empty')
  [[ -n "$token" ]] || die "Falha ao obter remove token para $(target_label "$t"): resposta sem .token"
  echo "$token"
}

# List runners registered on the target. Returns raw JSON array; != 0 se a API
# falhou.
#
# Segue a paginacao. Com `per_page=100` e uma pagina so, uma frota grande fazia
# `gh_runner_id_by_name` nao achar um runner que existe — e `remove_runner`
# deixava a registracao ativa sem host correspondente.
gh_list_runners() {
  local t="$1" page=1 body chunk n all='[]'
  while (( page <= 20 )); do
    body=$(gh_curl "$t" GET "$(gh_base "$t")/actions/runners?per_page=100&page=${page}") || return 1
    chunk=$(printf '%s' "$body" | jq -c '.runners // []') || return 1
    n=$(printf '%s' "$chunk" | jq 'length') || return 1
    all=$(jq -nc --argjson a "$all" --argjson b "$chunk" '$a + $b') || return 1
    (( n < 100 )) && break
    page=$(( page + 1 ))
  done
  printf '%s\n' "$all"
}

# Find a runner ID by name. Empty output if not found; != 0 se a API falhou.
gh_runner_id_by_name() {
  local t="$1" name="$2" json
  json=$(gh_list_runners "$t") || return 1
  printf '%s' "$json" | jq -r --arg n "$name" '.[] | select(.name == $n) | .id' | head -1
}

# Delete a runner by GitHub ID.
gh_delete_runner() {
  local t="$1" id="$2" code
  [[ "$id" =~ ^[0-9]+$ ]] || { log_warn "gh_delete_runner: id invalido '$id'"; return 1; }
  code=$(gh_curl_code "$t" DELETE "$(gh_base "$t")/actions/runners/${id}")
  [[ "$code" == "204" ]] \
    || { log_warn "Delete runner $id em $(target_label "$t") devolveu HTTP $code"; return 1; }
}

# Latest stable runner version (e.g. "2.334.0").
gh_latest_runner_version() {
  local body version
  body=$(gh_curl "$(default_target)" GET "/repos/actions/runner/releases/latest") || return 1
  version=$(printf '%s' "$body" | jq -r '.tag_name // empty' | sed 's/^v//')
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s\n' "$version"
}

# SHA256 esperado do tarball linux-x64 de uma versao, vindo dos metadados da
# release. Prefere o digest do asset; cai no marcador que o actions/runner
# publica nas notas da release.
gh_runner_sha256() {
  local version="$1" body sha
  body=$(gh_curl "$(default_target)" GET "/repos/actions/runner/releases/tags/v${version}") || return 1

  sha=$(printf '%s' "$body" \
        | jq -r --arg f "actions-runner-linux-x64-${version}.tar.gz" \
            '(.assets // [])[] | select(.name == $f) | .digest // empty' \
        | sed 's/^sha256://' | head -1)

  if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
    sha=$(printf '%s' "$body" | jq -r '.body // ""' \
          | sed -n 's/.*<!-- BEGIN SHA linux-x64 -->\([0-9a-f]\{64\}\).*/\1/p' | head -1)
  fi

  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$sha"
}

# Repositorios cobertos por um alvo, um "owner/repo" por linha.
#
# Para "repo:" e o proprio repo. Para "org:" e preciso consultar a API: a fila
# do Actions so existe POR REPOSITORIO (nao ha endpoint de fila da org), entao
# o monitor precisa saber sobre quais repos somar. Repos arquivados
# ficam de fora — nunca produzem fila e so gastariam chamada de API. Le uma
# pagina so: acima de 100 repos na org, os excedentes nao entram na conta. Devolve != 0 se nao conseguiu listar: uma lista vazia por erro
# faria o monitor concluir "nenhuma fila".
gh_target_repos() {
  local t="$1" body
  if [[ "$(target_kind "$t")" == "repo" ]]; then
    target_name "$t"
    return 0
  fi
  body=$(gh_curl "$t" GET "$(gh_base "$t")/repos?per_page=100&type=all") || return 1
  printf '%s' "$body" | jq -r '.[] | select(.archived != true) | .full_name' 2>/dev/null
}

# Ecoa o status HTTP de "posso registrar um runner neste alvo?".
#
# A sonda e o proprio endpoint de registration-token, e nao um GET na lista de
# runners, porque LER runners so exige Administration: *Read*. Um token com
# leitura passa no GET e so falha la na frente, no meio do provisionamento,
# com o diretorio do runner ja extraido. Foi o que aconteceu aqui com
# um repo pessoal: GET 200, POST 403.
#
# A chamada nao muda nada — devolve um token efemero de uso unico (~1h) que e
# simplesmente descartado. Nao registra, nao remove, nao toca em runner algum.
gh_can_admin_runners() {
  local t="$1"
  gh_curl_code "$t" POST "$(gh_base "$t")/actions/runners/registration-token"
}

# Valida token + alvo. Distingue "nao enxergo o alvo" de "enxergo mas nao posso
# administrar runners", que sao erros com correcoes bem diferentes no PAT.
gh_validate_auth() {
  local t="$1" base code
  base="$(gh_base "$t")"

  code=$(gh_curl_code "$t" GET "$base")
  case "$code" in
    200) ;;
    401) die "Auth falhou (401) em $(target_label "$t") — token invalido ou expirado (var: $(target_token_var "$t"))" ;;
    404) die "Alvo invisivel para o token (404): $(target_label "$t"). Num PAT fine-grained isso quase sempre e 'Resource owner' errado — o token precisa pertencer a $(target_owner "$t"). Var em uso: $(target_token_var "$t")" ;;
    *)   die "Status inesperado $code ao consultar $(target_label "$t")" ;;
  esac

  # O acesso de leitura acima nao implica permissao de runner. Um PAT que le a
  # org perfeitamente devolve 403 aqui quando falta a permissao de
  # self-hosted runners — foi exatamente o caso deste setup.
  code=$(gh_can_admin_runners "$t")
  case "$code" in
    201) return 0 ;;
    403)
      if [[ "$(target_kind "$t")" == "org" ]]; then
        die "Token sem administracao de runners na org $(target_name "$t") (403).
     Libere no PAT fine-grained ($(target_token_var "$t")):
       Organization permissions -> Self-hosted runners -> Read and write
     O token precisa ter Resource owner = $(target_name "$t") e, se a org exigir,
     ser aprovado por um owner em Settings -> Personal access tokens."
      else
        die "Token sem administracao de runners em $(target_name "$t") (403).
     Libere no PAT fine-grained ($(target_token_var "$t")):
       Repository permissions -> Administration -> Read and write"
      fi
      ;;
    404) die "API de runners nao encontrada para $(target_label "$t") (404) — alvo existe mas o token nao o alcanca." ;;
    *)   die "Status inesperado $code ao listar runners de $(target_label "$t")" ;;
  esac
}

# `true` quando o alvo e um repositorio publico, ou uma org com algum repo publico.
#
# Repo publico + self-hosted runner significa que qualquer PR de fork executa
# codigo arbitrario nesta maquina — o cenario que a documentacao do GitHub
# desaconselha explicitamente. Vale um aviso alto em cada provisionamento.
gh_repo_is_public() {
  local t="$1" body
  if [[ "$(target_kind "$t")" == "org" ]]; then
    body=$(gh_curl "$t" GET "$(gh_base "$t")/repos?per_page=1&type=public") || return 1
    [[ "$(printf '%s' "$body" | jq 'length')" != "0" ]]
    return
  fi
  body=$(gh_curl "$t" GET "$(gh_base "$t")") || return 1
  # Sem `// empty`: no jq, `false // empty` e vazio, e o aviso nunca sairia.
  [[ "$(printf '%s' "$body" | jq -r '.private')" == "false" ]]
}

# Aviso unico sobre a exposicao de repo publico. Nao bloqueia: quem opera decide.
warn_if_public_repo() {
  local t="$1"
  gh_repo_is_public "$t" 2>/dev/null || return 0
  log_warn "$(target_label "$t") e PUBLICO (ou tem repo publico). Qualquer PR de fork roda codigo arbitrario nesta maquina,"
  log_warn "com o mesmo usuario que o runner-mgr — inclusive lendo o .env. Veja SECURITY.md."
}
