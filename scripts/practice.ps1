# Practice round: deploy a broken workload you have NOT seen before.
#   .\scripts\practice.ps1            # one random practice (1-25)
#   .\scripts\practice.ps1 17         # a specific one
#   .\scripts\practice.ps1 -Chaos     # six random practices at once
#   .\scripts\practice.ps1 -Reveal    # which one(s) did I get?
param([int]$Pick = 0, [switch]$Chaos, [switch]$Reveal)
$root = Split-Path $PSScriptRoot -Parent
$state = Join-Path ([IO.Path]::GetTempPath()) 'hardparts-practice'
$count = 25

if ($Reveal) {
    if (-not (Test-Path $state)) { Write-Host 'no practice deployed yet'; exit 1 }
    Write-Host "You got practice #$(Get-Content $state). Answer key: practice/quick/ANSWERS.md"; exit 0
}

& (Join-Path $root 'setup\reset.ps1') | Out-Null
if ($Chaos) {
    # p19 is a namespace quota that would block the others, so chaos skips it
    $picks = 1..$count | Where-Object { $_ -ne 19 } | Get-Random -Count 6 | Sort-Object
    foreach ($p in $picks) { kubectl apply -f (Join-Path $root ('practice\quick\p{0:D2}.yaml' -f $p)) | Out-Null }
    ($picks -join ' ') | Set-Content $state
    Write-Host "Six things are broken in namespace 'workshop'. Find them all. Go."; exit 0
}
if ($Pick -lt 1 -or $Pick -gt $count) { $Pick = Get-Random -Minimum 1 -Maximum ($count + 1) }
kubectl apply -f (Join-Path $root 'labs\00-baseline\web.yaml') | Out-Null
kubectl apply -f (Join-Path $root ('practice\quick\p{0:D2}.yaml' -f $Pick)) | Out-Null
"$Pick" | Set-Content $state
Write-Host "Something in namespace 'workshop' is broken. You have five minutes. Go."
