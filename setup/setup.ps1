# Stand up the workshop cluster with k3d. Safe to re-run. (Windows PowerShell 5.1+ / PowerShell 7)
#   powershell -ExecutionPolicy Bypass -File setup\setup.ps1
$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

$Cluster = 'hardparts'

foreach ($tool in 'docker', 'k3d', 'kubectl') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        Write-Error "missing: $tool (see README.md, Setup)"; exit 1
    }
}

docker info *> $null
if ($LASTEXITCODE -ne 0) { Write-Error 'Docker is not running. Start Docker Desktop / Rancher Desktop and retry.'; exit 1 }

k3d cluster list $Cluster *> $null
if ($LASTEXITCODE -eq 0) {
    Write-Host "==> cluster '$Cluster' already exists, reusing it"
    k3d cluster start $Cluster *> $null
} else {
    Write-Host "==> creating k3d cluster '$Cluster' (about 30-60 seconds)"
    k3d cluster create --config k3d-config.yaml
    if ($LASTEXITCODE -ne 0) { Write-Error 'k3d cluster create failed'; exit 1 }
}
kubectl config use-context "k3d-$Cluster" | Out-Null

Write-Host '==> pre-loading workshop images (so conference wifi cannot hurt you)'
$arch = (docker info --format '{{.Architecture}}') -replace 'x86_64', 'amd64' -replace 'aarch64', 'arm64'
$images = Get-Content images.txt | Where-Object { $_.Trim() -ne '' }
$tar = Join-Path ([IO.Path]::GetTempPath()) 'workshop-images.tar'
foreach ($img in $images) {
    docker image inspect $img *> $null
    if ($LASTEXITCODE -ne 0) { docker pull -q --platform "linux/$arch" $img | Out-Null }
}
docker save --platform "linux/$arch" -o $tar @images 2> $null
if ($LASTEXITCODE -ne 0) { docker save -o $tar @images }
k3d image import $tar -c $Cluster *> $null
if ($LASTEXITCODE -eq 0) { Write-Host "    loaded: $($images -join ' ')" }
else { Write-Warning 'preload failed; nodes will pull images from the network instead' }
Remove-Item $tar -ErrorAction SilentlyContinue

Write-Host '==> creating the workshop namespace'
kubectl apply -f ..\labs\00-baseline\namespace.yaml | Out-Null
kubectl config set-context --current --namespace=workshop | Out-Null

Write-Host '==> waiting for metrics-server (bundled with k3s)'
kubectl -n kube-system rollout status deployment/metrics-server --timeout=120s | Out-Null

Write-Host ''
kubectl get nodes -L tier
Write-Host ''
Write-Host "Ready. Your default namespace is now 'workshop'."
Write-Host 'Next: kubectl apply -f labs/00-baseline/'
