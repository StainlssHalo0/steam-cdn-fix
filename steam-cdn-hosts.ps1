<#
.SYNOPSIS
    Находит рабочие Akamai-edge IP для CDN Steam и прописывает их в hosts.

.DESCRIPTION
    Проблема: локальный DNS (роутер/провайдер) может отдавать для доменов
    *.akamai.steamstatic.com недоступные IP, из-за чего в Steam не грузится
    магазин (нет меню и строки поиска).

    Скрипт:
      1. Спрашивает реальные IP у публичных DNS по HTTPS (Cloudflare 1.1.1.1, Google 8.8.8.8).
      2. Проверяет каждый IP реальным HTTPS-запросом к нужному домену.
      3. Заменяет свой блок в hosts (между маркерами STEAM-CDN-FIX) на рабочие IP.
      4. Сбрасывает DNS-кэш.

    Параметры:
      -InstallTask    дополнительно создать задачу планировщика: запуск при входе в Windows
      -UninstallTask  удалить эту задачу
      -Silent         тихий режим (для планировщика)

    hosts:   C:\Windows\System32\drivers\etc\hosts
    лог:     steam-cdn-hosts.log (рядом со скриптом)
    бэкап:   hosts.backup.bak (рядом со скриптом, создаётся один раз)
#>
[CmdletBinding()]
param(
    [switch]$InstallTask,
    [switch]$UninstallTask,
    [switch]$Silent
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$ScriptPath   = $PSCommandPath
$ScriptDir    = Split-Path -Parent $ScriptPath
$LogFile      = Join-Path $ScriptDir 'steam-cdn-hosts.log'
$ResultFile   = Join-Path $ScriptDir 'last-run.txt'
$BackupFile   = Join-Path $ScriptDir 'hosts.backup.bak'
$HostsPath    = Join-Path $env:WINDIR 'System32\drivers\etc\hosts'
$TaskName     = 'SteamCdnHostsFix'
$BeginMarker  = '# >>> STEAM-CDN-FIX BEGIN >>>'
$EndMarker    = '# <<< STEAM-CDN-FIX END <<<'

# Домены Steam CDN, которые чиним. Required = без него магазин/сообщество не работают.
$Targets = @(
    @{ Host = 'store.akamai.steamstatic.com';     Path = '/public/shared/css/motiva_sans.css'; Required = $true  },
    @{ Host = 'community.akamai.steamstatic.com'; Path = '/public/shared/css/motiva_sans.css'; Required = $true  },
    @{ Host = 'shared.akamai.steamstatic.com';    Path = '/';                                  Required = $false },
    @{ Host = 'cdn.akamai.steamstatic.com';       Path = '/';                                  Required = $false },
    @{ Host = 'avatars.akamai.steamstatic.com';   Path = '/';                                  Required = $false },
    @{ Host = 'clan.akamai.steamstatic.com';      Path = '/';                                  Required = $false },
    @{ Host = 'video.akamai.steamstatic.com';     Path = '/';                                  Required = $false }
)

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Самоповышение прав: если запущено без администратора — перезапускаемся с UAC.
if (-not (Test-Admin)) {
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"'))
    if ($InstallTask)   { $argList += '-InstallTask' }
    if ($UninstallTask) { $argList += '-UninstallTask' }
    if ($Silent)        { $argList += '-Silent' }
    if (Test-Path -LiteralPath $ResultFile) { Remove-Item -LiteralPath $ResultFile -Force -ErrorAction SilentlyContinue }
    try {
        $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -Wait -PassThru -WindowStyle Hidden
        if (Test-Path -LiteralPath $ResultFile) { Get-Content -LiteralPath $ResultFile -Raw }
        exit $p.ExitCode
    } catch {
        Write-Host 'Нужны права администратора: запрос UAC был отклонён или не показан.'
        exit 1
    }
}

$script:Summary = New-Object System.Collections.Generic.List[string]

function Say([string]$Message) {
    $script:Summary.Add($Message)
    if (-not $Silent) { Write-Host $Message }
    try {
        $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

function Save-Summary {
    try { Set-Content -LiteralPath $ResultFile -Value ($script:Summary -join "`r`n") -Encoding UTF8 } catch {}
}

# --- Работа с DNS / проверка IP -------------------------------------------------

function Get-CandidateIPs([string]$HostName) {
    $ips = New-Object System.Collections.Generic.List[string]
    $add = {
        param($ip)
        if ($ip -match '^\d{1,3}(\.\d{1,3}){3}$' -and -not $ips.Contains($ip)) { $ips.Add($ip) }
    }

    # 1) Cloudflare DoH (1.1.1.1)
    try {
        $r = Invoke-RestMethod -Uri ("https://cloudflare-dns.com/dns-query?name=$HostName&type=A") -Headers @{ accept = 'application/dns-json' } -TimeoutSec 8 -ErrorAction Stop
        foreach ($a in @($r.Answer)) { if ($a.type -eq 1) { & $add $a.data } }
    } catch {}

    # 2) Google DoH (8.8.8.8)
    try {
        $r = Invoke-RestMethod -Uri ("https://dns.google/resolve?name=$HostName&type=A") -TimeoutSec 8 -ErrorAction Stop
        foreach ($a in @($r.Answer)) { if ($a.type -eq 1) { & $add $a.data } }
    } catch {}

    # 3) обычный DNS-запрос к 1.1.1.1
    if ($ips.Count -lt 2) {
        try {
            $ans = Resolve-DnsName -Name $HostName -Type A -Server 1.1.1.1 -DnsOnly -QuickTimeout -ErrorAction Stop
            foreach ($a in @($ans)) { if ($a.IPAddress) { & $add $a.IPAddress } }
        } catch {}
    }
    return $ips
}

function Get-PinnedIPs([string]$HostName) {
    $ips = New-Object System.Collections.Generic.List[string]
    try {
        $raw = [System.IO.File]::ReadAllText($HostsPath)
        $rx = '(?m)^\s*(\d{1,3}(?:\.\d{1,3}){3})\s+' + [regex]::Escape($HostName) + '\s*(?:#.*)?$'
        foreach ($m in [regex]::Matches($raw, $rx)) {
            $ip = $m.Groups[1].Value
            if (-not $ips.Contains($ip)) { $ips.Add($ip) }
        }
    } catch {}
    return $ips
}

function Test-CdnIP([string]$HostName, [string]$IP, [string]$Path) {
    $url = 'https://' + $HostName + $Path
    $code = & curl.exe -s -o NUL -m 8 --connect-timeout 5 --noproxy '*' --resolve ($HostName + ':443:' + $IP) -w '%{http_code}' $url 2>$null
    if ($LASTEXITCODE -eq 0 -and "$code" -match '^[234]\d\d$') { return $true }
    return $false
}

function Test-SystemDns([string]$HostName, [string]$Path) {
    $url = 'https://' + $HostName + $Path
    $code = & curl.exe -s -o NUL -m 8 --connect-timeout 5 --noproxy '*' -w '%{http_code}' $url 2>$null
    if ($LASTEXITCODE -eq 0 -and "$code" -match '^[234]\d\d$') { return $true }
    return $false
}

# --- Задача планировщика --------------------------------------------------------

function Install-LogonTask {
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arg = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -Silent'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $arg
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME)
    try { $trigger.Delay = 'PT15S' } catch {}
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel Highest
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Steam CDN hosts fix: обновляет IP Akamai для store/community.akamai.steamstatic.com при входе в Windows' -Force | Out-Null
}

function Uninstall-LogonTask {
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($t) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false; return $true }
    return $false
}

# --- Точка входа ----------------------------------------------------------------

if ($UninstallTask) {
    if (Uninstall-LogonTask) { Say 'Автозапуск при входе в Windows удалён.' } else { Say 'Задача автозапуска не найдена.' }
    Save-Summary
    exit 0
}

Say ("Поиск рабочих серверов Akamai для {0} (DoH -> проверка HTTPS)..." -f (Get-Date -Format 'dd.MM.yyyy HH:mm'))

$resolved = @()
$failedRequired = @()

foreach ($t in $Targets) {
    $cands = New-Object System.Collections.Generic.List[string]
    foreach ($ip in @(Get-CandidateIPs $t.Host))     { if (-not $cands.Contains($ip)) { $cands.Add($ip) } }
    foreach ($ip in @(Get-PinnedIPs $t.Host))        { if (-not $cands.Contains($ip)) { $cands.Add($ip) } }

    $working = @()
    foreach ($ip in @($cands | Select-Object -First 8)) {
        if (Test-CdnIP -HostName $t.Host -IP $ip -Path $t.Path) {
            $working += $ip
            if ($working.Count -ge 2) { break }
        }
    }

    if ($working.Count -gt 0) {
        $resolved += [pscustomobject]@{ Host = $t.Host; IPs = $working }
        Say ("  OK   {0} -> {1}" -f $t.Host, ($working -join ', '))
    } elseif ($t.Required -and (Test-SystemDns -HostName $t.Host -Path $t.Path)) {
        # Наши кандидаты не ответили, но обычный DNS сейчас работает — не трогаем этот домен.
        Say ("  WARN {0}: рабочие IP не найдены, но системный DNS отвечает — оставляю как есть" -f $t.Host)
    } elseif ($t.Required) {
        $failedRequired += $t.Host
        Say ("  FAIL {0}: не найден ни один рабочий IP" -f $t.Host)
    } else {
        Say ("  SKIP {0}: рабочие IP не найдены (будет использован обычный DNS)" -f $t.Host)
    }
}

if ($failedRequired.Count -gt 0) {
    Say ''
    Say 'ОШИБКА: не удалось найти рабочие серверы для обязательных доменов: ' + ($failedRequired -join ', ')
    Say 'Файл hosts не изменён. Проверьте интернет/Cloudflare DoH и запустите скрипт ещё раз.'
    Save-Summary
    exit 1
}

# --- Обновление hosts ------------------------------------------------------------

$blockLines = New-Object System.Collections.Generic.List[string]
$blockLines.Add($BeginMarker)
$blockLines.Add('# Auto-generated by steam-cdn-hosts.ps1. Do not edit lines inside this block.')
foreach ($r in $resolved) {
    foreach ($ip in $r.IPs) { $blockLines.Add(("{0} {1}" -f $ip, $r.Host)) }
}
$blockLines.Add($EndMarker)

$raw = [System.IO.File]::ReadAllText($HostsPath)

# убрать старый блок по маркерам
$blockRx = '(?ms)^' + [regex]::Escape($BeginMarker) + '.*?^' + [regex]::Escape($EndMarker) + '\r?\n?'
$text = [regex]::Replace($raw, $blockRx, '')

# убрать прежние ручные записи для этих доменов и старый комментарий
$managedHosts = @($Targets | ForEach-Object { $_.Host })
$splitLines = [regex]::Split($text, "\r?\n")
$kept = New-Object System.Collections.Generic.List[string]
foreach ($line in $splitLines) {
    $tl = $line.Trim()
    if ($tl -match '^#\s*Steam store CDN \(working Akamai edge\)') { continue }
    $isManaged = $false
    foreach ($h in $managedHosts) {
        if ($tl -match ('^\d{1,3}(?:\.\d{1,3}){3}\s+' + [regex]::Escape($h) + '\s*(?:#.*)?$')) { $isManaged = $true; break }
    }
    if (-not $isManaged) { $kept.Add($line) }
}
while ($kept.Count -gt 0 -and $kept[$kept.Count - 1].Trim() -eq '') { $kept.RemoveAt($kept.Count - 1) }

$newText = (($kept -join "`r`n") + "`r`n`r`n" + ($blockLines -join "`r`n") + "`r`n")

$changed = ($newText -cne $raw)
if ($changed) {
    if (-not (Test-Path -LiteralPath $BackupFile)) { Copy-Item -LiteralPath $HostsPath -Destination $BackupFile -Force }
    $enc = [System.Text.Encoding]::ASCII
    if ($newText -match '[^\x00-\x7F]') { $enc = New-Object System.Text.UTF8Encoding($false) }
    [System.IO.File]::WriteAllText($HostsPath, $newText, $enc)
    & ipconfig /flushdns | Out-Null
    Say ''
    Say 'hosts обновлён, DNS-кэш сброшен.'
    Say 'Если Steam сейчас запущен — перезапустите его (меню Steam -> Выход, затем снова запустить), чтобы магазин перезагрузился.'
} else {
    Say ''
    Say 'hosts уже актуален — изменений не требуется.'
}

if ($InstallTask) {
    try {
        Install-LogonTask
        Say 'Автозапуск при входе в Windows включён (задача "' + $TaskName + '").'
    } catch {
        Say ('Не удалось создать задачу автозапуска: ' + $_.Exception.Message)
        Save-Summary
        exit 1
    }
}

Save-Summary
exit 0
