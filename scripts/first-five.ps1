# The First Five Minutes: a repeatable triage pass for a misbehaving cluster.
# Read-only. Safe to run against any cluster you have access to.
#   .\scripts\first-five.ps1                # all namespaces
#   .\scripts\first-five.ps1 -Namespace workshop
param([string]$Namespace = '')

$nsArgs = if ($Namespace) { @('-n', $Namespace) } else { @('-A') }
function Write-Section($t) { Write-Host "`n== $t ==" -ForegroundColor Red }

Write-Section '1. Are the nodes healthy?  (NotReady, pressure, cordoned)'
kubectl get nodes -o wide
kubectl top nodes 2>$null
if ($LASTEXITCODE -ne 0) { Write-Host '(metrics-server not available)' }

Write-Section '2. What is unhappy?  (not Running/Completed, not fully Ready, or restarting)'
$pods = (kubectl get pods @nsArgs -o json | ConvertFrom-Json).items
$unhappy = @($pods | Where-Object {
    $cs = @($_.status.containerStatuses)
    ($_.status.phase -notin 'Running', 'Succeeded') -or
    ($cs | Where-Object { -not $_.ready }) -or
    ($cs | Where-Object { $_.restartCount -gt 0 })
})
if ($unhappy.Count -eq 0) { Write-Host '(every pod is Running and Ready with 0 restarts)' }
$unhappy | ForEach-Object {
    $cs = @($_.status.containerStatuses)
    [pscustomobject]@{
        Namespace = $_.metadata.namespace
        Name      = $_.metadata.name
        Phase     = $_.status.phase
        Ready     = "$(@($cs | Where-Object ready).Count)/$($cs.Count)"
        Restarts  = [int]($cs | Measure-Object restartCount -Sum).Sum
        Waiting   = ($cs | ForEach-Object { $_.state.waiting.reason }) -join ','
    }
} | Format-Table -AutoSize

Write-Section '3. What has the cluster been complaining about?  (Warning events, newest last)'
kubectl get events @nsArgs --field-selector type=Warning --sort-by=.lastTimestamp | Select-Object -Last 20

Write-Section '4. For each unhappy pod: state, last state, and its own events'
foreach ($p in $unhappy) {
    $ns = $p.metadata.namespace; $name = $p.metadata.name
    Write-Host "--- $ns/$name"
    foreach ($c in @($p.status.containerStatuses)) {
        Write-Host "  container=$($c.name) ready=$($c.ready) restarts=$($c.restartCount)"
        Write-Host "    state=$($c.state | ConvertTo-Json -Compress -Depth 5)"
        Write-Host "    lastState=$($c.lastState | ConvertTo-Json -Compress -Depth 5)"
    }
    $desc = kubectl -n $ns describe pod $name
    $i = [array]::IndexOf($desc, ($desc | Where-Object { $_ -like 'Events:*' } | Select-Object -First 1))
    if ($i -ge 0) { $desc[$i..($desc.Count - 1)] | Select-Object -Last 6 }
}

Write-Section '5. What did they say before they died?  (logs --previous, last 10 lines)'
foreach ($p in $unhappy) {
    if ((@($p.status.containerStatuses) | Measure-Object restartCount -Sum).Sum -eq 0) { continue }
    Write-Host "--- $($p.metadata.namespace)/$($p.metadata.name) (previous container)"
    $out = kubectl -n $p.metadata.namespace logs $p.metadata.name --previous --all-containers --tail=10 2>$null
    if ($LASTEXITCODE -eq 0) { $out | ForEach-Object { "    $_" } }
    else {
        # the current container is itself already dead and "previous" was garbage-collected: show current
        kubectl -n $p.metadata.namespace logs $p.metadata.name --all-containers --tail=10 2>&1 |
            ForEach-Object { "    (current) $_" }
    }
}

Write-Host "`nNow match what you see to a signature in README.md#failure-signatures"
