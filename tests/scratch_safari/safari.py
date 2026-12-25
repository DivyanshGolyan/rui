import base64, json, subprocess, time, urllib.request

BASE = "https://harness-benchmark.divyanshgolyan.workers.dev"
driver = subprocess.Popen(["safaridriver", "-p", "4444"])
time.sleep(3)


def call(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request("http://localhost:4444" + path, data, {"Content-Type": "application/json"}, method=method)
    try:
        return json.load(urllib.request.urlopen(request, timeout=120))["value"]
    except urllib.error.HTTPError as error:
        return {"error": error.read().decode()[:600]}


opened = call("POST", "/session", {"capabilities": {"alwaysMatch": {"browserName": "safari"}}})
print(json.dumps(opened)[:500])
session = "/session/" + opened["sessionId"]
call("POST", session + "/timeouts", {"script": 100000})
call("POST", session + "/url", {"url": BASE + "/cotton-new/"})
print(json.dumps(call("POST", session + "/execute/async", {"script": open("tests/scratch_safari/probe.js").read(), "args": []}), indent=1))
driver.terminate()
