. /tmp/gr3/env.sh
. /tmp/gr3/hosts
for c in kh ks; do
  $c get ns gr-pass3 >/dev/null 2>&1 || $c create ns gr-pass3 >/dev/null
  $c label ns gr-pass3 oap.dev/live-test=guardrails-pass3 --overwrite >/dev/null
  $c -n gr-pass3 get sa gr-p3 >/dev/null 2>&1 || $c -n gr-pass3 create sa gr-p3 >/dev/null
done
TK=$(kh -n gr-pass3 create token gr-p3 --audience agentgateway --duration 20m)
B='{"model":"claude-sonnet","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}'
echo "# R23 / G9 $(date -u +%FT%TZ)"
for P in /llm/standard/v1/models /llm /llm/standard/v1/chat/completions /llm/strict/v1/models; do
  echo "no token        GET  <agents host>$P -> $(curl -s -o /dev/null -m 20 -w '%{http_code}' https://$AH$P)"
  echo "valid SA token  GET  <agents host>$P -> $(curl -s -o /dev/null -m 20 -w '%{http_code}' -H "Authorization: Bearer $TK" https://$AH$P)"
  echo "valid SA token  POST <agents host>$P -> $(curl -s -o /dev/null -m 20 -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d "$B" -H "Authorization: Bearer $TK" https://$AH$P)"
done
echo "garbage token   GET  <agents host>/llm/standard/v1/models -> $(curl -s -o /dev/null -m 20 -w '%{http_code}' -H 'Authorization: Bearer abc' https://$AH/llm/standard/v1/models)"
echo "no token        GET  <agents host>/ -> $(curl -s -o /dev/null -m 20 -w '%{http_code}' https://$AH/)"
echo "<idp host>/ -> $(curl -s -o /dev/null -m 20 -w '%{http_code}' https://$KH/)"
echo "<idp host> realm discovery -> $(curl -s -o /dev/null -m 20 -w '%{http_code}' https://$KH/keycloak/realms/platform/.well-known/openid-configuration)"
