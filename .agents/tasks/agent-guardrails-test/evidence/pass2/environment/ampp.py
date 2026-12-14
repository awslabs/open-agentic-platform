import json,sys
d=json.load(sys.stdin)
for r in d['data']['result']: print(r['metric'], r['value'][1])
if not d['data']['result']: print('(no series)')
