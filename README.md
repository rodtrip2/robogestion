# RoboGestion

Outil Windows avec interface graphique pour **rédiger, lister et planifier des scripts Robocopy**, **sans droits administrateur**.

## Fonctionnalités

- **Rédaction automatique** : un formulaire (source, destination, mode, options, exclusions) génère la commande Robocopy en direct, puis un script `.cmd` par tâche.
- **Liste des tâches** : planification, prochaine exécution, copie **en cours** (mise à jour automatique) et dernier résultat de chaque tâche ; historique complet des exécutions ; export CSV.
- **Exécution manuelle** : progression fichier par fichier affichée ; un clic dans la fenêtre ne met plus la copie en pause ; une même copie ne peut pas tourner deux fois en même temps.
- **Planification** : tous les jours, certains jours, toutes les X heures ou à l'ouverture de session, via le Planificateur de tâches Windows, sous le compte de l'utilisateur. Exécution possible en arrière-plan, sans fenêtre.
- **Simulation** : bouton « Tester » (Robocopy `/L`) pour voir ce qui serait copié ou supprimé, sans rien modifier.
- **Sécurité** : confirmation obligatoire pour les modes Miroir et Déplacement ; blocage si la destination est dans la source.

## Installation

1. Télécharger le dépôt (bouton **Code → Download ZIP**) et le décompresser, par exemple dans `Documents\RoboGestion`.
2. Ne plus déplacer le dossier ensuite : les tâches planifiées pointent vers lui.
3. Double-cliquer sur **`Lancer RoboGestion.cmd`**.

Prérequis : Windows 10 ou 11, Windows PowerShell 5.1 (inclus dans Windows).

## Modes de copie

| Mode | Option | Effet |
|---|---|---|
| Copie | `/E` | Ajoute et met à jour, ne supprime jamais rien |
| Miroir | `/MIR` | La destination devient identique à la source (supprime ce qui est en trop) |
| Déplacement | `/MOVE` | Copie puis supprime les fichiers de la source |

## Pourquoi aucun droit administrateur n'est nécessaire

- Les tâches sont créées sous le compte de l'utilisateur, en mode « uniquement si l'utilisateur est connecté » : elles s'exécutent quand la session est ouverte (même verrouillée).
- Robocopy est utilisé avec `/COPY:DAT /DCOPY:T` (données, attributs, dates). Les options qui exigent des droits administrateur (`/B`, `/COPYALL`, copie des permissions NTFS) ne sont pas utilisées.
- Si le Planificateur refuse une tâche « à l'ouverture de session », un raccourci est placé à la place dans le dossier Démarrage de l'utilisateur.

## Fichiers générés

Créés au premier lancement, à côté de l'outil (non versionnés) :

- `Scripts\` : un `.cmd` par tâche (lançable seul par double-clic) et sa configuration `.robojob.json`
- `Journaux\` : un journal par tâche (rotation à 5 Mo) et `historique.csv`

Les tâches apparaissent dans le Planificateur de tâches sous le nom `RoboGestion - <nom>`.

## Codes de retour Robocopy

`0` rien à copier · `1` fichiers copiés · `2` à `7` différences sans erreur · `8` et plus : **erreur**

## Limites

- Si une stratégie de groupe interdit les scripts PowerShell, l'outil ne s'ouvre pas.
- Préférer les chemins réseau complets (`\\serveur\partage`) aux lettres de lecteur, plus fiables dans une tâche planifiée.
- Si l'exécution en arrière-plan ne démarre pas (wscript bloqué sur certains postes), décocher « Exécuter en arrière-plan ».
