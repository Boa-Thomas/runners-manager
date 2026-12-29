#!/usr/bin/env bash
# Queue monitor — detects a stuck GitHub Actions queue (jobs waiting but not
# being consumed) and unhealthy/offline runners, then logs the result and pushes
# an ntfy alert. Designed to run one-shot from a systemd timer every ~30 min.
#
# Avalia um ALVO por vez ("org:X" ou "repo:O/R"), porque cada alvo tem seu
# proprio pool de runners e sua propria fila. So sao avaliados os alvos em que
# ESTA maquina tem runner: um alvo configurado mas ainda nao provisionado aqui
# apareceria como "fila cheia e nenhum runner online" — alarme sobre algo que
# nunca foi nossa responsabilidade.
#
# Alerts (only these push to ntfy; every run appends a line to the log):
#   - GitHub unreachable / PAT rejected (runners invisible from our side).
#   - Fewer runners online than expected (a runner died / went offline).
#   - Queue non-empty AND no runner online at all (nothing can consume it).
#   - Zero idle capacity AND o run mais antigo em que NADA comecou espera
#     >= QMON_STUCK_SECS.
#
#     Duas armadilhas ja pisadas nessa metrica, as duas por confiar num numero
#     agregado sem checar o que ele mede:
#       1. "ha quanto tempo a fila esta nao-vazia" nunca resetava com 100% de
#          utilizacao, entao saude virava alerta.
#       2. "idade do run `queued` mais antigo" tambem engana: o GitHub marca o
#          RUN como queued enquanto QUALQUER job dele espera slot. Visto aqui um
#          run com 8 de 9 jobs concluidos ainda rotulado "queued".
#     Por isso a medida e sobre run em que NENHUM job comecou.
#
# De-dup: a given problem signature pushes once; it re-pushes only when the
# situation changes, and sends one recovery ping when things normalise. O
# de-dup e POR ALVO — senao um alvo em alerta permanente mascararia a mudanca
# de estado de outro, que e justamente o evento que se quer receber.

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/github.sh"

# How long the queue must stay full (0 idle) before it counts as "stuck".
# Via sanitize_int: e avaliado em `(( queued_for >= QMON_STUCK_SECS ))`, e
# contexto aritmetico executa comando embutido no valor.
sanitize_int QMON_STUCK_SECS 1500            # 25 min — under the 30 min cadence

qmon_log_file()   { echo "$RM_LOGS/queue-monitor.log"; }
qmon_state_file() { echo "$RM_STATE/qmon.state"; }

# Chave de state derivada do alvo, restrita a [A-Za-z0-9_] — o state e lido com
# `grep -E "^${key}="`, entao um alvo com "/", "-" ou "." viraria regex.
qmon_target_key() { local t="$1"; echo "${t//[^a-zA-Z0-9]/_}"; }

qmon_state_get() {
  local key="$1" file; file="$(qmon_state_file)"
  [[ -f "$file" ]] || { echo ""; return; }
  grep -E "^${key}=" "$file" | tail -1 | cut -d= -f2-
}

# Rewrite-then-move instead of `sed -i "s|...|...|"`. The old version used `|`
# as the sed delimiter, and the stuck-queue signature CONTAINS `|`
# ("down0|q1|idle0"), so any transition into that signature died with
# "unknown option to `s'" and silently left last_alert_sig stale. With the
# signature never persisting, the de-dup in qmon_maybe_notify compared against
# the old value forever and re-pushed the same ntfy alert every 30 min.
# No delimiter here means no value can break it.
qmon_state_set() {
  local key="$1" val="$2" file tmp; file="$(qmon_state_file)"
  ensure_private_dir "$(dirname "$file")"
  tmp="$(mktemp "${file}.XXXXXX")" || die "mktemp falhou em $(dirname "$file")"
  {
    [[ -f "$file" ]] && grep -vE "^${key}=" "$file" || true
    echo "${key}=${val}"
  } > "$tmp"
  mv -f "$tmp" "$file"
}

qmon_log() {
  local line="$1" file; file="$(qmon_log_file)"
  ensure_private_dir "$(dirname "$file")"
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$line" >> "$file"
}

