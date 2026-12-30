# Mise à jour du cluster

## k3s (version de Kubernetes)

Règles :

- monter **une version mineure à la fois** (1.37 vers 1.38, jamais 1.37 vers 1.39) ;
- le serveur passe **en premier** : un agent ne doit jamais être plus récent que le serveur ;
- lire les notes de version de k3s et la liste des API supprimées.

Avant de commencer : une sauvegarde MySQL ([rebuild.md](rebuild.md), étape 2) et au moins 1 h avant l'arrêt automatique des VM. Un nœud éteint en plein `drain` reste fermé aux nouveaux pods : `kubectl uncordon <nœud>`.

```bash
# 1. Vérifier qu'aucun manifest n'utilise d'API supprimée dans la version cible
make validate

# 2. Changer la version épinglée
$EDITOR ansible/group_vars/all/versions.yml      # k3s_version: v1.38.x+k3s1

# 3. Mise à jour progressive, un nœud à la fois : drain -> upgrade -> Ready -> uncordon
cd ansible && ansible-playbook -i inventories/aws-perso upgrade.yml

# 4. Contrôler
kubectl get nodes        # même VERSION partout
kubectl -n argocd get applications
```

Pendant le drain :

- les pods web de l'app restent disponibles : 2 replicas sur des nœuds différents et un PodDisruptionBudget `minAvailable: 1` ;
- MySQL, Keycloak et sa base n'ont qu'une instance : l'app répond 503 et les logins s'arrêtent, le temps qu'ils redémarrent sur un autre nœud ;
- Prometheus et Loki sont liés au disque de leur nœud : ils attendent son retour.

## Composants de la plateforme

Tous les charts sont épinglés dans `platform/<composant>/kustomization.yaml`.

1. Lire le changelog du chart et de l'application (changements cassants, valeurs renommées).
2. Monter `version:` dans le `kustomization.yaml`.
3. `scripts/render.sh <cluster> platform/<composant> > new.yaml`, puis comparer avec le rendu de l'ancienne version.
4. `make validate`, commit, push. ArgoCD applique la mise à jour. Surveiller `Synced / Healthy`.
5. En cas de problème : `git revert`. ArgoCD revient à la version précédente.

Points d'attention :

| Composant | Attention |
|---|---|
| ArgoCD | se met à jour lui-même : une version à la fois |
| cert-manager | CRD incluses (`crds.keep: true`) |
| kube-prometheus-stack | monter `prometheus-operator-crds` d'abord, à la version correspondante |
| CloudNativePG | lire la procédure de montée de version de PostgreSQL avant une version majeure |
| MySQL Operator | monter l'opérateur (`platform/mysql-operator`) avant `serverVersion` dans le chart de l'app ; sauvegarde `mysqldump` récente avant |
| Keycloak | sauvegarder la base avant ; la migration de schéma est automatique |

## Système des nœuds

```bash
# Un nœud à la fois
kubectl drain kube-2 --ignore-daemonsets --delete-emptydir-data
aws ssm start-session --target <instance-id>   # puis : sudo apt upgrade && sudo reboot
kubectl uncordon kube-2
```
