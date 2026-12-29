#!/usr/bin/env bash
# Status snapshot + live monitor dashboard.

# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
# shellcheck disable=SC1091
source "$(dirname "${BASH_SOURCE[0]}")/github.sh"

# Per-process resource usage (CPU%, RSS in MB) for a runner including children.
process_stats() {
  local pid="$1"
  [[ -n "$pid" ]] || { echo "0.0 0"; return; }
  # Sum CPU% and RSS across the runner's process group / descendants.
  # Lista separada por virgula em vez de deixar o shell fazer word-splitting de
  # uma string sem aspas.
  local pids
  pids=$(pgrep -g "$pid" 2>/dev/null | paste -sd, - || true)
  [[ -n "$pids" ]] || pids="$pid"
  ps -o pcpu=,rss= -p "$pids" 2>/dev/null \
    | awk '{cpu+=$1; rss+=$2} END {printf "%.1f %d\n", cpu+0, int((rss+0)/1024)}'
}

# Render the status table to stdout.
render_status() {
  require_env

  # Uma consulta por ALVO, nao por runner: varios runners compartilham o mesmo
  # alvo e repetir a chamada gastaria rate limit a toa (o monitor ao vivo
  # redesenha a cada 2s). Falha de API vira '[]' para a tabela ainda mostrar o
  # lado local, mas fica marcada em gh_failed: "nao consegui perguntar" nao pode
  # passar por "nenhum runner registrado".
  local -A gh_by_target=() gh_failed=()
  local t targets
  targets="$(rm_targets)"
  for t in $targets; do
    gh_by_target["$t"]=$(gh_list_runners "$t" 2>/dev/null) \
      || { gh_failed["$t"]=1; gh_by_target["$t"]='[]'; }
  done

  # Header
  printf '%s\n' "${C_BOLD}Runners Manager${C_RESET}"
  printf '%s\n' "${C_DIM}$(date '+%Y-%m-%d %H:%M:%S')  •  $(hostname)  •  alvos: $(echo "$targets" | while read -r t; do [[ -n "$t" ]] && printf '%s ' "$(target_label "$t")"; done)${C_RESET}"
  echo

  # System summary
  local cpus mem_total mem_used load
  cpus=$(nproc)
  read -r mem_total mem_used <<<"$(free -m | awk '/^Mem:/ {print $2, $3}')"
  load=$(awk '{print $1, $2, $3}' /proc/loadavg)
  printf '%sHost%s  %d CPUs  •  RAM %d/%d MiB  •  load %s\n' \
    "$C_BOLD" "$C_RESET" "$cpus" "$mem_used" "$mem_total" "$load"
  echo

  # Larguras calculadas, nao fixas: "repo/<org>/<nome>" chega a
  # 36 caracteres e estourava a coluna de 26, empurrando toda a linha.
  local ids id name pid cpu rss started uptime gh_status busy color rtarget gh_json
  local nw=4 tw=6 s
  ids=$(list_local_runners)
  for id in $ids; do
    s="$(runner_state_get "$id" "name")"; (( ${#s} > nw )) && nw=${#s}
    s="$(target_label "$(runner_target "$id")")"; (( ${#s} > tw )) && tw=${#s}
  done

  # Table header
  printf "%s%-4s %-${nw}s %-${tw}s %-9s %-7s %-8s %-9s %-10s %s%s\n" \
    "$C_BOLD" "ID" "NAME" "TARGET" "PROC" "CPU%" "RAM(MB)" "UPTIME" "GH STATUS" "BUSY" "$C_RESET"

  if [[ -z "$ids" ]]; then
    printf '%s(no local runners — start with: runner-mgr up N)%s\n' "$C_DIM" "$C_RESET"
  fi

  for id in $ids; do
    name=$(runner_state_get "$id" "name")
    rtarget="$(runner_target "$id")"
    pid=$(cat "$(runner_pidfile "$id")" 2>/dev/null || echo "")
    started=$(runner_state_get "$id" "started_at")
    uptime="—"
    [[ -n "$started" ]] && uptime=$(human_elapsed "$started")

    if runner_is_running "$id"; then
      read -r cpu rss <<<"$(process_stats "$pid")"
      proc_status="${C_GREEN}running${C_RESET}"
    else
      cpu="—"; rss="—"; proc_status="${C_RED}stopped${C_RESET}"
    fi

    # Visao do GitHub — do alvo DESTE runner. Um runner cujo alvo saiu do
    # RUNNER_TARGETS nao tem json carregado; busca sob demanda em vez de
    # aparecer como offline, que seria um diagnostico falso.
    gh_json="${gh_by_target[$rtarget]:-}"
    if [[ -z "$gh_json" ]]; then
      gh_json=$(gh_list_runners "$rtarget" 2>/dev/null) \
        || { gh_failed["$rtarget"]=1; gh_json='[]'; }
      gh_by_target["$rtarget"]="$gh_json"
    fi
    gh_status=$(echo "$gh_json" | jq -r --arg n "$name" \
      '.[] | select(.name == $n) | .status' | head -1)
    busy=$(echo "$gh_json" | jq -r --arg n "$name" \
      '.[] | select(.name == $n) | .busy' | head -1)
    [[ -z "$gh_status" ]] && gh_status="—"
    case "$gh_status" in
      online)  color="$C_GREEN" ;;
      offline) color="$C_RED" ;;
      *)       color="$C_DIM" ;;
    esac
    case "$busy" in
      true)  busy="${C_YELLOW}yes${C_RESET}" ;;
      false) busy="no" ;;
      *)     busy="—" ;;
    esac

    printf "%-4s %-${nw}s %-${tw}s %-18s %-7s %-8s %-9s %s%-10s%s %s\n" \
      "$id" "${name:-—}" "$(target_label "$rtarget")" "$proc_status" "$cpu" "$rss" "$uptime" \
      "$color" "$gh_status" "$C_RESET" "$busy"
  done

  # Summary — uma linha por alvo. Somar tudo num numero so escondia o caso que
  # mais importa aqui: um alvo inteiro sem runner online enquanto outro vai bem.
  echo
  local total online_count busy_count
  for t in "${!gh_by_target[@]}"; do
    if [[ -n "${gh_failed[$t]:-}" ]]; then
      printf "%s%-${tw}s%s %sGitHub indisponivel — GH STATUS acima nao reflete a realidade%s\n" \
        "$C_BOLD" "$(target_label "$t")" "$C_RESET" "$C_RED" "$C_RESET"
      continue
    fi
    gh_json="${gh_by_target[$t]}"
    total=$(echo "$gh_json" | jq 'length')
    online_count=$(echo "$gh_json" | jq '[.[] | select(.status=="online")] | length')
    busy_count=$(echo "$gh_json" | jq '[.[] | select(.busy==true)] | length')
    printf "%s%-${tw}s%s %d total  •  %d online  •  %d busy\n" \
      "$C_BOLD" "$(target_label "$t")" "$C_RESET" "$total" "$online_count" "$busy_count"
  done

  local bogus; bogus="$(list_bogus_runner_dirs)"
  if [[ -n "$bogus" ]]; then
    printf '%s\n' "${C_YELLOW}[!] diretorios fora do padrao runner-<numero> em ${RM_RUNNERS} (ignorados):${C_RESET}"
    printf '%s\n' "$bogus" | sed 's/^/      /'
  fi
}

# Live dashboard — re-renders every N seconds.
live_monitor() {
  local interval="${1:-2}"
  trap 'echo; exit 0' INT
  while true; do
    clear
    render_status
    echo
    printf '%s(refresh %ss — Ctrl-C to exit)%s\n' "$C_DIM" "$interval" "$C_RESET"
    sleep "$interval"
  done
}
