#!/usr/bin/env bash
# Monitor externo de disponibilidade da LocPay (roda no GitHub Actions, fora do servidor).
# Checa backend e frontend, guarda o estado numa issue com o rótulo "fora-do-ar" e avisa
# SÓ na mudança (caiu / voltou) por WhatsApp (Evolution) e e-mail (AWS SES). Nunca falha
# por falta de secret ou erro de canal: registra ::warning e segue.
#
# Variáveis (todas opcionais para o script rodar; o que faltar vira aviso):
#   BACKEND_HEALTH_URL, FRONTEND_HEALTH_URL, UPTIME_ATTEMPTS (3), UPTIME_RETRY_WAIT (30)
#   EVOLUTION_API_URL, EVOLUTION_API_KEY, EVOLUTION_API_INSTANCE, WHATSAPP_ALERT_GROUP_JID
#   WHATSAPP_ALERT_GROUP_NAME: alternativa ao JID. O monitor busca o grupo pelo nome na hora de
#     avisar (nome exato; senão, o único grupo cujo nome contém o texto). O JID nunca é impresso.
#   ALERT_EMAILS, AWS_SES_ACCESS_KEY_ID, AWS_SES_SECRET_ACCESS_KEY, AWS_SES_REGION, ALERT_EMAIL_FROM
#   ALERT_GITHUB_USERS: logins do GitHub (separados por vírgula ou espaço) mencionados na issue.
#     O GitHub manda e-mail para quem é mencionado. É o único canal que não depende do servidor
#     da LocPay (o Evolution/WhatsApp roda no mesmo servidor e cai junto com ele).
#   GH_TOKEN + GITHUB_REPOSITORY (para o gh), SES_ENDPOINT (só para testes)
set -uo pipefail

BACKEND_URL="${BACKEND_HEALTH_URL:-https://locpay.com.br/api/v1/health}"
FRONTEND_URL="${FRONTEND_HEALTH_URL:-https://locpay.com.br/api/health}"
ATTEMPTS="${UPTIME_ATTEMPTS:-3}"
WAIT="${UPTIME_RETRY_WAIT:-30}"
LABEL="fora-do-ar"
# Simulação (workflow_dispatch com simular_queda): a API "cai" de propósito e tudo sai como TESTE.
TAG=""
if [ -n "${SIMULAR_QUEDA:-}" ]; then
  BACKEND_URL="${BACKEND_URL%/}-simulacao-de-queda"
  ATTEMPTS=1
  TAG="[TESTE] "
fi
RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-LocPayLtda/locpay-status}/actions/runs/${GITHUB_RUN_ID:-0}"

warn() { echo "::warning::$*"; }

# Uma tentativa. $1=nome $2=url $3=exige "database":"connected" (1/0). Imprime motivo da falha.
probe_once() {
  local name="$1" url="$2" need_db="$3" body code
  body="$(mktemp)"
  code="$(curl -sS -L --max-time 15 -o "$body" -w '%{http_code}' "$url" 2>/dev/null)" || code="000"
  if [ "$code" != "200" ]; then
    rm -f "$body"
    if [ "$code" = "000" ]; then echo "$name sem resposta"; else echo "$name respondeu HTTP $code"; fi
    return 1
  fi
  if [ "$need_db" = "1" ] && ! grep -Eq '"database"[[:space:]]*:[[:space:]]*"connected"' "$body"; then
    rm -f "$body"
    echo "$name no ar, mas banco de dados não conectado"
    return 1
  fi
  rm -f "$body"
  return 0
}

# Tenta ATTEMPTS vezes (espera WAIT s entre elas). Imprime o último motivo se todas falharem.
probe() {
  local i reason=""
  for ((i = 1; i <= ATTEMPTS; i++)); do
    if reason="$(probe_once "$@")"; then return 0; fi
    [ "$i" -lt "$ATTEMPTS" ] && sleep "$WAIT"
  done
  echo "$reason"
  return 1
}

hhmm() { # epoch -> "dd/mm HH:MM" em horário de Brasília
  local e="$1"
  TZ=America/Sao_Paulo date -d "@$e" '+%d/%m %H:%M' 2>/dev/null \
    || TZ=America/Sao_Paulo date -r "$e" '+%d/%m %H:%M'
}

