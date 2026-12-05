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
| **Mon PC** | Inventaire : processeur, carte mère, BIOS, chaque barrette de RAM, carte graphique et sa mémoire vidéo, disques (type, santé, température, usure), volumes, TPM, Secure Boot, batterie. |
| **Compatibilité** | Liste des défauts, chacun avec sa solution. Points vérifiés : exigences de Windows 11 (TPM 2.0, UEFI, Secure Boot, processeur), fin de support de Windows 10, RAM mélangée, simple canal, barrettes sur le même canal, XMP/EXPO désactivé, pilote graphique générique ou ancien, disque en fin de vie, Windows installé sur un disque dur, disque plein, périphériques en erreur (avec la signification du code), BIOS ancien, batterie usée, redémarrage en attente, possibilités d'évolution de la RAM. |
| **Configurateur PC** | Génère jusqu'à 3 configurations selon le budget, l'usage (jeu, bureautique, création, streaming), la plateforme (AMD ou Intel), le format (ATX, mATX, ITX) et le Wi-Fi. Chaque composant reste modifiable, et la compatibilité est revérifiée à chaque changement : socket, type de RAM, nombre d'emplacements, BIOS à mettre à jour, longueur de la carte graphique, hauteur du ventirad, puissance de l'alimentation, emplacement M.2, iGPU absent sur les modèles « F », goulot d'étranglement. |
| **Journaux et santé** | Analyse les journaux Système et Application sur 24 h, 7 jours ou 30 jours. Repère les écrans bleus et traduit leur code d'arrêt, les coupures brutales (Kernel-Power 41), les erreurs matérielles WHEA, les erreurs disque, NTFS, NVMe et SATA, les plantages du pilote graphique, les surchauffes du processeur et les applications qui plantent, avec la réparation conseillée. Double-cliquer sur une ligne affiche le message complet. |
| **Réparations** | Boutons pour : point de restauration, DISM, SFC, CHKDSK (en ligne ou au redémarrage), réinitialisation de Windows Update, réparation du réseau, nettoyage des fichiers temporaires et des anciennes mises à jour, diagnostic de la mémoire, rapports de batterie et d'énergie, moniteur de fiabilité, restauration du système. |
| **Pilotes et mises à jour** | Liste les pilotes en erreur, anciens ou génériques. Recherche et installe les mises à jour Windows **et les pilotes** distribués par Windows Update. Met à jour les applications avec winget. Ouvre le site officiel du pilote graphique et la page de support de la carte mère (le modèle est copié dans le presse-papiers). |

Le bouton **Exporter le rapport** enregistre l'ensemble des résultats dans une page HTML.

## Mettre à jour les prix du configurateur

Les composants et les prix se trouvent dans `composants.json`, que le bouton « Modifier les prix » ouvre directement. Les prix sont indicatifs : il suffit de modifier les valeurs `price` (ou d'ajouter des composants en gardant les mêmes champs), puis de relancer l'outil.

## Recompiler l'exe

Après une modification de `PCInspecteur.ps1` ou de `composants.json`, lancer `exe\build-exe.bat` sous Windows. Il utilise le compilateur C# déjà présent dans Windows (.NET Framework 4) : rien à installer.

## En cas de blocage

- **Windows SmartScreen ou l'antivirus** : l'exe n'est pas signé numériquement, Windows peut donc le signaler comme « éditeur inconnu ». Pour SmartScreen, cliquer sur « Informations complémentaires », puis « Exécuter quand même ».
- **Rien ne s'affiche** : faire un clic droit sur `PCInspecteur.ps1`, puis « Exécuter avec PowerShell », pour voir le message d'erreur.
