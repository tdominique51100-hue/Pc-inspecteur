# PC Inspecteur

Outil Windows 10/11 de diagnostic et de conseil matériel. Il n'y a rien à installer : il utilise PowerShell 5.1, déjà présent dans Windows.

## Lancement

**Le plus simple : un seul fichier, `PC Inspecteur.exe`.** Il n'y a rien d'autre à copier. On le met sur une clé USB (ou n'importe où), on double-clique dessus et on accepte la demande d'administrateur. L'exe contient tout : le programme, la base de composants et l'icône.

- **Utilisation sur clé USB (portable) :** les prix saisis et les configurations enregistrées vont dans un dossier caché « PC Inspecteur - données » à côté de l'exe. Ils suivent donc la clé d'un PC à l'autre. Sur le PC analysé, le programme lui-même est extrait dans `%LOCALAPPDATA%\PCInspecteur`.
- Si l'emplacement de l'exe est en lecture seule, les données vont dans `%LOCALAPPDATA%\PCInspecteur`.
- Pour mettre à jour, il suffit de remplacer l'exe : les données sont conservées.

**Sans l'exe :** télécharger tout le dépôt (bouton « Code », puis « Download ZIP »), le décompresser et double-cliquer sur `Lancer PC Inspecteur.bat`.

Sans les droits administrateur (demande refusée), l'outil fonctionne en mode limité : le TPM, la santé détaillée des disques, l'installation des mises à jour et certaines réparations ne sont pas disponibles.

L'analyse du matériel et des journaux démarre automatiquement à l'ouverture.

## Onglets

| Onglet | Rôle |
|---|---|
| **Santé** | Bilan de chaque composant du PC analysé : **Bon**, **À surveiller** ou **Défaillant / à traiter**, avec les détails et ce qu'il faut faire. Couvre le processeur (température si disponible, erreurs matérielles, bridage thermique), la RAM (erreurs mémoire, écrans bleus typiques), la ou les cartes graphiques (pilote, plantages, température et charge pour NVIDIA), chaque disque (santé SMART, usure, température, heures, erreurs), l'alimentation et la stabilité (extinctions brutales, écrans bleus), la carte mère et le BIOS, la batterie, Windows et les périphériques. |
| **Mon PC** | Inventaire : processeur, carte mère, BIOS, chaque barrette de RAM, carte graphique et sa mémoire vidéo, disques (type, santé, température, usure), volumes, TPM, Secure Boot, batterie. |
| **Compatibilité** | Liste des défauts, chacun avec sa solution. Points vérifiés : exigences de Windows 11 (TPM 2.0, UEFI, Secure Boot, processeur), fin de support de Windows 10, RAM mélangée, simple canal, barrettes sur le même canal, XMP/EXPO désactivé, pilote graphique générique ou ancien, disque en fin de vie, Windows installé sur un disque dur, disque plein, périphériques en erreur (avec la signification du code), BIOS ancien, batterie usée, redémarrage en attente, possibilités d'évolution de la RAM. |
| **Configurateur PC** | Catalogue d'environ 200 composants récents (processeurs AMD et Intel, cartes mères, RAM, cartes graphiques, SSD, alimentations, boîtiers, ventirads et watercoolings). Génère jusqu'à 3 configurations selon le budget, l'usage, la plateforme, le format et le Wi-Fi, ou se compose pièce par pièce, avec l'option « ne proposer que les pièces compatibles ». **Prix du jour** : un bouton Idealo par pièce, ou pour toute la config ; le prix trouvé se tape dans la case Prix et le total se recalcule. **Mes configurations** : enregistrer, rouvrir, supprimer, exporter en page HTML imprimable avec les liens Idealo. Compatibilité vérifiée à chaque changement : socket, type et quantité de RAM, BIOS à mettre à jour, carte mère trop faible pour le processeur, longueur et épaisseur de la carte graphique, connecteurs PCIe 8 broches / 12V-2x6, hauteur du ventirad et hauteur des barrettes sous le ventirad, taille du radiateur AIO, format et longueur de l'alimentation, puissance et norme ATX 3, emplacements M.2 et ports SATA, 4 barrettes DDR5, iGPU absent, goulot d'étranglement. Bouton **Fiche** : page officielle du fabricant de chaque pièce. |
| **Journaux et santé** | Analyse les journaux Système et Application sur 24 h, 7 jours ou 30 jours. Repère les écrans bleus et traduit leur code d'arrêt, les coupures brutales (Kernel-Power 41), les erreurs matérielles WHEA, les erreurs disque, NTFS, NVMe et SATA, les plantages du pilote graphique, les surchauffes du processeur et les applications qui plantent, avec la réparation conseillée. Le bouton de chaque ligne affiche le message complet de l'événement et la correction. |
| **Réparations** | Boutons pour : point de restauration, DISM, SFC, CHKDSK (en ligne ou au redémarrage), réinitialisation de Windows Update, réparation du réseau, nettoyage des fichiers temporaires et des anciennes mises à jour, diagnostic de la mémoire, rapports de batterie et d'énergie, moniteur de fiabilité, restauration du système. |
| **Pilotes et mises à jour** | Liste les pilotes en erreur, anciens ou génériques. Recherche et installe les mises à jour Windows **et les pilotes** distribués par Windows Update. Met à jour les applications avec winget. Ouvre le site officiel du pilote graphique et la page de support de la carte mère (le modèle est copié dans le presse-papiers). |
| **Espace disque** | Analyse un lecteur ou un dossier et classe son contenu du plus gros au plus petit (dossiers, fichiers, pourcentage), avec la liste des plus gros fichiers du disque. Double-clic pour descendre dans un dossier. Une colonne **Conseil** indique ce qui peut être supprimé (Windows.old, caches, téléchargements, veille prolongée…). Bouton **Mettre à la corbeille** ; les dossiers de Windows et des programmes sont protégés contre la suppression. |
| **Programmes** | Liste des programmes installés (éditeur, version, date, taille), avec recherche. **Désinstaller proprement** : point de restauration, désinstalleur de l'éditeur, puis recherche des **restes** (dossiers dans Program Files, ProgramData et AppData, raccourcis, clés de registre, entrée orpheline). Les restes sont proposés un par un : les dossiers vont à la corbeille et les clés de registre sont sauvegardées en `.reg` avant suppression. |
| **Sécurité** | Antivirus **Microsoft Defender**, avec sa base de signatures téléchargée chez Microsoft : état de la protection, **mise à jour de la base**, analyses rapide, complète, d'un dossier ou d'une clé USB, analyse **hors ligne** (rootkits), blocage des **adwares** (PUA), menaces détectées et suppression. Le bouton **Microsoft Safety Scanner** télécharge le scanner gratuit de Microsoft, qui fonctionne même avec un autre antivirus. **Points suspects** : programmes au démarrage et tâches planifiées non signés, placés dans des dossiers temporaires ou lançant des scripts, fichier hosts modifié, proxy, navigateur « géré par votre organisation » (adwares), exclusions de l'antivirus. On peut les désactiver (avec sauvegarde) ou les vérifier sur **VirusTotal** (seule l'empreinte du fichier est envoyée). |