# Acha o JID do grupo pelo nome (só leitura no Evolution). Imprime o JID ou nada.
resolve_group_jid() {
  local url="$1" key="$2" inst="$3" name="$4" groups
  groups="$(curl -sS --max-time 20 -H "apikey: $key" \
    "${url%/}/group/fetchAllGroups/$(jq -rn --arg i "$inst" '$i|@uri')?getParticipants=false" 2>/dev/null)" || return 0
  jq -r --arg n "$name" '
    (if type == "array" then . else [] end) as $g
    | ([$g[] | select(.subject == $n) | .id] | first)
      // ([$g[] | select((.subject // "") | ascii_downcase | contains($n | ascii_downcase)) | .id]
          | if length == 1 then .[0] else empty end)
    // empty' <<<"$groups" 2>/dev/null
}

send_whatsapp() {
  local text="$1" url key inst jid code
  url="${EVOLUTION_API_URL:-}"; key="${EVOLUTION_API_KEY:-}"; inst="${EVOLUTION_API_INSTANCE:-}"; jid="${WHATSAPP_ALERT_GROUP_JID:-}"
  if [ -z "$url" ] || [ -z "$key" ] || [ -z "$inst" ] || { [ -z "$jid" ] && [ -z "${WHATSAPP_ALERT_GROUP_NAME:-}" ]; }; then
    warn "WhatsApp não enviado: secrets EVOLUTION_API_URL/KEY/INSTANCE e WHATSAPP_ALERT_GROUP_JID (ou a variável WHATSAPP_ALERT_GROUP_NAME) não configurados."
    return 0
  fi
  if [ -z "$jid" ]; then
    jid="$(resolve_group_jid "$url" "$key" "$inst" "$WHATSAPP_ALERT_GROUP_NAME")"
    if [ -z "$jid" ]; then
      warn "WhatsApp não enviado: não achei um grupo com o nome configurado em WHATSAPP_ALERT_GROUP_NAME (ou o Evolution não respondeu)."
      return 0
    fi
    [ -n "${GITHUB_ACTIONS:-}" ] && echo "::add-mask::$jid"
  fi
  code="$(jq -n --arg n "$jid" --arg t "$text" '{number:$n,text:$t}' \
    | curl -sS --max-time 20 -o /dev/null -w '%{http_code}' -X POST \
        -H "apikey: $key" -H 'Content-Type: application/json' --data @- \
        "${url%/}/message/sendText/$(jq -rn --arg i "$inst" '$i|@uri')" 2>/dev/null)" || code="000"
  case "$code" in
    2??) echo "WhatsApp: enviado." ;;
    *) warn "WhatsApp não enviado (HTTP $code). O e-mail de reserva segue." ;;
  esac
  return 0
}

send_email() {
  local subject="$1" text="$2" to_json region from ep key secret code
  key="${AWS_SES_ACCESS_KEY_ID:-}"; secret="${AWS_SES_SECRET_ACCESS_KEY:-}"
  if [ -z "${ALERT_EMAILS:-}" ] || [ -z "$key" ] || [ -z "$secret" ]; then
    warn "E-mail não enviado: secrets ALERT_EMAILS/AWS_SES_ACCESS_KEY_ID/AWS_SES_SECRET_ACCESS_KEY não configurados."
    return 0
  fi
  region="${AWS_SES_REGION:-us-east-2}"
  from="${ALERT_EMAIL_FROM:-no-reply@locpay.com.br}"
  ep="${SES_ENDPOINT:-https://email.${region}.amazonaws.com}"
  to_json="$(jq -cn --arg l "$ALERT_EMAILS" '$l|split(",")|map(gsub("^\\s+|\\s+$";""))|map(select(length>0))')"
  code="$(jq -n --arg f "$from" --arg s "$subject" --arg t "$text" --argjson to "$to_json" \
    '{FromEmailAddress:$f,Destination:{ToAddresses:$to},Content:{Simple:{Subject:{Data:$s,Charset:"UTF-8"},Body:{Text:{Data:$t,Charset:"UTF-8"}}}}}' \
    | curl -sS --max-time 20 -o /dev/null -w '%{http_code}' -X POST \
        --aws-sigv4 "aws:amz:${region}:ses" --user "$key:$secret" \
        -H 'Content-Type: application/json' --data @- \
        "$ep/v2/email/outbound-emails" 2>/dev/null)" || code="000"
  case "$code" in
    2??) echo "E-mail: enviado." ;;
    *) warn "E-mail não enviado (HTTP $code)." ;;
  esac
  return 0
}

