#!/usr/bin/env bash
# Teste local do uptime-monitor.sh com servidor falso (python3) e um "gh" falso.
# Uso: bash .github/scripts/uptime-monitor.test.sh   (não toca em nada real)
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"; trap 'kill $srv 2>/dev/null; rm -rf "$tmp"' EXIT
port=$((20000 + RANDOM % 20000))

cat > "$tmp/server.py" <<'PY'
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
mode = os.environ["MODE_FILE"]; log = os.environ["REQ_LOG"]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def _send(self, code, body="{}"):
        self.send_response(code); self.send_header("Content-Type","application/json"); self.end_headers(); self.wfile.write(body.encode())
    def do_GET(self):
        m = open(mode).read().strip()
        if self.path == "/api/v1/health":
            if m == "backend500": return self._send(500)
            if m == "nodb": return self._send(200, '{"status":"ok","database":"disconnected"}')
            return self._send(200, '{"status":"ok","uptime":1,"database":"connected"}')
        if self.path.startswith("/group/fetchAllGroups/"):
            open(log, "a").write(json.dumps({"path": self.path, "apikey": self.headers.get("apikey")}) + "\n")
            return self._send(200, json.dumps([{"id": "111@g.us", "subject": "Outro grupo"},
                                               {"id": "999@g.us", "subject": "LocPay 💙🚀 [Geral]"},
                                               {"id": "222@g.us", "subject": "Geral antigo"}]))
        if self.path == "/api/health":
            return self._send(502 if m == "front502" else 200, '{"ok":true}')
        self._send(404)
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        open(log, "a").write(json.dumps({"path": self.path, "apikey": self.headers.get("apikey"), "auth": (self.headers.get("Authorization") or "")[:16], "body": json.loads(body)}) + "\n")
        self._send(201 if "message/sendText" in self.path else 200)
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
echo up > "$tmp/mode"; : > "$tmp/req.log"
MODE_FILE="$tmp/mode" REQ_LOG="$tmp/req.log" python3 "$tmp/server.py" "$port" & srv=$!
sleep 1

# gh falso: estado em $tmp/issue.json ({number,createdAt}) ou ausente
mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
printf 'gh %s\n' "$(printf '%s ' "$@" | tr '\n' ' ')" >> "$GH_LOG"
case "$1 $2" in
  "label create") exit 0 ;;
  "issue list") if [ -f "$STATE" ]; then echo "[$(cat "$STATE")]"; else echo "[]"; fi ;;
  "issue create") title=""; prev=""; for x in "$@"; do [ "$prev" = "--title" ] && title="$x"; prev="$x"; done
                  jq -cn --arg t "$title" --arg c "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{number:7,createdAt:$c,title:$t}' > "$STATE" ;;
  "issue comment") ;;
  "issue close") rm -f "$STATE" ;;
esac
GH
chmod +x "$tmp/bin/gh"

fail=0
run() { # $@ = env extras
  env PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" STATE="$tmp/issue.json" \
    BACKEND_HEALTH_URL="http://127.0.0.1:$port/api/v1/health" FRONTEND_HEALTH_URL="http://127.0.0.1:$port/api/health" \
    UPTIME_ATTEMPTS=2 UPTIME_RETRY_WAIT=0 SES_ENDPOINT="http://127.0.0.1:$port" \
    "$@" bash "$here/uptime-monitor.sh"
}
full=(EVOLUTION_API_URL="http://127.0.0.1:$port" EVOLUTION_API_KEY=fake-key EVOLUTION_API_INSTANCE=inst
      WHATSAPP_ALERT_GROUP_JID=000@g.us ALERT_EMAILS="a@example.com, b@example.com"
      AWS_SES_ACCESS_KEY_ID=AKIAFAKE AWS_SES_SECRET_ACCESS_KEY=fake AWS_SES_REGION=us-east-2)
check() { if eval "$2"; then echo "  ok: $1"; else echo "  FALHOU: $1"; fail=1; fi; }
reqs() { wc -l < "$tmp/req.log" | tr -d ' '; }
reset() { : > "$tmp/req.log"; : > "$tmp/gh.log"; }

echo "1) tudo no ar, sem issue: não avisa"
reset; echo up > "$tmp/mode"; run "${full[@]}" >/dev/null
check "nenhum envio" '[ "$(reqs)" = 0 ]'
check "não abriu issue" '! grep -q "issue create" "$tmp/gh.log"'

echo "2) cai (backend 500): abre issue e avisa WhatsApp + e-mail"
reset; echo backend500 > "$tmp/mode"; run "${full[@]}" >/dev/null
check "abriu issue" 'grep -q "issue create" "$tmp/gh.log"'
check "2 envios" '[ "$(reqs)" = 2 ]'
check "WhatsApp com apikey e JID" 'grep sendText "$tmp/req.log" | grep -q "\"apikey\": \"fake-key\"" && grep sendText "$tmp/req.log" | grep -q "000@g.us"'
check "e-mail assinado SigV4 p/ 2 destinatários" 'grep outbound-emails "$tmp/req.log" | grep -q "AWS4-HMAC-SHA256" && grep outbound-emails "$tmp/req.log" | grep -q "b@example.com"'
check "mensagem menciona backend" 'grep -q "Backend respondeu HTTP 500" "$tmp/req.log"'

echo "3) continua fora: não repete aviso"
reset; run "${full[@]}" >/dev/null
check "nenhum envio" '[ "$(reqs)" = 0 ]'

echo "4) volta: comenta, fecha e avisa"
reset; echo up > "$tmp/mode"; run "${full[@]}" >/dev/null
check "comentou e fechou" 'grep -q "issue comment" "$tmp/gh.log" && grep -q "issue close" "$tmp/gh.log"'
check "2 envios de volta" '[ "$(reqs)" = 2 ] && grep -q "voltou ao ar" "$tmp/req.log"'

