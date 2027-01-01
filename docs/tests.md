# Tests à la main

Une fiche par test : commandes, puis résultat attendu. Tout se lance depuis `kube-infra/`, dans le même terminal `bash`.

| Test | Durée | Effet sur l'app |
|---|---|---|
| [1. Allumer et contrôler](#1-allumer-et-contrôler) | 5 min | aucun |
| [2. Connexions OIDC](#2-connexions-oidc) | 10 min | aucun |
| [3. Preuves de sécurité](#3-preuves-de-sécurité) | 1 min | aucun |
| [4. Version buguée annulée](#4-version-buguée-annulée-par-le-canary) | 10 min | quelques erreurs 500, voulues |
| [5. Drain d'un worker](#5-drain-dun-worker) | 5 min | app coupée environ 40 s si MySQL change de nœud |
| [6. Éteindre](#6-éteindre) | 2 min | coupure |
| [7. Changer la taille des VM](#7-changer-la-taille-des-vm) | 5 min | coupure |
| [8. Pod Invaders et autoscaling](#8-pod-invaders-et-autoscaling) | 10 min | aucun |

Autres tests : version défaillante ([demo.md](demo.md#4-version-défaillante-8-min)), cluster recréé de zéro ([rebuild.md](rebuild.md)), upgrade de k3s ([upgrade.md](upgrade.md)).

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

`oauth2-proxy` peut mettre quelques minutes de plus que l'app : tant qu'il n'est pas prêt, Prometheus et Alertmanager ne répondent pas et `make demo-proofs` échoue sur eux.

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

## 5. Drain d'un worker

**But :** vider un nœud de ses pods, comme avant une maintenance, et voir si les deux autres tiennent.

> **Réussi le 01/01/2027 avec des VM de 8 Go :** aucun nœud figé, app coupée 37 s, login jamais coupé. **Échec le 31/12/2026 avec 4 Go :** deux nœuds figés, app coupée environ 12 min. Ne pas le faire sur des VM de 4 Go, ni sans sauvegarde.

Sauvegarder MySQL d'abord : [rebuild.md](rebuild.md#2-sauvegarder). Noter la valeur du compteur.

Terminal A, le suivi (avec `KUBECONFIG` de l'étape 1) :

```bash
watch -n 5 'kubectl get nodes; kubectl top nodes; kubectl get pods -A -o wide | grep -v Completed'
```

Terminal B :

```bash
kubectl get pods -A -o wide --field-selector spec.nodeName=kube-3      # ce qui va bouger
kubectl drain kube-3 --ignore-daemonsets --delete-emptydir-data --timeout=300s
```

Attendu : `kube-3` passe `Ready,SchedulingDisabled`, ses pods redémarrent sur les autres nœuds. Puis le rouvrir, toujours :

```bash
kubectl uncordon kube-3
curl -s https://app.$DOMAIN/api/counter/count      # même valeur qu'avant
```

Les pods ne reviennent pas d'eux-mêmes sur `kube-3`.

**Si un nœud passe `NotReady`, ou si `kubectl top nodes` affiche `<unknown>`** : il est figé. Ne pas attendre.

```bash
kubectl uncordon kube-3                                            # rendre de la place
aws ec2 describe-instances --filters 'Name=tag:Name,Values=kube-*' \
  --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceId]' --output text
aws ec2 reboot-instances --instance-ids <id du nœud figé>          # environ 3 min
```

Si c'est `kube-1`, le tunnel se coupe : relancer `make tunnel`. La suite est dans [upgrade.md](upgrade.md#si-un-nœud-ne-répond-plus).

### Résultat avec 8 Go (01/01/2027)

Sous charge : `../kube-app/scripts/load.sh https://app.$DOMAIN/api/counter/count 170 4`, lancé 10 s avant le drain.

| Heure | Ce qui se passe |
|---|---|
| 00:18:18 | début du drain de `kube-3` : MySQL, un pod web, Alertmanager |
| 00:19:22 | MySQL s'arrête, premières erreurs de l'app |
| 00:19:26 | drain terminé en 68 s, sans erreur |
| 00:19:59 | MySQL a redémarré sur `kube-2`, l'app répond de nouveau |

- App coupée **37 s** : 5 269 requêtes, 1 183 erreurs (500 puis 503), toutes dans cet intervalle. MySQL n'a qu'une instance, donc l'app attend qu'elle redémarre ailleurs. `load.sh` finit par `FAIL` : c'est attendu.
- Login (dex et Keycloak) jamais coupé : leurs pods n'étaient pas sur `kube-3`.
- Compteur inchangé, aucune donnée perdue.
- Mémoire utilisée au plus haut : `kube-1` 4,7 Go, `kube-2` 3,2 Go, sur 7,6 Go chacun. Les 3 nœuds sont restés `Ready`.

Limite du test : `kube-3` portait moins de pods que la veille (environ 0,9 Go au lieu de 1,9). Mais à la fin, les deux nœuds restants portaient bien toute la plateforme. Le drain de `kube-1` et de `kube-2` n'a pas été rejoué avec 8 Go.

### Résultat avec 4 Go (31/12/2026)

| Heure | Ce qui se passe |
|---|---|
| 15:17:51 | début du drain de `kube-3` |
| 15:18:14 | drain terminé en 23 s, sans erreur |
| vers 15:18:15 | `kube-2`, qui a reçu presque tous les pods, se fige |
| 15:22:32 | `kube-3` rouvert, `kube-2` redémarré |
| 15:24:35 | `kube-2` de retour, mais `kube-1` se fige : 229 Mio libres, 134 Mo/s de lecture disque |
| 15:27:20 | `kube-1` redémarré |
| 15:29:18 | les 3 nœuds sont `Ready` |
| 15:30:20 | app et login de retour, compteur inchangé : aucune donnée perdue |

**Cause :** la mémoire. À deux, `kube-1` et `kube-2` avaient environ 2,2 Go libres, pour 1,9 Go de pods à reprendre : presque aucune marge. Le nœud passe alors son temps à relire ses programmes sur le disque et ne répond plus. L'éviction ne se déclenche que sous 200 Mio libres : le gel arrive juste avant.

**Correction :** des VM de 8 Go ([test 7](#7-changer-la-taille-des-vm)).

## 6. Éteindre

Sinon, les VM consomment des crédits jusqu'à leur arrêt automatique.

```bash
aws ec2 stop-instances --instance-ids $IDS
aws ec2 wait instance-stopped --instance-ids $IDS
```

Crédits AWS restants :

```bash
aws freetier get-account-plan-state --region us-east-1 --query accountPlanRemainingCredits
```

## 7. Changer la taille des VM

Les disques, les données et l'IP fixe sont gardés. Le plan gratuit AWS n'autorise que certaines tailles :

```bash
aws ec2 describe-instance-types --filters Name=free-tier-eligible,Values=true \
  --query 'InstanceTypes[].[InstanceType,MemoryInfo.SizeInMiB]' --output text
```

VM éteintes ([étape 6](#6-éteindre)), modifier `instance_type` dans `terraform/terraform.tfvars` (hors Git), par exemple `"m7i-flex.large"`, puis :

```bash
make infra-plan      # attendu : 0 to add, 4 to change, 0 to destroy
make infra-apply
```

Les 4 changements sont les 3 VM et la règle d'arrêt du soir. **Si le plan annonce une destruction, ne pas appliquer.** Ensuite, rallumer et contrôler : [étape 1](#1-allumer-et-contrôler).

| Taille | Mémoire | Prix par VM et par heure (eu-north-1, 31/12/2026) |
|---|---|---|
| `c7i-flex.large` | 4 Go | 0,09077 $ |
| `m7i-flex.large` | 8 Go | 0,10175 $ |

Fait le 31/12/2026 : app de retour moins de 2 min après le démarrage des VM, compteur inchangé.

## 8. Pod Invaders et autoscaling

**But :** un pod détruit en jouant est remplacé par Kubernetes, le jeu ne peut rien supprimer d'autre, et KEDA ajoute des serveurs quand les joueurs arrivent. Règles du jeu : `docs/game.md` dans `kube-app`.

**État au 01/01/2027 :** réussi sur un cluster local. **Pas encore joué sur AWS.**

### Sur AWS

VM allumées ([étape 1](#1-allumer-et-contrôler)). Au premier allumage, ArgoCD installe KEDA et le jeu tout seul.

```bash
kubectl -n argocd get applications keda game-onboarding pod-invaders   # Synced / Healthy
kubectl -n game get pods          # 2 serveurs et Valkey, 1/1
kubectl -n arena get pods         # 12 cibles, 1/1
kubectl -n game get certificate   # READY True
make demo-proofs                  # section "Pod Invaders" comprise
```

Dans deux autres terminaux, avec le même `KUBECONFIG` :

```bash
kubectl -n arena get pods -w      # les pods détruits et leurs remplaçants
kubectl -n game get hpa -w        # le nombre de serveurs
```

1. Ouvrir `https://game.$DOMAIN/screen` avec `alice`, puis scanner le QR code avec un téléphone.
2. **Lancer 90 s** et jouer. Attendu : chaque créature détruite revient avec un autre nom.
3. Choisir **50 bots**. Attendu : de 2 à 5 serveurs, car KEDA vise 10 joueurs par serveur. Le 6e n'arrive qu'au-dessus de 50 joueurs.
4. Remettre **0 bot**. Attendu : retour à 2 serveurs en quelques minutes.
5. Ouvrir le tableau **Pod Invaders** dans Grafana : les courbes suivent les étapes 2 à 4.

À relever : temps de remplacement d'un pod, mémoire des nœuds (`kubectl top nodes`), processeur de `kube-1` pendant la partie.

### Sans cluster, avec de faux pods

Depuis `kube-app/`, avec Docker :

```bash
docker run -d --rm --name invaders-valkey -p 127.0.0.1:6379:6379 valkey/valkey:9.2.2-alpine
cd game
FLEET=fake PUBLIC_URL=http://<ip du PC>:8080 go run . serve    # grand écran : http://localhost:8081/screen
docker stop invaders-valkey                                     # à la fin
```

Le port 8080 est ouvert à tout le réseau local pendant ce temps, pour les téléphones.

### Résultat sur un cluster local (01/01/2027)

Cluster kind jetable de 3 nœuds, avec les vrais namespaces, règles d'admission, quotas, droits et KEDA.

| Mesure | Résultat |
|---|---|
| Remplacement d'un pod | 0,7 s en médiane, 1,4 s pour 95 % des pods |
| 50 bots | de 2 à 5 serveurs en 15 s environ, 10 joueurs sur chacun |
| Retour à 0 bot | 2 serveurs |
| Mémoire d'un serveur de jeu | 37 Mio au plus |
| Droits du jeu | supprimer un pod : oui dans `arena`, non dans `game` et `kube-system`. Créer un pod, lire un Secret : non |

Non testé en local : HTTPS, login du grand écran, téléchargement des images privées, tableau Grafana. Sur AWS, le remplacement sera sans doute plus lent.
