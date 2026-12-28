# aws-vpn: Disposable Personal VPN (AWS + WireGuard)

**Language**: [繁體中文](README.md) ｜ English ｜ [日本語](README.ja.md)

> **This document is for humans**: it explains the whole architecture and how it works from scratch, and includes a **step-by-step manual build** guide for the AWS console ([Chapter 5](#5-build-from-scratch-step-by-step)). No prior background needed.
>
> **Want an AI agent to build or maintain it** (Claude Code, Codex, etc.)? It doesn't need this document — just tell it to read [AGENTS.md](AGENTS.md), which is written for an AI to follow.

When you need a VPN, open a web page, sign in (with a Google account or a password — you choose one at deploy time), and press "Start". AWS launches a small virtual machine in Tokyo as your VPN exit. About 70 seconds later the page gives you a config file; import it into WireGuard and you're connected. When you're done, press "Stop" and the whole machine is deleted along with its keys.

- **Almost free when not in use**: the only things left on AWS are network settings, code, and permissions — none of which cost anything
- **About US$0.012 per hour while running**, plus data transfer (about US$0.114 per GB)
- **Forgot to stop it? No problem**: after 30 minutes idle, or 2 hours of uptime, the machine deletes itself
- **You can change the exit country**: this document uses Tokyo (`ap-northeast-1`) and the default values (30 min idle, 2 h max) as the example. To exit from the US, Singapore, Europe, etc., see "[Changing regions and running several](#changing-regions-and-running-several-exit-country)" in Chapter 5 — you can even run several countries at once

> Prices are the Tokyo list prices from the AWS Price List API as of 2026-12. Your AWS bill is authoritative.
>
> **The control page is in Traditional Chinese.** Buttons: 開機 = Start, 狀態 = Status, 關機 = Stop. Messages: 目前沒有 VPN 機器 = no VPN server running, 開機中 = starting, VPN 已就緒 = VPN ready, 下載設定檔 = download config, 已關機 = stopped, 使用 Google 帳戶登入 = Sign in with Google, 密碼 = password. `deploy.ps1` also prints its messages in Chinese.

## Contents

1. [What this is and why it's designed this way](#1-what-this-is-and-why-its-designed-this-way)
2. [Architecture overview](#2-architecture-overview)
3. [How it works](#3-how-it-works)
4. [Costs](#4-costs)
5. [Build from scratch, step by step](#5-build-from-scratch-step-by-step)
6. [Everyday use](#6-everyday-use)
7. [Test results](#7-test-results)
8. [Maintenance and troubleshooting](#8-maintenance-and-troubleshooting)

---

## 1. What this is and why it's designed this way

### How a typical VPN works

A VPN creates an encrypted tunnel between your computer and a remote server. All your traffic leaves through that server, so websites see the server's IP instead of yours.

There are two common ways to get one:

| Approach | Downsides |
|---|---|
| Buy a commercial VPN | Monthly fee; your traffic passes through someone else's servers, so you have to trust the provider; IPs are shared by many users and often get blocked or challenged |
| Rent a cloud server and run your own VPN | The server runs 24/7, so you pay even when you're not using it; a long-running server needs patching and hardening |

### This approach: create on demand, throw away after use

This flips it around: **normally there is no VPN server on AWS at all.** When you need one, a brand-new server is created; when you're done, the whole thing is deleted.

- **Cheap**: no server means no charges for the server, IP, or disk
- **Secure**: every time is a fresh server with fresh keys; once the server is deleted, the keys are useless. Nothing needs long-term storage or patching
- **Your IP isn't shared**: you get a fresh AWS public IP each time

To make "one click to create, one click to delete" work, you need an always-available "switch": that's Lambda (see below). Lambda costs nothing when idle, so the switch can stay in place forever.

---

## 2. Architecture overview

![aws-vpn architecture](docs/architecture-en.png)

> The source file [docs/architecture-en.drawio](docs/architecture-en.drawio) can be edited in draw.io; re-export the PNG afterwards.

| Component | In one sentence | Always present? | Charged when idle? |
|---|---|---|---|
| **Your device** | Open the control page in a browser; connect with the WireGuard client | — | — |
| **Google Sign-In** (optional) | Confirms it's really you; use a password instead if you don't want Google | — | No |
| **Lambda controller** | The control page itself, plus start, status, stop, and cleanup | Yes | No |
| **Launch template + user data** | The spec sheet and boot script for "launch a VPN server" | Yes | No |
| **EC2 VPN server** | The VPN itself; exists only while in use | No | — |
| **S3** | Temporarily holds the config file and QR code generated for this boot | Yes (empty) | No (empty buckets are free) |
| **EventBridge** | Calls Lambda every 10 minutes to check for servers that should have been deleted | Yes | No |
| **VPC / subnets / Internet Gateway** | The dedicated network the server lives in, and its way out to the internet | Yes | No |
| **Security group** | The server's firewall; only the VPN port is open | Yes | No |
| **IAM roles** | Define what Lambda and the server are each allowed to do | Yes | No |
| **Systems Manager** | Remote access to the server for debugging when needed (no SSH) | — | No |
| **CloudFormation** (optional) | Creates all of the above AWS resources from one template file; not used if you build by hand in the console | Yes | No |

---

## 3. How it works

### 1. Glossary

| Term | In plain words |
|---|---|
| **EC2** | AWS virtual machines. This uses the smallest, `t4g.nano` (ARM CPU, 0.5 GB RAM) — more than enough for a VPN |
| **AMI (image)** | The operating system image for a VM. This uses the official Ubuntu 24.04 image |
| **Launch template** | A complete spec sheet for "launch a machine": instance type, image, network, permissions, boot script… To launch, you just say "use this template" |
| **user data** | The boot script stored in the launch template; it runs automatically as root on the machine's first boot |
| **IMDS** | The metadata service built into every EC2 instance (`169.254.169.254`); the machine can look up its own public IP, ID, and region. This setup enforces the safer v2 (token required) |
| **WireGuard** | A modern VPN protocol built into the Linux kernel; simpler to configure than OpenVPN, faster, and easier on phone batteries |
| **Lambda** | AWS's "function" service: upload some code, it runs only when called, billed per invocation — no calls, no charge |
| **Function URL** | Gives a Lambda a fixed HTTPS address; opening it in a browser runs the Lambda. That's what the control page is |
| **S3** | AWS file storage. Files live in "buckets" |
| **Presigned URL** | An S3 download URL with a digital signature and an expiry time. The bucket is private; only someone holding this URL can download that one file before it expires |
| **EventBridge** | AWS's scheduling and event service; used here as a "10-minute alarm clock" |
| **IAM role** | Permissions. Lambda and EC2 each have a role defining which AWS actions they may call |
| **CloudFormation** | Describes all AWS resources in one template file (`template.yaml`); one command creates, updates, or deletes everything |
| **OAuth / ID Token** | The standard behind Google Sign-In. After you sign in, Google issues an "ID Token" containing your email, signed by Google so nobody can forge it |

### 2. From pressing "Start" to being connected

```mermaid
sequenceDiagram
    autonumber
    participant U as Your browser
    participant G as Google
    participant L as Lambda
    participant E as EC2
    participant S as S3
    U->>G: Sign in (get ID Token)
    U->>L: Press "Start" (request carries ID Token)
    L->>G: Verify token, check allowed emails
    L->>E: Launch a server from the launch template
    L-->>U: Reply "starting" (page polls status every 10 s)
    E->>E: Boot script: install WireGuard, generate keys, start VPN
    E->>S: Upload QR code and client.conf
    U->>L: Ask for status
    L->>S: Is client.conf there yet?
    L-->>U: Ready: QR code + download link valid for 10 min
    U->>E: Import config into WireGuard and connect
```

Step by step:

1. **Sign in**: the Google button on the control page asks Google for an ID Token (in password mode, the page reads the password from your bookmark instead — see section 6). The diagram above shows Google mode
2. **Press Start**: the browser sends the "start" command together with the ID Token to Lambda
3. **Verify**: Lambda sends the token to Google to confirm it's genuine, issued for this site, and that the email is on the allow list
4. **Launch**: Lambda calls EC2 `RunInstances`, saying "use the launch template" (see section 3)
5. **Reply**: Lambda doesn't wait for the server; it immediately replies "starting", and the page polls every 10 seconds
6. **The server configures itself**: after booting, the server runs the user data script, which takes about 45 seconds
7. **Upload config**: the server uploads your config file and QR code to S3 (see section 5)
8. **Ask for status**: the page asks Lambda every 10 seconds
9. **Check**: Lambda looks in S3 for this server's `client.conf`; if it's there, the server is ready
10. **Hand over the link**: Lambda creates a 10-minute download link and returns it with the QR code
11. **Connect**: you download the config, import it into WireGuard, and activate it

### 3. How EC2 is launched: launch template + user data

Launching an EC2 instance involves many decisions (instance type, OS, network, firewall, permissions, what to do at boot). They're all written in the **launch template**, so Lambda just says "use this" each time.

| Launch template setting | Value | Why |
|---|---|---|
| Instance type | `t4g.nano` | The cheapest tier; enough for one VPN |
| Image | `resolve:ssm:/aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id` | Instead of hard-coding one image ID, this says "the latest Ubuntu 24.04 published by Canonical". Every launch gets the newest version |
| Shutdown behavior | `terminate` (shutdown = delete) | Whenever the server shuts itself down (idle, timeout, or failure), AWS deletes it entirely, disk included |
| IMDS | v2 enforced | Prevents stealing the server's permissions through a vulnerability on the server |
| IAM role | Can only upload to this setup's S3; manageable by Systems Manager | Even if compromised, the server can't do anything else |
| Security group | UDP 51820 only | Nothing but WireGuard can reach it — not even SSH |
| Tag | `aws-vpn=<name of this setup>` (CloudFormation: the stack name; manual build: `wg`) | Lambda uses this tag to find "servers launched by this setup" and may only delete servers with this tag; two setups in the same region won't delete each other's servers |
| user data | Boot script (table below) | The server sets up the VPN by itself after booting |

**What the boot script (user data) does, in order:**

| Step | What | Details |
|---|---|---|
| 1 | Set "fail = self-destruct" | If any line fails, the script runs `shutdown -h now`. Since shutdown = delete, no half-built server is left running up charges |
| 2 | Schedule the time limit | `shutdown -h +120`: shut down after 120 minutes no matter what |
| 3 | Install packages | From the official Ubuntu repositories: `wireguard-tools`, `iptables`, `qrencode` (QR codes), `python3-boto3` (S3 upload). No third-party install scripts |
| 4 | Look up its own info | Public IP, instance ID, and region via IMDS. No public IP counts as failure (a config without an IP can't connect) |
| 5 | Generate keys | One key pair for the server, one for the client, plus a pre-shared key (PSK). All generated on the server |
| 6 | Write configs | `wg0.conf` for the server and `client.conf` for you (see section 4) |
| 7 | Start the VPN | Enable IP forwarding, set up NAT, start WireGuard |
| 8 | Install the idle check | Checks the last connection time every minute (see section 7) |
| 9 | Upload | First the QR code (`client.svg`), then `client.conf`, to S3 |

The script deliberately doesn't enable debug output (`set -x`), so keys never end up in the boot log.

### 4. How WireGuard works and what's in the config file

WireGuard pairs "public / private keys": each side has a private key (kept to itself) and a public key (given to the other side). A tunnel can be built only if each side has the other's public key — there are no usernames or passwords. A shared PSK adds another layer of protection.

The `client.conf` you download looks like this (keys masked):

```ini
[Interface]
PrivateKey = <your private key>
Address = 10.66.66.2/32          # your address inside the VPN
DNS = 1.1.1.1, 8.8.8.8           # DNS used while connected
MTU = 1420                       # packet size, avoids fragmentation

[Peer]
PublicKey = <server public key>
PresharedKey = <PSK>
Endpoint = 13.x.x.x:51820        # the server's public IP for this boot
AllowedIPs = 0.0.0.0/0, ::/0     # all IPv4 and IPv6 traffic goes through the VPN
PersistentKeepalive = 25         # send a small packet every 25 s to keep the connection alive
```

| Setting | Why |
|---|---|
| `AllowedIPs = 0.0.0.0/0, ::/0` | Means "all traffic goes through the VPN". With IPv4 only, networks that have IPv6 (most mobile networks) would let IPv6 traffic bypass the VPN and expose your real IP. The server doesn't forward IPv6, so IPv6 packets entering the tunnel are dropped and sites and apps fall back to IPv4 |
| `PersistentKeepalive = 25` | Keeps home routers and corporate firewalls from cutting the tunnel after a quiet period. Side effect: as long as the tunnel is up, the server thinks you're using it (see section 7) |
| `MTU = 1420` | VPN packets get an extra wrapper; if they're too big they get fragmented and slow down. 1420 is WireGuard's recommended value |

On the server: IP forwarding is enabled, and NAT (`iptables MASQUERADE`) rewrites traffic coming from the VPN to the server's own IP, so websites see the server's Tokyo IP.

### 5. Getting the config file to you: S3 + time-limited download link

**Problem**: the config file is generated on the server and contains your private key. How do you deliver it safely?

**Solution**: the server uploads the file to a **private** S3 bucket, and the control page gives you a **download link valid for 10 minutes**.

```mermaid
flowchart LR
    E[EC2 server<br/>generates client.conf] -- "Upload (upload permission only)" --> S[(Private S3 bucket<br/>instanceID/client.conf<br/>instanceID/client.svg)]
    L[Lambda] -- "Check the file exists<br/>create presigned URL" --> S
    L -- "Download link (valid 10 min)" --> U[Your browser]
    U -- "Download directly via the link" --> S
```

**Why this is safe:**

| Mechanism | Explanation |
|---|---|
| Private bucket | All public access blocked; any unsigned request is denied |
| Presigned URL | Lambda signs "this one file, valid for 10 minutes" with its own permissions, producing a URL. The URL itself is the pass, and it expires |
| Only Lambda can sign | And Lambda signs only after you pass authentication (Google or password) |
| The server can only upload | The server's permission is just "upload to this bucket" — no read, no delete |
| Encryption and HTTPS | Files are encrypted at rest in S3; the bucket policy denies any non-HTTPS access |
| No URL leaks | The control page sends `Referrer-Policy: no-referrer`, so loading the QR image or downloading the file doesn't reveal the control page URL |
| No email | The config isn't emailed, so it never sits on a mail server or in an inbox |

**How long files are kept:**

| Situation | When the file is deleted |
|---|---|
| You press "Stop" | Immediately (Lambda empties the bucket as it deletes the server) |
| The server self-destructs (idle, timeout, failure) | By the S3 lifecycle rule: "expire after 1 day". S3 processes this in a daily batch, so in practice within 1–2 days |

Leaving the files for an extra 1–2 days after a self-destruct is harmless: the server those keys belong to no longer exists, so they can't connect to anything.

**How S3 is billed:** by "how many GB, for how long" plus "number of requests".

- Storage: US$0.025 per GB-month in Tokyo. Each boot stores two files, about 120 KB (0.00012 GB) total; even kept for 2 days that's about US$0.0000002 — effectively zero
- Requests: a few uploads and a few dozen checks per boot; under 1 cent per thousand requests
- Empty buckets are free

### 6. Control page and authentication (pick one of two modes)

The control page is the Lambda's Function URL. The Function URL itself is set to "no auth" (anyone can open the page); **authentication is done in the code**:

| Request | Who can use it | What it does |
|---|---|---|
| `GET` (open the page) | Anyone | Returns the page only (sign-in button or password box); touches no AWS resources |
| `POST` (press a button) | Authenticated users | Start, status, stop |

There are two authentication modes, chosen at deploy time:

| | Google Sign-In | Password |
|---|---|---|
| How to enable | Set a Google client ID (`GOOGLE_CLIENT_ID`) | Don't set a Google client ID; set a password (`ACCESS_KEY`) |
| Preparation | Create an OAuth client in Google Cloud (two extra steps) | None |
| If the URL leaks | Fine — without an allowed Google account nobody gets in | A URL *without* `#key=` leaking is fine; a URL containing the password is a key |
| Who can use it | Only emails on the allow list | Anyone who knows the password |
| Best for | Long-term personal use, maximum safety | Trying it out, not wanting to set up Google |

#### How password mode works

1. Set a password of at least 16 characters at deploy time (the deploy script generates one automatically)
2. Bookmark it as `control page URL/#key=password`. The part after `#` is the "fragment", and **browsers never send it to the server**, so the password doesn't appear in AWS access logs and can't leak via Referer
3. The page's JavaScript reads the password from `#key=` and sends it in the `Authorization` header with every button press
4. Lambda compares it in constant time (so the password can't be guessed from response timing)
5. Without `#key=` in the URL, the page shows a password box
6. A wrong password returns 401 and the page shows "密碼錯誤" (wrong password)

The password is stored in a Lambda environment variable, visible to anyone who can sign in to your AWS console. To change it, change that variable (with the deploy script: `.\deploy.ps1 -RotateKey`).

#### How Google Sign-In works

1. The page loads Google's official sign-in component; you click sign in, and after Google confirms who you are it gives the page an **ID Token**
2. The ID Token contains your email, which site it was issued for (the OAuth client ID), when it expires (about 1 hour), and Google's digital signature
3. With every button press, the page sends the ID Token in the `Authorization` header to Lambda
4. Lambda sends the token to Google's verification service (`oauth2.googleapis.com/tokeninfo`), and Google returns its contents and vouches that it's genuine
   - The alternative is to verify the token's signature inside Lambda with Google's public keys, without asking Google every time. Google recommends that for production, because tokeninfo adds a network round trip and is rate-limited
   - tokeninfo was chosen here because it needs only Python's standard library, keeping the Lambda a single file that can be pasted in the console for a manual build; personal use stays far below the limit
5. Lambda checks three things:
   - `aud` (who it was issued for) equals this setup's client ID: prevents using a token issued for another site
   - `email_verified` is true
   - The email is on the allow list (the `AllowedEmails` parameter at deploy time)

| Result | Response | Page shows |
|---|---|---|
| No token, fake or expired token | 401 | 請重新登入 (please sign in again) |
| Genuine token but email not on the list | 403 | 此帳號（xxx）沒有權限 (this account has no permission) |
| Passed | 200 | Performs the action |

**Why a leaked URL doesn't matter**: the URL only opens a sign-in page. Without an allowed Google account, nothing can be done.

**What to set up on Google's side**: create an OAuth client (type "Web application") and add the control page URL to "Authorized JavaScript origins". Google lets only the sites listed there use this client's sign-in component (see steps 1 and 10 in Chapter 5).

### 7. Automatic deletion: four safety nets

The server is set so that "shutdown = delete", so whenever any of the following triggers a shutdown, the whole server is deleted.

```mermaid
flowchart TD
    B([Server boots]) --> U{Every step of the<br/>boot script succeeded?}
    U -- No --> X[Shut down now = delete]
    U -- Yes --> R[Ready; time-limit shutdown scheduled]
    R --> M{Check every minute}
    M --> T{Up for 120 minutes?}
    T -- Yes --> X
    T -- No --> H{Last WireGuard handshake<br/>over 30 minutes ago?}
    H -- Yes (tunnel closed) --> X
    H -- No (tunnel open) --> M
    L([EventBridge every 10 min<br/>or any button press]) --> C{Still running 5 min past the limit?<br/>Or not ready 10 min after boot?}
    C -- Yes --> K[Lambda deletes the server]
    C -- No --> N[Do nothing]
    P([You press Stop]) --> D[Delete server + empty S3]
```

| Safety net | Who runs it | Condition | Protects against |
|---|---|---|---|
| ① Idle deletion | The server itself, checks every minute | Last WireGuard handshake over 30 minutes ago | Forgetting to press Stop |
| ② Time limit | The server itself, scheduled at boot | 120 minutes after boot, **whether in use or not** | Leaving the tunnel on and forgetting |
| ③ Boot-failure self-destruct | The server itself | Any step of the boot script fails | A half-built server running up charges |
| ④ External check | Lambda (EventBridge every 10 min + every button press) | Still running 5 minutes past the limit, or not ready 10 minutes after boot | AWS rebooting the server and wiping the schedule; a stuck boot script |

**How "idle" is detected**: while the tunnel is up, the WireGuard client sends keepalive packets every 25 seconds, so as long as the tunnel is up the server keeps seeing handshakes and considers you active. **"Idle" = 30 minutes after you deactivate the tunnel in WireGuard (or your computer shuts down or goes offline).** If you never deactivate it, safety net ② (the 120-minute limit) takes over.

**Why safety net ④ exists**: ①②③ all run inside the server. If AWS reboots the server for maintenance, the scheduled shutdown disappears; if the boot script hangs, the idle check was never installed. Only an external Lambda checking periodically can delete servers that shouldn't be there.

### 8. Security design at a glance

| Area | Approach |
|---|---|
| Who can operate it | Google Sign-In + email allow list; or a password (kept in the URL `#` fragment, never sent to server logs) |
| Accidental triggers | Opening the page does nothing; start and stop require button presses (POST) |
| Keys | Generated on the server at each boot; the server's private key never leaves the server; never logged; useless once the server is deleted |
| Config delivery | Private S3 + encryption + HTTPS only + 10-minute presigned URL + no email |
| Exposure | Only UDP 51820 open; no SSH — use Systems Manager to get in |
| IPv6 | All routed into the tunnel; nothing bypasses the VPN |
| Lambda permissions | Can only launch from this launch template, only delete servers tagged `aws-vpn` (value = this setup's name), only read/write this setup's S3 |
| Server permissions | Can only upload to this setup's S3 |
| Worst case | Your Google account is stolen (or the password leaks): the attacker can start/stop this VPN and use your bandwidth, but can't touch anything else in your AWS account |

#### Risk: the control page being flooded with requests

The control page URL has no gate in front of it — authentication lives in the Lambda code — so **even unauthenticated requests invoke the Lambda once** (it decides and returns 401), and invocations are billed.

- **Cost**: about US$0.2 per million requests, plus a little execution time and logging; the first million each month are free. If someone scripts requests all day, they're limited by your account's Lambda concurrency limit (often 10 for new accounts), so the worst case is roughly US$2–3 per day until they stop or you act. While flooded, other Lambdas in the same account may also be starved of capacity
- **Can't be guessed**: the middle of the URL is 32 random characters (about 6×10⁴⁹ combinations), and AWS uses a shared wildcard certificate (`*.lambda-url.<region>.on.aws`), so your URL never appears in public certificate logs. An attacker can only get it if it leaks
- **Prevent leaks**: don't post the control page URL anywhere public, and hide the address bar in screenshots; the page is already set not to pass its URL to other sites via Referer
- **Find out early**: in "Billing and Cost Management" → "Budgets", create a monthly cost alert (for example, email when over US$5); any unusual charges will notify you
- **Stop the bleeding first**: Lambda → "Configuration" → "Function URL" → "Edit" → set Auth type to **AWS_IAM** → Save. The control page stops working immediately; requests are rejected before the Lambda is invoked, so there are no more charges. To bring the same URL back later, set it back to **NONE** (for CloudFormation deployments, re-running `deploy.ps1` won't change it back automatically); to get a new URL, see the next point
- **Get a new URL**:
  - Manual console build: on the same screen, "Delete" the Function URL, then create it again following step 9. The new URL is a different random string and the old one stops working for good. Then update your bookmark; in Google mode, add the new URL to the OAuth client's JavaScript origins (step 10)
  - CloudFormation deployment: delete the whole stack and rebuild with `deploy.ps1` (about 5 minutes); the bookmark file gets the new URL, and password mode also generates a new password. In Google mode, update the JavaScript origins as well

---

## 4. Costs

AWS bills by usage. These are the official Tokyo (ap-northeast-1) list prices as of 2026-12.

### Charged only while the server is running

| Item | Unit price | Per hour |
|---|---|---|
| EC2 t4g.nano | US$0.0054/hour | US$0.0054 |
| Public IPv4 address | US$0.005/hour | US$0.0050 |
| Root disk gp3 8 GB | US$0.096/GB-month | US$0.0011 |
| **Total** | | **about US$0.0115** |

### Charged by data transfer

| Item | Unit price |
|---|---|
| From AWS to the internet | US$0.114/GB (AWS gives a global free allowance of 100 GB per month) |
| Into AWS | Free |

VPN traffic goes "into the server once and out of the server once"; **what's billed is what the server sends out**: when you download 1 GB, the server has to send that 1 GB to you, which counts as 1 GB of outbound traffic.

### When not running

| Item | Cost |
|---|---|
| Lambda, Function URL | First million invocations per month free; EventBridge calls it every 10 minutes, about 4,300 times a month, far below the free tier |
| EventBridge schedule rule | No extra charge |
| VPC, subnets, Internet Gateway, security group, launch template, IAM, CloudFormation | Free |
| S3 | Free when empty; with files, see Chapter 3 section 5 — effectively zero |
| CloudWatch Logs | A few MB of Lambda logs per month, kept 30 days, within the free tier |

### Examples

| Scenario | Estimated cost |
|---|---|
| Not used all month | About 0 |
| Used for 1 hour, downloaded 1 GB | Server US$0.012 + data US$0.114 (if beyond the free allowance) ≈ US$0.13 |
| Forgot to stop it and left the tunnel on | Self-destructs within 2 hours at most: about US$0.023 for the server |

---

## 5. Build from scratch, step by step

This chapter walks you through building the whole thing by clicking around the **AWS console** (web UI) — no programming and no AWS CLI needed. It takes about 40–60 minutes. The code and permission policies you'll paste are in this repo's `lambda/` and `manual/` folders; just copy and paste.

If you already understand how it works and want one command, skip to "[Shortcut: one-command deploy with CloudFormation](#shortcut-one-command-deploy-with-cloudformation)" at the end. To have an AI agent build it for you, tell it to read [AGENTS.md](AGENTS.md).

```mermaid
flowchart TD
    S0[0. Preparation<br/>choose auth mode] --> S1[1. Google OAuth client<br/>Google mode only]
    S1 --> S2[2. VPC network]
    S2 --> S3[3. Security group]
    S3 --> S4[4. S3 bucket]
    S4 --> S5[5. IAM role for EC2]
    S5 --> S6[6. Launch template + boot script]
    S6 --> S7[7. IAM role for Lambda]
    S7 --> S8[8. Lambda function]
    S8 --> S9[9. Function URL]
    S9 --> S10[10. Add control page URL to Google<br/>Google mode only]
    S10 --> S11[11. EventBridge cleanup schedule]
    S11 --> S12[12. Test]
    S12 --> S13[13. Bookmark]
```

### Values to write down while building

Some IDs are created along the way and needed in later steps. Keep a notepad open and fill it in as you go:

| Item | Created in | Example format |
|---|---|---|
| AWS account ID | Account menu, top right of the console | `123456789012` (12 digits) |
| Region code | Region menu, top right of the console | `ap-northeast-1` (Tokyo) |
| Google client ID (Google mode) | Step 1 | `digits-randomstring.apps.googleusercontent.com` |
| Control page password (password mode) | Step 0, generated by you | At least 16 letters/digits |
| Subnet A and B IDs | Step 2 | `subnet-0abc...` |
| Bucket name | Step 4 | `aws-vpn-config-<random string>` |
| Launch template ID | Step 6 | `lt-0abc...` |
| Control page URL (Function URL) | Step 9 | `https://xxxx.lambda-url.ap-northeast-1.on.aws` |

### Step 0: Preparation

1. **AWS account** with a credit card attached. Sign in to the [AWS console](https://console.aws.amazon.com/)
2. **Pick the region**: in the region menu at the top right, choose "Asia Pacific (Tokyo) ap-northeast-1". **Do every following step in the same region** (except IAM, which is global). For a different exit country, pick that region throughout; all region codes and notes are in "Changing regions and running several" later in this chapter
3. **WireGuard client**: download and install from [wireguard.com/install](https://www.wireguard.com/install/) (Windows, macOS, iOS, Android)
4. **Choose how the control page authenticates** (differences in Chapter 3 section 6):
   - **Google Sign-In**: more secure; requires extra steps 1 and 10 and a Google account
   - **Password**: simpler; skip steps 1 and 10. Generate a password of **at least 16 letters/digits** now and note it down (use a password manager; only letters, digits, `-`, `_`)

### Step 1: Create a Google OAuth client (Google mode only)

**Purpose**: lets the control page confirm who you are via Google Sign-In. **If you chose password mode, skip to step 2.**

1. Open the [Google Cloud Console](https://console.cloud.google.com/), project menu at the top left → "New project", name it `aws-vpn` → Create, then switch to that project
2. Left menu (☰) → "Google Auth Platform" → "Get started":
   - App information: name `aws-vpn`, user support email: yourself
   - Audience: **External**
   - Contact information: your email
   - Agree to the policy → Create
3. Left "Audience" → "Test users" → "Add users" → enter the Google account you'll sign in with → Save
   (while the app is in "Testing" status, only accounts listed here can sign in — a handy first gate)
4. Left "Clients" → "Create client":
   - Application type: **Web application**
   - Name: `aws-vpn`
   - Authorized JavaScript origins: **leave empty for now** (you'll come back in step 10)
   - Create
5. Copy the **Client ID** and note it down. The client secret isn't used

> The client ID isn't secret; it appears in the page source anyway. This setup uses Google Sign-In only to confirm identity (openid, email), so no Google review is needed.

### Step 2: Create the VPC network

**Purpose**: a dedicated network for the VPN server, with two subnets that can reach the internet directly (two Availability Zones, so if one has no capacity the other is used).

1. Search the console for "**VPC**" → left "Your VPCs" → "**Create VPC**" at the top right
2. Settings:

   | Field | Value |
   |---|---|
   | Resources to create | **VPC and more** (creates the VPC, subnets, routes, and Internet Gateway in one go) |
   | Name tag auto-generation | Checked, enter `aws-vpn` |
   | IPv4 CIDR block | `10.200.0.0/16` |
   | IPv6 CIDR block | No IPv6 CIDR block |
   | Number of Availability Zones (AZs) | **2** |
   | Number of public subnets | **2** |
   | Number of private subnets | **0** |
   | NAT gateways | **None** (NAT Gateways are expensive and not needed) |
   | VPC endpoints | **None** |

3. "**Create VPC**" at the bottom right, wait for everything to finish → "View VPC"
4. **Enable auto-assigned public IPs**: left "**Subnets**" → find the two subnets whose names contain `aws-vpn` and `public`, and for **each one**:
   - Select it → "Actions" at the top right → "**Edit subnet settings**"
   - Check "**Enable auto-assign public IPv4 address**" → Save
5. Note down both **Subnet IDs** (`subnet-...`)

> Why auto-assign public IPs: the VPN server must have a public IP so that your WireGuard can reach it and so it can send traffic out to the internet.

### Step 3: Create the security group (the server's firewall)

**Purpose**: allow only WireGuard connections in; block everything else (not even SSH).

1. Search the console for "**EC2**" → left "Network & Security" → "**Security Groups**" → "**Create security group**"
2. Settings:

   | Field | Value |
   |---|---|
   | Security group name | `aws-vpn-wg` |
   | Description | `WireGuard only` |
   | VPC | The `aws-vpn-vpc` from step 2 |
   | Inbound rules | Add rule → Type **Custom UDP**, Port range **51820**, Source **Anywhere-IPv4** (`0.0.0.0/0`) |
   | Outbound rules | Leave the default (allow all; the server needs internet access) |

3. "**Create security group**"

### Step 4: Create the S3 bucket (temporary storage for configs)

**Purpose**: the config file generated by the server is placed here, and the control page then creates a time-limited download link for you.

1. Search the console for "**S3**" → "**Create bucket**"
2. Settings:

   | Field | Value |
   |---|---|
   | Bucket type | General purpose |
   | Bucket name | `aws-vpn-config-` followed by 5–8 random lowercase letters/digits (must be globally unique) |
   | Object Ownership | ACLs disabled (default) |
   | Block all public access | **Checked** (default) |
   | Bucket Versioning | Disable (default) |
   | Default encryption | SSE-S3 (default) |

3. "**Create bucket**", and note the **bucket name**
4. **Auto-delete after 1 day**: open the bucket → "**Management**" tab → "**Create lifecycle rule**"
   - Lifecycle rule name: `expire-configs`
   - Choose a rule scope: **Apply to all objects in the bucket**, and tick the acknowledgement box below
   - Lifecycle rule actions: check "**Expire current versions of objects**"
   - Days after object creation: **1**
   - "Create rule"
5. **Allow HTTPS only**: bucket → "**Permissions**" tab → "Bucket policy" → "**Edit**" → paste the contents of [`manual/bucket-policy.json`](manual/bucket-policy.json), replacing `<你的 bucket 名稱>` (your bucket name) with the real name → "Save changes"

> The placeholders in the `manual/` files are in Chinese: `<你的 bucket 名稱>` = your bucket name, `<區域>` = region, `<帳號 ID>` = account ID, `<啟動範本 ID>` = launch template ID, `<EC2 角色名稱>` = EC2 role name, `<你的 S3 bucket 名稱>` = your S3 bucket name.

### Step 5: Create the IAM role for EC2

**Purpose**: give the VPN server minimal permissions: upload the config to your bucket only, plus Systems Manager access so you can get in to debug if needed.

1. Search the console for "**IAM**" → left "**Roles**" → "**Create role**"
2. Trusted entity type: **AWS service**; Use case: **EC2** → Next
3. Permissions: search for and check **`AmazonSSMManagedInstanceCore`** → Next
4. Role name: `aws-vpn-ec2-role` → "**Create role**"
5. Open the new role → "**Add permissions**" → "**Create inline policy**" → switch to "**JSON**"
6. Paste the contents of [`manual/ec2-role-policy.json`](manual/ec2-role-policy.json), replacing `<你的 bucket 名稱>` → Next
7. Policy name: `put-config` → "**Create policy**"

### Step 6: Create the launch template + boot script

**Purpose**: write the spec sheet for "launch a VPN server". From then on, Lambda just says "use this".

1. Prepare the boot script first: open [`manual/user-data.sh`](manual/user-data.sh) and change `BUCKET="<你的 S3 bucket 名稱>"` at the top to your bucket name from step 4. The other three settings (120-minute limit, 30-minute idle, port 51820) can stay at their defaults
2. EC2 console → left "Instances" → "**Launch Templates**" → "**Create launch template**"
3. Settings:

   | Section | Field | Value |
   |---|---|---|
   | Name | Launch template name | `aws-vpn-wg` |
   | Application and OS Images | Image | Quick Start → "**Ubuntu**" → "Ubuntu Server 24.04 LTS", Architecture **64-bit (Arm)** |
   | Instance type | | **t4g.nano** |
   | Key pair | | **Don't include in launch template** (no SSH) |
   | Network settings | Subnet | **Don't include in launch template** (Lambda specifies it at launch) |
   | | Firewall (security groups) | Select existing → **aws-vpn-wg** |
   | Storage | | Leave the default (8 GiB gp3) |
   | Resource tags | 1st | Key `aws-vpn`, Value `wg`, Resource types: **Instances** and **Volumes** |
   | | 2nd | Key `Name`, Value `aws-vpn-wg`, Resource types: **Instances** |
   | Advanced details | IAM instance profile | **aws-vpn-ec2-role** |
   | | Shutdown behavior | **Terminate** (shutdown = delete — the most important setting) |
   | | Metadata accessible | Enabled |
   | | Metadata version | **V2 only (token required)** |
   | | User data | Paste the whole `user-data.sh` you edited in point 1 |

4. "**Create launch template**", and note the **Launch template ID** (`lt-...`)

> **The `aws-vpn=wg` tag is required**: Lambda finds servers by this tag, and its permissions only allow deleting servers that carry it.
>
> **You must change the bucket name**: if you don't, the server stops and destroys itself right after booting (the boot log says the BUCKET isn't set).
>
> **The image gets old**: you're picking the Ubuntu version available *now*, and it won't switch automatically when a new one comes out. Occasionally go to the launch template's "Actions → Modify template (Create new version)" and pick the latest Ubuntu 24.04 (Lambda always uses the latest template version).

### Step 7: Create the IAM role for Lambda

**Purpose**: restrict the controller to exactly what this setup needs: launch from this template, look up servers, delete tagged servers, read and write config files.

1. IAM → "Roles" → "**Create role**"
2. Trusted entity type: **AWS service**; Use case: **Lambda** → Next
3. Permissions: search for and check **`AWSLambdaBasicExecutionRole`** (for logging) → Next
4. Role name: `aws-vpn-lambda-role` → "Create role"
5. Open the role → "Add permissions" → "Create inline policy" → "JSON"
6. Paste [`manual/lambda-role-policy.json`](manual/lambda-role-policy.json) and replace all of these placeholders (Notepad's "Replace all" works):

   | Placeholder | Replace with |
   |---|---|
   | `<區域>` (region) | `ap-northeast-1` |
   | `<帳號 ID>` (account ID) | Your 12-digit account ID |
   | `<啟動範本 ID>` (launch template ID) | The `lt-...` from step 6 |
   | `<你的 bucket 名稱>` (bucket name) | The bucket name from step 4 |
   | `<EC2 角色名稱>` (EC2 role name) | The role name from step 5, `aws-vpn-ec2-role` |

7. Next → Policy name: `control-vpn` → "Create policy"

### Step 8: Create the Lambda function (the controller)

**Purpose**: holds the control page and the start/stop code.

1. Search the console for "**Lambda**" → "**Create function**"
2. Settings:

   | Field | Value |
   |---|---|
   | | **Author from scratch** |
   | Function name | `aws-vpn-controller` |
   | Runtime | **Python 3.13** |
   | Architecture | **arm64** |
   | Permissions → Change default execution role | **Use an existing role** → `aws-vpn-lambda-role` |

3. "**Create function**"
4. **Paste the code**: "Code" tab, open `lambda_function.py`, delete everything, paste the full contents of [`lambda/index.py`](lambda/index.py) → "**Deploy**"
5. **Change the handler**: further down the "Code" tab → "Runtime settings" → "Edit" → set Handler to **`lambda_function.handler`** → Save
6. **Change the timeout**: "Configuration" tab → "General configuration" → "Edit" → Timeout **15 sec** → Save
7. **Set environment variables**: "Configuration" → "Environment variables" → "Edit" → "Add environment variable" for each:

   | Key | Value |
   |---|---|
   | `GOOGLE_CLIENT_ID` | **Google mode**: the client ID from step 1. In password mode, **don't add this variable** |
   | `ALLOWED_EMAILS` | **Google mode**: the Google accounts allowed to sign in, comma-separated |
   | `ACCESS_KEY` | **Password mode**: the password from step 0 |
   | `LAUNCH_TEMPLATE_ID` | The `lt-...` from step 6 |
   | `SUBNET_IDS` | The two subnet IDs from step 2, comma-separated (`subnet-aaa,subnet-bbb`) |
   | `CONFIG_BUCKET` | The bucket name from step 4 |
   | `MAX_MINUTES` | `120` (must match the boot script) |
   | `IDLE_MINUTES` | `30` (must match the boot script) |

   → Save

### Step 9: Create the Function URL (the control page address)

1. Same Lambda → "Configuration" → "**Function URL**" → "**Create function URL**"
2. Auth type: **NONE** (anyone can open the page; real authentication happens in the code)
3. Save, then copy the **Function URL** shown and note it down

> The console automatically adds the permission that allows invoking via the URL; nothing else to configure.

### Step 10: Add the control page URL to Google (Google mode only)

Skip this step in password mode.

1. Back in the Google Cloud Console → "Google Auth Platform" → "Clients" → click `aws-vpn` from step 1
2. "Authorized JavaScript origins" → "Add URI" → paste the Function URL, **removing the trailing `/`** → Save
3. Wait a few minutes for it to take effect (test too soon and sign-in shows an "origin not authorized" error)

### Step 11: Set up the EventBridge cleanup schedule

**Purpose**: call Lambda every 10 minutes to delete servers that overran or got stuck (safety net ④ in Chapter 3 section 7).

1. Search the console for "**Amazon EventBridge**" → left "Scheduler" → "**Schedules**" → "**Create schedule**"
2. Settings:

   | Field | Value |
   |---|---|
   | Schedule name | `aws-vpn-sweep` |
   | Occurrence | **Recurring schedule** |
   | Schedule type | **Rate-based schedule**: `10` **minutes** |
   | Flexible time window | **Off** |

3. Next → Target: **AWS Lambda — Invoke** → Lambda function `aws-vpn-controller` → Payload `{}` → Next
4. Permissions: **Create new role for this schedule** → Next → "**Create schedule**"

(Optional) After the Lambda has been invoked once, go to **CloudWatch** → "Log groups" → `/aws/lambda/aws-vpn-controller` → "Actions → Edit retention setting" → **1 month**, so logs don't pile up forever.

### Step 12: Test

1. Open the Function URL in a browser:
   - Google mode: press "使用 Google 帳戶登入" (Sign in with Google)
   - Password mode: append `#key=yourpassword` directly to the Function URL, e.g. `https://xxxx.lambda-url.ap-northeast-1.on.aws/#key=yourpassword` (the Function URL already ends with `/`, don't add another); or open the plain Function URL and type the password in the box

   → It should show "目前沒有 VPN 機器" (no VPN server running)
2. Press "**開機**" (Start) → it shows "開機中…" (starting), and after about 70 seconds a QR code and "下載設定檔" (download config) appear
3. Download the config → WireGuard "Import tunnel(s) from file" → Activate
4. Open https://checkip.amazonaws.com → it should show an AWS IP (not your home IP)
5. Deactivate in WireGuard → press "**關機**" (Stop) on the control page → it should show "已關機" (stopped)
6. EC2 console "Instances" → that server's state should become **Terminated**

If something fails, see the troubleshooting table in Chapter 8.

### Step 13: Bookmark it

Add the control page to your browser bookmarks; from now on you start and stop from here. Done!

- Google mode: bookmark the Function URL
- Password mode: bookmark the URL with `#key=yourpassword` from step 12, which takes you straight in; this bookmark is a key — don't share it. If you'd rather not store the password in a bookmark, bookmark just the Function URL and type the password each time

### Changing settings later

| To change | Where |
|---|---|
| Time limit, idle time | **Change both places**: the Lambda environment variables `MAX_MINUTES` / `IDLE_MINUTES`, and the boot script in the launch template (launch template "Actions → Modify template (Create new version)", edit User data) |
| Allowed accounts (Google mode) | Lambda environment variable `ALLOWED_EMAILS`; if the Google app is still in "Testing", also add them as Google test users |
| Password (password mode) | Lambda environment variable `ACCESS_KEY`, then update your bookmark |
| Switch auth mode | Google → password: remove `GOOGLE_CLIENT_ID`, add `ACCESS_KEY`. Password → Google: do steps 1 and 10, add `GOOGLE_CLIENT_ID` and `ALLOWED_EMAILS` |
| Update the Ubuntu image | Create a new launch template version and pick the latest Ubuntu 24.04 |
| Change exit country | See the next section, "Changing regions and running several" |

### Removing everything

Delete in this order (the reverse order fails because of dependencies):

1. Press "Stop" on the control page and confirm no EC2 server is running
2. EventBridge Scheduler: delete `aws-vpn-sweep`
3. Lambda: delete `aws-vpn-controller` (the Function URL goes with it); CloudWatch → "Log groups" → delete `/aws/lambda/aws-vpn-controller` (the log group isn't deleted along with the Lambda)
4. S3: "Empty" the bucket first, then "Delete"
5. EC2: delete the launch template `aws-vpn-wg`
6. IAM: delete the roles `aws-vpn-lambda-role`, `aws-vpn-ec2-role`, and the role the Scheduler created automatically
7. VPC: delete `aws-vpn-vpc` (subnets, Internet Gateway, route tables, and the security group go with it)
8. Google Cloud Console: delete the `aws-vpn` project (or just remove the JavaScript origin)

### Changing regions and running several (exit country)

**The idea**: the country of your VPN exit IP is the AWS region the server runs in. The whole setup (VPC, server, Lambda, S3) is tied to one region, so:

- **Changing country = building another setup in another region**; the original can stay or be removed
- **You can have several at once**, each with its own control page URL — open the bookmark for the country you want to exit from; the control page shows "出口區域" (exit region)
- None of them cost anything while not running, so extra setups cost nothing extra

**Why each region needs a complete setup**: most AWS resources are regional — something built in Tokyo exists only in Tokyo and can't be seen or used from the US. Of the resources used here, only IAM is global:

| Resource | Scope | When changing region |
|---|---|---|
| EC2 server, launch template (incl. boot script) | Regional | Rebuild |
| VPC, subnets, Internet Gateway, security group | Regional | Rebuild |
| Lambda, Function URL | Regional | Rebuild (one control page URL per region) |
| S3 bucket | Regional (globally unique name; data stored in the region chosen at creation) | Rebuild |
| EventBridge schedule | Regional | Rebuild |
| IAM roles | **Global** | Could technically be shared, but the policy JSON contains the region, bucket, and launch template ID, so create a separate set per region |
| Google OAuth client (Google mode) | On Google's side, independent of AWS regions | Share the same one; add the new control page URL to "Authorized JavaScript origins" |

A complete setup per region keeps them independent: a problem in one region, or removing one country, doesn't affect the others.

**Switching between regions when you've built several:**

1. Deactivate the current tunnel in WireGuard (e.g. `aws-vpn-ap-northeast-1`)
2. Open the other country's control page bookmark → press Start → download `aws-vpn-<that region>.conf` → import → Activate
3. If you no longer need the original country, press Stop on its control page (if you forget, it self-destructs 30 minutes after the tunnel closes)

- **Only one country at a time**: each tunnel routes all traffic, and activating one full-traffic tunnel in WireGuard deactivates the other
- **If both are running, both are billed** — stop the one you're not using

**All AWS regions** (queried via the AWS API in 2026-12; copy straight from the "Region code" column):

| Location | AWS name | Region code | Opt-in required? | AZs offering t4g.nano |
|---|---|---|---|---|
| Tokyo, Japan | Asia Pacific (Tokyo) | `ap-northeast-1` | No | 3 |
| Osaka, Japan | Asia Pacific (Osaka) | `ap-northeast-3` | No | 3 |
| Seoul, South Korea | Asia Pacific (Seoul) | `ap-northeast-2` | No | 4 |
| Taipei, Taiwan | Asia Pacific (Taipei) | `ap-east-2` | **Yes** | 3 |
| Hong Kong | Asia Pacific (Hong Kong) | `ap-east-1` | **Yes** | 3 |
| Singapore | Asia Pacific (Singapore) | `ap-southeast-1` | No | 3 |
| Jakarta, Indonesia | Asia Pacific (Jakarta) | `ap-southeast-3` | **Yes** | 3 |
| Malaysia | Asia Pacific (Malaysia) | `ap-southeast-5` | **Yes** | Not checked |
| Thailand | Asia Pacific (Thailand) | `ap-southeast-7` | **Yes** | Not checked |
| Mumbai, India | Asia Pacific (Mumbai) | `ap-south-1` | No | 3 |
| Hyderabad, India | Asia Pacific (Hyderabad) | `ap-south-2` | **Yes** | 3 |
| Sydney, Australia | Asia Pacific (Sydney) | `ap-southeast-2` | No | 3 |
| Melbourne, Australia | Asia Pacific (Melbourne) | `ap-southeast-4` | **Yes** | 3 |
| New Zealand | Asia Pacific (New Zealand) | `ap-southeast-6` | **Yes** | Not checked |
| N. Virginia, USA | US East (N. Virginia) | `us-east-1` | No | 5 |
| Ohio, USA | US East (Ohio) | `us-east-2` | No | 3 |
| N. California, USA | US West (N. California) | `us-west-1` | No | 2 |
| Oregon, USA | US West (Oregon) | `us-west-2` | No | 4 |
| Central Canada | Canada (Central) | `ca-central-1` | No | 3 |
| Calgary, Canada | Canada West (Calgary) | `ca-west-1` | **Yes** | Not checked |
| Mexico | Mexico (Central) | `mx-central-1` | **Yes** | Not checked |
| São Paulo, Brazil | South America (Sao Paulo) | `sa-east-1` | No | 3 |
| Chile | South America (Chile) | `sa-west-1` | **Yes** | Not checked |
| Ireland | Europe (Ireland) | `eu-west-1` | No | 3 |
| London, UK | Europe (London) | `eu-west-2` | No | 4 |
| Paris, France | Europe (Paris) | `eu-west-3` | No | 3 |
| Frankfurt, Germany | Europe (Frankfurt) | `eu-central-1` | No | 3 |
| Zurich, Switzerland | Europe (Zurich) | `eu-central-2` | **Yes** | 3 |
| Stockholm, Sweden | Europe (Stockholm) | `eu-north-1` | No | 3 |
| Milan, Italy | Europe (Milan) | `eu-south-1` | **Yes** | Not checked |
| Spain | Europe (Spain) | `eu-south-2` | **Yes** | 3 |
| Tel Aviv, Israel | Israel (Tel Aviv) | `il-central-1` | **Yes** | 3 |
| UAE | Middle East (UAE) | `me-central-1` | **Yes** | 2 |
| Bahrain | Middle East (Bahrain) | `me-south-1` | **Yes** | Not checked |
| Cape Town, South Africa | Africa (Cape Town) | `af-south-1` | **Yes** | 3 |

- **Opt-in required = Yes**: these regions are disabled by default. Enable them via the account menu at the top right of the AWS console → "Account" → "AWS Regions" → select the region → "Enable"; it can take minutes to hours before you can use it
- **AZs offering t4g.nano**: this setup needs **at least 2**. "Not checked" means the region wasn't enabled on the account used for the query; after enabling it, check yourself: EC2 console in that region → left "Instance Types" → search `t4g.nano` → see "Availability zones"; or run:
  ```powershell
  aws ec2 describe-instance-type-offerings --region <region code> --location-type availability-zone --filters Name=instance-type,Values=t4g.nano --query "InstanceTypeOfferings[].Location"
  ```
- AWS keeps adding regions; for the latest list see the [AWS global infrastructure page](https://aws.amazon.com/about-aws/global-infrastructure/regions_az/), or run `aws ec2 describe-regions --all-regions --query "Regions[].[RegionName,OptInStatus]" --output table`
- Server and data prices differ slightly by region — see the AWS pricing pages. Regions close to you have lower latency

**Building by hand in the console:**

1. Switch to the new region at the top right of the console
2. Redo steps 2–11; add a region suffix to names to avoid confusion (e.g. `aws-vpn-usw2-vpc`, `aws-vpn-config-usw2-xxxx`)
3. Create a **new set** of IAM roles (steps 5, 7), e.g. `aws-vpn-ec2-role-usw2`, `aws-vpn-lambda-role-usw2`: use the new region's region, bucket, and launch template ID in the policy JSON, and replace `<EC2 角色名稱>` with the new EC2 role name (e.g. `aws-vpn-ec2-role-usw2`; otherwise launches are denied by `iam:PassRole`). Don't modify the old roles
4. Google mode: add the new Function URL to the same OAuth client's "Authorized JavaScript origins" (one client can list several URLs)
5. Bookmark the new control page separately (e.g. "VPN US")

**With CloudFormation:**

```powershell
# One stack per region; names must not collide
.\deploy.ps1 -Region us-west-2 -StackName aws-vpn-usw2                                   # password mode
.\deploy.ps1 -Region us-west-2 -StackName aws-vpn-usw2 -GoogleClientId <client ID> -AllowedEmails <Gmail>   # Google mode
```

- The script first checks that the region has at least 2 AZs offering t4g.nano, and stops if not
- Each region gets its own bookmark file (`bookmarks.aws-vpn-usw2-us-west-2.local.txt`), so the original region's isn't overwritten; `python make_bookmarks.py` combines all regions into one bookmark import file
- When updating a setup later, pass the same `-Region` and `-StackName`
- To remove one region: `aws cloudformation delete-stack --stack-name aws-vpn-usw2 --region us-west-2`

---

### Shortcut: one-command deploy with CloudFormation

The 13 steps above can actually be done with one command: this repo's [`template.yaml`](template.yaml) describes all the AWS resources as a CloudFormation template, and [`deploy.ps1`](deploy.ps1) deploys it. The differences:

| | Manual (console) | CloudFormation |
|---|---|---|
| Best for | Learning for the first time, understanding each component | You already understand it; rebuilding or changing region |
| Image | The version current when you created the launch template | Latest Ubuntu automatically at every launch (`resolve:ssm`) |
| Changing settings | Two places to edit (Lambda, launch template) | Change a parameter and re-run |
| Removal | Delete 8 kinds of resources in order | One command |

**You need**: Windows PowerShell 5.1, [AWS CLI v2](https://aws.amazon.com/cli/) 2.32 or later (`winget install Amazon.AWSCLI`; `aws login` requires this version), Git; for Google mode, also the client ID from step 1. On other platforms, or to let an AI agent do it, see the bash commands in [AGENTS.md](AGENTS.md).

```powershell
git clone https://github.com/burma2005/aws-vpn.git
cd aws-vpn
aws login                                    # sign in to AWS (or set access keys with aws configure)
aws configure set region ap-northeast-1
Set-ExecutionPolicy -Scope Process Bypass    # Windows blocks .ps1 scripts by default; this applies to the current window only

# Pick one
.\deploy.ps1                                                           # password mode: password generated automatically
.\deploy.ps1 -GoogleClientId <client ID> -AllowedEmails <your Gmail>   # Google mode
```

Takes about 3–5 minutes. Afterwards the control page URL is written to `bookmarks.<stack name>-<region>.local.txt` (e.g. `bookmarks.aws-vpn-ap-northeast-1.local.txt`; in password mode it includes `#key=password`; this file is not committed). Then do **steps 12 and 13** of the console guide; in Google mode, do **step 10** first.

What `deploy.ps1` does:

```mermaid
flowchart TD
    S([deploy.ps1]) --> R{Stack stuck in<br/>ROLLBACK_COMPLETE?}
    R -- Yes --> STOP[Stop: tell you to delete the stack first]
    R -- No --> CF[aws cloudformation deploy<br/>create / update all resources in the template]
    CF --> Z[Zip lambda/index.py]
    Z --> UP[aws lambda update-function-code<br/>upload and wait for the update]
    UP --> LOG[Set Lambda log retention to 30 days]
    LOG --> OUT[Write the control page URL to<br/>bookmarks.stack-region.local.txt]
```

- A **stack** is the "whole set of resources" CloudFormation builds from one template, named `aws-vpn`. If the first creation fails it ends in `ROLLBACK_COMPLETE`, and must be deleted before you can rebuild
- The Lambda code in the template is only a placeholder; the real code is uploaded separately by the script, and later CloudFormation updates don't overwrite it
- `deploy.ps1` must be saved as **UTF-8 with BOM**, otherwise Windows PowerShell 5.1 misreads the Chinese text in it

**Template resources vs. console steps:**

| Template resource | Type | Console step |
|---|---|---|
| `Vpc`, `InternetGateway`, `GatewayAttachment`, `RouteTable`, `DefaultRoute`, `SubnetA`, `SubnetB` (+ route associations) | VPC network | Step 2 |
| `VpnSecurityGroup` | Security group | Step 3 |
| `ConfigBucket`, `ConfigBucketPolicy` | S3 | Step 4 |
| `InstanceRole`, `InstanceProfile` | IAM | Step 5 |
| `LaunchTemplate` | Launch template | Step 6 |
| `ControllerRole` | IAM | Step 7 |
| `Controller` | Lambda | Step 8 |
| `ControllerUrl`, `ControllerUrlPermission`, `ControllerInvokePermission` | Function URL | Step 9 |
| `SweepSchedule`, `SweepPermission` | EventBridge rule | Step 11 |

**Parameters:**

| Parameter | Default | Description |
|---|---|---|
| `GoogleClientId` | Empty | Google OAuth client ID; if set, Google mode is used |
| `AllowedEmails` | Empty | Required in Google mode: Google accounts allowed to start/stop, comma-separated |
| `AccessKey` | Empty | Required in password mode: at least 16 letters/digits (`deploy.ps1` generates it automatically) |
| `InstanceType` | `t4g.nano` | If you switch to an x86 instance type, change `arm64` to `amd64` in `AmiParameter` |
| `AmiParameter` | Ubuntu 24.04 arm64 | Public SSM parameter holding the image ID |
| `MaxMinutes` | `120` | Maximum lifetime after boot in minutes (3–1440); always deleted after this |
| `IdleMinutes` | `30` | Minutes after the tunnel closes before deletion (2–240) |
| `WireGuardPort` | `51820` | WireGuard UDP port (1024–65535) |

At least one of `GoogleClientId` and `AccessKey` must be set, or the deployment is rejected. The value of the server tag `aws-vpn` is the stack name automatically, so several setups in the same region won't delete each other's servers.

**Updating and removing:**

```powershell
.\deploy.ps1                                   # after changing template.yaml or lambda/index.py
.\deploy.ps1 -MaxMinutes 120 -IdleMinutes 30   # change parameters (omitted ones keep their current values)
.\deploy.ps1 -RotateKey                        # password mode: new password (old bookmark stops working)
aws cloudformation delete-stack --stack-name aws-vpn --region ap-northeast-1   # remove everything
```

Before removing, press "Stop" once and wait until the server is fully deleted and S3 is empty, otherwise deletion gets stuck. The log group is created by `deploy.ps1` outside the template, so deleting the stack doesn't remove it; delete it separately: note the function name in the Lambda console (it starts with `<stack name>-Controller-`, e.g. `aws-vpn-Controller-xxxx`), then run `aws logs delete-log-group --log-group-name /aws/lambda/<function name> --region ap-northeast-1` (before deleting the stack you can also get the name from the `ControllerFunction` output of `aws cloudformation describe-stacks`).

---

## 6. Everyday use

1. Open the control page bookmark → in Google mode, sign in (one click if your browser is already signed in to Google); a password-mode bookmark with `#key=` takes you straight in
2. Press "**開機**" (Start) → the page shows "開機中" (starting) and refreshes every 10 seconds
3. After about 70 seconds a QR code and "下載設定檔" (download config) appear
4. Computer: download `aws-vpn-<region>.conf` (e.g. `aws-vpn-ap-northeast-1.conf`) → WireGuard "Import tunnel(s) from file" (or drag the file into the WireGuard window) → Activate
   - Keys are different at every boot, so **you have to re-import every time**; a tunnel with the same name in the same region is simply replaced
   - Tunnel names include the region, so if you've built several regions, each country gets its own tunnel in WireGuard and they don't overwrite each other
   - Phone: the WireGuard app can scan the QR code shown on another screen
5. When done: Deactivate in WireGuard → press "**關機**" (Stop) on the control page (if you forget, it self-destructs anyway)

On computers without WireGuard, the bottom of the control page links to the official download.

---

## 7. Test results

These are the tests run after actually deploying this in the Tokyo region. For the self-destruct tests, the times were temporarily shortened to 3 minutes idle and a 5-minute limit, rather than waiting two hours.

### Functionality

| Test | Result |
|---|---|
| CloudFormation deployment | Succeeded |
| Boot to ready | About 70–75 seconds (the boot script itself takes about 45 seconds) |
| Connection | After importing the config on Windows, the exit IP is the server's Tokyo public IP; the server sees handshakes and traffic |
| Stop | Server terminated, S3 emptied, control page shows no server |
| Leftover charges | Nothing left after stopping: no servers, disks, Elastic IPs, or snapshots |
| Server configuration (checked via Systems Manager) | IPv6 routed into the tunnel (`::/0`), MTU 1420, NAT and IP forwarding on, idle check running every minute, time-limit shutdown scheduled, no private keys in the boot log |
| Boot script for the manual console build, `manual/user-data.sh` | Behaves the same as the template version |

### Authentication

| Test | Result |
|---|---|
| Google mode: no token, fake token | 401, nothing executed |
| Google mode: sign in with an account not on the allow list | 403, shows "此帳號沒有權限" (this account has no permission) |
| Google mode: sign in with an allowed account | Succeeded |
| Password mode: deploy | `deploy.ps1` generates a 32-character password; the bookmark is written as `URL/#key=password` |
| Password mode: control page | Shows a password box; doesn't load the Google component |
| Password mode: no password / wrong / correct | 401 / 401 / 200 |

### Automatic deletion

| Test | Result |
|---|---|
| Idle deletion (temporarily 3 minutes, never connected) | The server shut itself down about 3.5 minutes after becoming ready |
| Time limit (temporarily 5 minutes) | The server shut itself down about 5.5 minutes after boot (the boot script schedules it about 30 seconds after boot, which matches) |
| Boot script failure | When the script failed midway, the server destroyed itself immediately, leaving nothing billable |
| External scheduled check | Runs every 10 minutes; didn't wrongly delete a freshly launched server |

### Issues found in design reviews and fixed

During development, AI agents were also asked to do independent reviews. The issues below have been fixed, and explain why the design looks the way it does:

| Issue | Fix |
|---|---|
| Starting via a URL plus page auto-refresh could launch a new server right after you stopped it somewhere else | Start/stop are button presses (POST); opening the page only checks status |
| Querying right after launch might not see the new server yet (EC2 data lags a few seconds), so double clicks could launch two | Use the instance ID returned by the launch API directly |
| The client routed only IPv4 into the tunnel, so IPv6 bypassed the VPN | Added `::/0` to `AllowedIPs` |
| If AWS rebooted the server, the time-limit shutdown schedule disappeared | External check by EventBridge every 10 minutes |
| A boot script failing midway left a half-built server | Self-destruct on failure; the external check deletes servers not ready after 10 minutes |
| Lambda's launch permission was too broad | Restricted to this launch template and related resources only |
| Several setups in the same region could delete each other's servers | The server tag value is the stack name; each setup manages only its own |
| On a new stack the log group didn't exist yet, so setting retention failed | Create the log group first, then set retention |
| Forgetting to change the bucket name in the boot script for a manual build | The script checks at the start and stops immediately if unchanged |
| An extra `/` in a password-mode bookmark URL broke the buttons | The control page always sends requests to the site root |

---

## 8. Maintenance and troubleshooting

```powershell
# Is a VPN server running right now?
# Replace <region> with this setup's region code, e.g. ap-northeast-1
# Tag value: CloudFormation = stack name (default aws-vpn); manual console build = wg
aws ec2 describe-instances --region <region> --filters Name=tag:aws-vpn,Values=aws-vpn Name=instance-state-name,Values=pending,running --query "Reservations[].Instances[].[InstanceId,State.Name,PublicIpAddress,LaunchTime]" --output table

# Get into the server (no SSH needed)
aws ssm start-session --region <region> --target <instance-id>
# On the server: boot log /var/log/aws-vpn.log; tunnel status: sudo wg show

# The server's console output during boot (look here when boot fails)
aws ec2 get-console-output --region <region> --instance-id <instance-id> --latest --output text

# Recent stack events (look here when deployment fails)
aws cloudformation describe-stack-events --region <region> --stack-name aws-vpn --max-items 20
```

| Symptom | Cause and fix |
|---|---|
| Control page stuck on "開機中" (starting) | The boot script may have failed or hung; the external check deletes it within 10 minutes. See the console output for the cause |
| Shows "請重新登入" (please sign in again) | The ID Token expired (about 1 hour); reload the page and sign in again |
| Shows "密碼錯誤" (wrong password) | Password mode: the password after `#key=` in your bookmark doesn't match the Lambda's `ACCESS_KEY` |
| The server disappears right after booting | The boot script failed and self-destructed. For manual builds the most common cause is not changing the bucket name at the top of `user-data.sh` |
| Shows "此帳號沒有權限" (this account has no permission) | The Google account isn't in `AllowedEmails`; switch accounts or redeploy with `-AllowedEmails` |
| Google sign-in shows "origin not authorized" | The control page URL isn't in the OAuth client's JavaScript origins, or was just added and hasn't taken effect yet |
| Opening the control page shows 403 Forbidden | A Function URL needs two resource-based policy statements: `lambda:InvokeFunctionUrl` and `lambda:InvokeFunction`. Check both exist under Lambda "Configuration" → "Permissions" → "Resource-based policy statements" (the CloudFormation version includes them) |
| Connected but no internet | Make sure you imported the config from this boot (keys change every time) |
| Want to test self-destruct | Temporarily deploy with `.\deploy.ps1 -IdleMinutes 3` or `-MaxMinutes 5`, then change back to 30 / 120 |

---

## License and disclaimer

This project is released into the public domain under the [Unlicense](LICENSE): anyone may freely copy, modify, use, and distribute it, with no notice required.

Any AWS charges incurred by deploying this are the deployer's responsibility; when using a VPN, follow your local laws and the AWS Acceptable Use Policy.
