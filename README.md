# Monitor de disponibilidade da LocPay

Verifica a cada 5 minutos, de fora do servidor, se o site e a API da LocPay estão no ar. Roda no GitHub Actions; repositório público porque, assim, o GitHub não cobra os minutos.

## Como funciona

1. Abre `https://locpay.com.br/api/v1/health` (exige o banco conectado) e `https://locpay.com.br/api/health`.
2. Antes de considerar fora do ar, tenta 3 vezes, com 30 segundos entre elas.
3. Na queda, abre uma issue "Sistema fora do ar" e avisa uma vez. Enquanto continuar fora, não repete.
4. Na volta, comenta a duração, fecha a issue e avisa.

## Canais de aviso

| Canal | Configuração | Observação |
|---|---|---|
| Menção na issue (e-mail do GitHub) | variável `ALERT_GITHUB_USERS` (logins separados por vírgula) | Não depende do servidor da LocPay |
| WhatsApp (grupo) | secrets `EVOLUTION_API_URL`, `EVOLUTION_API_KEY`, `EVOLUTION_API_INSTANCE`; e o grupo: secret `WHATSAPP_ALERT_GROUP_JID` ou a variável `WHATSAPP_ALERT_GROUP_NAME` (o monitor procura o grupo pelo nome na hora de avisar) | O Evolution roda no mesmo servidor: não avisa se o servidor inteiro cair |
| E-mail (AWS SES) | secrets `ALERT_EMAILS`, `ALERT_AWS_SES_ACCESS_KEY_ID`, `ALERT_AWS_SES_SECRET_ACCESS_KEY`; variáveis opcionais `ALERT_AWS_SES_REGION`, `ALERT_EMAIL_FROM` | Use um usuário IAM só com `ses:SendEmail` |

Canal sem configuração só gera um aviso no log; a checagem continua.

## Teste de ponta a ponta

Actions > "Monitor de disponibilidade" > Run workflow, marcando "simular_queda". Abre a issue "[TESTE] Sistema fora do ar" e manda os avisos marcados como TESTE. A próxima checagem normal (até 5 minutos) fecha a issue e avisa a volta.

## Teste local

```bash
bash .github/scripts/uptime-monitor.test.sh
```

Usa um servidor falso e um `gh` falso; não toca em nada real.