# Push an ntfy notification. No-op (warns) when NTFY_TOPIC is unset.
#
# O NTFY_TOKEN sai por arquivo de config do curl no stdin, nunca no argv, pela
# mesma razao do PAT do GitHub: /proc/<pid>/cmdline e legivel por qualquer
# processo do host, e neste host rodam jobs de CI de PRs de fork.
qmon_notify() {
  local title="$1" body="$2" priority="${3:-high}" tags="${4:-warning}"
  local topic="${NTFY_TOPIC:-}" server="${NTFY_SERVER:-https://ntfy.sh}"
  [[ -n "$topic" ]] || { log_warn "NTFY_TOPIC unset in .env — skipping push (logged only)"; return 0; }

  # CR/LF em valor de header e injecao de header. Estes valores sao internos
  # hoje, mas o corpo carrega nome de runner vindo da API — nao custa podar.
  title="${title//[$'\r\n']/ }"
  tags="${tags//[$'\r\n']/ }"
  priority="${priority//[$'\r\n']/ }"

  local cfg=""
  if [[ -n "${NTFY_TOKEN:-}" ]]; then
    if [[ "$NTFY_TOKEN" =~ ^[A-Za-z0-9_.~+/=-]+$ ]]; then
      cfg=$(printf 'header = "Authorization: Bearer %s"\n' "$NTFY_TOKEN")
    else
      log_warn "NTFY_TOKEN com caracteres inesperados — enviando sem autenticacao."
    fi
  fi

  printf '%s' "$cfg" | curl -sS -m 15 --config - \
    -H "Title: ${title}" \
    -H "Priority: ${priority}" \
    -H "Tags: ${tags}" \
    -d "${body}" \
    "${server%/}/${topic}" >/dev/null 2>&1 \
    || log_warn "ntfy push to ${server%/}/${topic} failed"
}

# Push only when the problem signature differs from the last one pushed FOR
# THIS TARGET, so an ongoing issue doesn't re-notify every interval.
qmon_maybe_notify() {
  local target="$1" sig="$2" title="$3" body="$4" prio="${5:-high}" tags="${6:-warning}"
  local key; key="$(qmon_target_key "$target")"
  qmon_state_set "alerting_${key}" 1
  local last; last="$(qmon_state_get "last_alert_sig_${key}")"
  if [[ "$sig" != "$last" ]]; then
    qmon_notify "$title" "$body" "$prio" "$tags"
    qmon_state_set "last_alert_sig_${key}" "$sig"
  fi
}

