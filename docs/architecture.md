# Architecture

## Vue d'ensemble

```mermaid
flowchart LR
  user((Utilisateur)) -->|"HTTPS *.IP.sslip.io"| T["Traefik<br/>NodePort 80/443"]
  subgraph cluster [Cluster k3s]
    T --> KC[Keycloak] & DEX[dex] & ARGO[ArgoCD] & HL[Headlamp] & GF[Grafana]
    T -->|forwardAuth| O2P[oauth2-proxy] --> PROM[Prometheus] & AM[Alertmanager]
    DEX -->|connecteur OIDC| KC
    ARGO & HL & GF & O2P -.OIDC.-> DEX
    API[kube-apiserver] -.valide les JWT.-> DEX
    KC --> KCDB[(PostgreSQL CNPG)]
    ALLOY[Alloy] --> LOKI[Loki]
    GF --> LOKI & PROM
    AM -->|webhook| DISCORD((Discord))
  end
  kubectl -->|tunnel SSM + kubelogin| API
  ARGO -->|pull| GIT[(Git : kube-infra / kube-app)]
  KCDB --> EFS[(EFS)]
```

## Nœuds

| Nœud | Rôle | Réseau |
|---|---|---|
| `kube-1` | serveur k3s (control plane + worker) | IP publique fixe (EIP) : seul point d'entrée |
| `kube-2`, `kube-3` | agents k3s (workers) | IP publique changeante, jamais utilisée |

Les nœuds communiquent par leurs IP privées (stables). Flannel (VXLAN) relie les pods, et le contrôleur NetworkPolicy de k3s applique les règles réseau.

`kube-1` est le nœud le plus chargé : k3s y occupe environ 1,5 Go, et Prometheus 650 Mo. Keycloak va donc de préférence sur un worker (`nodeAffinity`). Avec lui en plus, l'API a cessé de répondre par manque de mémoire. 2,2 Go y sont donc réservés au système (300 Mo sur les workers) : Kubernetes ne place des pods que dans la mémoire restante. Sous 200 Mo libres, il doit arrêter un pod plutôt que de laisser le nœud se figer. En pratique, le gel peut arriver juste avant ce seuil : vu le 31/12/2026 pendant un drain, avec des VM de 4 Go. Elles ont 8 Go depuis, et le drain passe ([tests.md](tests.md#5-drain-dun-worker)).

## Exposition

- Traefik est un Service `NodePort` sur les ports **80 et 443** (plage NodePort élargie à `80-32767`). Seul `kube-1` accepte ces ports dans le Security Group.
- Noms : `<service>.<ip-avec-tirets>.sslip.io`, par exemple `grafana.15-236-10-20.sslip.io`.
- Le port 80 redirige vers 443, sauf pour les challenges HTTP-01 de Let's Encrypt, que Let's Encrypt suit à travers la redirection.
- La policy `restrict-nodeport` interdit tout autre Service NodePort ou LoadBalancer : la plage commençant à 80, un NodePort aléatoire pourrait masquer un port système.
- L'API Kubernetes n'est pas exposée sur Internet. On y accède par un tunnel SSM (`make tunnel`).

| URL | Service | Authentification |
|---|---|---|
| `auth.<domaine>` | Keycloak (IdP) | comptes Keycloak |
| `dex.<domaine>` | dex (émetteur OIDC) | redirige vers Keycloak |
| `argocd.<domaine>` | ArgoCD | OIDC natif |
| `grafana.<domaine>` | Grafana | OIDC natif |
| `headlamp.<domaine>` | Headlamp | OIDC natif, token transmis à l'API |
| `prometheus.<domaine>` | Prometheus | oauth2-proxy (groupe `k8s-admins`) |
| `alertmanager.<domaine>` | Alertmanager | oauth2-proxy (groupe `k8s-admins`) |
| `oauth.<domaine>` | oauth2-proxy (callback) | — |
| `game.<domaine>` | Pod Invaders, téléphones | code du QR code |
| `game.<domaine>/screen` | Pod Invaders, grand écran et boutons | oauth2-proxy (groupe `k8s-admins`) |

## Isolation réseau

Par défaut, tout pod peut parler à tout autre. `platform/network-policies` ferme toutes les entrées, puis chaque fichier rouvre ce dont un namespace a besoin.

| Destination | Qui peut s'y connecter |
|---|---|
| Traefik (80, 443) | tout le monde : c'est l'entrée du cluster |
| Interfaces web (Keycloak, dex, oauth2-proxy, Headlamp, Grafana, Prometheus, Alertmanager) | Traefik |
| Base de Keycloak | Keycloak, et l'opérateur CloudNativePG |
| Prometheus | Traefik (login oauth2-proxy), son `kube-rbac-proxy`, Argo Rollouts et KEDA |
| Loki | Alloy (écriture) et son `kube-rbac-proxy` (lecture) |
| `kube-rbac-proxy` | Grafana |
| Ports de métriques | Prometheus |
| CoreDNS, metrics-server, webhooks d'admission | tout le monde : l'API les appelle depuis un nœud, sans IP stable |
| Namespace `app` | règles du chart `kube-app` |
| Namespace `game` | règles du chart `pod-invaders` |
| Namespace `arena` | personne, et aucune sortie |
| Composants d'ArgoCD | règles du chart ArgoCD |

