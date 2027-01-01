# Démo de soutenance

Déroulé à suivre tel quel, environ **35 minutes**. Il couvre les 4 démonstrations imposées par le sujet :

| Exigé en direct | Étape |
|---|---|
| Cluster neuf avec Ansible | 1 |
| Nouvelle version par GitOps | 3 |
| Release canary sans coupure, version défaillante bloquée | 3 et 4 |
| OIDC, HTTPS et admission appliqués | 5 |

L'ordre compte : la recréation du cluster prend 11 minutes, pendant lesquelles on présente l'architecture.

## La veille

- [ ] Répéter tout ce déroulé une fois.
- [ ] `make validate` et `make lint` sans erreur, les deux dépôts poussés.
- [ ] Relancer la CI de `kube-app` et vérifier que `Scan image` passe : une faille publiée dans la nuit bloque toute release. Commande : `gh run rerun $(gh run list -R KuberneFreeze/kube-app -b main -L 1 --json databaseId -q '.[0].databaseId') -R KuberneFreeze/kube-app`.
- [ ] Choisir deux numéros de version libres (trois avec la version buguée) : `git -C ../kube-app tag | tail -3`.
- [ ] Vérifier que les fichiers hors Git sont sur le PC de démo (liste dans [rebuild.md](rebuild.md#avant-de-commencer)).

## 30 minutes avant

- [ ] Étapes 1 et 2 de [rebuild.md](rebuild.md) : VM allumées, `make lab-extend MINUTES=120`, sauvegardes MySQL et TLS faites. Ce terminal devient le terminal A : le garder ouvert, sa variable `$DUMP` sert à l'étape 2.
- [ ] Pas de démo après 20:00 : les VM s'éteignent.
- [ ] Onglets ouverts : ArgoCD, l'app, Grafana, GitHub Actions de `kube-app`, [architecture.md](architecture.md).
- [ ] Trois terminaux, police agrandie :

| Terminal | Dossier | Usage |
|---|---|---|
| A | `kube-infra/` | commandes |
| B | `kube-infra/` | `make tunnel`, reste ouvert |
| C | `kube-app/` | charge HTTP et releases |

Dans A et C :

```bash
export KUBECONFIG=~/chemin/vers/kube-infra/.kube/aws-perso-admin.yaml   # adapter le chemin
export DOMAIN=13-61-74-246.sslip.io                                     # CLUSTER_DOMAIN du cluster
```

## 1. Cluster neuf (0 à 12 min)

Terminal A :

```bash
make reset          # taper yes, 30 s
```

Mettre de côté les anciennes bases : commande de l'étape 4 de [rebuild.md](rebuild.md#4-mettre-de-côté-les-anciennes-bases). Puis :

```bash
make provision      # environ 3 min
kubectl get nodes   # 3 nœuds Ready
watch kubectl -n argocd get applications
```

**À présenter pendant l'attente**, avec [architecture.md](architecture.md) :

1. Ansible prépare les nœuds, installe k3s, puis ArgoCD. Il s'arrête là.
2. ArgoCD installe tout le reste depuis Git, par vagues : on les voit apparaître à l'écran.
3. Le trafic : Traefik sur `kube-1`, seul point d'entrée, en HTTPS.
4. L'identité : Keycloak stocke les comptes, dex est le seul émetteur de tokens.
5. Les deux dépôts : `kube-infra` pour la plateforme, `kube-app` pour l'application.
6. Les choix d'outils : [choices.md](choices.md).

Continuer quand les **25 Applications** sont `Synced` et `Healthy`.

## 2. Données restaurées (1 min)

Étape 6 de [rebuild.md](rebuild.md#6-remettre-les-données), puis montrer que le compteur a retrouvé sa valeur :

```bash
curl -s https://app.$DOMAIN/api/counter/count; echo
```

## 3. Nouvelle version par GitOps (7 min)

Terminal A, la charge HTTP (18 minutes, elle couvre aussi l'étape 4) :

```bash
../kube-app/scripts/load.sh https://app.$DOMAIN/api/counter/count 1080 4
```

Terminal C :

```bash
NEW=0.3.1              # numéro libre
git pull
git tag -a v$NEW -m "v$NEW" && git push origin v$NEW
```

| Montrer | Où |
|---|---|
| Tests, audit, scan, puis push dans le registre privé (environ 2 min) | GitHub Actions |
| Le commit `chore(release): deploy` : une ligne change, le tag de l'image | GitHub |
| `kube-app` passe `OutOfSync`, puis `Synced` | ArgoCD, bouton **Refresh** pour ne pas attendre |
| La nouvelle version reçoit 10 % du trafic (2 min), 50 % (1 min), puis 100 %. `errors=0` | terminal A, et dashboard **Kube App** dans Grafana |

À dire : personne n'a lancé `kubectl apply`. Les deux anciens pods restent en service jusqu'à la fin, et le taux d'erreur de la nouvelle version est mesuré en continu. `Suspended` dans ArgoCD : c'est une pause du canary.

## 4. Version défaillante (8 min)

Le suffixe `-faulty` construit une image dont `/readyz` répond toujours 503. Terminal C :

```bash
BAD=0.3.2-faulty       # numéro libre, suffixe obligatoire
git tag -a v$BAD -m "faulty demo" && git push origin v$BAD
kubectl -n app get pods -l app.kubernetes.io/component=web -w
```

| Montrer | Où |
|---|---|
| Le nouveau pod reste `0/1`, les deux anciens restent `1/1` | terminal C |
| `errors=0`, seule l'ancienne version répond | terminal A |
| `kube-app` passe `Degraded` après 3 min | ArgoCD |

Retour arrière, par Git lui aussi :

```bash
git pull
scripts/set-version.sh $NEW
git commit -am "chore(release): roll back to $NEW" && git push
```

Dans ArgoCD, **Refresh** : `kube-app` redevient `Healthy`. À la fin, `load.sh` affiche `OK: no error during the run`.

### Option : version buguée, annulée par le canary (8 min)

La version `-faulty` ne démarre jamais, donc Kubernetes suffit. La version `-buggy` démarre bien, mais une requête sur deux échoue : seul le canary la voit. Une fois l'étape 4 finie, relancer une charge de 480 s dans le terminal A (5 min mesurées entre le tag et l'annulation), puis dans le terminal C :

```bash
BUG=0.3.3-buggy        # numéro libre, suffixe obligatoire
git tag -a v$BUG -m "buggy demo" && git push origin v$BUG
kubectl -n app get analysisrun -w
```

| Montrer | Où |
|---|---|
| 10 % du trafic va vers la version buguée, environ 5 % des requêtes échouent | terminal A, dashboard **Kube App** |
| Deux mauvaises mesures : la release est annulée, les erreurs s'arrêtent | terminal C, ArgoCD (`Degraded`) |

À dire : ces erreurs sont voulues, et `load.sh` finit par `FAIL`. Sans canary, la moitié de toutes les requêtes échouerait jusqu'à ce que quelqu'un réagisse. Retour arrière par Git, comme à l'étape 4.

## 5. Sécurité (5 min)

Terminal A, toutes les preuves en 10 secondes :

```bash
make demo-proofs       # finit par "OK: every proof passed"
```

Puis deux démonstrations visuelles.

**OIDC sur l'API Kubernetes :**

```bash
make kubeconfig
KUBECONFIG=.kube/aws-perso-oidc.yaml kubectl auth whoami      # le navigateur s'ouvre : alice
```

**Droits selon le groupe :** ouvrir ArgoCD en navigation privée avec `bob` (`k8s-viewers`). Il voit les Applications, mais ne peut pas les synchroniser.

À dire : aucun secret en clair dans Git (Sealed Secrets), et l'image de l'app vient d'un registre privé.

## Si ça tourne mal

| Problème | Réaction |
|---|---|
| `make provision` échoue | le relancer, il est idempotent |
| Une Application bloquée | ArgoCD, **Refresh** puis **Sync**. Sinon [runbook.md](runbook.md#dépannage) |
| GitHub Actions en panne ou trop lent | déployer une image déjà publiée : dans `kube-app`, `scripts/set-version.sh 0.2.2`, commit, push. Pour la version défaillante : `0.2.4-faulty` |
| Plus de réseau vers AWS | montrer les résultats mesurés : [rebuild.md](rebuild.md#temps-mesurés-30122026) et `kube-app/docs/release.md` |

## Questions probables

| Question | Réponse courte |
|---|---|
| Pourquoi k3s ? | léger, configuration en un fichier, redémarre seul après l'extinction du soir |
| Pourquoi dex **et** Keycloak ? | Keycloak est l'annuaire, dex le seul émetteur de confiance pour les outils et l'API |
| Pourquoi pas Kyverno ? | `ValidatingAdmissionPolicy` est natif et imposé : aucun composant de plus à installer ni à maintenir |
| Et si `kube-1` tombe ? | l'entrée et l'API tombent : un seul control plane, limite du lab. L'app a 2 replicas sur des nœuds différents, donc la perte d'un worker ne la coupe pas, sauf si MySQL (une seule instance) s'y trouve |
| Où sont les secrets ? | chiffrés dans Git. La clé est dans le vault Ansible, restaurée à chaque recréation |
| Les données survivent à quoi ? | au redémarrage du pod MySQL (EFS). Après une recréation, on restaure le dump |
