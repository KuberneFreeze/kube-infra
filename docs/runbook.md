# Exploitation

## Démarrage quotidien

Les VM s'éteignent chaque soir. Au rallumage, k3s, puis tous les pods, redémarrent seuls. L'IP publique de `kube-1` ne change pas, donc les noms et les certificats restent valides.

```bash
make tunnel                                    # terminal dédié
export KUBECONFIG=$PWD/.kube/aws-perso-oidc.yaml
kubectl get nodes                              # 3 Ready après 2 à 3 minutes
kubectl -n argocd get applications             # Synced / Healthy
```

L'app répond après 2 à 4 minutes. `dex` et `oauth2-proxy` redémarrent plusieurs fois (`CrashLoopBackOff`) tant que Keycloak n'est pas prêt : attendre quelques minutes, sans rien faire.

## Accès

| Besoin | Comment |
|---|---|
| UI (ArgoCD, Grafana, Headlamp...) | navigateur, login Keycloak |
| kubectl nominatif | `make tunnel` + `make kubeconfig` |
| kubectl d'urgence (cluster-admin, sans OIDC) | `make tunnel` + `.kube/<cluster>-admin.yaml` |
| Shell sur un nœud | `aws ssm start-session --target <instance-id>` |

## Dépannage

| Symptôme | Vérification | Cause fréquente |
|---|---|---|
| Une Application reste `OutOfSync` ou `Degraded` | UI ArgoCD, ou `kubectl -n argocd get app <nom> -o yaml` (section `status.conditions`) | erreur de rendu : lancer `scripts/render.sh <cluster> platform/<nom>` en local |
| Certificat non émis | `kubectl get certificate,challenge -A`, puis `kubectl describe challenge -n <ns>` | port 80 fermé, nom sslip.io erroné, quota Let's Encrypt |
| Login OIDC en erreur | `kubectl -n auth logs deploy/dex` | Keycloak pas encore prêt, secret client différent entre dex et l'outil |
| `kubectl` répond `Unauthorized` en OIDC | `kubectl oidc-login get-token ...` (voir le kubeconfig), puis `sudo journalctl -u k3s` sur `kube-1` | dex injoignable depuis `kube-1`, certificat dex non valide |
| `Forbidden` ou 401 dans un panneau Grafana | `kubectl -n monitoring logs deploy/prometheus-rbac-proxy -c cluster`, `kubectl -n logging logs deploy/loki-rbac-proxy` | la personne n'a pas le droit dans ce namespace, ou dex est injoignable. Se déconnecter puis se reconnecter |
| Release de l'app `Degraded`, l'ancienne version sert toujours | `kubectl -n app describe rollout kube-app-web`, `kubectl -n app get analysisrun` | canary annulé : trop d'erreurs 5xx, pods jamais prêts, ou Prometheus injoignable. Remettre l'ancienne version dans Git, puis corriger |
| Pod `Pending` | `kubectl describe pod` | requests trop élevées, PVC non lié (EFS injoignable) |
| Requête refusée par l'admission | message du refus | policy `kubefreeze.io/...` : corriger le manifest (ressources, labels, registre, tag) |
| Connexion refusée entre deux pods, alors que les deux sont `Ready` | `kubectl get networkpolicy -n <namespace de destination>` | port non ouvert dans `platform/network-policies/` |
| VM bloquée en `stopping`, ou `running` après l'heure d'arrêt | au démarrage suivant : `sudo journalctl -b -1 -u k8s-pods-stop` sur le nœud | processus bloqué sur l'EFS. Forcer : `aws ec2 stop-instances --instance-ids <id>` |
| `kube-app-0` en erreur dès sa création, `Access denied for user 'localroot'` | `kubectl -n app get pod kube-app-0 -o yaml` (`initmysql` en `OOMKilled`) | initialisation de MySQL tuée par manque de mémoire : le volume est inutilisable |
| `kube-app-0` reste en `Init:0/3`, `mount failed: exit status 32` | `kubectl -n app describe pod kube-app-0` | dossier du volume absent de l'EFS après la recréation du PVC : le recréer vide sous `/mnt/efs/k8s/app/` sur `kube-1` |
| App en 503 après un allumage, InnoDBCluster `OFFLINE` | `kubectl -n app logs deploy/kube-app-db-watchdog` | l'opérateur a démarré après MySQL : le watchdog répare seul en 2 à 3 minutes |
| Aucun message sur Discord | métrique `alertmanager_notifications_failed_total{integration="discord"}` dans Grafana | webhook absent ou faux dans le vault : voir [provisioning.md](provisioning.md), section 1 |
| SealedSecret non déchiffré | `kubectl -n sealed-secrets logs deploy/sealed-secrets-controller` | clé non restaurée : relancer `make provision` |

## Rendu local d'un composant

```bash
scripts/render.sh aws-perso platform/monitoring | less   # exactement ce qu'ArgoCD applique
make validate                                            # tous les composants + schémas
```

## Ajouter un composant de plateforme

1. Créer `platform/<nom>/kustomization.yaml` (chart épinglé, `valuesFile`, labels).
2. Ajouter `platform/apps/application-<nom>.yaml` avec la bonne sync wave, puis le référencer dans `platform/apps/kustomization.yaml`.
3. Si le composant a besoin d'un namespace, l'ajouter dans `platform/namespaces/`.
4. Ouvrir ses ports dans `platform/network-policies/` : tout est fermé par défaut. Un nouveau namespace s'ajoute aussi à `networkpolicy-default-deny.yaml`, et à la liste de la source `Loki` dans `platform/monitoring/values.yaml` (sinon ses logs n'apparaissent pas dans Grafana).
5. Vérifier la mémoire réservée : le total doit rester sous le seuil de l'alerte `KubeMemoryOvercommit` (environ 4 690 Mo sur 12 650 avec des VM de 8 Go, mais sur 4 724 avec 4 Go). Réduire une réservation ailleurs si besoin.
6. Lancer `make validate`, `make lint` et `make scan`, puis commit et push. ArgoCD fait le reste.