Limites : les sorties ne sont filtrées que dans `app`, `game` et `arena`, et une NetworkPolicy ne s'applique pas aux pods du réseau hôte (node-exporter, csi-nfs).

Conséquence pour le debug : `kubectl get --raw .../proxy/` vers Prometheus ou Loki est refusé si le pod n'est pas sur `kube-1`. Utiliser `kubectl port-forward`.

## Authentification

```mermaid
sequenceDiagram
  participant U as Utilisateur
  participant G as Grafana / ArgoCD / Headlamp / kubectl
  participant D as dex
  participant K as Keycloak
  U->>G: accès
  G->>D: redirection OIDC (client_id de l'outil)
  D->>K: redirection (connecteur OIDC, client "dex")
  U->>K: login + mot de passe
  K-->>D: ID token (email, groups)
  D-->>G: ID token signé par dex (email, groups)
  G->>G: rôle selon le groupe
```

- **Keycloak** stocke les utilisateurs et les groupes (realm `kube`).
- **dex** est le seul émetteur de tokens : tous les outils et l'API Kubernetes ne font confiance qu'à lui.
- L'**API server** valide les tokens dex grâce à `AuthenticationConfiguration` (audiences `kubernetes` et `headlamp`). Utilisateur : `oidc:<email>`, groupes : `oidc:<groupe>`.

| Groupe Keycloak | Kubernetes | ArgoCD | Grafana | Prometheus / Alertmanager |
|---|---|---|---|---|
| `k8s-admins` | `cluster-admin` | admin | Admin | accès |
| `k8s-viewers` | `view` | lecture | Viewer | refusé |
| `app-devs` | `edit` sur le namespace `app` | sync de l'Application `kube-app` | Editor | refusé |

### Métriques et logs : qui voit quoi

Prometheus et Loki n'ont pas de login. Un `kube-rbac-proxy` se trouve devant chacun : Grafana lui transmet le token de la personne connectée, et il demande à Kubernetes si elle a le droit.

| Donnée | Droit Kubernetes vérifié | Équivalent |
|---|---|---|
| Logs d'un namespace | `get pods/log` | `kubectl logs` |
| Métriques d'un namespace | `get pods.metrics.k8s.io` | `kubectl top pods` |

- `alice` et `bob` voient tous les namespaces (sources `Prometheus` et `Loki`).
- `carol` ne voit que `app` (sources `Prometheus (app)` et `Loki (app)`). Les autres sources lui répondent `Forbidden`, donc aussi les panneaux qui les utilisent.
- Loki range chaque namespace dans un tenant séparé. Pour Prometheus, `prom-label-proxy` limite chaque requête au namespace demandé.
- Le token est émis pour Grafana seulement : il ne donne aucun accès à l'API Kubernetes.
- La session Grafana dure 55 min, moins que le token (1 h) : il faut se reconnecter ensuite.

Utilisateurs de démo : `alice` (admins), `bob` (viewers), `carol` (app-devs). Les mots de passe sont dans le vault.

## GitOps

```mermaid
flowchart LR
  A[Ansible] -->|1. installe| ARGO[ArgoCD]
  A -->|2. crée| ROOT[Application root]
  ROOT -->|rend platform/apps| APPS[22 Applications]
  APPS -->|plugin kustomize-envsubst| C[platform/&lt;composant&gt;]
  APPS -->|app-onboarding| APP[Application kube-app]
  APPS -->|game-onboarding| GAME[Application pod-invaders]
  APP -->|deploy/overlays/prod| KA[(dépôt kube-app)]
  GAME -->|deploy/game/overlays/prod| KA
```

- **Ansible** installe k3s, restaure la clé Sealed Secrets, applique `namespaces`, `prometheus-operator-crds`, `sealed-secrets` et `argocd`, puis crée l'Application `root`. Ensuite, Ansible ne touche plus au cluster.
- **ArgoCD** déploie et réconcilie tout le reste, y compris lui-même.
- **Plugin `kustomize-envsubst`** : remplace les `${CLUSTER_DOMAIN}`, `${EFS_SERVER}`... des sources par les valeurs de `clusters/<cluster>.yaml`, puis exécute `kustomize build --enable-helm`. Le même script sert en local (`scripts/render.sh`) : ce qui est validé est exactement ce qu'ArgoCD déploie.

Ordre de déploiement (sync waves) :

