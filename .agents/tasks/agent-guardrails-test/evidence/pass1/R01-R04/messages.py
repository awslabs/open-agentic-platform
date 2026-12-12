import json, subprocess, time
KC=["kubectl","--kubeconfig","/Users/hmmuthus/.kube/oap-dev-guardrails.kc","--context","oap-dev"]
def run(*a, i=None): return subprocess.run(KC+list(a), input=i, capture_output=True, text=True)
cases=[("gr-m2","gr-test",{"enabled":True,"profile":"nope"}),("gr-m3","gr-required",{"enabled":True,"profile":"standard"}),("gr-m4a","gr-required",{"enabled":False})]
for n,ns,g in cases:
    app={"apiVersion":"core.oam.dev/v1beta1","kind":"Application","metadata":{"name":n,"namespace":ns},"spec":{"components":[{"name":n,"type":"agent","properties":{"description":"t","systemMessage":"t","modelConfig":{"modelId":"claude-sonnet"},"guardrails":g}}]}}
    print("##",n,ns,json.dumps(g))
    d=run("apply","--dry-run=server","-f","-",i=json.dumps(app)); print("dry-run rc",d.returncode,(d.stdout+d.stderr)[:500])
    if d.returncode==0:
        run("apply","-f","-",i=json.dumps(app)); time.sleep(15)
        print(run("get","application",n,"-n",ns,"-o","jsonpath={.status}").stdout[:600])
        run("delete","application",n,"-n",ns,"--wait=false","--ignore-not-found")
