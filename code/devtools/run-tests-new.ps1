$ErrorActionPreference = 'Stop'

# 覆盖本轮新增功能：哈希清单、哈希不符保护、单文件大小上限
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = Split-Path -Parent (Split-Path -Parent $here)
$exe = Join-Path $root 'dist\upload\FolderSyncer.exe'
$mockExe = Join-Path $here 'MockFtpServer.exe'
& "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /target:exe /platform:anycpu /codepage:65001 /out:"$mockExe" /r:System.dll /r:System.Core.dll "$here\MockFtpServer.cs" | Out-Null

$t = Join-Path $root '_newfeat'
Remove-Item -Recurse -Force $t -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$t\up\sub", "$t\arc", "$t\remote" | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText("$t\up\a.txt", "AAA", $utf8)
[System.IO.File]::WriteAllText("$t\up\sub\b.txt", "BBBB", $utf8)
[System.IO.File]::WriteAllText("$t\up\big.bin", ("x" * 1048577), $utf8)   # 1 MB + 1 字节
$pass = 0; $fail = 0
function A($c, $m) { if ($c) { $script:pass++; "  [PASS] $m" } else { $script:fail++; "  [FAIL] $m" } }

function Cfg($port, $name, $maxMb) {
@"
[general]
log_dir=logs-$name
state_dir=state-$name

[server]
host = 127.0.0.1
port = $port
user = u
password = p
tls = off
allow_plaintext = true
manifest_dir = /_foldersyncer

[update]
enabled = false

[job:site]
enabled = true
local = $t\up
remote = /site
mode = upload
max_file_mb = $maxMb
verify_hash = true
"@ | Set-Content "$t\$name.ini" -Encoding UTF8
}

$mock = Start-Process -FilePath $mockExe -ArgumentList @("--root=$t\remote", '--port=2201') -PassThru -WindowStyle Hidden
Start-Sleep -Milliseconds 900
Cfg 2201 up 0

"== 1) 上传并生成哈希清单 =="
$p1 = Start-Process -FilePath $exe -ArgumentList @('--config', "$t\up.ini", '--sync') -Wait -PassThru -WindowStyle Hidden
A ($p1.ExitCode -eq 0) "sync exit 0"
$hashFile = "$t\remote\_foldersyncer\hash-site.tsv"
A (Test-Path $hashFile) "hash journal written"
if (Test-Path $hashFile) {
    $lines = @(Get-Content $hashFile -Encoding UTF8 | Where-Object { $_ -and $_ -notlike '#*' })
    A ($lines.Count -eq 3) "journal has 3 entries (actual $($lines.Count))"
    A (($lines | Where-Object { $_ -match '^a\.txt\t3\t[0-9A-F]{64}$' }).Count -eq 1) "a.txt entry has size + sha256"
}

"== 2) 归档（哈希一致）=="
@"
[general]
log_dir=logs-arc
state_dir=state-arc

[server]
host = 127.0.0.1
port = 2201
user = u
password = p
tls = off
allow_plaintext = true
manifest_dir = /_foldersyncer

[update]
enabled = false

[job:site]
enabled = true
local = $t\arc
remote = /site
verify_hash = true
"@ | Set-Content "$t\arc.ini" -Encoding UTF8
$p2 = Start-Process -FilePath $exe -ArgumentList @('--config', "$t\arc.ini", '--archive') -Wait -PassThru -WindowStyle Hidden
A ($p2.ExitCode -eq 0) "archive exit 0"
A (Test-Path "$t\arc\a.txt") "a.txt archived"
A (-not (Test-Path "$t\remote\site\a.txt")) "a.txt removed from server"
$lines2 = @(Get-Content $hashFile -Encoding UTF8 | Where-Object { $_ -and $_ -notlike '#*' })
A ($lines2.Count -eq 0) "journal cleared after archive (actual $($lines2.Count))"

"== 3) 哈希不符时拒绝删除服务器文件 =="
[System.IO.File]::WriteAllText("$t\up\a.txt", "AAA-changed", $utf8)
Start-Process -FilePath $exe -ArgumentList @('--config', "$t\up.ini", '--sync') -Wait -WindowStyle Hidden | Out-Null
# 篡改服务器上的哈希清单，模拟传输损坏
$h = Get-Content "$hashFile" -Encoding UTF8
$tampered = $h | ForEach-Object {
    if ($_ -match '^a\.txt\t') { "a.txt`t9`t" + ("0" * 64) } else { $_ }
}
[System.IO.File]::WriteAllText($hashFile, ($tampered -join "`r`n") + "`r`n", $utf8)
$p3 = Start-Process -FilePath $exe -ArgumentList @('--config', "$t\arc.ini", '--archive') -Wait -PassThru -WindowStyle Hidden
A ($p3.ExitCode -ne 0) "archive reports error on hash mismatch (exit $($p3.ExitCode))"
A (Test-Path "$t\remote\site\a.txt") "server file kept when hash mismatches"
$arcLog = Get-Content "$t\logs-arc\sync-$(Get-Date -Format yyyyMMdd).log" -Encoding UTF8 -Raw
A ($arcLog -match '哈希不符') "log explains hash mismatch"
A ($arcLog -match '重新下载一次') "downloaded a second time before giving up"
A (Test-Path "$t\remote\_foldersyncer\redo-site.tsv") "redo marker written on server"

