# 部署或更新 aws-vpn（CloudFormation ＋ 上傳 Lambda 程式碼）
# 第一次部署，二選一：
#   Google 登入：.\deploy.ps1 -GoogleClientId <用戶端 ID> -AllowedEmails <email>
#   密碼登入：  .\deploy.ps1                （自動產生密碼；或用 -AccessKey 自己指定，至少 16 碼英數字）
# 之後更新：    .\deploy.ps1（參數沿用上次的值；要改再帶參數，例如 -MaxMinutes 120 -IdleMinutes 30）
# 換新密碼：    .\deploy.ps1 -RotateKey（密碼模式才有用）
# 換／加區域：  .\deploy.ps1 -Region us-west-2 -StackName aws-vpn-usw2（每個區域一個 stack）
# 控制頁網址（密碼模式含 #key=密碼）寫在 bookmarks.<stack>-<區域>.local.txt，不進版控
param(
    [string]$StackName = "aws-vpn",
    [string]$Region = "ap-northeast-1",
    [string]$GoogleClientId,
    [string]$AllowedEmails,
    [string]$AccessKey,
    [switch]$RotateKey,
    [string]$MaxMinutes,
    [string]$IdleMinutes
)
$ErrorActionPreference = "Stop"
$env:AWS_CLI_FILE_ENCODING = "UTF-8"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

# 0. 查 stack 現況；第一次建立失敗會停在 ROLLBACK_COMPLETE，無法更新，要先刪掉
$ErrorActionPreference = "Continue"
$status = aws cloudformation describe-stacks --stack-name $StackName --region $Region `
    --query "Stacks[0].StackStatus" --output text 2>$null
$exists = ($LASTEXITCODE -eq 0)
$ErrorActionPreference = "Stop"
if ($status -eq "ROLLBACK_COMPLETE") {
    throw "stack $StackName 停在 ROLLBACK_COMPLETE（第一次建立失敗）。先執行 aws cloudformation delete-stack --stack-name $StackName --region $Region，等刪完再重跑"
}

# 換區域時先確認：至少 2 個可用區有 t4g.nano（範本取該區域前兩個可用區）
# 固定查範本預設機型 t4g.nano；自行改了範本的 InstanceType 時，這裡要跟著改
if (-not $exists) {
    $azs = aws ec2 describe-instance-type-offerings --region $Region --location-type availability-zone `
        --filters Name=instance-type,Values=t4g.nano --query "length(InstanceTypeOfferings)" --output text
    if ($LASTEXITCODE -ne 0) { throw "無法查詢區域 $Region：區域代碼是否正確？需要先啟用（opt-in）的區域要先到帳號設定開啟" }
    if ([int]$azs -lt 2) { throw "區域 $Region 只有 $azs 個可用區提供 t4g.nano，範本需要 2 個。請換區域" }
}

# -RotateKey 只適用密碼模式：有設 Google 用戶端 ID 時 Lambda 以 Google 登入為準，產生的密碼用不到
if ($RotateKey) {
    $gid = $GoogleClientId
    if (-not $gid -and $exists) {
        $gid = aws cloudformation describe-stacks --stack-name $StackName --region $Region `
            --query "Stacks[0].Parameters[?ParameterKey=='GoogleClientId'].ParameterValue | [0]" --output text
        if ($gid -eq "None") { $gid = "" }
    }
    if ($gid) { throw "這套是 Google 登入模式，-RotateKey 只適用密碼模式" }
}

# 密碼模式：第一次部署又沒給 Google 用戶端 ID、也沒給密碼 → 自動產生；-RotateKey 也重新產生
if ((-not $exists -and -not $GoogleClientId -and -not $AccessKey) -or $RotateKey) {
    $bytes = New-Object byte[] 24
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $AccessKey = [Convert]::ToBase64String($bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=')
}

# 1. 範本（基礎設施）
$overrides = @()
foreach ($p in "GoogleClientId", "AllowedEmails", "AccessKey", "MaxMinutes", "IdleMinutes") {
    $v = Get-Variable $p -ValueOnly
    if ($v) { $overrides += "$p=$v" }
}
$cmd = @("cloudformation", "deploy", "--stack-name", $StackName, "--region", $Region,
         "--template-file", (Join-Path $here "template.yaml"),
         "--capabilities", "CAPABILITY_IAM", "--no-fail-on-empty-changeset")
if ($overrides) { $cmd += "--parameter-overrides"; $cmd += $overrides }
aws @cmd
if ($LASTEXITCODE -ne 0) { throw "範本部署失敗" }

function Get-Output($key) {
    $v = aws cloudformation describe-stacks --stack-name $StackName --region $Region `
        --query "Stacks[0].Outputs[?OutputKey=='$key'].OutputValue | [0]" --output text
    return ($v | Out-String).Trim()
}

# 2. Lambda 程式碼（lambda/index.py）
$fn = Get-Output "ControllerFunction"
$zip = Join-Path $env:TEMP "aws-vpn-lambda.zip"
if (Test-Path $zip) { Remove-Item $zip }
Compress-Archive -Path (Join-Path $here "lambda\index.py") -DestinationPath $zip
aws lambda update-function-code --function-name $fn --region $Region `
    --zip-file "fileb://$zip" --query "LastUpdateStatus" --output text
if ($LASTEXITCODE -ne 0) { throw "程式碼上傳失敗" }
aws lambda wait function-updated-v2 --function-name $fn --region $Region
Remove-Item $zip
# Lambda 日誌保留 30 天（log group 平常由 Lambda 第一次執行時自動建立；新部署時還不存在，先建）
$ErrorActionPreference = "Continue"
aws logs create-log-group --log-group-name "/aws/lambda/$fn" --region $Region 2>$null
$ErrorActionPreference = "Stop"
aws logs put-retention-policy --log-group-name "/aws/lambda/$fn" --retention-in-days 30 --region $Region

# 3. 控制頁網址
$url = (Get-Output "ControllerUrl").TrimEnd('/')
# 每個 stack／區域一個書籤檔，部署多個區域時不會互相覆蓋
$bookmarks = Join-Path $here "bookmarks.$StackName-$Region.local.txt"
if ($AccessKey) {
    "# aws-vpn 控制頁（密碼登入；#key= 後面是密碼，不要分享）`r`n$url/#key=$AccessKey" | Out-File -Encoding utf8 $bookmarks
    Write-Host "完成。控制頁網址（含密碼）已寫入 $bookmarks"
} elseif (-not $exists -or $GoogleClientId) {
    "# aws-vpn 控制頁（Google 登入）`r`n$url" | Out-File -Encoding utf8 $bookmarks
    Write-Host "完成。控制頁：$url（記得加進 Google 用戶端的已授權 JavaScript 來源）"
} else {
    Write-Host "完成。設定沿用，書籤不變（$bookmarks）"
}