| Wave | Composants | Pourquoi |
|---|---|---|
| -10 | namespaces | tout le reste s'y installe |
| -9 | sealed-secrets, prometheus-operator-crds | déchiffrer les secrets, CRD ServiceMonitor |
| -8 | cert-manager, cnpg-operator, mysql-operator, argo-rollouts, keda, storage | CRD et opérateurs |
| -7 | traefik, policies, network-policies, rbac | entrée HTTP, contrôle d'admission, isolation réseau, droits |
| -6 | keycloak | IdP |
| -5 | dex | dépend de Keycloak |
| -4 | oauth2-proxy | dépend de dex |
| -3 | argocd, headlamp, monitoring, logging | outils, en OIDC |
| 0 | app-onboarding | AppProject `app`, Application `kube-app`, quota et limites du namespace `app` |
| 0 | game-onboarding | AppProject `game`, Application `pod-invaders`, quotas et droits du jeu |

## Application

`platform/app-onboarding` enregistre l'application. Tout le reste vit dans le dépôt `kube-app` (chart, overlay, CI).

| Élément | Où | Rôle |
|---|---|---|
| Namespace `app` | `platform/namespaces` | Pod Security `baseline` (init containers de l'opérateur MySQL), VAP actives (`kubefreeze.io/policy-enforce`) |
| AppProject `app` | `platform/app-onboarding` | seul le dépôt `kube-app`, seul le namespace `app`, aucune ressource de niveau cluster, ni ResourceQuota ni LimitRange |
| ResourceQuota, LimitRange | `platform/app-onboarding` | plafond du namespace et valeurs par défaut |
| MySQL Operator | `platform/mysql-operator` | gère l'InnoDBCluster déclaré par le chart de l'app |
| Argo Rollouts | `platform/argo-rollouts` | canary de l'app : règle le poids de chaque version dans Traefik, lit le taux d'erreur dans Prometheus, annule si besoin. Déroulé : `kube-app/docs/release.md` |
| Santé InnoDBCluster | `platform/argocd/values.yaml` | `Healthy` une fois `ONLINE`, pour que les migrations attendent la base |
| Secrets de l'app | vault, puis `scripts/seal-secrets.py` | scellés directement dans `kube-app/deploy/overlays/prod/` |

## Pod Invaders

Jeu multijoueur dont les ennemis sont de vrais pods. `platform/game-onboarding` l'enregistre et garde les limites ; le code et le chart sont dans `kube-app` (`docs/game.md`).

| Élément | Où | Rôle |
|---|---|---|
| Namespaces `game` et `arena` | `platform/namespaces` | serveurs de jeu d'un côté, pods cibles de l'autre. Pod Security `restricted`, VAP actives |
| Role `pod-invaders` | `platform/game-onboarding` | seul droit du jeu : lire et supprimer des pods dans `arena`. L'AppProject `game` interdit au dépôt `kube-app` de créer un Role |
| ResourceQuota | `platform/game-onboarding` | 30 pods au plus dans `arena`, 10 dans `game` |
| KEDA | `platform/keda` | de 2 à 6 serveurs selon le nombre de joueurs, lu dans Prometheus. Ne surveille que `game` |

## Stockage

| Classe | Support | Usage |
|---|---|---|
| `efs-nfs` | EFS du groupe (csi-driver-nfs), un sous-dossier par PVC | bases de données (Keycloak, app), sauvegardes |
| `local-path` (défaut k3s) | disque du nœud | Prometheus et Loki : leurs index ne supportent pas NFS |

## Arrêt et démarrage des nœuds

| Moment | Mécanisme | Où |
|---|---|---|
| Arrêt | `k8s-pods-stop` arrête les conteneurs avant le réseau, en 60 s au plus. Sans lui, une base qui écrit sur l'EFS bloque l'extinction. | rôle Ansible `common` |
| Arrêt | Postgres n'attend que 10 s le départ de Keycloak (`smartShutdownTimeout`), pour se fermer proprement dans ce délai | `platform/keycloak` |
| Arrêt | le sidecar `kustomize-envsubst` passe par un shell, car `argocd-cmp-server` ignore `SIGTERM` | `platform/argocd` |
| Arrêt | l'opérateur MySQL s'arrête en 10 s au plus : il peut se bloquer quand MySQL s'arrête en même temps que lui. Il ne garde aucun état | `platform/mysql-operator` |
| Démarrage | `k8sClusterDomain` est fixé : l'opérateur MySQL ne dépend plus du DNS, pas encore prêt | `platform/mysql-operator` |
| Démarrage | `kube-app-db-watchdog` remet MySQL en ligne si l'opérateur a démarré trop tard | dépôt `kube-app` |

## Observabilité

- **Métriques** : kube-prometheus-stack (Prometheus, Alertmanager, Grafana, node-exporter, kube-state-metrics). Rétention de 3 jours.
- **Logs** : Alloy lit les logs des pods et les événements Kubernetes via l'API, puis les envoie à Loki (rétention 72 h). On les consulte dans Grafana (Explore, source Loki).
- **Alertes** : règles par défaut, plus `platform` (certificats, ArgoCD Degraded/OutOfSync, CronJob en échec). Notifications envoyées sur Discord.
