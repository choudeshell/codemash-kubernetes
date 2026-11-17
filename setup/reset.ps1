# Wipe everything the labs and practice exercises created, keep the cluster. Use between labs.
kubectl delete namespace workshop shop inventory lab-07 lab-08 lab-10 --ignore-not-found --wait=true
# practice exercises each get their own practice-<id> namespace
kubectl get ns -o name | Where-Object { $_ -like 'namespace/practice-*' } | ForEach-Object {
    kubectl delete $_ --wait=true
}
kubectl apply -f (Join-Path $PSScriptRoot '..\labs\00-baseline\namespace.yaml')
kubectl config set-context --current --namespace=workshop | Out-Null
# undo the CoreDNS stretch exercise from Lab 06 if someone ran it
kubectl -n kube-system scale deployment coredns --replicas=1 | Out-Null
Write-Host "Reset complete. Namespace 'workshop' is empty."