"== 3b) 上传端看到重传标记后强制重传 =="
$p3b = Start-Process -FilePath $exe -ArgumentList @('--config', "$t\up.ini", '--sync') -Wait -PassThru -WindowStyle Hidden
A ($p3b.ExitCode -eq 0) "sync exit 0"
$upLog = Get-Content "$t\logs-up\sync-$(Get-Date -Format yyyyMMdd).log" -Encoding UTF8 -Raw
A ($upLog -match '已按保存端要求重传并清除标记') "uploader re-sent the file on request"
A (-not (Test-Path "$t\remote\_foldersyncer\redo-site.tsv")) "redo marker cleared after re-upload"
$sumUp = Get-Content "$t\logs-up\last-run.txt" -Encoding UTF8 -Raw
A ($sumUp -match '重传 1 个') "summary reports the re-upload"

"== 3c) 重传后归档成功 =="
$p3c = Start-Process -FilePath $exe -ArgumentList @('--config', "$t\arc.ini", '--archive') -Wait -PassThru -WindowStyle Hidden
A ($p3c.ExitCode -eq 0) "archive exit 0 after re-upload"
A (-not (Test-Path "$t\remote\site\a.txt")) "file archived after re-upload"

"== 4) 单文件大小上限 =="
Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300
Remove-Item -Recurse -Force "$t\remote" -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$t\remote" | Out-Null
$mock2 = Start-Process -FilePath $mockExe -ArgumentList @("--root=$t\remote", '--port=2202') -PassThru -WindowStyle Hidden
Start-Sleep -Milliseconds 900
Cfg 2202 upbig 1
$p4 = Start-Process -FilePath $exe -ArgumentList @('--config', "$t\upbig.ini", '--sync') -Wait -PassThru -WindowStyle Hidden
A ($p4.ExitCode -eq 0) "sync with size limit exit 0"
A (-not (Test-Path "$t\remote\site\big.bin")) "1MB+1 file skipped when max_file_mb=1"
A (Test-Path "$t\remote\site\a.txt") "small files still uploaded"
$sum = Get-Content "$t\logs-upbig\last-run.txt" -Encoding UTF8 -Raw
A ($sum -match '超限跳过 1 个') "summary reports skipped oversize file"
Stop-Process -Id $mock2.Id -Force -ErrorAction SilentlyContinue
Get-Process MockFtpServer -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

"== 5) 并发上传（parallel=3）=="
$t5 = "$t\par"
Remove-Item -Recurse -Force $t5 -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$t5\local", "$t5\remote" | Out-Null
1..8 | ForEach-Object { Set-Content "$t5\local\f$_.txt" ("data-" * 200) }
$mockP = Start-Process -FilePath $mockExe -ArgumentList @("--root=$t5\remote", '--port=2191') -PassThru -WindowStyle Hidden
Start-Sleep -Milliseconds 900
$cfgP = @"
[general]
log_dir=$t5\logs
state_dir=$t5\state
parallel = 3

[server]
host = 127.0.0.1
port = 2191
user = u
password = p
tls = off
allow_plaintext = true

[update]
enabled = false

[job:p]
enabled = true
local = $t5\local
remote = /p
mode = upload
"@
[System.IO.File]::WriteAllText("$t5\cfg.ini", $cfgP, $utf8)
$pp = Start-Process -FilePath $exe -ArgumentList @('--config', "$t5\cfg.ini", '--sync') -Wait -PassThru -WindowStyle Hidden
A ($pp.ExitCode -eq 0) "parallel sync exit 0 (actual $($pp.ExitCode))"
$up5 = @(Get-ChildItem "$t5\remote\p" -File -ErrorAction SilentlyContinue)
A ($up5.Count -eq 8) "all 8 files uploaded (actual $($up5.Count))"
$pLog = Get-Content "$t5\logs\sync-$(Get-Date -Format yyyyMMdd).log" -Encoding UTF8 -Raw
A ($pLog -match '并发上传：3') "log says 3 parallel workers"
Stop-Process -Id $mockP.Id -Force -ErrorAction SilentlyContinue