Le bouton **Exporter le rapport** enregistre l'ensemble des résultats dans une page HTML.

## Une solution pour chaque défaut

Dans les onglets Santé, Compatibilité, Journaux et Pilotes, chaque ligne en défaut a un bouton dans la colonne **Solution directe**. On peut aussi double-cliquer sur la ligne. Une fenêtre s'ouvre avec le problème, la solution, le message Windows d'origine et :

- **🔧 Corriger** quand l'outil peut agir lui-même. Exemples :
  - réactiver ou réinstaller un périphérique en erreur (pnputil) ;
  - réparer Windows (DISM + SFC) ;
  - vérifier ou réparer le disque ;
  - réinitialiser Windows Update ;
  - réparer le réseau ;
  - lancer le test de la mémoire ;
  - désactiver l'économie d'énergie PCI Express (erreurs WHEA 17) ;
  - télécharger le pilote graphique officiel ;
  - ouvrir la page BIOS du fabricant ;
  - redémarrer directement dans le BIOS/UEFI (TPM, Secure Boot, XMP/EXPO) ;
  - rechercher les mises à jour ;
  - nettoyer le disque.

  Pour les corrections qui modifient le système, la case **point de restauration** (cochée par défaut) en crée un avant.
- **📋 Comment faire** quand l'intervention est manuelle (dépoussiérer, remplacer une pièce…) : les étapes sont affichées et peuvent être copiées.
- **🤖 Demander à Claude** pour une explication détaillée du problème.

## Masquer les défauts déjà vus

- **Journaux et santé**, bouton **✔ Marquer comme vu** : les erreurs déjà présentes ne sont plus affichées ni comptées dans l'onglet Santé (écrans bleus, coupures…). Seules les nouvelles erreurs apparaissent ensuite. Les journaux de Windows ne sont pas effacés.
- Dans la fenêtre de solution de chaque ligne, **✔ Masquer ce défaut** le retire de la liste. Il réapparaît s'il se reproduit : nouvelle occurrence dans les journaux, ou changement d'état d'un composant.
- La case **Afficher les masqués** (en haut) permet de tout revoir. Le bouton **Tout réafficher** (onglet Journaux) annule tous les masquages.
- Les choix sont propres à chaque PC et sont enregistrés dans `%LOCALAPPDATA%\PCInspecteur\vus.json`.

