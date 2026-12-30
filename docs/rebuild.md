# Recréer le cluster de zéro

Supprime k3s des 3 nœuds, réinstalle tout avec Ansible, puis remet les données de l'app. **15 à 20 minutes** en suivant cette page. Les VM et l'EFS sont conservés.

> Perdu définitivement : métriques Prometheus, logs Loki, comptes créés à la main dans Keycloak. `alice`, `bob` et `carol` reviennent seuls.

## Avant de commencer

Outils : voir [provisioning.md](provisioning.md#0-prérequis-poste-local). Ces fichiers ne viennent pas avec `git clone`, les demander à l'équipe :

- `.vault-pass` : sans lui, rien n'est possible
- `ansible/inventories/aws-perso/hosts.yml`
- `clusters/aws-perso.yaml`

Tout se lance depuis `kube-infra/`, **dans le même terminal `bash`** (les variables servent d'une étape à l'autre).

## 1. Allumer les VM

```bash
aws login
export AWS_REGION=eu-north-1
IDS=$(aws ec2 describe-instances --filters 'Name=tag:Name,Values=kube-*' \
  --query 'Reservations[].Instances[].InstanceId' --output text)
aws ec2 start-instances --instance-ids $IDS
aws ec2 wait instance-status-ok --instance-ids $IDS
make lab-extend MINUTES=120     # sinon les VM s'éteignent au bout d'une heure
```

Dans un **second terminal**, à laisser ouvert : `make tunnel`

## 2. Sauvegarder

```bash
export KUBECONFIG=$PWD/.kube/aws-perso-admin.yaml
DOMAIN=$(awk '/^CLUSTER_DOMAIN:/ {print $2}' clusters/aws-perso.yaml)
curl -s https://app.$DOMAIN/api/counter/count; echo     # noter la valeur

# Base MySQL : nouveau dump, puis copie sur le poste
JOB=backup-$(date +%H%M%S)
kubectl -n app create job --from=cronjob/kube-app-backup $JOB
kubectl -n app wait --for=condition=complete job/$JOB --timeout=120s
DUMP=$(kubectl -n app logs job/$JOB | grep -o 'app-[0-9TZ]*\.sql' | head -1); echo "$DUMP"
mkdir -p ../backups
(cd ansible && ansible kube-1 -b -m ansible.builtin.fetch \
  -a "src=/mnt/efs/k8s/app/kube-app-backup/$DUMP dest=../../backups/ flat=true")

# Certificats HTTPS
make backup-tls
head -c 14 ansible/files/aws-perso-tls-backup.vault.yml; echo     # doit afficher $ANSIBLE_VAULT
```

**Ne pas continuer** si `$DUMP` est vide, si `../backups/$DUMP` n'existe pas ou si `$ANSIBLE_VAULT` ne s'affiche pas.

## 3. Supprimer le cluster

```bash
make reset     # taper yes
```

## 4. Mettre de côté les anciennes bases

À ne pas oublier : le nouveau cluster réutilise les mêmes dossiers EFS. MySQL et Keycloak risquent de ne pas démarrer sur les anciens fichiers.

```bash
(cd ansible && ansible kube-1 -b -m ansible.builtin.shell -a 'set -e; cd /mnt/efs/k8s; d=$(date +%Y%m%d-%H%M%S);
  mkdir -p archived-app archived-auth;
  mv app/datadir-kube-app-0 archived-app/datadir-kube-app-0-$d;
  mv auth/keycloak-db-1 archived-auth/keycloak-db-1-$d')
```

Ne pas toucher à `app/kube-app-backup` : il contient le dump à restaurer.

## 5. Recréer le cluster

```bash
make provision                                      # environ 3 min
watch kubectl -n argocd get applications            # environ 8 min, Ctrl-C pour quitter
```

Attendre **20 Applications `Synced` et `Healthy`**. Des états `Missing`, `Degraded` ou `OutOfSync` en cours de route sont normaux.

## 6. Remettre les données

```bash
kubectl -n app create job --from=cronjob/kube-app-restore restore-rebuild --dry-run=client -o yaml \
  | kubectl set env --local -f - RESTORE_TARGET=app RESTORE_FILE=$DUMP -o yaml \
  | kubectl create -f -
kubectl -n app wait --for=condition=complete job/restore-rebuild --timeout=120s
kubectl -n app logs job/restore-rebuild                 # finit par "restore OK"
```

## 7. Vérifier

```bash
curl -s https://app.$DOMAIN/api/counter/count; echo     # la valeur notée à l'étape 2
echo "https://argocd.$DOMAIN"                           # se connecter avec alice
```

Mot de passe d'`alice` : `ansible-vault view --vault-password-file .vault-pass ansible/vars/secrets.vault.yml`.

## En cas de problème

| Symptôme | Que faire |
|---|---|
| `Your session has expired` | `aws login` |
| `kubectl` : `connection refused` | relancer `make tunnel` dans le second terminal |
| L'app répond 503 pendant l'étape 5 | normal, elle démarre en dernier, après MySQL |
| `make provision` échoue | le relancer : il reprend sans casser ce qui est fait |
| Autre | [runbook.md](runbook.md#dépannage) |

## Temps mesurés (30/12/2026)

| Étape | Durée |
|---|---|
| `make reset` | 30 s |
| `make provision` | 2 min 45 |
| Du début du reset aux 20 Applications `Healthy` | 10 min 54 |
| Restauration MySQL | 9 s |
| **Total, du reset aux données restaurées** | **11 min 03** |
