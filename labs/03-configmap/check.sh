#!/usr/bin/env bash
# Print what the running pod actually sees, all three ways.
P=deploy/pricing-api
echo "1) env var        : $(kubectl exec $P -- printenv TARIFF_VERSION)"
echo "2) volume file    : $(kubectl exec $P -- cat /etc/pricing/TARIFF_VERSION)"
echo "3) subPath file   : $(kubectl exec $P -- grep tariff /app/settings.yaml)"
echo "   app says       : $(kubectl exec $P -- wget -qO- localhost:9898 | grep message)"