## Assistant Claude

Le bouton **🤖 Demander à Claude** (en haut de la fenêtre) ouvre un assistant. Le diagnostic du PC peut y être joint : matériel et défauts détectés, sans nom ni fichier personnel. Deux modes :

1. **Mon compte Claude, gratuit ou Pro** : la question et le diagnostic sont copiés, puis claude.ai s'ouvre dans le navigateur. On se connecte avec son compte habituel. C'est gratuit avec un compte gratuit, et avec un compte Pro/Max ce sont les limites de l'abonnement qui s'appliquent. Si la zone de message est vide, faire Ctrl+V.
2. **Clé API Anthropic** : les réponses s'affichent directement dans le logiciel, avec une vraie conversation. Il faut une clé créée sur console.anthropic.com. C'est un compte distinct de l'abonnement Claude Pro, facturé à l'usage (quelques centimes par question). La clé est enregistrée chiffrée par Windows dans `%LOCALAPPDATA%\PCInspecteur\claude-cle.dat` : seul votre compte Windows sur ce PC peut la lire. Elle n'est jamais copiée sur la clé USB et doit donc être saisie sur chaque PC.

Un abonnement Claude Pro ne peut pas servir de clé à un logiciel tiers : c'est pour cela que le mode 1 passe par le navigateur.

## Catalogue vérifié sur les fiches des fabricants

Les caractéristiques qui servent aux contrôles de compatibilité (mémoire maximale, emplacements M.2, ports SATA, dimensions maximales des boîtiers, hauteur des ventirads et dégagement mémoire, longueur et connecteurs des alimentations, hauteur des barrettes, consommation des cartes graphiques) ont été relevées sur les pages officielles des fabricants (décembre 2026). Chaque composant a un lien `url` vers sa fiche, ouvert par le bouton **Fiche** du configurateur. Le champ `verif` vaut `partiel` quand le fabricant ne publie pas toutes les valeurs.

Limites : la longueur et l'épaisseur d'une carte graphique dépendent du modèle (MSI, ASUS, Gigabyte…) ; le catalogue indique des valeurs courantes, à vérifier sur la fiche du modèle acheté. Le catalogue se met à jour avec le logiciel (`catalogVersion`) en gardant les prix déjà saisis.

## Prix du jour et configurations enregistrées

- Le bouton **Idealo** d'une pièce ouvre la recherche Idealo de ce produit. **Prix du jour de toute la config** ouvre un onglet par pièce.
- Le prix trouvé se tape dans la case **Prix (€)** : le total et le reste du budget se recalculent tout de suite. **Enregistrer les prix saisis** les garde pour la prochaine fois et pour la génération automatique.
- **Enregistrer cette config** la garde sous un nom (par exemple « PC de Julien » ou « Devis client Martin »), avec le prix de ce jour-là. À la réouverture, l'outil indique le prix d'origine et le prix actuel.
- Les fichiers se trouvent à côté du script : `composants.json` pour le catalogue et `mes-configs.json` pour les configurations. Avec l'exe, ils sont dans le dossier caché « PC Inspecteur - données » à côté de l'exe, et sont conservés lors des mises à jour de l'exe.
- Si l'adresse de recherche Idealo change, il suffit de modifier `priceSearchUrl` dans `composants.json`.

## Codes erreur

L'onglet « Codes erreur » explique un code ou un journal et propose la solution. On peut :

- taper un code ;
- coller un message ou un journal entier ;
- ouvrir un fichier `.log` ou `.txt`.

Il reconnaît :