echo "5) banco desconectado e frontend 502 contam como queda"
reset; echo nodb > "$tmp/mode"; run "${full[@]}" >/dev/null
check "motivo do banco" 'grep -q "banco de dados" "$tmp/req.log"'
run "${full[@]}" >/dev/null; reset; echo front502 > "$tmp/mode"; run "${full[@]}" >/dev/null; rm -f "$tmp/issue.json"
echo front502 > "$tmp/mode"; reset; run "${full[@]}" >/dev/null
check "motivo do frontend" 'grep -q "Frontend respondeu HTTP 502" "$tmp/req.log"'
rm -f "$tmp/issue.json"

echo "6) sem nenhum secret: avisa no log, não envia, sai com 0"
reset; echo backend500 > "$tmp/mode"; out="$(run 2>&1)"; rc=$?
check "saiu com 0" '[ $rc = 0 ]'
check "avisos de secrets" 'echo "$out" | grep -c "::warning::" | grep -q "^2$"'
check "nenhum envio" '[ "$(reqs)" = 0 ]'
rm -f "$tmp/issue.json"

echo "7) Evolution fora (porta fechada): e-mail segue"
reset; run "${full[@]}" EVOLUTION_API_URL="http://127.0.0.1:1" >/dev/null; rc=$?
check "saiu com 0" '[ $rc = 0 ]'
check "e-mail enviado" 'grep -q outbound-emails "$tmp/req.log"'
rm -f "$tmp/issue.json"

echo "8) queda menciona os usuários do GitHub; login inválido é ignorado; volta menciona de novo"
rm -f "$tmp/issue.json"; reset; echo backend500 > "$tmp/mode"
run "${full[@]}" ALERT_GITHUB_USERS="ana-x, @bruno2 inválido!;rm" >/dev/null
check "issue com @ana-x e @bruno2" 'grep "issue create" "$tmp/gh.log" | grep -q "Avisando: @ana-x @bruno2"'
check "login inválido fora" '! grep "issue create" "$tmp/gh.log" | grep -q "rm"'
reset; echo up > "$tmp/mode"; run "${full[@]}" ALERT_GITHUB_USERS="ana-x" >/dev/null
check "comentário de volta menciona" 'grep "issue comment" "$tmp/gh.log" | grep -q "@ana-x"'
rm -f "$tmp/issue.json"

echo "9) sem ALERT_GITHUB_USERS: issue sem linha de aviso"
reset; echo backend500 > "$tmp/mode"; run "${full[@]}" >/dev/null
check "sem 'Avisando'" '! grep -q "Avisando" "$tmp/gh.log"'
rm -f "$tmp/issue.json"

echo "10) simulação: tudo no ar, mas a checagem usa a URL de teste e marca TESTE"
reset; echo up > "$tmp/mode"; run "${full[@]}" SIMULAR_QUEDA=1 >/dev/null
check "abriu issue [TESTE]" 'grep "issue create" "$tmp/gh.log" | grep -q "\[TESTE\] Sistema fora do ar"'
check "WhatsApp marcado TESTE" 'grep sendText "$tmp/req.log" | grep -q "\[TESTE\] ALERTA"'
reset; run "${full[@]}" >/dev/null
check "checagem normal seguinte fecha e avisa a volta" 'grep -q "issue close" "$tmp/gh.log" && grep -q "voltou ao ar" "$tmp/req.log"'
check "volta da simulação marcada TESTE" 'grep sendText "$tmp/req.log" | grep -q "\[TESTE\] OK: LocPay voltou"'
rm -f "$tmp/issue.json"

echo "11) grupo pelo nome: acha o JID sem imprimir; nome não encontrado só avisa"
named=(EVOLUTION_API_URL="http://127.0.0.1:$port" EVOLUTION_API_KEY=fake-key EVOLUTION_API_INSTANCE=inst)
reset; echo backend500 > "$tmp/mode"; out="$(run "${named[@]}" WHATSAPP_ALERT_GROUP_NAME="LocPay 💙🚀 [Geral]" 2>&1)"
check "enviou para o JID achado pelo nome exato" 'grep sendText "$tmp/req.log" | grep -q "999@g.us"'
check "JID não aparece na saída" '! echo "$out" | grep -q "999@g.us"'
rm -f "$tmp/issue.json"
reset; out="$(run "${named[@]}" WHATSAPP_ALERT_GROUP_NAME="locpay" 2>&1)"
check "nome parcial (único) também acha" 'grep sendText "$tmp/req.log" | grep -q "999@g.us"'
rm -f "$tmp/issue.json"
reset; out="$(run "${named[@]}" WHATSAPP_ALERT_GROUP_NAME="geral" 2>&1)"; rc=$?
check "nome ambíguo: não envia, avisa e sai com 0" '[ $rc = 0 ] && ! grep -q sendText "$tmp/req.log" && echo "$out" | grep -q "não achei um grupo"'
rm -f "$tmp/issue.json"
reset; out="$(run "${named[@]}" WHATSAPP_ALERT_GROUP_NAME="Inexistente" 2>&1)"
check "nome inexistente: não envia" '! grep -q sendText "$tmp/req.log"'
rm -f "$tmp/issue.json"
reset; echo backend500 > "$tmp/mode"; run "${full[@]}" WHATSAPP_ALERT_GROUP_NAME="Outro grupo" >/dev/null
check "JID configurado tem prioridade sobre o nome" 'grep sendText "$tmp/req.log" | grep -q "000@g.us" && ! grep -q fetchAllGroups "$tmp/req.log"'
rm -f "$tmp/issue.json"

[ "$fail" = 0 ] && echo "TUDO OK" || { echo "COM FALHAS"; exit 1; }
