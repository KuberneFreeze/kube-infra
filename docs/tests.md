# Tests à la main

Une fiche par test : commandes, puis résultat attendu. Tout se lance depuis `kube-infra/`, dans le même terminal `bash`.

| Test | Durée | Effet sur l'app |
|---|---|---|
| [1. Allumer et contrôler](#1-allumer-et-contrôler) | 5 min | aucun |
| [2. Connexions OIDC](#2-connexions-oidc) | 10 min | aucun |
| [3. Preuves de sécurité](#3-preuves-de-sécurité) | 1 min | aucun |
| [4. Version buguée annulée](#4-version-buguée-annulée-par-le-canary) | 10 min | quelques erreurs 500, voulues |
| [5. Éteindre](#5-éteindre) | 2 min | coupure |

Autres tests : version défaillante ([demo.md](demo.md#4-version-défaillante-8-min)), cluster recréé de zéro ([rebuild.md](rebuild.md)), upgrade et drain ([upgrade.md](upgrade.md)).

## 1. Allumer et contrôler

```bash
aws login
export AWS_REGION=eu-north-1
IDS=$(aws ec2 describe-instances --filters 'Name=tag:Name,Values=kube-*' \
  --query 'Reservations[].Instances[].InstanceId' --output text)
aws ec2 start-instances --instance-ids $IDS
aws ec2 wait instance-running --instance-ids $IDS
```

Dans un **second terminal**, à laisser ouvert : `make tunnel`

```bash
export KUBECONFIG=$PWD/.kube/aws-perso-admin.yaml
export DOMAIN=$(awk '/^CLUSTER_DOMAIN:/ {print $2}' clusters/aws-perso.yaml)
kubectl get nodes                                  # 3 nœuds Ready
kubectl -n argocd get applications                 # toutes Synced / Healthy
kubectl get pods -A | grep -v Completed            # tous prêts : 1/1, 2/2...
curl -s https://app.$DOMAIN/api/counter/count      # {"value":...}
```

Compter 4 minutes. Pendant ce temps, dex, oauth2-proxy et le router MySQL passent par `CrashLoopBackOff`, et l'app répond 503 : c'est normal, ils attendent Keycloak et MySQL. ArgoCD peut afficher `Healthy` trop tôt : se fier aux pods.

Heure d'extinction automatique (en UTC), et prolongation :

```bash
(cd ansible && ansible kube-1 -b -m ansible.builtin.command -a "systemctl list-timers lab-auto-stop.timer")
make lab-extend MINUTES=120
```

## 2. Connexions OIDC

Mots de passe, à afficher seulement dans son propre terminal :

```bash
ansible-vault view --vault-password-file .vault-pass ansible/vars/secrets.vault.yml | grep -A3 'users:'
```

Dans le navigateur :

| Compte | Outil | Attendu |
|---|---|---|
| `alice` (admins) | `https://grafana.$DOMAIN` | tout est visible, dont le dashboard **Kube App** |
| `carol` (app-devs) | Grafana | données de `app` avec `Prometheus (app)` et `Loki (app)`, `Forbidden` avec les autres sources |
| `alice` | `https://argocd.$DOMAIN` | toutes les Applications, synchronisation possible |
| `bob` (viewers) | ArgoCD | toutes les Applications, synchronisation refusée |

**Changer de compte.** Le bouton de l'outil ne ferme pas la session Keycloak, qui reconnecte aussitôt le même utilisateur :

1. Se déconnecter de l'outil.
2. Ouvrir `https://auth.$DOMAIN/realms/kube/protocol/openid-connect/logout` et confirmer.
3. Se reconnecter avec l'autre compte.

Avec `kubectl` :

```bash
make kubeconfig                                               # une seule fois
KUBECONFIG=.kube/aws-perso-oidc.yaml kubectl auth whoami      # le navigateur s'ouvre
```

Attendu : `oidc:alice@kubefreeze.local` et le groupe `oidc:k8s-admins`. Pour un autre compte : déconnexion Keycloak (étape 2 ci-dessus), `kubectl oidc-login clean` pour oublier l'ancien jeton, puis la même commande. Les lignes `ERROR:content/zygote` viennent du navigateur : les ignorer.

## 3. Preuves de sécurité

```bash
make demo-proofs       # finit par "OK: every proof passed"
```

Contrôle HTTPS, OIDC, droits des trois comptes, règles d'admission et réseau. Rien n'est créé dans le cluster.

## 4. Version buguée, annulée par le canary

**But :** prouver qu'une version qui démarre bien mais répond mal est retirée toute seule. L'image `-buggy` a le même code, mais une requête sur deux renvoie une 500.

**Laisse des traces :** un tag et deux commits publics dans `kube-app`, une image dans GHCR.

Terminal A, la charge (sans trafic, il n'y a rien à mesurer et la version passe) :

```bash
../kube-app/scripts/load.sh https://app.$DOMAIN/api/counter/count 660 4
```

Terminal B, la release :

```bash
cd ../kube-app && git pull
git tag | tail -5                    # choisir un numéro libre
BUG=0.3.4-buggy                      # le suffixe -buggy est obligatoire
git tag -a v$BUG -m "buggy demo" && git push origin v$BUG
```

Terminal C, le suivi (avec `KUBECONFIG` de l'étape 1) :

```bash
kubectl -n app get analysisrun -w                      # Running, puis Failed
kubectl -n app get rollout kube-app-web -o jsonpath='{.status.phase} {.status.message}{"\n"}'
kubectl -n app get traefikservice kube-app-web -o jsonpath='{.spec.weighted.services[*].weight}{"\n"}'   # stable, canary
```

Mesuré sur AWS le 31/12/2026 (`0.3.2-buggy`) :

| Heure | Ce qui se passe |
|---|---|
| 15:08:21 | tag publié |
| 15:10:26 | CI verte, commit `deploy 0.3.2-buggy` |
| 15:11:54 | ArgoCD démarre 1 pod bugué, les 2 pods `0.3.0` restent |
| 15:12:01 | le pod bugué reçoit 10 % du trafic, premières erreurs |
| 15:13:03 | 1re mesure : 51,8 % d'erreurs sur la version buguée (seuil : 5 %) |
| 15:13:23 | 2e mesure : 49,1 %. **Release annulée, 100 % du trafic revient à `0.3.0`** |
| 15:13:33 | retour arrière par Git |
| 15:14:06 | ArgoCD `Synced / Healthy` |

Annulation **82 s** après l'arrivée à 10 %, sans intervention. Pendant ces 82 s, environ 5 % des requêtes échouent, aucune ensuite. Total : 20 465 requêtes, 124 erreurs 500 (0,6 %). `load.sh` finit par `FAIL` : c'est attendu.

**Remettre la bonne version**, dans le terminal B. Obligatoire : Git demande encore la version buguée, donc ArgoCD reste `Degraded`.

```bash
git pull
scripts/set-version.sh 0.3.0         # la dernière bonne version
git commit -am "chore(release): roll back to 0.3.0" && git push
```

Dans ArgoCD, **Refresh** sur `kube-app` : elle redevient `Healthy`.

**Si la CI échoue sur `Scan image`** : une faille corrigeable vient d'être publiée, et rien n'est déployé. Lire le paquet en cause, corriger, pousser sur `main`, puis publier un **nouveau** numéro :

```bash
gh run list -R KuberneFreeze/kube-app -L 3
gh run view <id> -R KuberneFreeze/kube-app --log-failed | grep -E 'Total|CVE'
```

**Si le canary n'annule pas** (poids à `50 50` ou plus) : faire tout de suite ce retour arrière.

## 5. Éteindre

Sinon, les VM consomment des crédits jusqu'à leur arrêt automatique.

```bash
aws ec2 stop-instances --instance-ids $IDS
aws ec2 wait instance-stopped --instance-ids $IDS
```

Crédits AWS restants :

```bash
aws freetier get-account-plan-state --region us-east-1 --query accountPlanRemainingCredits
```