- les codes Windows (`0x80070005`, `0xC000021A`…), y compris ceux de Windows Update, de l'activation et du Microsoft Store ;
- les écrans bleus (`0x0000007E`, `IRQL_NOT_LESS_OR_EQUAL`…) ;
- les codes du Gestionnaire de périphériques (`Code 43`…) ;
- les ID d'événements (`ID d'événement 41`…) ;
- les erreurs MySQL / MariaDB (`[1062]`, `ERROR 1064`…) et les codes HTTP.

Les lignes sans code sont regroupées par type de message (les nombres sont ignorés), avec leur nombre d'apparitions. Le bouton « Solution directe » applique la correction quand elle existe. « Demander à Claude » envoie le résumé à l'assistant pour une analyse complète.

## Redémarrer sur le BIOS

Le bouton « ⚙ Redémarrer sur le BIOS », en haut de la fenêtre, propose :

- de redémarrer tout de suite sur le BIOS / UEFI ;
- d'éteindre le PC, le BIOS s'ouvrant au rallumage ;
- de programmer seulement : le BIOS s'ouvre au prochain démarrage, que le PC soit redémarré ou éteint puis rallumé ;
- d'annuler une programmation ;
- d'ouvrir le démarrage avancé de Windows.

La consigne est écrite dans la variable UEFI standard `OsIndications`, comme le fait `shutdown /fw`. Elle ne sert qu'une fois. Sur un PC en BIOS ancien (Legacy), le logiciel indique la touche à utiliser (Suppr ou F2).

## Mises à jour du logiciel

Au démarrage, PC Inspecteur vérifie s'il existe une nouvelle version sur GitHub (fichier `version.json` du dépôt). Si c'est le cas, le bouton **Mises à jour** devient vert. Un clic télécharge la nouvelle version, vérifie son empreinte SHA-256 et remplace l'exe à son emplacement (clé USB comprise). Il ne reste qu'à redémarrer le logiciel. Les configurations et les prix enregistrés sont conservés.

Le dépôt doit être **public** pour que le téléchargement fonctionne sans compte GitHub.

**Publier une nouvelle version :**
1. Augmenter `$AppVersion` dans `PCInspecteur.ps1`.
2. Recompiler l'exe.
3. Mettre à jour `version.json` : numéro de version, empreinte SHA-256 de l'exe (commande PowerShell `Get-FileHash "PC Inspecteur.exe"`) et nouveautés.
4. Envoyer le tout sur `main`.

## Signature du code et confidentialité

### Politique de signature (code signing policy)

Free code signing provided by [SignPath.io](https://about.signpath.io/), certificate by [SignPath Foundation](https://signpath.org/).

- L'exe est compilé à partir des sources de ce dépôt par GitHub Actions (`.github/workflows/compiler-et-signer.yml`), puis signé par SignPath. Aucun exe compilé sur une machine personnelle n'est signé.
- Rôles :
  - auteurs et relecteurs (committers and reviewers) : [tdominique51100-hue](https://github.com/tdominique51100-hue) ;
  - approbateurs (approvers) : [tdominique51100-hue](https://github.com/tdominique51100-hue).
- Chaque demande de signature est approuvée manuellement.
- Les comptes ayant accès au dépôt et à SignPath utilisent l'authentification à deux facteurs.

### Politique de confidentialité (privacy policy)

This program will not transfer any information to other networked systems unless specifically requested by the user or the person installing or operating it.

Connexions réseau du logiciel :

- **Au démarrage**, lecture de `version.json` sur `raw.githubusercontent.com` pour savoir si une mise à jour existe. Aucune donnée n'est envoyée.
- **Sur demande de l'utilisateur uniquement :**
  - téléchargement de la mise à jour depuis GitHub ;
  - questions à l'assistant Claude envoyées à `api.anthropic.com` avec la clé de l'utilisateur ; le résumé du diagnostic n'est joint que si l'utilisateur le choisit ;
  - ouverture dans le navigateur des sites de prix, des sites des fabricants, de Bing et de VirusTotal (seule l'empreinte SHA-256 du fichier est transmise) ;
  - téléchargement de l'outil de suppression de logiciels malveillants de Microsoft (MSERT) depuis `go.microsoft.com` ;
  - mises à jour Windows, winget et Microsoft Defender par les outils de Windows.

Le logiciel ne collecte aucune statistique et n'envoie aucune télémétrie.

## Licence

MIT : voir [LICENSE](LICENSE).

## Recompiler l'exe

Après une modification de `PCInspecteur.ps1` ou de `composants.json`, lancer `exe\build-exe.bat` sous Windows. Il utilise le compilateur C# déjà présent dans Windows (.NET Framework 4) : rien à installer.

## En cas de blocage

- **Windows SmartScreen ou l'antivirus** : l'exe n'est pas signé numériquement, Windows peut donc le signaler comme « éditeur inconnu ». Pour SmartScreen, cliquer sur « Informations complémentaires », puis « Exécuter quand même ».
- **L'antivirus bloque ou met l'exe en quarantaine** (fausse alerte) :
  - le restaurer depuis la quarantaine (Sécurité Windows > Protection contre les virus et menaces > Historique de protection > Autoriser) ;
  - ajouter une exclusion pour le dossier de l'exe ;
  - signaler le faux positif sur https://www.microsoft.com/wdsi/filesubmission.

  Depuis la version 1.1, l'exe exécute le script en interne avec le moteur PowerShell de Windows, sans lancer de PowerShell caché, ce qui réduit ces fausses alertes.
- **Rien ne s'affiche** : faire un clic droit sur `PCInspecteur.ps1`, puis « Exécuter avec PowerShell », pour voir le message d'erreur.
