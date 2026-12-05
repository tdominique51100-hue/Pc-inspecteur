# PC Inspecteur

Outil Windows 10/11 de diagnostic et de conseil matériel. Il n'y a rien à installer : il utilise PowerShell 5.1, déjà présent dans Windows.

## Lancement

**Le plus simple :** copier **`PC Inspecteur.exe`** n'importe où (Bureau, clé USB…), double-cliquer dessus et accepter la demande d'administrateur. L'exe est autonome : il contient le script, la base de composants et l'icône. Il les extrait dans `%LOCALAPPDATA%\PCInspecteur`, où vos prix modifiés sont conservés d'une version à l'autre.

**Sans l'exe :** télécharger tout le dépôt (bouton « Code », puis « Download ZIP »), le décompresser et double-cliquer sur `Lancer PC Inspecteur.bat`.

Sans les droits administrateur (demande refusée), l'outil fonctionne en mode limité : le TPM, la santé détaillée des disques, l'installation des mises à jour et certaines réparations ne sont pas disponibles.

L'analyse du matériel et des journaux démarre automatiquement à l'ouverture.

## Onglets

| Onglet | Rôle |
|---|---|
| **Santé** | Bilan de chaque composant du PC analysé : **Bon**, **À surveiller** ou **Défaillant / à traiter**, avec les détails et ce qu'il faut faire. Couvre le processeur (température si disponible, erreurs matérielles, bridage thermique), la RAM (erreurs mémoire, écrans bleus typiques), la ou les cartes graphiques (pilote, plantages, température et charge pour NVIDIA), chaque disque (santé SMART, usure, température, heures, erreurs), l'alimentation et la stabilité (extinctions brutales, écrans bleus), la carte mère et le BIOS, la batterie, Windows et les périphériques. |
| **Mon PC** | Inventaire : processeur, carte mère, BIOS, chaque barrette de RAM, carte graphique et sa mémoire vidéo, disques (type, santé, température, usure), volumes, TPM, Secure Boot, batterie. |
| **Compatibilité** | Liste des défauts, chacun avec sa solution. Points vérifiés : exigences de Windows 11 (TPM 2.0, UEFI, Secure Boot, processeur), fin de support de Windows 10, RAM mélangée, simple canal, barrettes sur le même canal, XMP/EXPO désactivé, pilote graphique générique ou ancien, disque en fin de vie, Windows installé sur un disque dur, disque plein, périphériques en erreur (avec la signification du code), BIOS ancien, batterie usée, redémarrage en attente, possibilités d'évolution de la RAM. |
| **Configurateur PC** | Catalogue d'environ 200 composants récents (processeurs AMD et Intel, cartes mères, RAM, cartes graphiques, SSD, alimentations, boîtiers, ventirads et watercoolings). Génère jusqu'à 3 configurations selon le budget, l'usage, la plateforme, le format et le Wi-Fi, ou se compose pièce par pièce, avec l'option « ne proposer que les pièces compatibles ». **Prix du jour** : un bouton Idealo par pièce, ou pour toute la config ; le prix trouvé se tape dans la case Prix et le total se recalcule. **Mes configurations** : enregistrer, rouvrir, supprimer, exporter en page HTML imprimable avec les liens Idealo. Compatibilité vérifiée à chaque changement : socket, type et quantité de RAM, BIOS à mettre à jour, carte mère trop faible pour le processeur, longueur de la carte graphique, hauteur du ventirad, taille du radiateur AIO, format d'alimentation ATX/SFX, puissance et norme ATX 3, emplacement M.2, iGPU absent, goulot d'étranglement. |
| **Journaux et santé** | Analyse les journaux Système et Application sur 24 h, 7 jours ou 30 jours. Repère les écrans bleus et traduit leur code d'arrêt, les coupures brutales (Kernel-Power 41), les erreurs matérielles WHEA, les erreurs disque, NTFS, NVMe et SATA, les plantages du pilote graphique, les surchauffes du processeur et les applications qui plantent, avec la réparation conseillée. Double-cliquer sur une ligne affiche le message complet. |
| **Réparations** | Boutons pour : point de restauration, DISM, SFC, CHKDSK (en ligne ou au redémarrage), réinitialisation de Windows Update, réparation du réseau, nettoyage des fichiers temporaires et des anciennes mises à jour, diagnostic de la mémoire, rapports de batterie et d'énergie, moniteur de fiabilité, restauration du système. |
| **Pilotes et mises à jour** | Liste les pilotes en erreur, anciens ou génériques. Recherche et installe les mises à jour Windows **et les pilotes** distribués par Windows Update. Met à jour les applications avec winget. Ouvre le site officiel du pilote graphique et la page de support de la carte mère (le modèle est copié dans le presse-papiers). |

Le bouton **Exporter le rapport** enregistre l'ensemble des résultats dans une page HTML.

## Prix du jour et configurations enregistrées

- Le bouton **Idealo** d'une pièce ouvre la recherche Idealo de ce produit. **Prix du jour de toute la config** ouvre un onglet par pièce.
- Le prix trouvé se tape dans la case **Prix (€)** : le total et le reste du budget se recalculent tout de suite. **Enregistrer les prix saisis** les garde pour la prochaine fois et pour la génération automatique.
- **Enregistrer cette config** la garde sous un nom (par exemple « PC de Julien » ou « Devis client Martin »), avec le prix de ce jour-là. À la réouverture, l'outil indique le prix d'origine et le prix actuel.
- Les fichiers se trouvent à côté du script : `composants.json` pour le catalogue et `mes-configs.json` pour les configurations. Avec l'exe, ils sont dans `%LOCALAPPDATA%\PCInspecteur` et sont conservés lors des mises à jour de l'exe.
- Si l'adresse de recherche Idealo change, il suffit de modifier `priceSearchUrl` dans `composants.json`.

## Recompiler l'exe

Après une modification de `PCInspecteur.ps1` ou de `composants.json`, lancer `exe\build-exe.bat` sous Windows. Il utilise le compilateur C# déjà présent dans Windows (.NET Framework 4) : rien à installer.

## En cas de blocage

- **Windows SmartScreen ou l'antivirus** : l'exe n'est pas signé numériquement, Windows peut donc le signaler comme « éditeur inconnu ». Pour SmartScreen, cliquer sur « Informations complémentaires », puis « Exécuter quand même ».
- **Rien ne s'affiche** : faire un clic droit sur `PCInspecteur.ps1`, puis « Exécuter avec PowerShell », pour voir le message d'erreur.
