# X10 helper: every 5s, total connected subscribers across all rates-client pods + server restarts.
# Usage: .\exercises\extreme\x10-reconnect-storm\watch-connected.ps1
$ns = "practice-x10"
while ($true) {
  $total = 0
  kubectl -n $ns logs -l app=rates-client --tail=1 2>$null | ForEach-Object {
    if ($_ -match 'connected=\s*(\d+)/') { $total += [int]$Matches[1] }
  }
  $pods = kubectl -n $ns get pods -l app=rates-stream --no-headers 2>$null | ForEach-Object {
    $f = -split $_; "$($f[0]) $($f[1]) restarts=$($f[3])"
  }
  "{0} connected={1}/180  {2}" -f (Get-Date -Format HH:mm:ss), $total, ($pods -join "  ")
  Start-Sleep 5
}
