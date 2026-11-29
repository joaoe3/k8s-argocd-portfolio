#!/usr/bin/env bash
# Recover the kind cluster after a slow start (laptop/WSL/Docker boot).
# Symptoms it fixes: Argo CD stuck in "Unknown" (DNS timeouts, repo-server
# restarting), and NetworkPolicies not enforced because kindnet couldn't
# load them from the API server while the network was still settling.
set -euo pipefail

echo "1/4 Waiting for CoreDNS..."
kubectl rollout status deployment coredns -n kube-system --timeout=120s

echo "2/4 Restarting kindnet so it reloads NetworkPolicies..."
kubectl rollout restart daemonset kindnet -n kube-system
kubectl rollout status daemonset kindnet -n kube-system --timeout=120s

echo "3/4 Restarting Argo CD repo-server and application controller..."
kubectl rollout restart deployment argocd-repo-server -n argocd
kubectl rollout restart statefulset argocd-application-controller -n argocd
kubectl rollout status deployment argocd-repo-server -n argocd --timeout=180s
kubectl rollout status statefulset argocd-application-controller -n argocd --timeout=180s

echo "4/4 Refreshing the application..."
kubectl annotate application dashboard-app -n argocd \
  argocd.argoproj.io/refresh=hard --overwrite >/dev/null
sleep 20
kubectl get applications -n argocd
