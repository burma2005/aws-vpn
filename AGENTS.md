# AGENTS.md：給 AI 代理的部署與維護手冊

本檔給代替使用者操作的 AI 代理（Claude Code、Codex、Cursor 等）閱讀。給人看的說明與原理在 [README.md](README.md)；本檔只寫代理執行時需要的事實、指令、檢查點與規則。

## 0. 專案摘要

- 用途：拋棄式個人 VPN。控制頁（Lambda Function URL）驗證後，依 EC2 啟動範本開一台 WireGuard 主機；用完銷毀
- 驗證二選一：**Google 登入**（參數 `GoogleClientId`＋`AllowedEmails`）或**密碼**（參數 `AccessKey`，書籤為 `控制頁網址/#key=密碼`）。兩者至少填一個，範本的 `Rules` 會擋
- 部署方式：CloudFormation 範本 `template.yaml`＋另外上傳 Lambda 程式 `lambda/index.py`；另有主控台手動建置用的 `manual/`
- 預設區域：`ap-northeast-1`；stack 名稱：`aws-vpn`
- 資源辨識：主機與磁碟帶標籤 `aws-vpn=<stack 名稱>`（手動建置為 `aws-vpn=wg`），Lambda 環境變數 `INSTANCE_TAG` 決定要管哪個值
- 不用 SSH；進主機用 `aws ssm start-session`

## 1. 代理必須遵守的規則

1. **會產生費用的動作先取得人類同意**：開 VPN 主機（`RunInstances`、控制頁「開機」）、在新區域部署。部署 stack 本身不產生持續費用，但第一次部署前仍要告知會建立哪些資源
2. **不放寬安全設定**：不在安全群組開 SSH（22）或其他埠；不關閉 S3 的封鎖公開存取；不把 Function URL 改成其他驗證方式；不擴大 IAM 權限（`template.yaml` 的權限已收窄，改動要人類同意）
3. **不讀出、不記錄機密**：WireGuard 設定檔（`client.conf`）含私鑰，不要下載後印出內容、不要存進 repo。`.gitignore` 已排除 `*.conf`、`*.local.*`
4. **測試後清除**：自己為測試開的主機，測完要確認 `terminated`；S3 裡測試主機的檔案要刪除
5. **改參數要明確帶值**：`deploy.ps1` 與 `aws cloudformation deploy` 不帶參數時沿用 stack 現值；只改範本預設值不會生效
6. **不能由代理完成的步驟要停下來交給人類**（見第 3 節），不要嘗試繞過 Google 登入或自行建立 OAuth 用戶端
7. 時區：AWS 回傳的時間是 UTC，回報給人類前換算成對方的時區

## 2. 環境前提與檢查

| 項目 | 檢查指令 | 預期 |
|---|---|---|
| AWS CLI v2 | `aws --version` | `aws-cli/2.x` |
| 已登入 | `aws sts get-caller-identity` | 回傳帳號 ID；失敗時請人類執行 `aws login` 或 `aws configure` |
| 區域 | `aws configure get region` | `ap-northeast-1`（或人類指定的區域；以下指令都要帶同一個 `--region`） |
| 讀含中文的檔案 | 設環境變數 `AWS_CLI_FILE_ENCODING=UTF-8` | Windows 上不設會出現「text contents could not be decoded」 |
| t4g 機型供應 | `aws ec2 describe-instance-type-offerings --region <區域> --location-type availability-zone --filters Name=instance-type,Values=t4g.nano --query "InstanceTypeOfferings[].Location"` | 至少 2 個可用區。範本取 `!GetAZs` 的前兩個；若其中之一不支援，改參數 `InstanceType` 或換區域 |

## 3. 必須由人類完成的步驟

先問人類要哪一種驗證模式：**密碼模式**不需要任何 Google 設定，代理可以獨力完成部署；**Google 模式**要人類做下表前兩列。

| 步驟 | 為什麼代理做不了 | 代理要做的事 |
|---|---|---|
| （Google 模式）建 Google OAuth 用戶端（類型「網頁應用程式」） | 需要人類的 Google 帳號與主控台操作 | 把 README 第五章步驟 1 的操作給人類看，等人類回傳**用戶端 ID** 與允許的 email |
| （Google 模式）把控制頁網址加進該用戶端的「已授權的 JavaScript 來源」 | 同上 | 部署完成後把 Function URL（去掉結尾 `/`）交給人類，請他加入；生效需數分鐘 |
| 登入控制頁、按「開機」、匯入 WireGuard | 登入是人類的身分驗證；代理不得代為登入 | 請人類操作，代理用 CLI 驗證主機與 S3 狀態 |
| AWS 登入 | 需要人類的憑證／MFA | 請人類執行 `aws login` |