# Profundidade de fila e maior espera real de um alvo, somando seus repos.
# Define QM_QUEUED (runs enfileirados) e QM_WAIT (segundos do run mais antigo
# em que NENHUM job comecou).
#
# Runs com `event == "dynamic"` sao do Dependabot (os "npm_and_yarn in /x").
# Eles rodam na infraestrutura do GitHub e NUNCA consomem runner self-hosted,
# mas ficam em `queued` por horas — foram vistos 7 parados de 4h a 16h com os
# 4 runners ociosos. Contar isso criava um piso permanente na profundidade da
# fila: a fila nunca aparecia vazia, e bastava os runners ficarem ocupados
# para o alerta de "fila parada" disparar por causa de runs que nao dependem
# de runner nenhum. So conta o que a nossa capacidade pode de fato consumir.
#
# Devolve != 0 quando NAO CONSEGUIU medir nenhum repo. 0 e valor valido ("nada
# esperando"): transformar falha de API em 0 faria o monitor concluir "fila
# saudavel" e ate mandar o ping de recuperacao com um run parado ha horas. Falha
# em parte dos repos (ex.: um sem permissao) so vai para o log, para um unico
# repo inacessivel nao virar alerta permanente do alvo inteiro.
qmon_target_queue() {
  local t="$1"; shift
  local repos=("$@")
  QM_QUEUED=0; QM_WAIT=0
  local repo body runs id created started jobs_json created_epoch age n now asked=0 failed=0
  now=$(date +%s)

  for repo in "${repos[@]}"; do
    [[ -n "$repo" ]] || continue
    asked=$(( asked + 1 ))
    if ! body=$(gh_curl "$t" GET "/repos/${repo}/actions/runs?status=queued&per_page=100") \
       || ! runs=$(printf '%s' "$body" \
          | jq -r '[(.workflow_runs // [])[] | select(.event != "dynamic")]
                   | sort_by(.created_at) | .[] | "\(.id) \(.created_at)"' 2>/dev/null); then
      failed=$(( failed + 1 ))
      qmon_log "NOTE nao consegui medir a fila de ${repo}"
      continue
    fi
    [[ -n "$runs" ]] || continue

    n=$(awk 'NF{c++} END{print c+0}' <<< "$runs")
    QM_QUEUED=$(( QM_QUEUED + n ))
    # Teto de 100 por pagina: acima disso a profundidade para de crescer e a fila
    # parece estavel enquanto acumula. Dizer no log e melhor que truncar calado.
    (( n < 100 )) || qmon_log "NOTE fila de ${repo} bateu o teto de 100/pagina — profundidade real pode ser maior"

    # Varre do mais antigo para o mais novo e para no primeiro run em que nada
    # comecou — normalmente 1 ou 2 chamadas extras por repo, nao uma por run.
    #
    # Nao basta `status != "queued"` para dizer que um job comecou: job
    # `skipped` tambem sai de queued, e completa instantaneamente. Um monorepo
    # tem o job `changes` com path-filters, entao um PR estreito produz varios
    # `completed/skipped`. Um run cujos jobs REAIS estao todos esperando slot
    # apareceria como "ja comecou" so por causa dos pulados — e o run
    # genuinamente parado ficaria invisivel para o alerta. Visto na pratica:
    # run com 5 skipped em que este filtro contava 7 iniciados quando o certo
    # eram 2.
    #
    # `|| echo 0` seria pior que inutil aqui: uma falha de rede viraria
    # "nada comecou" e ressuscitaria o falso positivo. Em caso de erro,
    # pula o run em vez de chutar.
    while read -r id created; do
      [[ -n "$id" ]] || continue
      jobs_json=$(gh_curl "$t" GET "/repos/${repo}/actions/runs/${id}/jobs?per_page=100") || continue
      started=$(echo "$jobs_json" | jq '[(.jobs // [])[]
                  | select(.status == "in_progress"
                           or (.status == "completed" and .conclusion != "skipped"))] | length' 2>/dev/null)
      [[ "$started" =~ ^[0-9]+$ ]] || continue   # resposta inesperada: nao chuta
      (( started > 0 )) && continue              # ja esta sendo trabalhado, nao conta
      created_epoch=$(date -d "$created" +%s 2>/dev/null) || continue
      age=0; (( now > created_epoch )) && age=$(( now - created_epoch ))
      (( age > QM_WAIT )) && QM_WAIT=$age
      break
    done <<< "$runs"
  done
  (( asked == 0 || failed < asked ))
}

# Avalia UM alvo. Nunca falha o timer: problemas viram log + ntfy.
qmon_check_target() {
  local t="$1"
  local label; label="$(target_label "$t")"

  # Expected online = runners locais DESTE alvo nao parados de proposito
  # (mesmo criterio do watchdog).
  local expected=0 id ds
  for id in $(list_local_runners_for "$t"); do
    ds="$(runner_state_get "$id" desired_state)" || true   # sem isto, chave ausente aborta o check inteiro sob set -e
    [[ "$ds" == "stopped" ]] || expected=$((expected + 1))
  done

  # Sem runner nosso no alvo, nao ha nada que esta maquina possa consumir nem
  # consertar. Registra e sai — ver comentario do cabecalho.
  if [[ -z "$(list_local_runners_for "$t")" ]]; then
    qmon_log "SKIP ${label} :: nenhum runner local neste alvo"
    return 0
  fi

  # --- GitHub reachability / auth ---
  local code
  code=$(gh_curl_code "$t" GET "$(gh_base "$t")")
  if [[ "$code" != "200" ]]; then
    qmon_log "ALERT ${label} github-unreachable http=${code} (PAT expired? network down?)"
    qmon_maybe_notify "$t" "gh-${code}" "runner-mgr: sem acesso ao GitHub" \
      "HTTP ${code} ao consultar ${label}. PAT expirado ou rede caiu — runners invisiveis." \
      max rotating_light
    return 0
  fi

  # --- runner health ---
  # Ler a org com sucesso NAO garante poder listar os runners dela: sem a
  # permissao de self-hosted runners a API devolve 403, e `jq '.runners // []'`
  # transforma esse corpo de erro num array vazio. O monitor entao anunciaria
  # "0 runners online" — um diagnostico errado que manda o operador procurar
  # processo morto quando o problema e permissao de token.
  local rcode
  rcode=$(gh_curl_code "$t" GET "$(gh_base "$t")/actions/runners?per_page=1")
  if [[ "$rcode" != "200" ]]; then
    qmon_log "ALERT ${label} runners-invisiveis http=${rcode} (token sem permissao de self-hosted runners?)"
    qmon_maybe_notify "$t" "runners-${rcode}" "runner-mgr: ${label} runners invisiveis" \
      "HTTP ${rcode} ao listar runners de ${label}. Rode 'runner-mgr targets' — provavelmente falta permissao no PAT." \
      high rotating_light
    return 0
  fi

  local runners_json total online busy offline_names idle
  if ! runners_json="$(gh_list_runners "$t")"; then
    qmon_log "ALERT ${label} runner-list-failed — a listagem de runners falhou"
    qmon_maybe_notify "$t" "gh-list-fail" "runner-mgr: nao consegui listar os runners" \
      "A API falhou ao listar os runners de ${label}. Estado da frota desconhecido." \
      high warning
    return 0
  fi
  total=$(echo   "$runners_json" | jq 'length')
  online=$(echo  "$runners_json" | jq '[.[]|select(.status=="online")]|length')
  busy=$(echo    "$runners_json" | jq '[.[]|select(.busy==true)]|length')
  offline_names=$(echo "$runners_json" | jq -r '[.[]|select(.status!="online")|.name]|join(", ")')
  idle=$(( online - busy )); (( idle < 0 )) && idle=0

  # --- queue depth ---
  # `QM_WAIT` = idade do run enfileirado MAIS ANTIGO em que nada comecou, nao ha
  # quanto tempo a fila esta continuamente nao-vazia (que era o que o antigo
  # `queued_since` media). A diferenca importa: um CI saudavel e bem utilizado
  # quase sempre tem algum run esperando, entao aquele contador nunca zerava e
  # crescia para sempre — 100% de utilizacao disparava "fila parada". Visto na
  # pratica: alerta de "2 run(s) ha 26min sem runner ocioso" com a fila drenando
  # normal. Idade do mais antigo distingue os dois casos.
  local -a repos=()
  local repo_list
  if ! repo_list="$(gh_target_repos "$t")" \
     || ! { mapfile -t repos <<< "$repo_list"; qmon_target_queue "$t" "${repos[@]}"; }; then
    qmon_log "ALERT ${label} queue-measure-failed — nao consegui medir a fila"
    qmon_maybe_notify "$t" "gh-queue-fail" "runner-mgr: nao consegui medir a fila" \
      "A API do GitHub falhou ao consultar a fila de ${label}. Estado real desconhecido." \
      high warning
    return 0
  fi
  local queued="$QM_QUEUED" queued_for="$QM_WAIT"

  # --- decide ---
  local -a problems=()
  if (( online < expected )); then
    problems+=("runners down: ${online}/${expected} online${offline_names:+ (offline: ${offline_names})}")
  fi
  if (( queued > 0 )); then
    if (( online == 0 )); then
      problems+=("fila com ${queued} run(s) e NENHUM runner online")
    elif (( idle == 0 && queued_for >= QMON_STUCK_SECS )); then
      problems+=("fila parada: run mais antigo esperando ha $((queued_for/60))min com 0 runner ocioso (${queued} na fila)")
    fi
  fi

  local summary="repos=${#repos[@]} queued=${queued} espera_max=$((queued_for/60))min online=${online}/${expected} busy=${busy} idle=${idle}"
  local key; key="$(qmon_target_key "$t")"

  if (( ${#problems[@]} > 0 )); then
    local msg; msg="$(printf '%s; ' "${problems[@]}")"; msg="${msg%; }"
    qmon_log "ALERT ${label} ${summary} :: ${msg}"
    local sig="down$((expected-online))|q$(( queued>0 ? 1 : 0 ))|idle${idle}"
    qmon_maybe_notify "$t" "$sig" "runner-mgr: ${label} com problema" \
      "${msg} [${summary}]" high warning
  else
    qmon_log "OK ${label} ${summary}"
    if [[ "$(qmon_state_get "alerting_${key}")" == "1" ]]; then
      qmon_notify "runner-mgr: ${label} recuperado" "Fila/runners normalizaram. ${summary}" default white_check_mark
    fi
    qmon_state_set "alerting_${key}" 0
    qmon_state_set "last_alert_sig_${key}" ""
  fi
  return 0
}

# One evaluation pass over every configured target. Returns 0 always (a monitor
# shouldn't fail the timer).
qmon_check() {
  require_env
  # Alertas indo para servidor publico sem autenticacao: o topico e o unico
  # segredo, e o corpo carrega nome do repo e dos runners. Quem descobrir o
  # topico le o status do CI e pode forjar alerta.
  if [[ "${NTFY_SERVER:-https://ntfy.sh}" == *ntfy.sh* && -z "${NTFY_TOKEN:-}" && -n "${NTFY_TOPIC:-}" ]]; then
    qmon_log "NOTE alertas vao para servidor publico sem auth — veja SECURITY.md"
  fi
  local t
  for t in $(rm_targets); do
    # Um alvo quebrado (token revogado, org renomeada) nao pode impedir a
    # avaliacao dos demais — este laco e a unica chance que os outros alvos tem
    # de alertar nesta rodada.
    qmon_check_target "$t" || qmon_log "ERRO ao avaliar $(target_label "$t") — seguindo para o proximo"
  done
  return 0
}
