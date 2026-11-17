# Print what the running pod actually sees, all three ways.
$P = 'deploy/pricing-api'
Write-Host "1) env var        : $(kubectl exec $P -- printenv TARIFF_VERSION)"
Write-Host "2) volume file    : $(kubectl exec $P -- cat /etc/pricing/TARIFF_VERSION)"
Write-Host "3) subPath file   : $(kubectl exec $P -- grep tariff /app/settings.yaml)"
Write-Host "   app says       : $(kubectl exec $P -- sh -c 'wget -qO- localhost:9898 | grep message')"