密碼模式的密碼由代理產生（至少 16 碼，只用英數字與 `-`、`_`），**只交給人類、不寫進對話紀錄以外的任何地方、不 commit**。`deploy.ps1` 會把它寫進 `bookmarks.<stack>-<區域>.local.txt`（`*.local.txt` 已在 `.gitignore`）。

## 4. 部署（CloudFormation）

需要的輸入：
- Google 模式：`GOOGLE_CLIENT_ID`、`ALLOWED_EMAILS`（人類提供，逗號分隔）
- 密碼模式：`ACCESS_KEY`（代理產生，例如 `openssl rand -base64 24 | tr '+/' '-_' | tr -d '='`）

### Windows（PowerShell 5.1）

```powershell
.\deploy.ps1                                                             # 密碼模式（自動產生密碼）
.\deploy.ps1 -GoogleClientId <GOOGLE_CLIENT_ID> -AllowedEmails <ALLOWED_EMAILS>   # Google 模式
```

`deploy.ps1` 必須保持 UTF-8 含 BOM；編輯後要確認第一個位元組是 `0xEF`。

### 其他平台（bash）：等同 deploy.ps1 的指令

```bash
export AWS_CLI_FILE_ENCODING=UTF-8
REGION=ap-northeast-1; STACK=aws-vpn

# 1) stack 若停在 ROLLBACK_COMPLETE，先刪除並等待
aws cloudformation describe-stacks --stack-name $STACK --region $REGION \
  --query "Stacks[0].StackStatus" --output text 2>/dev/null
# 回傳 ROLLBACK_COMPLETE 時：
#   aws cloudformation delete-stack --stack-name $STACK --region $REGION
#   aws cloudformation wait stack-delete-complete --stack-name $STACK --region $REGION

# 2) 部署範本（更新時可省略 --parameter-overrides，沿用現值）
#    Google 模式：--parameter-overrides GoogleClientId=<GOOGLE_CLIENT_ID> AllowedEmails=<ALLOWED_EMAILS>
#    密碼模式：  --parameter-overrides AccessKey=<ACCESS_KEY>
aws cloudformation deploy --stack-name $STACK --region $REGION \
  --template-file template.yaml --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset \
  --parameter-overrides AccessKey=<ACCESS_KEY>

# 3) 上傳 Lambda 程式（範本裡只是佔位程式）
FN=$(aws cloudformation describe-stacks --stack-name $STACK --region $REGION \
  --query "Stacks[0].Outputs[?OutputKey=='ControllerFunction'].OutputValue | [0]" --output text)
(cd lambda && python3 -m zipfile -c ../lambda.zip index.py)   # 不依賴 zip 指令；Windows 用 python
aws lambda update-function-code --function-name $FN --zip-file fileb://lambda.zip --region $REGION
aws lambda wait function-updated-v2 --function-name $FN --region $REGION
rm lambda.zip

# 4) 日誌保留 30 天（新 stack 的 Lambda 還沒執行過，日誌群組不存在，要先建）
aws logs create-log-group --log-group-name /aws/lambda/$FN --region $REGION 2>/dev/null || true
aws logs put-retention-policy --log-group-name /aws/lambda/$FN --retention-in-days 30 --region $REGION

# 5) 取得控制頁網址（Google 模式：交給人類加進 JavaScript 來源；密碼模式：書籤＝網址去掉結尾 / 再加 /#key=<ACCESS_KEY>）
aws cloudformation describe-stacks --stack-name $STACK --region $REGION \
  --query "Stacks[0].Outputs[?OutputKey=='ControllerUrl'].OutputValue | [0]" --output text
```

### 部署後驗證（代理可自行完成）

| 檢查 | 指令 | 預期 |
|---|---|---|
| stack 狀態 | `aws cloudformation describe-stacks --stack-name $STACK --region $REGION --query "Stacks[0].StackStatus"` | `CREATE_COMPLETE` 或 `UPDATE_COMPLETE` |
| 控制頁可開 | `curl -s -o /dev/null -w "%{http_code}" <ControllerUrl>` | `200` |
| 未登入請求被擋 | `curl -s -o /dev/null -w "%{http_code}" -X POST -d '{"action":"status"}' <ControllerUrl>` | `401` |
| （密碼模式）正確密碼可查狀態 | `curl -s -X POST -H "Authorization: Bearer <ACCESS_KEY>" -d '{"action":"status"}' <ControllerUrl>` | `{"state": "none"}`；這個指令不會開機、不產生費用 |
| 定時清理可執行 | `aws lambda invoke --function-name $FN --region $REGION --cli-binary-format raw-in-base64-out --payload '{}' out.json` 後看 `out.json`，看完刪掉 | `{"swept": []}`（沒有主機時） |
| 定時規則 | `aws events describe-rule --region $REGION --name $(aws cloudformation describe-stack-resource --stack-name $STACK --region $REGION --logical-resource-id SweepSchedule --query StackResourceDetail.PhysicalResourceId --output text) --query "[ScheduleExpression,State]"` | `rate(10 minutes)`、`ENABLED` |

