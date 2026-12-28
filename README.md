# aws-vpn：拋棄式個人 VPN（AWS＋WireGuard）

> **本文件給人閱讀**：從零說明整套架構與原理，並附在 AWS 主控台**一步一步手動建置**的 SOP（[第五章](#五從零建置-sop)），不需要任何事前背景。
>
> **要讓 AI 代理建置或維護**（Claude Code、Codex 等）：不必讀本文件，直接叫它讀 [AGENTS.md](AGENTS.md)，那一頁是寫給 AI 照著操作的。

需要 VPN 時，打開一個網頁、登入（Google 帳號或一組密碼，部署時二選一）、按「開機」，AWS 就在東京開一台小型虛擬機當你的 VPN 出口。約 70 秒後網頁給你一個設定檔，匯入 WireGuard 就能連線。用完按「關機」，整台虛擬機連同金鑰一起刪除。

- **沒開機時幾乎不花錢**：AWS 上留著的只有網路設定、程式、權限這些不收費的東西
- **開機時約每小時台幣 0.4 元**，加上流量費（約每 GB 台幣 3.6 元）
- **忘了關也沒關係**：沒在用 30 分鐘、或開機滿 2 小時，機器會自己刪掉
- **出口國家可以換**：本文以東京（`ap-northeast-1`）和預設值（閒置 30 分鐘、上限 2 小時）為例；想從美國、新加坡、歐洲等地出去，見第五章「[換區域、多區域](#換區域多區域換出口國家)」，也可以同時建好幾個國家

> 文中價格是 2026-12 從 AWS 官方價格 API 查到的東京區牌價，匯率以 1 美元 ≈ 32 台幣估算，實際以 AWS 帳單為準。

## 目錄

1. [這是什麼、為什麼這樣設計](#一這是什麼為什麼這樣設計)
2. [架構總覽](#二架構總覽)
3. [運作原理](#三運作原理)
4. [費用怎麼算](#四費用怎麼算)
5. [從零建置 SOP](#五從零建置-sop)
6. [日常使用](#六日常使用)
7. [驗證紀錄](#七驗證紀錄)
8. [維護與除錯](#八維護與除錯)

---

## 一、這是什麼、為什麼這樣設計

### 一般 VPN 的做法

VPN 的本質是：你的電腦和一台遠端伺服器之間建一條加密通道，你的網路流量全部從那台伺服器出去，所以網站看到的是那台伺服器的 IP，而不是你的。

常見做法有兩種：

| 做法 | 缺點 |
|---|---|
| 買商業 VPN | 按月付費；流量經過別人的伺服器，隱私要信任業者；IP 多人共用，常被網站擋或要求驗證 |
| 自己租一台雲端主機架 VPN | 主機 24 小時開著，不用也在付錢；長期開著的主機要自己更新、防入侵 |

### 這套的做法：要用才建、用完就丟

這套反過來：**平常 AWS 上根本沒有 VPN 主機。** 要用的時候才建一台全新的，用完整台刪掉。

- **省錢**：主機不存在就不收主機費、IP 費、磁碟費
- **安全**：每次都是全新主機、全新金鑰；主機刪掉，金鑰就作廢，沒有東西需要長期保管或更新
- **IP 不跟別人共用**：每次拿到一個全新的 AWS 公網 IP

要做到「按一下就建好、按一下就刪掉」，需要一個常駐的「開關」：這就是 Lambda（見下一節）。Lambda 不用時不收費，所以「開關」可以永遠放著。

---

## 二、架構總覽

![aws-vpn 架構圖](docs/architecture.png)

> 原始檔 [docs/architecture.drawio](docs/architecture.drawio) 可用 draw.io 開啟修改，改完重新匯出 PNG。

| 元件 | 一句話說明 | 常駐？ | 沒用時收費？ |
|---|---|---|---|
| **你的電腦** | 用瀏覽器開控制頁；用 WireGuard 用戶端連 VPN | — | — |
| **Google 登入**（可選） | 確認操作的人是你本人；不用 Google 時改用密碼 | — | 否 |
| **Lambda 控制端** | 控制頁本身＋開機、查狀態、關機、清理 | 是 | 否 |
| **啟動範本＋user data** | 「開一台 VPN 主機」的規格書與開機腳本 | 是 | 否 |
| **EC2 VPN 機器** | VPN 本體，用時才存在 | 否 | — |
| **S3** | 暫放這次開機產生的設定檔與 QR Code | 是（空的） | 否（空的不收費） |
| **EventBridge** | 每 10 分鐘叫 Lambda 檢查有沒有該刪沒刪的主機 | 是 | 否 |
| **VPC／子網路／Internet Gateway** | 主機所在的專用網路與對外出口 | 是 | 否 |
| **安全群組** | 主機的防火牆，只開 VPN 用的埠 | 是 | 否 |
| **IAM 角色** | 規定 Lambda、主機各自能做什麼 | 是 | 否 |
| **Systems Manager** | 需要時遠端進主機除錯（不用開 SSH） | — | 否 |
| **CloudFormation**（選用） | 用一份範本檔一次建出上面所有 AWS 資源；用主控台手動建置時沒有這一項 | 是 | 否 |

---

## 三、運作原理

### 1. 名詞速查

| 名詞 | 白話說明 |
|---|---|
| **EC2** | AWS 的虛擬機。這套用最小的 `t4g.nano`（ARM 處理器、0.5 GB 記憶體），跑 VPN 綽綽有餘 |
| **AMI（映像檔）** | 虛擬機的作業系統安裝檔。這套用 Ubuntu 24.04 官方映像檔 |
| **啟動範本（Launch Template）** | 「開一台機器」的完整規格書：機型、映像檔、網路、權限、開機腳本⋯⋯開機時只要說「照這份開」 |
| **user data** | 寫在啟動範本裡的開機腳本，機器第一次開機時自動以 root 執行 |
| **IMDS** | 每台 EC2 內建的資訊查詢服務（`169.254.169.254`），機器可以查自己的公網 IP、ID、所在區域。這套強制用較安全的 v2 版（要先拿 token） |
| **WireGuard** | 新一代 VPN 協定，Linux 核心內建，比 OpenVPN 設定簡單、速度快、手機省電 |
| **Lambda** | AWS 的「函式」服務：上傳一段程式，被呼叫時才執行，按執行次數計費，沒被呼叫就不收錢 |
| **Function URL** | 給 Lambda 一個固定的 HTTPS 網址，用瀏覽器打開就會執行這個 Lambda。控制頁就是這樣來的 |
| **S3** | AWS 的檔案儲存服務。檔案放在「bucket」裡 |
| **預簽名網址（presigned URL）** | 一個帶數位簽章、有到期時間的 S3 下載網址。bucket 是私有的，只有拿到這個網址的人能在期限內下載那一個檔案 |
| **EventBridge** | AWS 的排程與事件服務，這裡當成「每 10 分鐘鬧鐘」用 |
| **IAM 角色** | 權限設定。Lambda 和 EC2 各有一個角色，規定它們能呼叫哪些 AWS 功能 |
| **CloudFormation** | 把所有 AWS 資源寫在一份範本檔（`template.yaml`），一個指令建好、改好、刪光 |
| **OAuth／ID Token** | Google 登入的標準。登入後 Google 發一張「ID Token」，裡面寫著你的 email，並由 Google 簽章，別人偽造不了 |

### 2. 從按下「開機」到連上 VPN

```mermaid
sequenceDiagram
    autonumber
    participant U as 你的瀏覽器
    participant G as Google
    participant L as Lambda
    participant E as EC2
    participant S as S3
    U->>G: 登入（取得 ID Token）
    U->>L: 按「開機」（請求帶 ID Token）
    L->>G: 驗證 Token、比對允許的 email
    L->>E: 照啟動範本開一台主機
    L-->>U: 回「開機中」（頁面之後每 10 秒問一次狀態）
    E->>E: 執行開機腳本：裝 WireGuard、產生金鑰、啟動 VPN
    E->>S: 上傳 QR Code 與 client.conf
    U->>L: 問狀態
    L->>S: client.conf 在了嗎？
    L-->>U: 就緒：QR Code＋10 分鐘有效的下載連結
    U->>E: WireGuard 匯入設定檔、連線
```

各步驟說明：

1. **登入**：控制頁上的 Google 登入按鈕會向 Google 要一張 ID Token（密碼模式則是讀出書籤裡的密碼，見第 6 節）。上圖以 Google 模式為例
2. **按開機**：瀏覽器把「開機」指令連同 ID Token 送給 Lambda
3. **驗證**：Lambda 把 Token 送去 Google 驗證，確認是真的、是發給這個網站的、email 在允許清單裡
4. **開機**：Lambda 呼叫 EC2 的 `RunInstances`，指定「照啟動範本開」（詳見第 3 節）
5. **回應**：Lambda 不等主機開好，直接回「開機中」，頁面之後自己每 10 秒問一次
6. **主機自己設定**：主機開機後執行 user data 腳本，約 45 秒完成
7. **上傳設定檔**：主機把給你用的設定檔和 QR Code 上傳到 S3（詳見第 5 節）
8. **問狀態**：頁面每 10 秒問 Lambda
9. **檢查**：Lambda 去 S3 看這台主機的 `client.conf` 在不在，在就代表就緒
10. **給連結**：Lambda 產生 10 分鐘有效的下載連結，連同 QR Code 回給頁面
11. **連線**：你下載設定檔匯入 WireGuard，按啟用

### 3. EC2 怎麼開：啟動範本＋user data

開一台 EC2 要決定一堆東西（機型、作業系統、網路、防火牆、權限、開機要做什麼）。全部寫在**啟動範本**裡，Lambda 開機時只要說「照這份開」，不用每次重填。

| 啟動範本的設定 | 值 | 為什麼 |
|---|---|---|
| 機型 | `t4g.nano` | 最便宜的等級，跑一個 VPN 夠用 |
| 映像檔 | `resolve:ssm:/aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id` | 不寫死某一版映像檔 ID，而是寫「Canonical 官方發布的最新 Ubuntu 24.04」。每次開機自動拿最新版，不會越用越舊 |
| 關機行為 | `terminate`（關機＝銷毀） | 主機只要自己關機（不管是閒置、超時、失敗），AWS 就整台刪除，磁碟也一起刪 |
| IMDS | 強制 v2 | 防止透過主機上的漏洞偷查主機權限 |
| IAM 角色 | 只能上傳到這套的 S3、可被 Systems Manager 管理 | 主機被入侵也做不了別的事 |
| 安全群組 | 只開 UDP 51820 | 除了 WireGuard，外面什麼都連不進來，連 SSH 都沒開 |
| 標籤 | `aws-vpn=<這套的名稱>`（CloudFormation 部署＝stack 名稱；手動建置用 `wg`） | Lambda 用這個標籤找「這套開出來的主機」，也只准刪帶這個標籤的主機；同一區域部署兩套也不會互刪 |
| user data | 開機腳本（下表） | 主機開機後自己把 VPN 架好 |

**開機腳本（user data）依序做的事：**

| 步驟 | 做什麼 | 細節 |
|---|---|---|
| 1 | 設「失敗即自毀」 | 腳本任何一行出錯就 `shutdown -h now`，因為「關機＝銷毀」，不會留下半套主機在計費 |
| 2 | 排定上限關機 | `shutdown -h +120`：120 分鐘後無論如何關機 |
| 3 | 安裝套件 | 從 Ubuntu 官方套件庫裝 `wireguard-tools`、`iptables`、`qrencode`（產 QR Code）、`python3-boto3`（上傳 S3 用）。不用任何第三方安裝腳本 |
| 4 | 查自己的資訊 | 透過 IMDS 查公網 IP、主機 ID、區域。查不到公網 IP 就算失敗（設定檔沒有 IP 就連不上） |
| 5 | 產生金鑰 | 伺服器一組、用戶端一組，加一把預共用金鑰（PSK）。都在主機上當場產生 |
| 6 | 寫設定檔 | 伺服器用的 `wg0.conf`、給你用的 `client.conf`（見第 4 節） |
| 7 | 啟動 VPN | 開 IP 轉送、設 NAT、啟動 WireGuard |
| 8 | 裝閒置檢查 | 每分鐘檢查一次最後連線時間（見第 7 節） |
| 9 | 上傳 | 先傳 QR Code（`client.svg`），再傳 `client.conf` 到 S3 |

腳本刻意不開除錯輸出（`set -x`），避免金鑰被印進開機日誌。

### 4. WireGuard 原理與設定檔內容

WireGuard 用「公鑰／私鑰」配對：每一端各有一把私鑰（自己保管）和公鑰（給對方）。雙方都有對方的公鑰，才建得起通道，沒有帳號密碼。另外再加一把雙方共用的 PSK，多一層保護。

你下載到的 `client.conf` 長這樣（金鑰已遮蔽）：

```ini
[Interface]
PrivateKey = <你這端的私鑰>
Address = 10.66.66.2/32          # 你在 VPN 裡的位址
DNS = 1.1.1.1, 8.8.8.8           # 連上後用的 DNS
MTU = 1420                       # 封包大小，避免被切片

[Peer]
PublicKey = <主機的公鑰>
PresharedKey = <PSK>
Endpoint = 13.x.x.x:51820        # 主機這次的公網 IP
AllowedIPs = 0.0.0.0/0, ::/0     # 所有 IPv4、IPv6 流量都走 VPN
PersistentKeepalive = 25         # 每 25 秒送一個小封包保持連線
```

| 設定 | 為什麼這樣設 |
|---|---|
| `AllowedIPs = 0.0.0.0/0, ::/0` | 代表「全部流量都走 VPN」。只寫 IPv4 的話，有 IPv6 的網路（多數手機網路）會讓 IPv6 流量繞過 VPN、露出真實 IP。主機不轉送 IPv6，IPv6 封包進通道後被丟掉，網站和 App 會自動改用 IPv4 |
| `PersistentKeepalive = 25` | 讓家用路由器、公司防火牆不會因為一陣子沒流量就把通道切斷。副作用：只要通道開著，主機就認為你在用（見第 7 節） |
| `MTU = 1420` | VPN 封包外面多包一層，太大會被切片變慢。1420 是 WireGuard 的建議值 |

主機那端：開啟 IP 轉送，並用 NAT（`iptables MASQUERADE`）把從 VPN 進來的流量改成主機自己的 IP 送出去，所以網站看到的是這台主機的東京 IP。

### 5. 設定檔怎麼交到你手上：S3＋限時下載連結

**問題**：設定檔是在主機上產生的，裡面有你的私鑰。要怎麼安全地交給你？

**做法**：主機把檔案上傳到一個**私有**的 S3 bucket，控制頁再給你一個 **10 分鐘有效的下載連結**。

```mermaid
flowchart LR
    E[EC2 主機<br/>產生 client.conf] -- "上傳（只有上傳權限）" --> S[(S3 私有 bucket<br/>主機ID/client.conf<br/>主機ID/client.svg)]
    L[Lambda] -- "確認檔案在不在<br/>產生預簽名網址" --> S
    L -- "下載連結（10 分鐘有效）" --> U[你的瀏覽器]
    U -- "用連結直接下載" --> S
```

**為什麼這樣安全：**

| 機制 | 說明 |
|---|---|
| bucket 私有 | 封鎖所有公開存取。沒有簽章的請求一律拒絕 |
| 預簽名網址 | Lambda 用自己的權限對「這一個檔案、10 分鐘內有效」簽章，產生一個網址。網址本身就是通行證，過期就失效 |
| 只有 Lambda 能簽 | 而 Lambda 只在你通過驗證（Google 或密碼）後才簽 |
| 主機只能上傳 | 主機的權限只有「上傳到這個 bucket」，不能讀、不能刪 |
| 加密與 HTTPS | 檔案在 S3 加密儲存；bucket 政策拒絕任何非 HTTPS 的存取 |
| 不外洩網址 | 控制頁帶 `Referrer-Policy: no-referrer`，瀏覽器載入 QR 圖、下載檔案時不會把控制頁網址透露出去 |
| 不經過信箱 | 設定檔不寄信，不會留在郵件伺服器或收件匣裡 |

**檔案存多久：**

| 情況 | 檔案何時刪除 |
|---|---|
| 你按「關機」 | 立刻刪除（Lambda 銷毀主機的同時清空 bucket） |
| 主機自動銷毀（閒置、超時、失敗） | 由 S3 生命週期規則刪除：規則設「1 天後過期」，S3 每天批次處理一次，實際約 1～2 天內刪掉 |

自動銷毀時檔案多留 1～2 天沒有風險：裡面的金鑰對應的主機已經不存在，拿到也連不上任何東西。

**S3 費用怎麼算：** S3 依「存了多少 GB、存多久」和「請求次數」計費。

- 儲存：東京區 US$0.025／GB-月。每次開機只放兩個檔案，合計約 120 KB（0.00012 GB），就算放滿 2 天，費用約 US$0.0000002，等於 0
- 請求：每次開機約幾次上傳、幾十次查詢，每千次請求的費用不到 1 美分
- 空的 bucket 不收費

### 6. 控制頁與登入驗證（兩種模式擇一）

控制頁就是 Lambda 的 Function URL。Function URL 本身設成「不驗證」（任何人都能打開網頁），**驗證寫在程式裡**：

| 請求 | 誰能用 | 做什麼 |
|---|---|---|
| `GET`（打開網頁） | 任何人 | 只回傳網頁本身（登入按鈕或密碼框），不碰任何 AWS 資源 |
| `POST`（按按鈕） | 通過驗證的人 | 開機、查狀態、關機 |

驗證有兩種模式，部署時決定：

| | Google 登入 | 密碼 |
|---|---|---|
| 怎麼啟用 | 設定 Google 用戶端 ID（`GOOGLE_CLIENT_ID`） | 不設 Google 用戶端 ID，改設密碼（`ACCESS_KEY`） |
| 事前準備 | 要在 Google Cloud 建 OAuth 用戶端（多兩個步驟） | 不用 |
| 網址外洩 | 沒關係，沒有允許的 Google 帳號進不去 | 只外洩「不含 `#key=`」的網址沒關係；含密碼的網址等於鑰匙 |
| 誰能用 | 只有允許清單裡的 email | 知道密碼的人 |
| 適合 | 長期自用、想要最安全 | 試用、不想設定 Google |

#### 密碼模式的原理

1. 部署時設一組至少 16 碼的密碼（用部署腳本會自動產生）
2. 書籤存成 `控制頁網址/#key=密碼`。網址 `#` 後面的部分叫「片段」，**瀏覽器不會把它送到伺服器**，所以密碼不會出現在 AWS 的存取紀錄裡，也不會透過 Referer 外洩
3. 網頁用 JavaScript 讀出 `#key=` 的密碼，每次按按鈕時放在請求的 `Authorization` 標頭送給 Lambda
4. Lambda 用固定時間比對（防止用回應時間猜密碼）確認密碼一致
5. 網址沒帶 `#key=` 時，頁面顯示密碼輸入框
6. 密碼錯誤回 401，頁面顯示「密碼錯誤」

密碼存在 Lambda 的環境變數裡，能登入你 AWS 主控台的人看得到；換密碼就是改這個環境變數（部署腳本：`.\deploy.ps1 -RotateKey`）。

#### Google 登入的原理

1. 網頁載入 Google 官方的登入元件，你點登入，Google 確認你的身分後發一張 **ID Token** 給網頁
2. ID Token 裡寫著你的 email、是發給哪個網站（OAuth 用戶端 ID）、何時過期（約 1 小時），並且有 Google 的數位簽章
3. 網頁每次按按鈕，都把 ID Token 放在請求的 `Authorization` 標頭送給 Lambda
4. Lambda 把 Token 送到 Google 的驗證服務（`oauth2.googleapis.com/tokeninfo`），Google 回覆 Token 內容並保證是真的
   - 另一種做法是用 Google 公開的金鑰，在 Lambda 裡自己驗 Token 的簽章，不必每次問 Google。Google 建議正式產品用這種做法，因為 tokeninfo 每次多一趟網路往返，而且有呼叫次數限制
   - 這裡選 tokeninfo，是因為只需要 Python 內建功能，Lambda 程式維持單一檔案，主控台手動建置可以直接貼上；個人使用的呼叫次數遠低於限制
5. Lambda 檢查三件事：
   - `aud`（發給誰）等於這套的用戶端 ID：防止拿別的網站的 Token 來用
   - `email_verified` 為真
   - email 在允許清單（部署時的 `AllowedEmails` 參數）

| 結果 | 回應 | 頁面顯示 |
|---|---|---|
| 沒帶 Token、Token 假的或過期 | 401 | 請重新登入 |
| Token 是真的，但 email 不在清單 | 403 | 此帳號（xxx）沒有權限 |
| 通過 | 200 | 執行動作 |

**為什麼網址外洩也沒關係**：網址只會打開一個登入頁。沒有允許的 Google 帳號，什麼都做不了。

**Google 那邊要做的設定**：建一個 OAuth 用戶端（類型「網頁應用程式」），並把控制頁網址加進「已授權的 JavaScript 來源」。Google 只允許列在這裡的網站使用這個用戶端的登入元件（見第五章步驟 1、10）。

### 7. 自動銷毀：四道保險

主機設定成「關機＝銷毀」，所以下面任何一道觸發關機，主機就整台刪掉。

```mermaid
flowchart TD
    B([主機開機]) --> U{開機腳本<br/>每一步都成功？}
    U -- 否 --> X[立刻關機＝銷毀]
    U -- 是 --> R[就緒，排定上限關機]
    R --> M{每分鐘檢查}
    M --> T{開機滿 120 分鐘？}
    T -- 是 --> X
    T -- 否 --> H{WireGuard 最後握手<br/>超過 30 分鐘？}
    H -- 是（通道關了） --> X
    H -- 否（通道開著） --> M
    L([EventBridge 每 10 分鐘<br/>或有人按按鈕]) --> C{超過上限 5 分鐘還在？<br/>或開機 10 分鐘還沒就緒？}
    C -- 是 --> K[Lambda 直接刪除主機]
    C -- 否 --> N[不動作]
    P([你按「關機」]) --> D[刪除主機＋清空 S3]
```

| 保險 | 誰執行 | 條件 | 防的是什麼 |
|---|---|---|---|
| ① 閒置銷毀 | 主機自己，每分鐘檢查 | WireGuard 最後一次握手超過 30 分鐘 | 用完忘了按關機 |
| ② 上限銷毀 | 主機自己，開機時排程 | 開機滿 120 分鐘，**不管有沒有在用** | 通道一直開著忘了關 |
| ③ 開機失敗自毀 | 主機自己 | 開機腳本任一步出錯 | 半套主機卡著計費 |
| ④ 外部檢查 | Lambda（EventBridge 每 10 分鐘＋每次按按鈕） | 超過上限 5 分鐘還在跑，或開機 10 分鐘還沒就緒 | 主機被 AWS 重開導致排程消失、開機腳本卡死 |

**「閒置」怎麼判斷**：WireGuard 用戶端在通道開著時，每 25 秒會送保持連線的封包，所以只要通道開著，主機就會一直看到握手，認定你在用。**「閒置」＝ 你在 WireGuard 按了停用（或電腦關機、斷網）之後 30 分鐘。** 如果你一直沒停用，就靠第 ② 道的 120 分鐘上限。

**為什麼要第 ④ 道**：①②③ 都在主機裡面執行。萬一主機被 AWS 維護重開，排好的關機排程會消失；萬一開機腳本卡住，閒置檢查還沒裝上。這時只能靠外部的 Lambda 定時看一眼，把不該在的主機刪掉。

### 8. 安全設計總覽

| 項目 | 做法 |
|---|---|
| 誰能操作 | Google 登入＋email 允許清單；或密碼（放在網址 `#` 片段，不送到伺服器紀錄） |
| 誤觸 | 打開網頁不會做任何事，開關機都要按按鈕（POST） |
| 金鑰 | 每次開機在主機上產生；伺服器私鑰不離開主機；不進日誌；主機刪除即作廢 |
| 設定檔傳遞 | 私有 S3＋加密＋只收 HTTPS＋10 分鐘預簽名網址＋不寄信 |
| 對外開放 | 只開 UDP 51820；不開 SSH，要進主機用 Systems Manager |
| IPv6 | 全部導進通道，不會繞過 VPN |
| Lambda 權限 | 只能用這份啟動範本開機、只能刪帶 `aws-vpn` 標籤（值為這套的名稱）的主機、只能讀寫這套的 S3 |
| 主機權限 | 只能上傳到這套的 S3 |
| 最壞情況 | Google 帳號被盜（或密碼外洩），對方能開關這台 VPN、用你的流量；碰不到 AWS 帳號裡其他任何東西 |

#### 控制頁被大量請求的風險

控制頁網址不設門檻，驗證寫在 Lambda 程式裡，所以**沒登入的請求也會叫起 Lambda 一次**（判斷後回 401），照次數計費。

- **費用**：每 100 萬次約 US$0.2，加上很少的執行時間與日誌費；每月前 100 萬次免費。有人寫程式整天不停送請求時，會受帳號的 Lambda 同時執行上限（新帳號通常是 10）限制，最壞約每天 US$2～3，持續到對方停手或你處理為止。被灌的期間，同帳號的其他 Lambda 也可能搶不到執行名額
- **猜不到**：網址中間是 32 個隨機字元（約 6×10⁴⁹ 種組合）；AWS 用的是共用的萬用憑證（`*.lambda-url.<區域>.on.aws`），你的網址不會出現在任何公開的憑證紀錄裡。對方只能從外流拿到網址
- **預防外流**：不要把控制頁網址貼到公開的地方，截圖時遮住網址列；頁面已設定不把網址透過 Referer 帶給其他網站
- **提早發現**：到「Billing and Cost Management」→「Budgets」建一個每月費用警示（例如超過 US$5 寄信），任何異常費用都會通知你
- **出事時先止血**：Lambda →「Configuration」→「Function URL」→「Edit」→ Auth type 改成 **AWS_IAM** → Save。控制頁立刻打不開，請求在叫起 Lambda 之前就被擋掉，不再計費
- **換新網址**：
  - 主控台手動建置：同一個畫面「Delete」刪掉 Function URL，再照步驟 9 重新建立。新網址是另一串隨機字元，舊網址從此失效。接著更新書籤；Google 模式要把新網址加進 OAuth 用戶端的 JavaScript 來源（步驟 10）
  - CloudFormation 部署：刪除整個 stack 後用 `deploy.ps1` 重建（約 5 分鐘），書籤檔會寫入新網址；密碼模式會一起產生新密碼。Google 模式一樣要更新 JavaScript 來源

---

## 四、費用怎麼算

AWS 依用量計費。以下是東京區（ap-northeast-1）2026-12 的官方牌價。

### 開機期間才收的費用

| 項目 | 單價 | 每小時 |
|---|---|---|
| EC2 t4g.nano | US$0.0054／小時 | US$0.0054 |
| 公網 IPv4 位址 | US$0.005／小時 | US$0.0050 |
| 根磁碟 gp3 8 GB | US$0.096／GB-月 | US$0.0011 |
| **合計** | | **約 US$0.0115 ≈ 台幣 0.37 元** |

### 依流量收的費用

| 項目 | 單價 |
|---|---|
| 從 AWS 流向網際網路 | US$0.114／GB ≈ 台幣 3.6 元／GB（每月前 100 GB 有 AWS 全球免費額度） |
| 流進 AWS | 免費 |

VPN 流量是「進主機一次、出主機一次」，**收費的是主機送出去的量**：你下載 1 GB 的東西，主機要把這 1 GB 送給你，就算 1 GB 的對外流量。

### 沒開機時

| 項目 | 費用 |
|---|---|
| Lambda、Function URL | 每月前 100 萬次呼叫免費；EventBridge 每 10 分鐘叫一次，一個月約 4,300 次，遠低於免費額度 |
| EventBridge 排程規則 | 不另收費 |
| VPC、子網路、Internet Gateway、安全群組、啟動範本、IAM、CloudFormation | 免費 |
| S3 | 空的不收費；有檔案時見第三章第 5 節，約等於 0 |
| CloudWatch 日誌 | Lambda 日誌每月幾 MB，保留 30 天，在免費額度內 |

### 試算

| 使用情境 | 估計費用 |
|---|---|
| 一個月都沒用 | 約 0 |
| 用 1 小時，下載 1 GB | 主機 0.37 元＋流量（若超過免費額度）3.6 元 ≈ 台幣 4 元 |
| 忘了關，通道也沒停用 | 最多 2 小時就自毀：主機約 0.75 元 |

---

## 五、從零建置 SOP

這一章一步一步教你在 **AWS 主控台**（網頁）上把整套點出來，不需要寫程式，也不需要安裝 AWS CLI。全程約 40～60 分鐘。要貼上的程式碼和權限設定都在本 repo 的 `lambda/`、`manual/` 資料夾，直接複製貼上即可。

已經懂原理、想一個指令建好的，可以跳到最後的「[捷徑：用 CloudFormation 一鍵部署](#捷徑用-cloudformation-一鍵部署)」。要讓 AI 代理直接幫你建好，叫它讀 [AGENTS.md](AGENTS.md)。

```mermaid
flowchart TD
    S0[0. 事前準備<br/>決定驗證模式] --> S1[1. Google OAuth 用戶端<br/>（只有 Google 模式）]
    S1 --> S2[2. VPC 網路]
    S2 --> S3[3. 安全群組]
    S3 --> S4[4. S3 bucket]
    S4 --> S5[5. EC2 用的 IAM 角色]
    S5 --> S6[6. 啟動範本＋開機腳本]
    S6 --> S7[7. Lambda 用的 IAM 角色]
    S7 --> S8[8. Lambda 函式]
    S8 --> S9[9. Function URL]
    S9 --> S10[10. Google 加控制頁網址<br/>（只有 Google 模式）]
    S10 --> S11[11. EventBridge 定時清理]
    S11 --> S12[12. 測試]
    S12 --> S13[13. 加書籤]
```

### 建置時要記下來的值

做的過程中會產生一些 ID，後面步驟要用。建議開一個記事本邊做邊填：

| 項目 | 在哪一步產生 | 範例格式 |
|---|---|---|
| AWS 帳號 ID | 主控台右上角帳號選單 | `123456789012`（12 位數字） |
| 區域代碼 | 主控台右上角區域選單 | `ap-northeast-1`（東京） |
| Google 用戶端 ID（Google 模式） | 步驟 1 | `數字-亂碼.apps.googleusercontent.com` |
| 控制頁密碼（密碼模式） | 步驟 0 自己產生 | 至少 16 碼英數字 |
| 子網路 A、B 的 ID | 步驟 2 | `subnet-0abc...` |
| bucket 名稱 | 步驟 4 | `aws-vpn-config-<隨機字串>` |
| 啟動範本 ID | 步驟 6 | `lt-0abc...` |
| 控制頁網址（Function URL） | 步驟 9 | `https://xxxx.lambda-url.ap-northeast-1.on.aws` |

### 步驟 0：事前準備

1. **AWS 帳號**：已綁信用卡。登入 [AWS 主控台](https://console.aws.amazon.com/)
2. **切換區域**：主控台右上角的區域選單選「Asia Pacific (Tokyo) ap-northeast-1」。**之後每一步都要在同一個區域做**（IAM 除外，IAM 不分區域）。想要別國出口，就全程改選那個區域；全部區域的代碼與注意事項見本章後面的「換區域、多區域」
3. **WireGuard 用戶端**：到 [wireguard.com/install](https://www.wireguard.com/install/) 下載安裝（Windows、macOS、iOS、Android 都有）
4. **決定控制頁的驗證方式**（差別見第三章第 6 節）：
   - **Google 登入**：較安全，要多做步驟 1 和 10，需要一個 Gmail
   - **密碼**：較簡單，跳過步驟 1 和 10。現在先產生一組**至少 16 碼的英數字**密碼記下來（可用密碼管理器產生，只用英文字母、數字、`-`、`_`）

### 步驟 1：建 Google OAuth 用戶端（只有 Google 模式）

**目的**：讓控制頁能用「Google 登入」確認你是誰。**選密碼模式的直接跳到步驟 2。**

1. 開 [Google Cloud Console](https://console.cloud.google.com/)，左上角專案選單 →「新增專案」，名稱填 `aws-vpn` → 建立，並切換到這個專案
2. 左側選單（☰）→「Google Auth Platform」→「開始使用」：
   - 應用程式資訊：名稱 `aws-vpn`，使用者支援 email 選自己
   - 目標對象：**外部**
   - 聯絡資訊：填自己的 email
   - 勾選同意政策 → 建立
3. 左側「目標對象」→「測試使用者」→「新增使用者」→ 填你要用來登入的 Gmail → 儲存
   （應用程式在「測試」狀態時，只有這裡列的帳號能登入，正好當成第一道門檻）
4. 左側「用戶端」→「建立用戶端」：
   - 應用程式類型：**網頁應用程式**
   - 名稱：`aws-vpn`
   - 已授權的 JavaScript 來源：**先空著**（步驟 10 再回來加）
   - 建立
5. 複製「**用戶端 ID**」記下來。用戶端密鑰用不到，不用管

> 用戶端 ID 不是機密，它本來就會出現在網頁原始碼裡。這套只用 Google 登入確認身分（openid、email），不用送 Google 審核。

### 步驟 2：建 VPC 網路

**目的**：給 VPN 主機一個專用網路，有兩個能直接上網的子網路（兩個可用區，一區沒容量時用另一區）。

1. AWS 主控台搜尋「**VPC**」→ 左側「Your VPCs」→ 右上「**Create VPC**」
2. 設定：

   | 欄位 | 值 |
   |---|---|
   | Resources to create | **VPC and more**（一次建好 VPC、子網路、路由、Internet Gateway） |
   | Name tag auto-generation | 勾選，填 `aws-vpn` |
   | IPv4 CIDR block | `10.200.0.0/16` |
   | IPv6 CIDR block | No IPv6 CIDR block |
   | Number of Availability Zones (AZs) | **2** |
   | Number of public subnets | **2** |
   | Number of private subnets | **0** |
   | NAT gateways | **None**（NAT Gateway 很貴，這套用不到） |
   | VPC endpoints | **None** |

3. 右下「**Create VPC**」，等全部打勾 →「View VPC」
4. **開啟自動配發公網 IP**：左側「**Subnets**」→ 找到名稱含 `aws-vpn` 且有 `public` 的兩個子網路，**每一個**都做：
   - 勾選 → 右上「Actions」→「**Edit subnet settings**」
   - 勾選「**Enable auto-assign public IPv4 address**」→ Save
5. 記下兩個子網路的 **Subnet ID**（`subnet-...`）

> 為什麼要自動配發公網 IP：VPN 主機一定要有公網 IP，你的 WireGuard 才連得到它，它也才能把流量送上網路。

### 步驟 3：建安全群組（主機的防火牆）

**目的**：只允許 WireGuard 的連線進來，其他一律擋掉（連 SSH 都不開）。

1. 主控台搜尋「**EC2**」→ 左側「Network & Security」→「**Security Groups**」→「**Create security group**」
2. 設定：

   | 欄位 | 值 |
   |---|---|
   | Security group name | `aws-vpn-wg` |
   | Description | `WireGuard only` |
   | VPC | 選步驟 2 建的 `aws-vpn-vpc` |
   | Inbound rules | Add rule → Type **Custom UDP**、Port range **51820**、Source **Anywhere-IPv4**（`0.0.0.0/0`） |
   | Outbound rules | 保持預設（允許全部，主機要能上網） |

3. 「**Create security group**」

### 步驟 4：建 S3 bucket（暫放設定檔）

**目的**：主機產生的設定檔先放這裡，控制頁再產生限時下載連結給你。

1. 主控台搜尋「**S3**」→「**Create bucket**」
2. 設定：

   | 欄位 | 值 |
   |---|---|
   | Bucket type | General purpose |
   | Bucket name | `aws-vpn-config-` 加一串隨機小寫英數字（全球不可重複，例如 `aws-vpn-config-` 後面接 5～8 個隨機小寫英數字） |
   | Object Ownership | ACLs disabled（預設） |
   | Block all public access | **勾選**（預設） |
   | Bucket Versioning | Disable（預設） |
   | Default encryption | SSE-S3（預設） |

3. 「**Create bucket**」，記下 **bucket 名稱**
4. **設定 1 天後自動刪除**：點進 bucket →「**Management**」分頁 →「**Create lifecycle rule**」
   - Lifecycle rule name：`expire-configs`
   - Choose a rule scope：**Apply to all objects in the bucket**，並勾選下方的確認框
   - Lifecycle rule actions：勾選「**Expire current versions of objects**」
   - Days after object creation：**1**
   - 「Create rule」
5. **只允許 HTTPS 存取**：bucket →「**Permissions**」分頁 →「Bucket policy」→「**Edit**」→ 貼上 [`manual/bucket-policy.json`](manual/bucket-policy.json) 的內容，把 `<你的 bucket 名稱>` 換成實際名稱 →「Save changes」

### 步驟 5：建 EC2 用的 IAM 角色

**目的**：給 VPN 主機最小權限：只能把設定檔上傳到你的 bucket，以及讓你需要時能用 Systems Manager 遠端進去除錯。

1. 主控台搜尋「**IAM**」→ 左側「**Roles**」→「**Create role**」
2. Trusted entity type：**AWS service**；Use case：**EC2** → Next
3. Permissions：搜尋並勾選 **`AmazonSSMManagedInstanceCore`** → Next
4. Role name：`aws-vpn-ec2-role` →「**Create role**」
5. 點進剛建的角色 →「**Add permissions**」→「**Create inline policy**」→ 切到「**JSON**」
6. 貼上 [`manual/ec2-role-policy.json`](manual/ec2-role-policy.json) 的內容，把 `<你的 bucket 名稱>` 換掉 → Next
7. Policy name：`put-config` →「**Create policy**」

### 步驟 6：建啟動範本＋開機腳本

**目的**：寫好「開一台 VPN 主機」的規格書。之後 Lambda 只要說「照這份開」。

1. 先準備開機腳本：打開 [`manual/user-data.sh`](manual/user-data.sh)，把開頭的 `BUCKET="<你的 S3 bucket 名稱>"` 改成步驟 4 的 bucket 名稱。其他三個設定（120 分鐘上限、30 分鐘閒置、51820 埠）可先用預設
2. EC2 主控台 → 左側「Instances」→「**Launch Templates**」→「**Create launch template**」
3. 設定：

   | 區塊 | 欄位 | 值 |
   |---|---|---|
   | 名稱 | Launch template name | `aws-vpn-wg` |
   | Application and OS Images | 映像檔 | Quick Start →「**Ubuntu**」→「Ubuntu Server 24.04 LTS」，Architecture 選 **64-bit (Arm)** |
   | Instance type | | **t4g.nano** |
   | Key pair | | **Don't include in launch template**（不用 SSH） |
   | Network settings | Subnet | **Don't include in launch template**（Lambda 開機時會指定） |
   | | Firewall (security groups) | Select existing → **aws-vpn-wg** |
   | Storage | | 保持預設（8 GiB gp3） |
   | Resource tags | 第 1 個 | Key `aws-vpn`、Value `wg`、Resource types 勾 **Instances** 和 **Volumes** |
   | | 第 2 個 | Key `Name`、Value `aws-vpn-wg`、Resource types 勾 **Instances** |
   | Advanced details | IAM instance profile | **aws-vpn-ec2-role** |
   | | Shutdown behavior | **Terminate**（關機＝銷毀，最重要的一項） |
   | | Metadata accessible | Enabled |
   | | Metadata version | **V2 only (token required)** |
   | | User data | 貼上第 1 點改好的整份 `user-data.sh` |

4. 「**Create launch template**」，記下 **Launch template ID**（`lt-...`）

> **標籤 `aws-vpn=wg` 一定要加**：Lambda 靠這個標籤找主機，權限也只准刪帶這個標籤的主機。
>
> **bucket 名稱一定要改**：沒改的話，主機開機後會立刻停止並自我銷毀（開機日誌寫「BUCKET 沒有設定」）。
>
> **映像檔會變舊**：這裡選的是「當下」的 Ubuntu 版本，之後新版出來不會自動換。偶爾到啟動範本「Actions → Modify template (Create new version)」重選最新的 Ubuntu 24.04 即可（Lambda 一律用最新版本的範本）。

### 步驟 7：建 Lambda 用的 IAM 角色

**目的**：規定控制端只能做這套需要的事：用這份啟動範本開機、查主機、刪帶標籤的主機、讀寫設定檔。

1. IAM →「Roles」→「**Create role**」
2. Trusted entity type：**AWS service**；Use case：**Lambda** → Next
3. Permissions：搜尋並勾選 **`AWSLambdaBasicExecutionRole`**（寫日誌用）→ Next
4. Role name：`aws-vpn-lambda-role` →「Create role」
5. 點進角色 →「Add permissions」→「Create inline policy」→「JSON」
6. 貼上 [`manual/lambda-role-policy.json`](manual/lambda-role-policy.json)，把下列佔位文字全部換掉（可用記事本的「取代全部」）：

   | 佔位文字 | 換成 |
   |---|---|
   | `<區域>` | `ap-northeast-1` |
   | `<帳號 ID>` | 你的 12 位數帳號 ID |
   | `<啟動範本 ID>` | 步驟 6 的 `lt-...` |
   | `<你的 bucket 名稱>` | 步驟 4 的 bucket 名稱 |
   | `<EC2 角色名稱>` | 步驟 5 的角色名稱 `aws-vpn-ec2-role` |

7. Next → Policy name：`control-vpn` →「Create policy」

### 步驟 8：建 Lambda 函式（控制端）

**目的**：放控制頁和開關機的程式。

1. 主控台搜尋「**Lambda**」→「**Create function**」
2. 設定：

   | 欄位 | 值 |
   |---|---|
   | | **Author from scratch** |
   | Function name | `aws-vpn-controller` |
   | Runtime | **Python 3.13** |
   | Architecture | **arm64** |
   | Permissions → Change default execution role | **Use an existing role** → `aws-vpn-lambda-role` |

3. 「**Create function**」
4. **貼程式**：「Code」分頁，打開 `lambda_function.py`，全部刪掉，貼上 [`lambda/index.py`](lambda/index.py) 的完整內容 →「**Deploy**」
5. **改進入點**：「Code」分頁往下 →「Runtime settings」→「Edit」→ Handler 改成 **`lambda_function.handler`** → Save
6. **改逾時**：「Configuration」分頁 →「General configuration」→「Edit」→ Timeout 改成 **15 sec** → Save
7. **設環境變數**：「Configuration」→「Environment variables」→「Edit」→ 逐一「Add environment variable」：

   | Key | Value |
   |---|---|
   | `GOOGLE_CLIENT_ID` | **Google 模式**：步驟 1 的用戶端 ID。密碼模式**不要加這個變數** |
   | `ALLOWED_EMAILS` | **Google 模式**：允許登入的 Gmail，多個用逗號分隔 |
   | `ACCESS_KEY` | **密碼模式**：步驟 0 產生的密碼 |
   | `LAUNCH_TEMPLATE_ID` | 步驟 6 的 `lt-...` |
   | `SUBNET_IDS` | 步驟 2 的兩個子網路 ID，用逗號分隔（`subnet-aaa,subnet-bbb`） |
   | `CONFIG_BUCKET` | 步驟 4 的 bucket 名稱 |
   | `MAX_MINUTES` | `120`（要和開機腳本一致） |
   | `IDLE_MINUTES` | `30`（要和開機腳本一致） |

   → Save

### 步驟 9：建 Function URL（控制頁網址）

1. 同一個 Lambda →「Configuration」→「**Function URL**」→「**Create function URL**」
2. Auth type：**NONE**（任何人都能打開網頁；真正的驗證在程式裡做）
3. Save，複製畫面上的 **Function URL** 記下來

> 主控台會自動加上「允許透過網址呼叫」的權限，不用另外設定。

### 步驟 10：回 Google 加控制頁網址（只有 Google 模式）

選密碼模式的跳過這步。

1. 回 Google Cloud Console →「Google Auth Platform」→「用戶端」→ 點步驟 1 的 `aws-vpn`
2. 「已授權的 JavaScript 來源」→「新增 URI」→ 貼上 Function URL，**刪掉結尾的 `/`** → 儲存
3. 等幾分鐘生效（太快測試，登入會出現「來源未授權」）

### 步驟 11：設定 EventBridge 定時清理

**目的**：每 10 分鐘叫 Lambda 檢查一次，把超時或卡住的主機刪掉（第三章第 7 節的第 ④ 道保險）。

1. 主控台搜尋「**Amazon EventBridge**」→ 左側「Scheduler」→「**Schedules**」→「**Create schedule**」
2. 設定：

   | 欄位 | 值 |
   |---|---|
   | Schedule name | `aws-vpn-sweep` |
   | Occurrence | **Recurring schedule** |
   | Schedule type | **Rate-based schedule**：`10` **minutes** |
   | Flexible time window | **Off** |

3. Next → Target：**AWS Lambda — Invoke** → Lambda function 選 `aws-vpn-controller` → Payload 填 `{}` → Next
4. Permissions：**Create new role for this schedule** → Next →「**Create schedule**」

（選用）Lambda 被呼叫過一次後，到 **CloudWatch** →「Log groups」→ `/aws/lambda/aws-vpn-controller` →「Actions → Edit retention setting」→ **1 month**，避免日誌無限累積。

### 步驟 12：測試

1. 瀏覽器開 Function URL：
   - Google 模式：按「使用 Google 帳戶登入」
   - 密碼模式：在 Function URL 後面直接接上 `#key=你的密碼`，例如 `https://xxxx.lambda-url.ap-northeast-1.on.aws/#key=你的密碼`（Function URL 結尾本來就有 `/`，不要再多加一個）；也可以只開 Function URL，再在密碼框輸入

   → 應顯示「目前沒有 VPN 機器」
2. 按「**開機**」→ 顯示「開機中…」，約 70 秒後出現 QR Code 與「下載設定檔」
3. 下載設定檔 → WireGuard「從檔案匯入通道」→ 啟用
4. 開 https://checkip.amazonaws.com → 應顯示一個 AWS 的 IP（不是你家的 IP）
5. WireGuard 按「停用」→ 控制頁按「**關機**」→ 應顯示「已關機」
6. EC2 主控台「Instances」→ 那台主機的狀態應變成 **Terminated**

測試沒過，看第八章的除錯表。

### 步驟 13：加書籤

把控制頁加進瀏覽器書籤，以後就從這裡開關。完成！

- Google 模式：書籤存 Function URL
- 密碼模式：書籤存步驟 12 那個帶 `#key=你的密碼` 的網址，點了直接進入；這個書籤等於鑰匙，不要分享。不想把密碼存在書籤裡，就只存 Function URL，每次在密碼框輸入

### 之後要改設定

| 要改 | 改哪裡 |
|---|---|
| 上限時間、閒置時間 | **兩處都要改**：Lambda 環境變數 `MAX_MINUTES`／`IDLE_MINUTES`，以及啟動範本的開機腳本（啟動範本「Actions → Modify template (Create new version)」改 User data） |
| 允許登入的帳號（Google 模式） | Lambda 環境變數 `ALLOWED_EMAILS`；若 Google 應用程式還在「測試」狀態，也要加到 Google 的測試使用者 |
| 換密碼（密碼模式） | Lambda 環境變數 `ACCESS_KEY`，並更新書籤 |
| 換驗證模式 | Google → 密碼：刪掉 `GOOGLE_CLIENT_ID`、加 `ACCESS_KEY`；密碼 → Google：做步驟 1、10，加 `GOOGLE_CLIENT_ID`、`ALLOWED_EMAILS` |
| 更新 Ubuntu 映像檔 | 啟動範本建立新版本，重選最新的 Ubuntu 24.04 |
| 換出口國家 | 見下一節「換區域、多區域」 |

### 全部移除

依序刪除（順序反過來會因為相依關係刪不掉）：

1. 控制頁按「關機」，確認 EC2 沒有主機在跑
2. EventBridge Scheduler：刪除 `aws-vpn-sweep`
3. Lambda：刪除 `aws-vpn-controller`（Function URL 一起刪）；CloudWatch →「Log groups」→ 刪除 `/aws/lambda/aws-vpn-controller`（Lambda 刪掉後日誌群組不會跟著刪）
4. S3：先「Empty」清空 bucket，再「Delete」
5. EC2：刪除啟動範本 `aws-vpn-wg`
6. IAM：刪除角色 `aws-vpn-lambda-role`、`aws-vpn-ec2-role`，以及 Scheduler 自動建的那個角色
7. VPC：刪除 `aws-vpn-vpc`（子網路、Internet Gateway、路由表、安全群組會一起刪）
8. Google Cloud Console：刪除 `aws-vpn` 專案（或只刪 JavaScript 來源）

### 換區域、多區域（換出口國家）

**原理**：VPN 的出口 IP 在哪個國家，取決於主機開在哪個 AWS 區域。整套東西（VPC、主機、Lambda、S3）都綁在同一個區域，所以：

- **換國家＝在另一個區域再建一套**，原本那套可以留著或刪掉
- **可以同時有好幾套**，每套各自一個控制頁網址，想從哪國出去就開哪個書籤；控制頁上會顯示「出口區域」
- 沒開機時每一套都不收費，多建幾套不會多花錢

**為什麼每個區域都要整套重建**：AWS 的資源大多是「區域級」的，建在東京就只存在東京，美國那邊看不到也用不到。這套用到的資源只有 IAM 是全域的：

| 資源 | 範圍 | 換區域時 |
|---|---|---|
| EC2 主機、啟動範本（含開機腳本） | 區域 | 重建 |
| VPC、子網路、Internet Gateway、安全群組 | 區域 | 重建 |
| Lambda、Function URL | 區域 | 重建（每區一個控制頁網址） |
| S3 bucket | 區域（名稱全球唯一，資料存在建立時選的區域） | 重建 |
| EventBridge 排程 | 區域 | 重建 |
| IAM 角色 | **全域** | 技術上可共用，但權限 JSON 裡寫了區域、bucket、啟動範本 ID，建議每區另建一組 |
| Google OAuth 用戶端（Google 模式） | Google 那邊，與 AWS 區域無關 | 共用同一個，把新控制頁網址加進「已授權的 JavaScript 來源」 |

每區完整一套的好處是彼此獨立：某一區出問題、或要刪掉某一國，都不影響其他區。

**同時建了多個區域，怎麼切換：**

1. WireGuard 按「停用」目前的通道（例如 `aws-vpn-ap-northeast-1`）
2. 開另一國的控制頁書籤 → 按「開機」→ 下載 `aws-vpn-<該區域>.conf` → 匯入 → 啟用
3. 原本那國不用了，回它的控制頁按「關機」（忘了也會在通道關閉 30 分鐘後自動銷毀）

- **同一時間只會用一個國家**：每條通道都把全部流量導進去，WireGuard 啟用一條全流量通道時會自動停用另一條
- **兩邊都開著就兩邊都計費**，不用的那一國記得關

**AWS 全部區域**（2026-12 用 AWS API 查詢；「區域代碼」欄可直接複製）：

| 地點 | AWS 名稱 | 區域代碼 | 要先啟用？ | 有 t4g.nano 的可用區數 |
|---|---|---|---|---|
| 日本東京 | Asia Pacific (Tokyo) | `ap-northeast-1` | 否 | 3 |
| 日本大阪 | Asia Pacific (Osaka) | `ap-northeast-3` | 否 | 3 |
| 韓國首爾 | Asia Pacific (Seoul) | `ap-northeast-2` | 否 | 4 |
| 台灣台北 | Asia Pacific (Taipei) | `ap-east-2` | **是** | 3 |
| 香港 | Asia Pacific (Hong Kong) | `ap-east-1` | **是** | 3 |
| 新加坡 | Asia Pacific (Singapore) | `ap-southeast-1` | 否 | 3 |
| 印尼雅加達 | Asia Pacific (Jakarta) | `ap-southeast-3` | **是** | 3 |
| 馬來西亞 | Asia Pacific (Malaysia) | `ap-southeast-5` | **是** | 未查 |
| 泰國 | Asia Pacific (Thailand) | `ap-southeast-7` | **是** | 未查 |
| 印度孟買 | Asia Pacific (Mumbai) | `ap-south-1` | 否 | 3 |
| 印度海德拉巴 | Asia Pacific (Hyderabad) | `ap-south-2` | **是** | 3 |
| 澳洲雪梨 | Asia Pacific (Sydney) | `ap-southeast-2` | 否 | 3 |
| 澳洲墨爾本 | Asia Pacific (Melbourne) | `ap-southeast-4` | **是** | 3 |
| 紐西蘭 | Asia Pacific (New Zealand) | `ap-southeast-6` | **是** | 未查 |
| 美國維吉尼亞北部 | US East (N. Virginia) | `us-east-1` | 否 | 5 |
| 美國俄亥俄 | US East (Ohio) | `us-east-2` | 否 | 3 |
| 美國加州北部 | US West (N. California) | `us-west-1` | 否 | 2 |
| 美國奧勒岡 | US West (Oregon) | `us-west-2` | 否 | 4 |
| 加拿大中部 | Canada (Central) | `ca-central-1` | 否 | 3 |
| 加拿大卡加利 | Canada West (Calgary) | `ca-west-1` | **是** | 未查 |
| 墨西哥 | Mexico (Central) | `mx-central-1` | **是** | 未查 |
| 巴西聖保羅 | South America (Sao Paulo) | `sa-east-1` | 否 | 3 |
| 智利 | South America (Chile) | `sa-west-1` | **是** | 未查 |
| 愛爾蘭 | Europe (Ireland) | `eu-west-1` | 否 | 3 |
| 英國倫敦 | Europe (London) | `eu-west-2` | 否 | 4 |
| 法國巴黎 | Europe (Paris) | `eu-west-3` | 否 | 3 |
| 德國法蘭克福 | Europe (Frankfurt) | `eu-central-1` | 否 | 3 |
| 瑞士蘇黎世 | Europe (Zurich) | `eu-central-2` | **是** | 3 |
| 瑞典斯德哥爾摩 | Europe (Stockholm) | `eu-north-1` | 否 | 3 |
| 義大利米蘭 | Europe (Milan) | `eu-south-1` | **是** | 未查 |
| 西班牙 | Europe (Spain) | `eu-south-2` | **是** | 3 |
| 以色列特拉維夫 | Israel (Tel Aviv) | `il-central-1` | **是** | 3 |
| 阿聯 | Middle East (UAE) | `me-central-1` | **是** | 2 |
| 巴林 | Middle East (Bahrain) | `me-south-1` | **是** | 未查 |
| 南非開普敦 | Africa (Cape Town) | `af-south-1` | **是** | 3 |

- **要先啟用＝是**：這些區域預設關閉，要到 AWS 主控台右上角帳號選單 →「Account」→「AWS Regions」→ 選該區域 →「Enable」，等幾分鐘到幾小時生效後才能使用
- **t4g.nano 可用區數**：這套需要**至少 2 個**。「未查」是查詢時帳號尚未啟用該區域，啟用後請自行確認：EC2 主控台切到該區域 → 左側「Instance Types」搜尋 `t4g.nano`，看「Availability zones」；或用指令：
  ```powershell
  aws ec2 describe-instance-type-offerings --region <區域代碼> --location-type availability-zone --filters Name=instance-type,Values=t4g.nano --query "InstanceTypeOfferings[].Location"
  ```
- AWS 會陸續新增區域，最新清單看 [AWS 官方全球基礎設施頁](https://aws.amazon.com/about-aws/global-infrastructure/regions_az/)，或用指令 `aws ec2 describe-regions --all-regions --query "Regions[].[RegionName,OptInStatus]" --output table`
- 各區域的主機與流量單價略有不同，以 AWS 價格頁為準；離台灣近的區域（台北、香港、東京、首爾、新加坡）延遲較低

**用主控台手動建：**

1. 主控台右上角切換到新區域
2. 照步驟 2～11 重做一次，名稱建議加區域後綴避免混淆（例如 `aws-vpn-usw2-vpc`、`aws-vpn-config-usw2-xxxx`）
3. IAM 角色（步驟 5、7）**另外建一組新的**（例如 `aws-vpn-ec2-role-usw2`、`aws-vpn-lambda-role-usw2`）：權限 JSON 裡的區域、bucket、啟動範本 ID 都換成新區域的，`<EC2 角色名稱>` 換成新的 EC2 角色名稱（例如 `aws-vpn-ec2-role-usw2`；沒換的話開機會被 `iam:PassRole` 拒絕），不要改舊角色
4. Google 模式：把新的 Function URL 也加進同一個 OAuth 用戶端的「已授權的 JavaScript 來源」（同一個用戶端可以列多個網址）
5. 把新控制頁加成另一個書籤（例如「VPN 美國」）

**用 CloudFormation：**

```powershell
# 每個區域一個 stack，名稱不要重複
.\deploy.ps1 -Region us-west-2 -StackName aws-vpn-usw2                                   # 密碼模式
.\deploy.ps1 -Region us-west-2 -StackName aws-vpn-usw2 -GoogleClientId <用戶端 ID> -AllowedEmails <Gmail>   # Google 模式
```

- 腳本會先檢查該區域有沒有至少 2 個可用區提供 t4g.nano，沒有就停下
- 書籤檔各自獨立（`bookmarks.aws-vpn-usw2-us-west-2.local.txt`），不會蓋掉原本區域的；`python make_bookmarks.py` 會把所有區域做成同一個書籤匯入檔
- 之後更新某一套，記得帶同樣的 `-Region` 和 `-StackName`
- 移除某一區：`aws cloudformation delete-stack --stack-name aws-vpn-usw2 --region us-west-2`

---

### 捷徑：用 CloudFormation 一鍵部署

上面 13 步其實可以用一個指令完成：本 repo 的 [`template.yaml`](template.yaml) 用 CloudFormation 把所有 AWS 資源寫成一份範本，[`deploy.ps1`](deploy.ps1) 負責部署。差別：

| | 主控台手動 | CloudFormation |
|---|---|---|
| 適合 | 第一次學、想看懂每個元件 | 已經懂了、要重建或換區域 |
| 映像檔 | 建啟動範本當下的版本 | 每次開機自動取最新 Ubuntu（`resolve:ssm`） |
| 改設定 | 要改兩處（Lambda、啟動範本） | 改參數重跑一次 |
| 移除 | 依序刪 8 類資源 | 一個指令 |

**需要**：Windows PowerShell 5.1、[AWS CLI v2](https://aws.amazon.com/cli/) 2.32 以上（`winget install Amazon.AWSCLI`；`aws login` 要這個版本以上才有）、Git；Google 模式另外要步驟 1 的用戶端 ID。其他平台或要讓 AI 代理操作，見 [AGENTS.md](AGENTS.md) 的 bash 版指令。

```powershell
git clone https://github.com/burma2005/aws-vpn.git
cd aws-vpn
aws login                                    # 登入 AWS（或用 aws configure 設定存取金鑰）
aws configure set region ap-northeast-1
Set-ExecutionPolicy -Scope Process Bypass    # Windows 預設不允許執行 .ps1；這行只對目前這個視窗有效

# 二選一
.\deploy.ps1                                                           # 密碼模式：自動產生密碼
.\deploy.ps1 -GoogleClientId <用戶端 ID> -AllowedEmails <你的 Gmail>    # Google 模式
```

約 3～5 分鐘。完成後控制頁網址寫在 `bookmarks.<stack 名稱>-<區域>.local.txt`（例如 `bookmarks.aws-vpn-ap-northeast-1.local.txt`；密碼模式含 `#key=密碼`；此檔不進版控）。接著做主控台 SOP 的**步驟 12、13**；Google 模式還要先做**步驟 10**。

`deploy.ps1` 做的事：

```mermaid
flowchart TD
    S([deploy.ps1]) --> R{stack 卡在<br/>ROLLBACK_COMPLETE？}
    R -- 是 --> STOP[停止：提示先刪 stack]
    R -- 否 --> CF[aws cloudformation deploy<br/>建立／更新範本裡的所有資源]
    CF --> Z[lambda/index.py 壓成 zip]
    Z --> UP[aws lambda update-function-code<br/>上傳並等待更新完成]
    UP --> LOG[Lambda 日誌保留設 30 天]
    LOG --> OUT[控制頁網址寫進<br/>bookmarks.stack-區域.local.txt]
```

- **stack** 是 CloudFormation 用一份範本建出來的「一整組資源」，名稱 `aws-vpn`。第一次建立失敗時會停在 `ROLLBACK_COMPLETE`，要先刪掉才能重建
- 範本裡 Lambda 的程式碼只是佔位，實際程式由腳本另外上傳，CloudFormation 之後更新時不會覆蓋它
- `deploy.ps1` 要存成 **UTF-8 含 BOM**，否則 Windows PowerShell 5.1 讀中文會出錯

**範本資源與主控台步驟的對照：**

| 範本資源 | 類型 | 對應主控台步驟 |
|---|---|---|
| `Vpc`、`InternetGateway`、`GatewayAttachment`、`RouteTable`、`DefaultRoute`、`SubnetA`、`SubnetB`（＋路由關聯） | VPC 網路 | 步驟 2 |
| `VpnSecurityGroup` | 安全群組 | 步驟 3 |
| `ConfigBucket`、`ConfigBucketPolicy` | S3 | 步驟 4 |
| `InstanceRole`、`InstanceProfile` | IAM | 步驟 5 |
| `LaunchTemplate` | 啟動範本 | 步驟 6 |
| `ControllerRole` | IAM | 步驟 7 |
| `Controller` | Lambda | 步驟 8 |
| `ControllerUrl`、`ControllerUrlPermission`、`ControllerInvokePermission` | Function URL | 步驟 9 |
| `SweepSchedule`、`SweepPermission` | EventBridge 規則 | 步驟 11 |

**參數：**

| 參數 | 預設 | 說明 |
|---|---|---|
| `GoogleClientId` | 空白 | Google OAuth 用戶端 ID；填了就是 Google 模式 |
| `AllowedEmails` | 空白 | Google 模式必填：允許開關機的 Google 帳號，多個用逗號分隔 |
| `AccessKey` | 空白 | 密碼模式必填：至少 16 碼英數字（`deploy.ps1` 會自動產生） |
| `InstanceType` | `t4g.nano` | 改 x86 機型時，`AmiParameter` 裡的 `arm64` 要改成 `amd64` |
| `AmiParameter` | Ubuntu 24.04 arm64 | 映像檔 ID 的 SSM 公開參數 |
| `MaxMinutes` | `120` | 開機後最長存活分鐘數（3～1440），一律銷毀 |
| `IdleMinutes` | `30` | 通道關閉後幾分鐘銷毀（2～240） |
| `WireGuardPort` | `51820` | WireGuard UDP 埠（1024～65535） |

`GoogleClientId` 與 `AccessKey` 至少要填一個，否則部署時就會被擋下。主機標籤 `aws-vpn` 的值自動用 stack 名稱，同一區域部署多套也不會互相誤刪。

**更新與移除：**

```powershell
.\deploy.ps1                                   # 改了 template.yaml 或 lambda/index.py 後
.\deploy.ps1 -MaxMinutes 120 -IdleMinutes 30   # 改參數（不帶就沿用目前的值）
.\deploy.ps1 -RotateKey                        # 密碼模式換新密碼（舊書籤失效）
aws cloudformation delete-stack --stack-name aws-vpn --region ap-northeast-1   # 整套移除
```

移除前先按一次「關機」，等主機完全銷毀、S3 清空，否則刪除會卡住。日誌群組是 `deploy.ps1` 在範本外建的，刪除 stack 不會一起刪，要另外刪：到 Lambda 主控台記下函式名稱（`<stack 名稱>-Controller-` 開頭，例如 `aws-vpn-Controller-xxxx`）後，執行 `aws logs delete-log-group --log-group-name /aws/lambda/<函式名稱> --region ap-northeast-1`（stack 刪除前也可用 `aws cloudformation describe-stacks` 的輸出 `ControllerFunction` 取得名稱）。

---

## 六、日常使用

1. 開控制頁書籤 → Google 模式按登入（瀏覽器已登入時一鍵通過）；密碼模式的書籤含 `#key=` 會直接進入
2. 按「**開機**」→ 頁面顯示「開機中」，每 10 秒自動更新
3. 約 70 秒後出現 QR Code 與「下載設定檔」
4. 電腦：下載 `aws-vpn-<區域>.conf`（例如 `aws-vpn-ap-northeast-1.conf`）→ WireGuard「從檔案匯入通道」（或直接把檔案拖進 WireGuard 視窗）→ 啟用
   - 每次開機金鑰都不同，**每次都要重新匯入**；同一區域的同名通道直接覆蓋
   - 通道名稱帶區域，建了多個區域時，WireGuard 裡每個國家各一條，不會互相蓋掉
   - 手機：WireGuard App 可以掃另一台螢幕上的 QR Code
5. 用完：WireGuard 按「停用」→ 控制頁按「**關機**」（忘了也會自動銷毀）

還沒裝 WireGuard 的電腦，控制頁底部有官方下載連結。

---

## 七、驗證紀錄

時間皆為台灣時間（UTC+8）。

### 2026-12-24：第一版上線

| 項目 | 結果 |
|---|---|
| CloudFormation 部署 | 成功。過程中發現 Lambda 需要讀 SSM 公開參數的權限（啟動範本用 `resolve:ssm` 取映像檔），補上後正常 |
| 開機速度 | 17:28:13 開機，17:29:26 就緒，約 75 秒 |
| 主機端檢查（透過 Systems Manager） | WireGuard 監聽 51820、NAT 與 IP 轉送已開、閒置計時器運作、上限關機已排程 |
| Windows 連線 | 出口 IP 為主機的東京公網 IP，主機端看得到握手與流量 |
| 關機 | 主機 terminated、S3 清空、控制頁顯示沒有主機 |
| 計費殘留 | 全部區域都沒有 EC2；東京區沒有殘留磁碟、彈性 IP、NAT Gateway、負載平衡器、快照 |

### 2026-12-24：獨立程式審查

另外派一個 AI 代理（Claude Opus）只讀不改地審查整套，回報的問題與處理：

| 類別 | 問題 | 處理 |
|---|---|---|
| 必修 | 開機用網址觸發，加上頁面自動重新整理，可能在別處關機後又開一台 | 改成按按鈕（POST），打開網頁只查狀態 |
| 必修 | 剛開機時立刻查詢可能查不到新主機（EC2 資料有幾秒延遲），連點會開兩台 | 直接用開機 API 回傳的主機 ID |
| 必修 | 用戶端只把 IPv4 導進通道，IPv6 會繞過 VPN | `AllowedIPs` 加 `::/0` |
| 建議 | 主機被 AWS 重開後，上限關機排程會消失 | EventBridge 每 10 分鐘外部檢查 |
| 建議 | 開機腳本中途失敗會留下半套主機、頁面卡在開機中 | 失敗即自毀；外部檢查刪除 10 分鐘還沒就緒的主機 |
| 建議 | 拿不到公網 IP 仍顯示就緒 | 拿不到就算失敗 |
| 建議 | QR 圖可能比設定檔晚到 | 先傳 QR 再傳設定檔 |
| 建議 | 參數填小數會讓閒置檢查失效 | 參數加整數範圍限制 |
| 建議 | Lambda 開機權限過寬 | 限定只能用這份啟動範本與相關資源 |
| 建議 | 第一次部署失敗後無法重跑 | `deploy.ps1` 偵測 `ROLLBACK_COMPLETE` |
| 小問題 | MTU、S3 未強制 HTTPS、日誌沒有保留期限 | MTU 1420、S3 拒絕非 HTTPS、日誌保留 30 天 |

### 2026-12-28：Google 登入

| 項目 | 結果 |
|---|---|
| 沒帶 Token 呼叫 | 401，不執行任何動作 |
| 帶假 Token 呼叫 | 401 |
| 用不在允許清單的 Google 帳號登入 | 403，顯示「此帳號沒有權限」 |
| 用允許的帳號登入 | 成功，顯示「目前沒有 VPN 機器」 |
| 開機 | 09:59:36 開機，10:00:47 就緒（約 70 秒） |
| Windows 連線 | 出口 IP 為主機的東京公網 IP |
| 關機 | 主機 terminated、S3 清空 |

### 2026-12-28：審查修正後的自動銷毀測試

為了不真的等兩小時，測試時暫時把時間縮短，測完改回 30 分鐘／120 分鐘。

| 測試 | 暫用參數 | 過程 | 結果 |
|---|---|---|---|
| 收窄後的開機權限 | — | 從控制頁按開機 | 正常開機 |
| 主機端設定 | — | 透過 Systems Manager 檢查 | `::/0`、MTU 1420、每分鐘閒置檢查都生效；開機日誌裡沒有私鑰；開機腳本 45 秒跑完 |
| 閒置銷毀 | 閒置 3 分鐘 | 10:14:45 就緒，不連線 | **10:18:13** 主機自己關機 ✅ |
| 上限銷毀 | 上限 5 分鐘 | 10:19:24 開機 | **10:25:10** 主機自己關機 ✅（開機腳本在開機後約 30 秒才排程，時間吻合） |
| 外部檢查 | — | 直接觸發 Lambda 定時檢查 | 正常執行，沒有誤刪剛開的主機 |
| 定時規則 | — | 查 EventBridge | 每 10 分鐘一次，啟用中 |

### 2026-12-28：密碼模式與主控台手動建置的開機腳本

| 測試 | 過程 | 結果 |
|---|---|---|
| 密碼模式部署 | 另建一個測試 stack，不填 Google 用戶端 ID，`deploy.ps1` 自動產生密碼 | 產生 32 碼密碼，書籤寫成 `網址/#key=密碼` ✅ |
| 密碼模式控制頁 | 打開網頁 | 顯示密碼框、不載入 Google 元件 ✅ |
| 密碼驗證 | 不帶密碼／帶錯密碼／帶對密碼查狀態 | 401／401／200 ✅；測完刪除測試 stack |
| 手動建置用的開機腳本 `manual/user-data.sh` | 用啟動範本開一台主機、改用這份腳本 | 11:08:21 開機，11:09:32 就緒（腳本 42 秒）；`::/0`、MTU 1420、閒置計時器、上限排程都正確，日誌無私鑰 ✅ |
| 開機腳本忘了改 bucket 名稱 | 測試過程實際發生 | 腳本在最後上傳時失敗並自毀，沒有留下計費主機；之後在腳本開頭加了檢查，沒改就立刻停止 |
| 部署腳本在全新帳號 | 新 stack 的 Lambda 還沒執行過，日誌群組不存在，設定保留期限失敗 | 修正為先建日誌群組再設定 ✅ |
| Google 模式更新後 | 正式環境重新部署 | 控制頁顯示 Google 登入按鈕、未登入請求 401、定時清理正常 ✅ |

---

## 八、維護與除錯

```powershell
# 目前有沒有 VPN 主機
# 標籤值：CloudFormation 部署＝stack 名稱（預設 aws-vpn）；主控台手動建置＝wg
aws ec2 describe-instances --filters Name=tag:aws-vpn,Values=aws-vpn Name=instance-state-name,Values=pending,running --query "Reservations[].Instances[].[InstanceId,State.Name,PublicIpAddress,LaunchTime]" --output table

# 進主機（不需要 SSH）
aws ssm start-session --target <instance-id>
# 主機上：開機日誌 /var/log/aws-vpn.log；通道狀態 sudo wg show

# 主機開機過程的主控台輸出（開機失敗時看）
aws ec2 get-console-output --instance-id <instance-id> --latest --output text

# stack 最近的事件（部署失敗時看）
aws cloudformation describe-stack-events --stack-name aws-vpn --max-items 20
```

| 狀況 | 原因與處理 |
|---|---|
| 控制頁一直「開機中」 | 開機腳本可能失敗或卡住；10 分鐘內會被外部檢查刪掉。原因看主控台輸出 |
| 顯示「請重新登入」 | ID Token 過期（約 1 小時），重新整理頁面再登入 |
| 顯示「密碼錯誤」 | 密碼模式：書籤 `#key=` 後面的密碼和 Lambda 的 `ACCESS_KEY` 不一致 |
| 主機開機後馬上消失 | 開機腳本失敗自毀。手動建置最常見是 `user-data.sh` 開頭的 bucket 名稱沒改 |
| 顯示「此帳號沒有權限」 | 登入的 Google 帳號不在 `AllowedEmails`，換帳號或用 `-AllowedEmails` 重新部署 |
| Google 登入出現「來源未授權」 | OAuth 用戶端的 JavaScript 來源沒加控制頁網址，或剛加還沒生效 |
| 打開控制頁顯示 403 Forbidden | Function URL 需要兩條資源型政策：`lambda:InvokeFunctionUrl` 和 `lambda:InvokeFunction`。到 Lambda「Configuration」→「Permissions」→「Resource-based policy statements」確認兩條都在（CloudFormation 版已包含） |
| 連上但不能上網 | 確認匯入的是這次開機的設定檔（每次金鑰不同） |
| 要測自動銷毀 | `.\deploy.ps1 -IdleMinutes 3` 或 `-MaxMinutes 5` 暫時部署，測完改回 30／120 |

---

## 授權與免責

本專案以 [Unlicense](LICENSE) 釋出到公有領域：任何人都可以自由複製、修改、使用、散布，不需要保留任何聲明。

照本文件部署產生的 AWS 費用由部署者自行負擔；使用 VPN 時請遵守當地法規與 AWS 的可接受使用政策。
