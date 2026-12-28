import os, json, base64, datetime, hmac, urllib.request, urllib.parse, boto3
from botocore.exceptions import ClientError
E = os.environ
B = E["CONFIG_BUCKET"]
# 驗證模式：有設 GOOGLE_CLIENT_ID 用 Google 登入；否則用 ACCESS_KEY 密碼
GOOGLE = bool(E.get("GOOGLE_CLIENT_ID", "").strip())
ec2 = boto3.client("ec2")
s3 = boto3.client("s3")
# 只管帶 aws-vpn=<INSTANCE_TAG> 標籤的主機（CloudFormation 部署時＝stack 名稱，手動建置預設 wg）
F = [{"Name": "tag:aws-vpn", "Values": [E.get("INSTANCE_TAG", "wg")]},
     {"Name": "instance-state-name", "Values": ["pending", "running"]}]
PAGE = """<!doctype html><html lang="zh-Hant"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>aws-vpn（{{REGION}}）</title>
{{GSI}}
<style>body{background:#111;color:#ddd;font:16px system-ui;text-align:center;padding:24px}
button,input{font-size:16px;margin:6px;padding:8px 18px}a{color:#6cf}
img{background:#fff;padding:12px;width:260px}#g{display:inline-block}[hidden]{display:none!important}</style>
<h2>aws-vpn</h2><p style="color:#888;margin-top:-8px">出口區域：{{REGION}}</p><div id="g"></div>
<form id="k" hidden onsubmit="T=$('kp').value;ui(1);go('status');return false">
<input id="kp" type="password" placeholder="密碼" autocomplete="current-password"><button>進入</button></form>
<div id="c" hidden><button onclick="go('start')">開機</button>
<button onclick="go('status')">狀態</button><button onclick="go('stop')">關機</button></div>
<div id="o"></div>
<p style="margin-top:40px;font-size:14px;color:#888">還沒裝用戶端？
<a href="https://www.wireguard.com/install/" target="_blank" rel="noopener">下載 WireGuard（官方）</a></p><script>
const MODE="{{AUTHMODE}}";let T,P;const $=i=>document.getElementById(i),o=$("o");
function ui(x){$(MODE=="google"?"g":"k").hidden=x;$("c").hidden=!x}
onload=()=>{if(MODE=="google"){google.accounts.id.initialize({client_id:"{{CID}}",auto_select:true,
callback:r=>{T=r.credential;ui(1);go("status")}});
google.accounts.id.renderButton($("g"),{theme:"filled_black"});google.accounts.id.prompt()}
else{const h=new URLSearchParams(location.hash.slice(1)).get("key");
if(h){T=h;ui(1);go("status")}else ui(0)}};
async function go(a){clearTimeout(P);o.textContent="處理中…";
const r=await fetch("/",{method:"POST",
headers:{Authorization:"Bearer "+T},body:JSON.stringify({action:a})});
let d;try{d=await r.json()}catch(e){o.textContent="伺服器錯誤（"+r.status+"），請稍後按「狀態」重試";return}
if(r.status==401||r.status==403){ui(0);o.textContent=d.err;
if(MODE=="google")google.accounts.id.disableAutoSelect();return}
if(d.err){o.textContent=d.err;return}
if(d.state=="none")o.innerHTML="<p>"+(d.msg||"目前沒有 VPN 機器")+"</p>";
else if(d.state=="boot"){o.innerHTML="<p>開機中… "+d.id+"（約 75 秒，自動更新）</p>";
P=setTimeout(()=>go("status"),10000)}
else o.innerHTML=`<p>VPN 已就緒：${d.ip}</p><img src="${d.qr}">
<p><a href="${d.conf}">下載設定檔</a></p><p>通道關閉 {{IDLE}} 分鐘，或開機滿 {{MAXM}} 分鐘（一律）自動銷毀</p>`}
</script>"""


def who(event):
    """回傳 None＝通過；否則回傳 (HTTP 狀態碼, 訊息)。"""
    h = (event.get("headers") or {}).get("authorization", "")
    t = h[7:] if h.startswith("Bearer ") else ""
    if not GOOGLE:  # 密碼模式
        key = E.get("ACCESS_KEY", "")
        if key and t and hmac.compare_digest(t.encode(), key.encode()):
            return None
        return 401, "密碼錯誤"
    if not t:
        return 401, "請重新登入"
    try:
        q = urllib.parse.urlencode({"id_token": t})
        with urllib.request.urlopen("https://oauth2.googleapis.com/tokeninfo?" + q, timeout=5) as r:
            i = json.load(r)
    except Exception:
        return 401, "請重新登入"
    if i.get("aud") != E["GOOGLE_CLIENT_ID"] or i.get("email_verified") != "true":
        return 401, "請重新登入"
    allow = [x.strip().lower() for x in E["ALLOWED_EMAILS"].split(",")]
    email = i.get("email", "").lower()
    if email not in allow:
        return 403, f"此帳號（{email}）沒有權限，請改用允許的帳號登入"
    return None


