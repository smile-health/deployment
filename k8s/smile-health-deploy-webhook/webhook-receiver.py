#!/usr/bin/env python3
"""Webhook receiver using Kubernetes API directly (no kubectl needed)."""
import json, os, ssl, urllib.request, base64
from http.server import HTTPServer, BaseHTTPRequestHandler

WEBHOOK_SECRET = os.environ["WEBHOOK_SECRET"]
NAMESPACE = "smile-health"
REGISTRY = "ghcr.io/smile-health/platform"
PORT = 9101
K8S_API = "https://kubernetes.default.svc"
SA_TOKEN_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/token"
CA_CERT_PATH = "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"

SERVICE_MAP = {
    "auth-service": "smile-health-auth",
    "core": "smile-health-core",
    "main": "smile-health-main",
    "notification": "smile-health-notification",
    "wms-service": "smile-health-wms",
    "web": "smile-health-frontend",
}

def get_k8s_token():
    try:
        with open(SA_TOKEN_PATH) as f:
            return f.read().strip()
    except:
        return ""

def patch_deployment(deployment, image):
    """Patch deployment image using Kubernetes API."""
    token = get_k8s_token()
    if not token:
        return False, "No service account token"
    
    ctx = ssl.create_default_context()
    try:
        with open(CA_CERT_PATH, 'rb') as f:
            ctx.load_verify_locations(cadata=f.read().decode())
    except:
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    
    payload = json.dumps({
        "spec": {"template": {"spec": {"containers": [{"name": "smile-app", "image": image}]}}}
    }).encode()
    
    url = f"{K8S_API}/apis/apps/v1/namespaces/{NAMESPACE}/deployments/{deployment}"
    req = urllib.request.Request(url, data=payload, method="PATCH")
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("Content-Type", "application/strategic-merge-patch+json")
    
    try:
        with urllib.request.urlopen(req, context=ctx) as resp:
            return True, f"patched {deployment}"
    except Exception as e:
        return False, str(e)

class WebhookHandler(BaseHTTPRequestHandler):
    def do_POST(self):
        content_length = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(content_length)
        
        try:
            data = json.loads(body)
        except json.JSONDecodeError:
            self.send_response(400)
            self.end_headers()
            self.wfile.write(b'{"error": "invalid json"}')
            return
        
        if data.get("webhook_secret") != WEBHOOK_SECRET:
            self.send_response(401)
            self.end_headers()
            self.wfile.write(b'{"error": "unauthorized"}')
            return
        
        sha = data.get("sha", "")
        services = data.get("services", [])
        
        if not sha or not services:
            self.send_response(400)
            self.end_headers()
            self.wfile.write(b'{"error": "missing sha or services"}')
            return
        
        results = []
        for svc in services:
            deployment = SERVICE_MAP.get(svc)
            if not deployment:
                results.append({"service": svc, "error": "unknown service"})
                continue
            
            image = f"{REGISTRY}/{svc}:{sha}"
            ok, msg = patch_deployment(deployment, image)
            if ok:
                results.append({"service": svc, "status": "deployed", "image": image})
            else:
                results.append({"service": svc, "error": msg})
        
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        response = json.dumps({"results": results}, indent=2)
        self.wfile.write(response.encode())
        print(f"Deploy: {response}")
    
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"smile-health deploy webhook OK")

if __name__ == "__main__":
    server = HTTPServer(("0.0.0.0", PORT), WebhookHandler)
    print(f"Webhook receiver (K8s API mode) listening on :{PORT}")
    server.serve_forever()