## 5. 端對端測試（需要人類配合）

以下指令沿用第 4 節的 `REGION`、`STACK` 變數。

1. 請人類開控制頁、登入、按「開機」
2. 代理查主機：
   ```bash
   aws ec2 describe-instances --region $REGION --filters Name=tag:aws-vpn,Values=$STACK Name=instance-state-name,Values=pending,running \
     --query "Reservations[].Instances[].[InstanceId,State.Name,PublicIpAddress,LaunchTime]" --output table
   ```
3. 查就緒（`client.conf` 出現在 S3 即就緒，通常 45～75 秒）：
   ```bash
   BUCKET=$(aws cloudformation describe-stacks --stack-name $STACK --region $REGION \
     --query "Stacks[0].Outputs[?OutputKey=='ConfigBucket'].OutputValue | [0]" --output text)
   aws s3api head-object --region $REGION --bucket $BUCKET --key <InstanceId>/client.conf --query LastModified
   ```
4. 主機內檢查（不輸出私鑰）：用 `aws ssm send-command --region $REGION --document-name AWS-RunShellScript`，指令含引號時用 `--parameters file://params.json` 傳。建議檢查：
   - `grep -E 'AllowedIPs|MTU|Endpoint' /etc/wireguard/client.conf` → 含 `::/0`、`MTU = 1420`
   - `systemctl is-active wg-quick@wg0 aws-vpn-idle.timer` → 兩個 `active`
   - `shutdown --show` → 有排程
   - `grep -c PrivateKey /var/log/aws-vpn.log` → `0`
5. 請人類匯入設定檔連線，代理可在主機上看握手：`wg show wg0 latest-handshakes`
6. 請人類按「關機」，代理確認：主機 `shutting-down`／`terminated`；`aws s3api list-objects-v2 --region $REGION --bucket $BUCKET` 無物件

### 測自動銷毀（不要真等兩小時）

```bash
# 暫時縮短：閒置 3 分鐘（測完改回）
aws cloudformation deploy ... --parameter-overrides IdleMinutes=3 MaxMinutes=120
# 開機後不連線 → 預期就緒後約 3～4 分鐘主機自行關機（StateTransitionReason 為 User initiated）

# 暫時縮短：上限 5 分鐘
aws cloudformation deploy ... --parameter-overrides IdleMinutes=30 MaxMinutes=5
# 預期開機後約 5.5 分鐘主機自行關機

# 改回正式值
aws cloudformation deploy ... --parameter-overrides IdleMinutes=30 MaxMinutes=120
```

（`...` 為第 4 節的 `--stack-name`、`--region`、`--template-file`、`--capabilities` 等固定參數。代理可以不經控制頁、直接用啟動範本開測試主機：`aws ec2 run-instances --region $REGION --launch-template LaunchTemplateId=<LaunchTemplateId>,Version='$Latest' --subnet-id <SubnetA>`，這同樣會產生費用，要先取得同意。）

## 6. 換區域、多區域

- 出口國家＝主機所在區域。換國家就在新區域部署**另一個 stack**；多個區域可以並存，各自獨立、各自一個控制頁
- 除了 IAM，這套的資源（EC2、啟動範本、VPC、Lambda、Function URL、S3、EventBridge）都是區域級，所以每區是完整一套；不要改成跨區共用一個 Lambda：EC2、啟動範本、子網路都是區域級，Lambda 只能用同區域的啟動範本開機，跨區共用要額外處理多區權限與設定，徒增複雜度
- 下載的設定檔名為 `aws-vpn-<區域>.conf`，WireGuard 通道名稱因此帶區域；同時間只會有一條全流量通道啟用
- stack 名稱每個區域要不同（例如 `aws-vpn-usw2`）；主機標籤、資源 Name 都會帶 stack 名稱，不會互相誤刪
- 部署前檢查：`aws ec2 describe-instance-type-offerings --region <區域> --location-type availability-zone --filters Name=instance-type,Values=t4g.nano --query "length(InstanceTypeOfferings)"` 至少 2；`deploy.ps1` 已內建這個檢查
- 指令：`.\deploy.ps1 -Region <區域> -StackName <名稱>`，或第 4 節 bash 指令把 `REGION`、`STACK` 換掉；之後所有 `aws` 指令都要帶同一個 `--region`
- 需要 opt-in 的區域（例如 `ap-east-1`）未啟用時，CLI 會回錯；請人類到帳號設定啟用，代理不要自行變更帳號設定
- Google 模式：新的 Function URL 要請人類加進同一個 OAuth 用戶端的 JavaScript 來源
- 書籤檔：`bookmarks.<stack>-<區域>.local.txt`，每個區域一個