notify() { # $1 assunto, $2 texto
  send_whatsapp "$2"
  send_email "$1" "$2"
}

# "@a @b" a partir de ALERT_GITHUB_USERS (só caracteres válidos de login do GitHub).
mentions() {
  local out="" u
  for u in $(printf '%s' "${ALERT_GITHUB_USERS:-}" | tr ',' ' '); do
    u="${u#@}"
    [[ "$u" =~ ^[A-Za-z0-9-]{1,39}$ ]] && out="$out @$u"
  done
  printf '%s' "${out# }"
}

# ---------- checagem ----------
failures=(); nfail=0
reason="$(probe "Backend" "$BACKEND_URL" 1)" || { failures+=("$reason"); nfail=$((nfail + 1)); }
reason="$(probe "Frontend" "$FRONTEND_URL" 0)" || { failures+=("$reason"); nfail=$((nfail + 1)); }
now="$(date +%s)"

# ---------- estado (issue aberta com o rótulo) ----------
gh label create "$LABEL" --color B60205 --description "Monitor de disponibilidade: sistema fora do ar" >/dev/null 2>&1 || true
if ! open_json="$(gh issue list --label "$LABEL" --state open --json number,createdAt,title --limit 1)"; then
  warn "Não consegui ler o estado (issues). Nada foi avisado nesta execução."
  exit 0
fi
issue="$(jq -r '.[0].number // empty' <<<"$open_json")"
created="$(jq -r '.[0].createdAt // empty' <<<"$open_json")"
# A volta de uma queda simulada também sai marcada como TESTE.
case "$(jq -r '.[0].title // empty' <<<"$open_json")" in "[TESTE]"*) TAG="[TESTE] " ;; esac

if [ "$nfail" -gt 0 ]; then
  summary="$(printf '%s; ' "${failures[@]}")"; summary="${summary%; }"
  if [ -n "$issue" ]; then
    echo "Continua fora do ar (issue #$issue já aberta): $summary. Sem novo aviso."
    exit 0
  fi
  body="Fora do ar desde $(hhmm "$now") (Brasília).

Motivo: $summary

${TAG:+Simulação: esta queda foi provocada por um teste manual do monitor. O sistema não caiu de verdade.
}Primeira detecção: $RUN_URL

Esta issue é aberta e fechada pelo monitor de disponibilidade (.github/workflows/uptime.yml). Fecha sozinha quando o sistema voltar."
  m="$(mentions)"
  [ -n "$m" ] && body="$body

Avisando: $m"
  if ! gh issue create --title "${TAG}Sistema fora do ar" --label "$LABEL" --body "$body" >/dev/null; then
    warn "Não consegui abrir a issue de estado; sem ela o aviso se repetiria a cada 5 min. Nada foi avisado."
    exit 0
  fi
  notify "${TAG}LocPay fora do ar" "${TAG}ALERTA: LocPay fora do ar desde $(hhmm "$now"). $summary. Detalhes: $RUN_URL"
  exit 0
fi

echo "Tudo no ar."
if [ -n "$issue" ]; then
  start="$(jq -rn --arg c "$created" '$c|fromdateiso8601')"
  mins=$(( (now - start) / 60 ))
  dur="${mins}min"; [ "$mins" -ge 60 ] && dur="$((mins / 60))h$(printf '%02d' $((mins % 60)))min"
  msg="${TAG}OK: LocPay voltou ao ar às $(hhmm "$now"). Ficou fora por cerca de $dur (desde $(hhmm "$start")). Detalhes: $RUN_URL"
  m="$(mentions)"
  cbody="Voltou ao ar às $(hhmm "$now") (Brasília). Duração aproximada: $dur. Checagem: $RUN_URL"
  [ -n "$m" ] && cbody="$cbody

$m"
  gh issue comment "$issue" --body "$cbody" >/dev/null \
    || warn "Não consegui comentar na issue #$issue."
  if gh issue close "$issue" >/dev/null; then
    notify "${TAG}LocPay voltou ao ar" "$msg"
  else
    warn "Não consegui fechar a issue #$issue; o aviso de volta será tentado na próxima execução."
  fi
fi
exit 0
