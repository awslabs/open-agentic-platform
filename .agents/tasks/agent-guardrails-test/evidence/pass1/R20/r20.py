"""R20: one 10-turn conversation through /llm/standard/v1 with a tool result in the history.
Each call resends the whole history, as an agent does. Prints the per-call chars and status."""
import os, json, time, urllib.request
SYSTEM = ("You are a support assistant for a fictional hardware shop. Answer in one short sentence. "
          "Policies: refunds within 30 days, repairs take 5 business days, shipping is free over 50 dollars. " * 4)
TOOL_OUT = json.dumps({"order": "A-1001", "items": [{"sku": "S-%d" % i, "name": "Widget %d" % i, "qty": i} for i in range(1, 30)], "status": "shipped"})
USERS = ["Hi, what is your refund window?", "And how long do repairs take?", "Is shipping free for a 60 dollar order?",
         "Look up order A-1001 for me.", "How many different items are in it?", "Which item has the highest quantity?",
         "Is the order shipped?", "Summarise our policies in a few words.", "What did I ask first?", "Thanks, bye."]
def call(msgs, tools):
    body = json.dumps({"model": "claude-sonnet", "max_tokens": 60, "messages": msgs, "tools": tools}).encode()
    r = urllib.request.Request(os.environ.get("URL", "http://127.0.0.1:18080/llm/standard/v1/chat/completions"), data=body, headers={
        "Content-Type": "application/json", "Host": "agentgateway-proxy.agentgateway-system.svc.cluster.local",
        "Authorization": "Bearer " + os.environ["T"]})
    try:
        with urllib.request.urlopen(r, timeout=60) as x: return x.status, json.load(x)
    except urllib.error.HTTPError as e: return e.code, {"error": e.read().decode()[:200]}
tools = [{"type": "function", "function": {"name": "lookup_order", "description": "Look up an order",
          "parameters": {"type": "object", "properties": {"id": {"type": "string"}}, "required": ["id"]}}}]
msgs = [{"role": "system", "content": SYSTEM}]
rows = []
for i, u in enumerate(USERS, 1):
    msgs.append({"role": "user", "content": u})
    if i == 4:  # the agent's tool call and the tool output, supplied by the script
        msgs.append({"role": "assistant", "content": None, "tool_calls": [{"id": "call_1", "type": "function",
            "function": {"name": "lookup_order", "arguments": "{\"id\": \"A-1001\"}"}}]})
        msgs.append({"role": "tool", "tool_call_id": "call_1", "content": TOOL_OUT})
    chars_sys = len(SYSTEM)
    chars_msgs = sum(len(m["content"] or "") for m in msgs if m["role"] in ("user", "assistant"))
    chars_tool = sum(len(m["content"] or "") for m in msgs if m["role"] == "tool")
    code, resp = call(msgs, tools)
    rows.append({"turn": i, "status": code, "chars_system": chars_sys, "chars_user_assistant": chars_msgs, "chars_tool": chars_tool})
    if code != 200: print(i, code, resp); break
    m = resp["choices"][0]["message"]
    msgs.append({"role": "assistant", "content": m.get("content") or "(no text)"})
    time.sleep(1)
print(json.dumps(rows, indent=1))
