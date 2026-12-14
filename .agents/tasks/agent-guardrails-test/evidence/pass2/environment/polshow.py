import json,sys
d=json.load(sys.stdin)
for g in d['spec']['backend']['ai']['promptGuard']['request']:
  b=g['bedrockGuardrails']; print('identifier=…'+b['identifier'][-12:],'version='+str(b['version']),'failureMode='+str(b.get('failureMode')),'action='+str(g.get('action', b.get('action'))),'scope='+json.dumps(g.get('scope', b.get('scope'))))
mf=[(m['manager'],m.get('operation'),m.get('time')) for m in d['metadata'].get('managedFields',[])]
print('managedFields',mf)
