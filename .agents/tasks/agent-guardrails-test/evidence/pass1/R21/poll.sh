for i in 1 2 3 4; do echo "## poll $i at $(date -u +%FT%TZ)"; sh /tmp/amp.sh 'agentgateway_requests_total{cluster="oap-dev",agent="system:serviceaccount:gr-test:gr-r21-new"}' | python3 -c "
import json,sys;d=json.load(sys.stdin)
for r in d['data']['result']: m=r['metric'];print(m.get('job'),m.get('route'),m.get('status'),m.get('reason'),r['value'])
print(len(d['data']['result']),'series')"; sleep 20; done