def out(d, c=200):
    return {"statusCode": c, "headers": {"Content-Type": "application/json",
            "Cache-Control": "no-store"}, "body": json.dumps(d, ensure_ascii=False)}


def running():
    return [i for r in ec2.describe_instances(Filters=F)["Reservations"] for i in r["Instances"]]


def ready(iid):
    try:
        s3.head_object(Bucket=B, Key=f"{iid}/client.conf")
        return True
    except ClientError:
        return False


def sweep():
    """外部保護：超過上限 5 分鐘仍在跑（機器重開導致排程消失），
    或開機 10 分鐘還沒就緒（開機腳本卡住）的機器直接銷毀。"""
    now = datetime.datetime.now(datetime.timezone.utc)
    kill = []
    for i in running():
        age = (now - i["LaunchTime"]).total_seconds() / 60
        if age > int(E["MAX_MINUTES"]) + 5 or (age > 10 and not ready(i["InstanceId"])):
            kill.append(i["InstanceId"])
    if kill:
        ec2.terminate_instances(InstanceIds=kill)
        print("sweep terminated", kill)
    return kill


def handler(event, context):
    if "requestContext" not in event:  # EventBridge 定時觸發
        return {"swept": sweep()}
    if event["requestContext"]["http"]["method"] == "GET":
        gsi = '<script src="https://accounts.google.com/gsi/client" async></script>' if GOOGLE else ""
        html = PAGE
        for k, v in {"GSI": gsi, "AUTHMODE": "google" if GOOGLE else "key",
                     "CID": E.get("GOOGLE_CLIENT_ID", ""), "IDLE": E["IDLE_MINUTES"],
                     "MAXM": E["MAX_MINUTES"], "REGION": E.get("AWS_REGION", "")}.items():
            html = html.replace("{{" + k + "}}", v)
        return {"statusCode": 200, "body": html, "headers": {
            "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store",
            "Referrer-Policy": "no-referrer"}}
    deny = who(event)
    if deny:
        return out({"err": deny[1]}, deny[0])
    try:
        b = event.get("body") or "{}"
        if event.get("isBase64Encoded"):
            b = base64.b64decode(b).decode()
        a = json.loads(b).get("action", "status")
    except (ValueError, AttributeError):  # 含 base64 格式錯誤與非 UTF-8 內容
        return out({"err": "請求格式錯誤"}, 400)
    sweep()
    if a == "stop":
        ids = [i["InstanceId"] for i in running()]
        if ids:
            ec2.terminate_instances(InstanceIds=ids)
        for o in s3.list_objects_v2(Bucket=B).get("Contents", []):
            s3.delete_object(Bucket=B, Key=o["Key"])
        return out({"state": "none", "msg": "已關機" if ids else "本來就沒有機器"})
    inst = running()
    if a == "start" and not inst:
        for sn in E["SUBNET_IDS"].split(","):
            try:
                r = ec2.run_instances(MinCount=1, MaxCount=1, SubnetId=sn, LaunchTemplate={
                    "LaunchTemplateId": E["LAUNCH_TEMPLATE_ID"], "Version": "$Latest"})
                return out({"state": "boot", "id": r["Instances"][0]["InstanceId"]})
            except ClientError as e:
                if e.response["Error"]["Code"] not in ("InsufficientInstanceCapacity", "Unsupported"):
                    return out({"err": str(e)})
        return out({"err": "各可用區都沒有容量，稍後再試"})
    if not inst:
        return out({"state": "none"})
    i = inst[0]
    iid = i["InstanceId"]
    if not ready(iid):
        return out({"state": "boot", "id": iid})
    u = lambda k, **kw: s3.generate_presigned_url(
        "get_object", ExpiresIn=600, Params={"Bucket": B, "Key": f"{iid}/{k}", **kw})
    return out({"state": "ready", "ip": i.get("PublicIpAddress", ""), "qr": u("client.svg"),
                # 檔名帶區域：匯入 WireGuard 後通道名稱就是 aws-vpn-<區域>，多個區域不會互相覆蓋
                "conf": u("client.conf", ResponseContentDisposition=
                          f'attachment; filename="aws-vpn-{E.get("AWS_REGION", "")}.conf"')})