## 7. 檔案與修改注意

| 檔案 | 用途 | 修改注意 |
|---|---|---|
| `template.yaml` | 所有 AWS 資源 | user data 在 `Fn::Sub` 內：`${名稱}` 會被 CloudFormation 代換，bash 變數只能寫 `$VAR`、不能寫 `${VAR}`；寫在 heredoc（`<<CONF`）內的文字會進入使用者的設定檔 |
| `lambda/index.py` | 控制端 | `deploy.ps1`／第 4 節步驟 3 上傳；範本的 `ZipFile` 只是佔位，不會覆蓋實際程式 |
| `deploy.ps1` | Windows 部署腳本 | 必須 UTF-8 含 BOM |
| `manual/` | 主控台手動建置用的開機腳本與 IAM JSON | 與 `template.yaml` 的 user data、IAM 權限是兩份，改其中一邊要同步另一邊 |
| `docs/architecture.drawio`、`.png` | 架構圖 | 改 `.drawio` 後用 draw.io 重新匯出 PNG：`draw.io --export --format png --scale 2 --border 20 --output docs/architecture.png docs/architecture.drawio` |

## 8. 常見錯誤

| 錯誤 | 原因 | 處理 |
|---|---|---|
| `text contents could not be decoded` | Windows 上 AWS CLI 讀含中文的檔案 | 設 `AWS_CLI_FILE_ENCODING=UTF-8` |
| `SsmAccessDenied ... ssm:GetParameters` | Lambda 角色缺讀映像檔 SSM 參數的權限 | 範本已包含；若自行改 `AmiParameter` 成非公開參數，要同步改權限 |
| `UnauthorizedOperation` 呼叫 `RunInstances` | 開機請求用了非本範本的啟動範本或資源 | 權限刻意限定；不要放寬，檢查請求參數 |
| stack 停在 `ROLLBACK_COMPLETE` | 第一次建立失敗 | 看 `describe-stack-events` 找原因，刪除 stack 後重建 |
| 控制頁 Google 登入顯示來源未授權 | JavaScript 來源沒加或尚未生效 | 交給人類處理 |
| 控制頁一直「開機中」 | 開機腳本失敗或卡住 | `aws ec2 get-console-output --region $REGION --instance-id <id> --latest`；10 分鐘內定時清理會刪除該主機 |

## 9. 移除

```bash
# REGION、STACK 換成要移除的那一套
REGION=ap-northeast-1; STACK=aws-vpn
BUCKET=$(aws cloudformation describe-stacks --stack-name $STACK --region $REGION \
  --query "Stacks[0].Outputs[?OutputKey=='ConfigBucket'].OutputValue | [0]" --output text)
# 先關掉還在跑的主機、清空 bucket，否則 stack 刪除會失敗（主機占用子網路與安全群組）
IDS=$(aws ec2 describe-instances --region $REGION --filters Name=tag:aws-vpn,Values=$STACK \
  Name=instance-state-name,Values=pending,running --query "Reservations[].Instances[].InstanceId" --output text)
if [ -n "$IDS" ]; then
  aws ec2 terminate-instances --region $REGION --instance-ids $IDS
  aws ec2 wait instance-terminated --region $REGION --instance-ids $IDS
fi
aws s3 rm s3://$BUCKET --recursive --region $REGION
FN=$(aws cloudformation describe-stacks --stack-name $STACK --region $REGION \
  --query "Stacks[0].Outputs[?OutputKey=='ControllerFunction'].OutputValue | [0]" --output text)
aws cloudformation delete-stack --stack-name $STACK --region $REGION
aws cloudformation wait stack-delete-complete --stack-name $STACK --region $REGION
# 日誌群組在範本外建立，stack 刪除不會帶走
aws logs delete-log-group --log-group-name /aws/lambda/$FN --region $REGION
```

刪除 stack 是不可逆操作，執行前要取得人類同意。Google OAuth 用戶端的 JavaScript 來源由人類自行移除。