"== 6) 断点续传（REST）=="
$t6 = "$t\resume"
Remove-Item -Recurse -Force $t6 -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$t6\remote\rc", "$t6\up", "$t6\arc" | Out-Null
$content = ("0123456789abcdefghij" * 5000)   # 100 KB
[System.IO.File]::WriteAllText("$t6\up\big.txt", $content, $utf8)
$mockR = Start-Process -FilePath $mockExe -ArgumentList @("--root=$t6\remote", '--port=2192') -PassThru -WindowStyle Hidden
Start-Sleep -Milliseconds 900
$cfgR = @"
[general]
log_dir=$t6\logs
state_dir=$t6\state
parallel = 1

[server]
host = 127.0.0.1
port = 2192
user = u
password = p
tls = off
allow_plaintext = true

[update]
enabled = false

[job:r]
enabled = true
local = $t6\up
remote = /rc
mode = upload
"@
[System.IO.File]::WriteAllText("$t6\up.ini", $cfgR, $utf8)
Start-Process -FilePath $exe -ArgumentList @('--config', "$t6\up.ini", '--sync') -Wait -WindowStyle Hidden | Out-Null
# 预置一半的 .part，模拟上次中断
$bytes = [System.IO.File]::ReadAllBytes("$t6\remote\rc\big.txt")
$half = [int]($bytes.Length / 2)
[System.IO.File]::WriteAllBytes("$t6\arc\big.txt.part", $bytes[0..($half-1)])
$cfgA = @"
[general]
log_dir=$t6\logsA
state_dir=$t6\stateA
parallel = 1

[server]
host = 127.0.0.1
port = 2192
user = u
password = p
tls = off
allow_plaintext = true

[update]
enabled = false

[job:r]
enabled = true
local = $t6\arc
remote = /rc
verify_hash = false
"@
[System.IO.File]::WriteAllText("$t6\arc.ini", $cfgA, $utf8)
$pr = Start-Process -FilePath $exe -ArgumentList @('--config', "$t6\arc.ini", '--archive') -Wait -PassThru -WindowStyle Hidden
A ($pr.ExitCode -eq 0) "resume archive exit 0 (actual $($pr.ExitCode))"
$got = [System.IO.File]::ReadAllText("$t6\arc\big.txt", $utf8)
A ($got -eq $content) "resumed file content is complete and correct"
$aLog = Get-Content "$t6\logsA\sync-$(Get-Date -Format yyyyMMdd).log" -Encoding UTF8 -Raw
A ($aLog -match '断点续传') "log says resumed from existing .part"
Stop-Process -Id $mockR.Id -Force -ErrorAction SilentlyContinue
"== 7) 并发下载（parallel=3）=="
$t7 = "$t\pardl"
Remove-Item -Recurse -Force $t7 -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$t7\remote\pd", "$t7\up", "$t7\arc" | Out-Null
$mockD = Start-Process -FilePath $mockExe -ArgumentList @("--root=$t7\remote", '--port=2193') -PassThru -WindowStyle Hidden
Start-Sleep -Milliseconds 900
1..6 | ForEach-Object { Set-Content "$t7\up\d$_.txt" ("row-" * 300) }
$cfgUp = @"
[general]
log_dir=$t7\logsU
state_dir=$t7\stateU
parallel = 1

[server]
host = 127.0.0.1
port = 2193
user = u
password = p
tls = off
allow_plaintext = true

[update]
enabled = false

[job:d]
enabled = true
local = $t7\up
remote = /pd
mode = upload
"@
[System.IO.File]::WriteAllText("$t7\up.ini", $cfgUp, $utf8)
Start-Process -FilePath $exe -ArgumentList @('--config', "$t7\up.ini", '--sync') -Wait -WindowStyle Hidden | Out-Null
$cfgDl = @"
[general]
log_dir=$t7\logsD
state_dir=$t7\stateD
parallel = 3

[server]
host = 127.0.0.1
port = 2193
user = u
password = p
tls = off
allow_plaintext = true

[update]
enabled = false

[job:d]
enabled = true
local = $t7\arc
remote = /pd
verify_hash = false
"@
[System.IO.File]::WriteAllText("$t7\arc.ini", $cfgDl, $utf8)
$pd = Start-Process -FilePath $exe -ArgumentList @('--config', "$t7\arc.ini", '--archive') -Wait -PassThru -WindowStyle Hidden
A ($pd.ExitCode -eq 0) "parallel archive exit 0 (actual $($pd.ExitCode))"
A (@(Get-ChildItem "$t7\arc" -File -ErrorAction SilentlyContinue).Count -eq 6) "all 6 files archived"
A (([System.IO.File]::ReadAllText("$t7\logsD\sync-$(Get-Date -Format yyyyMMdd).log", [Text.Encoding]::UTF8)) -match '并发下载：3') "log says 3 download workers"
Stop-Process -Id $mockD.Id -Force -ErrorAction SilentlyContinue
"==== PASS=$pass FAIL=$fail ===="
