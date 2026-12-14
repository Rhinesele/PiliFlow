param(
    [string]$Arg = ''
)

try {
    $versionCode = [int](git rev-list --count HEAD).Trim()

    $commitHash = (git rev-parse HEAD).Trim()

    # 版本号规则：年份后两位.月日.当天第几次编译（按北京时间计算当天）
    $now = [DateTimeOffset]::UtcNow.ToOffset([TimeSpan]::FromHours(8))
    $datePart = $now.ToString('yy.MMdd')
    $dayStartLocal = [DateTimeOffset]::new(
        $now.Year, $now.Month, $now.Day, 0, 0, 0, [TimeSpan]::FromHours(8)
    )
    $dayStartUtc = $dayStartLocal.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')

    $dailyBuild = 1
    try {
        if ($env:GITHUB_ACTIONS -eq 'true' -and $env:GITHUB_REPOSITORY -and $env:GITHUB_RUN_ID -and $env:GH_TOKEN) {
            $headers = @{
                Authorization = "Bearer $env:GH_TOKEN"
                Accept = 'application/vnd.github+json'
            }
            $url = "https://api.github.com/repos/$($env:GITHUB_REPOSITORY)/actions/workflows/build.yml/runs?per_page=100"
            $resp = Invoke-RestMethod -Uri $url -Headers $headers -Method Get
            $currentId = [long]$env:GITHUB_RUN_ID
            $runs = @($resp.workflow_runs | Where-Object {
                $createdRaw = $_.created_at
                if ($createdRaw -is [DateTime]) {
                    $created = $createdRaw.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
                } else {
                    $created = [string]$createdRaw
                }
                $created -ge $dayStartUtc -and [long]$_.id -le $currentId
            })
            $dailyBuild = $runs.Count
            if (-not ($runs | Where-Object { [long]$_.id -eq $currentId })) {
                $dailyBuild += 1
            }
        }
    } catch {
        Write-Warning "Cannot determine daily build number, fallback to 1: $($_.Exception.Message)"
        $dailyBuild = 1
    }
    if ($dailyBuild -lt 1) { $dailyBuild = 1 }

    $versionName = "$datePart.$dailyBuild"

    $updatedContent = foreach ($line in (Get-Content -Path 'pubspec.yaml' -Encoding UTF8)) {
        if ($line -match '^\s*version:\s*[\d\.]+') {
            "version: $versionName+$versionCode"
        }
        else {
            $line
        }
    }

    $updatedContent | Set-Content -Path 'pubspec.yaml' -Encoding UTF8

    $buildTime = [int]([DateTimeOffset]::Now.ToUnixTimeSeconds())

    $data = @{
        'pili.name' = $versionName
        'pili.code' = $versionCode
        'pili.hash' = $commitHash
        'pili.time' = $buildTime
    }

    $data | ConvertTo-Json -Compress | Out-File 'pili_release.json' -Encoding UTF8

    Add-Content -Path $env:GITHUB_ENV -Value "version=$versionName"
}
catch {
    Write-Error "Prebuild Error: $($_.Exception.Message)"
    exit 1
}
