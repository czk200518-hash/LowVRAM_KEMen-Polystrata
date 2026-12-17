param(
    [string]$RepoUrl = "",
    [string]$RemoteName = "origin",
    [string]$Branch = "main"
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location -LiteralPath $root

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw '未找到 git。请先安装 Git for Windows 并重新打开脚本。'
}

# Windows Git does not read the browser/IE proxy automatically. If Clash/another
# system proxy is active and the user did not set proxy env vars, use it for this run.
if (-not $env:HTTPS_PROXY -and -not $env:https_proxy) {
    try {
        $inet = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
        if ($inet -and $inet.ProxyEnable -eq 1 -and $inet.ProxyServer) {
            $server = [string]$inet.ProxyServer
            if ($server -match '(?i)(?:^|;)https?=([^;]+)') { $server = $Matches[1] }
            else { $server = ($server -split ';')[0] }
            $server = $server.Trim()
            if ($server -and $server -notmatch '^(?:https?|socks5h?)://') { $server = "http://$server" }
            if ($server) {
                $env:HTTP_PROXY = $server
                $env:HTTPS_PROXY = $server
                $env:http_proxy = $server
                $env:https_proxy = $server
                Write-Host "检测到 Windows 系统代理，Git 将使用：$server"
            }
        }
    } catch { }
}

function Invoke-Git {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs)
    & git @GitArgs
    if ($LASTEXITCODE -ne 0) { throw ("git 失败: git " + ($GitArgs -join ' ')) }
}

# 1. Initialize repository if needed.
if (-not (Test-Path -LiteralPath (Join-Path $root '.git'))) {
    Invoke-Git init -b $Branch
} else {
    $currentBranch = $null
    try { $currentBranch = (& git rev-parse --abbrev-ref HEAD 2>$null) } catch { $currentBranch = $null }
    if ($currentBranch -and $currentBranch -ne 'HEAD' -and $currentBranch -ne $Branch) {
        Write-Host "当前分支为 $currentBranch，后续将推送到 $currentBranch。"
        $Branch = $currentBranch
    }
}

# 2. Stage and commit local changes.
Invoke-Git add -A
$pending = (& git status --porcelain)
if ($pending) {
    Invoke-Git commit -m "Initial commit: low-VRAM LLM inference tuning skill"
} else {
    $hasHead = $true
    & git rev-parse --verify HEAD *> $null
    if ($LASTEXITCODE -ne 0) { $hasHead = $false }
    if (-not $hasHead) {
        Invoke-Git commit --allow-empty -m "Initial commit: low-VRAM LLM inference tuning skill"
    } else {
        Write-Host '工作区已提交，无需新提交。'
    }
}

# 3. Resolve remote URL. If gh is available and user gives no URL, offer auto-create.
$validGithubUrl = '^(?:(?:https://github\.com/|ssh://git@github\.com/|git@github\.com:)[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:\.git)?/?)$'
$existingUrl = $null
try { $existingUrl = (& git remote get-url $RemoteName 2>$null) } catch { $existingUrl = $null }
if ($existingUrl) { $existingUrl = ($existingUrl | Out-String).Trim() }
$remoteExists = [bool]$existingUrl
if ($existingUrl -and ($existingUrl -notmatch $validGithubUrl)) {
    Write-Warning "已有远端 $RemoteName 地址无效：$existingUrl"
    Write-Warning 'GitHub 仓库名只能包含字母、数字、点、连字符和下划线，不能包含 & 或空格。将移除无效远端并重新询问。'
    Invoke-Git remote remove $RemoteName
    $existingUrl = $null
    $remoteExists = $false
}
if (-not $RepoUrl -and $env:GITHUB_REPO_URL) { $RepoUrl = $env:GITHUB_REPO_URL.Trim() }

if (-not $RepoUrl -and $existingUrl) {
    Write-Host "使用已有远端 $RemoteName`: $existingUrl"
    $RepoUrl = $existingUrl
}

if (-not $RepoUrl) {
    $gh = Get-Command gh -ErrorAction SilentlyContinue
    $ghReady = $false
    if ($gh) {
        try {
            & gh auth status *> $null
            $ghReady = ($LASTEXITCODE -eq 0)
        } catch { $ghReady = $false }
    }
    if ($ghReady) {
        $repoName = Read-Host '未提供仓库地址。输入要新建的 GitHub 仓库名（如 low-vram-llm-inference-tuning；回车取消）'
        if ($repoName) {
            $repoName = $repoName.Trim()
            & gh repo create $repoName --public --source . --remote $RemoteName --push
            if ($LASTEXITCODE -ne 0) { throw 'gh repo create 失败。' }
            Write-Host '已通过 gh 创建并上传仓库。'
            exit 0
        }
    }
    Write-Host '请先在 GitHub 网页创建一个空仓库（不要初始化 README）。'
    $RepoUrl = (Read-Host '输入仓库 HTTPS 地址（例如 https://github.com/用户名/repo.git）').Trim()
}

if (-not $RepoUrl) { throw '未提供仓库地址，已取消。' }
if ($RepoUrl -notmatch $validGithubUrl) {
    throw '仓库地址无效：应为 https://github.com/<用户名>/<仓库>.git（或 git@github.com:<用户名>/<仓库>.git）。仓库名只能包含字母、数字、点、连字符和下划线，不能包含 & 等字符。'
}

# 4. Configure remote and push. No force push.
if ($remoteExists) {
    if ($existingUrl -ne $RepoUrl) { Invoke-Git remote set-url $RemoteName $RepoUrl }
} else {
    Invoke-Git remote add $RemoteName $RepoUrl
}

# 4. If remote already has a branch (e.g. GitHub-created placeholder README), fetch and reconcile it.
Write-Host "正在访问远端 $RemoteName ..."
try { & git fetch $RemoteName $Branch } catch { throw '无法访问 GitHub 远端。请检查网络、仓库地址，以及是否已通过 Git Credential Manager 登录后重试。' }
if ($LASTEXITCODE -ne 0) { throw '无法访问 GitHub 远端。请检查网络、仓库地址，以及是否已通过 Git Credential Manager 登录后重试。' }

$remoteRefExists = $false
try { & git rev-parse --verify "$RemoteName/$Branch" *> $null; $remoteRefExists = ($LASTEXITCODE -eq 0) } catch { $remoteRefExists = $false }
if ($remoteRefExists) {
    & git merge-base --is-ancestor "$RemoteName/$Branch" HEAD 2>$null
    $isAncestor = ($LASTEXITCODE -eq 0)
    if (-not $isAncestor) {
        Write-Host '远端已有提交（例如空仓库自带的 README），正在合并远端历史；冲突时保留本地 pack 文件。'
        try { & git merge --allow-unrelated-histories -X ours --no-edit "$RemoteName/$Branch" } catch { throw '合并远端历史失败，请手动处理冲突后重试。' }
        if ($LASTEXITCODE -ne 0) { throw '合并远端历史失败，请手动处理冲突后重试。' }
    }
}

Invoke-Git push -u $RemoteName $Branch
Write-Host ''
Write-Host "上传完成：$RepoUrl"
